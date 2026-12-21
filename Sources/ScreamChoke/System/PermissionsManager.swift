import AVFoundation
import ApplicationServices
import AppKit
import Foundation
import IOKit.hid

enum MicrophonePermissionState: Equatable {
    case authorized
    case notDetermined
    case denied
    case restricted

    var isGranted: Bool { self == .authorized }
}

@MainActor
final class PermissionsManager: ObservableObject {
    @Published private(set) var microphoneState: MicrophonePermissionState = .notDetermined
    @Published private(set) var accessibilityGranted: Bool = false
    @Published private(set) var inputMonitoringGranted: Bool = false

    private var pollTask: Task<Void, Never>?
    private var activeObserverTask: Task<Void, Never>?

    init() {
        refresh()
        startMonitoring()
    }

    deinit {
        pollTask?.cancel()
        activeObserverTask?.cancel()
    }

    var microphoneGranted: Bool {
        microphoneState.isGranted
    }

    /// True once microphone works and Accessibility is granted (which covers both CGEventTap hotkeys and Cmd+V paste).
    var allGranted: Bool {
        microphoneGranted && accessibilityGranted
    }

    /// True when the app is running inside a proper `.app` bundle (required for macOS TCC matching).
    var isRunningFromAppBundle: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    var appBundlePath: String {
        Bundle.main.bundleURL.path
    }

    func refresh() {
        let avStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        let mic: MicrophonePermissionState
        switch avStatus {
        case .authorized: mic = .authorized
        case .notDetermined: mic = .notDetermined
        case .denied: mic = .denied
        case .restricted: mic = .restricted
        @unknown default: mic = .denied
        }

        let ax = AXIsProcessTrusted()
        let hidAccess = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
        let cgListen = CGPreflightListenEventAccess()
        let listen = ax || hidAccess || cgListen

        if microphoneState != mic { microphoneState = mic }
        if accessibilityGranted != ax { accessibilityGranted = ax }
        if inputMonitoringGranted != listen { inputMonitoringGranted = listen }
    }

    func requestMicrophone() {
        refresh()
        switch microphoneState {
        case .authorized:
            return
        case .notDetermined:
            // LSUIElement menu-bar apps must activate so macOS presents the consent alert in front.
            NSApp.activate(ignoringOtherApps: true)
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                Task { @MainActor in
                    self?.refresh()
                }
            }
        case .denied, .restricted:
            openPrivacyPane("Privacy_Microphone")
        }
    }

    func requestAccessibility() {
        NSApp.activate(ignoringOtherApps: true)
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        openPrivacyPane("Privacy_Accessibility")
        refresh()
    }

    func requestInputMonitoring() {
        NSApp.activate(ignoringOtherApps: true)
        // Call both IOKit and CoreGraphics request APIs so macOS registers the app in Input Monitoring.
        _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        _ = CGRequestListenEventAccess()
        openPrivacyPane("Privacy_ListenEvent")
        refresh()
    }

    func revealAppInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    /// Relaunches the current `.app` bundle cleanly—often required by macOS TCC right after toggling permissions.
    func relaunchApp(beforeExit: () -> Void) {
        let bundlePath = Bundle.main.bundleURL.path
        beforeExit()

        if isRunningFromAppBundle {
            let pid = ProcessInfo.processInfo.processIdentifier
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [
                "-c",
                "while kill -0 \(pid) 2>/dev/null; do sleep 0.1; done; open -n \"$1\"",
                "scream-choke-relaunch",
                bundlePath
            ]
            try? process.run()
        }
        NSApp.terminate(nil)
    }

    func openPrivacyPane(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }

    private func startMonitoring() {
        pollTask?.cancel()
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                // Poll briskly while onboarding; back off once everything is granted.
                let intervalNs: UInt64 = (self?.allGranted == true) ? 8_000_000_000 : 1_000_000_000
                try? await Task.sleep(nanoseconds: intervalNs)
                guard !Task.isCancelled, let self else { break }
                self.refresh()
            }
        }

        activeObserverTask?.cancel()
        activeObserverTask = Task { @MainActor [weak self] in
            let stream = NotificationCenter.default.notifications(named: NSApplication.didBecomeActiveNotification)
            for await _ in stream {
                guard !Task.isCancelled, let self else { break }
                self.refresh()
            }
        }
    }
}
