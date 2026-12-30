import AppKit
import Combine
import ServiceManagement
import SwiftUI
import ScreamChokeCore

// MARK: - App Entry Point

@main
struct ScreamChokeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var controller = AppController()

    var body: some Scene {
        MenuBarExtra {
            MenuBarView(controller: controller, permissions: controller.permissions)
        } label: {
            Image(systemName: controller.menuBarSymbolName)
                .symbolRenderingMode(.hierarchical)
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Ensure accessory (menu-bar-only) policy even when launched unbundled via `swift run`.
        if NSApp.activationPolicy() != .accessory {
            NSApp.setActivationPolicy(.accessory)
        }
    }
}

// MARK: - Models

enum AppStatus: Equatable {
    case initializing
    case ready
    case needsT3Code(title: String, detail: String)
    case needsModel
    case recording(locked: Bool)
    case transcribing
    case error(String)
}

struct RecentDictation: Identifiable, Codable, Equatable {
    let id: UUID
    let text: String
    let timestamp: Date
    let latencyMs: Double
    let backend: String
    let usedCleanup: Bool
}

// MARK: - Background SpeechPipeline Worker

private struct PipelineSnapshot: Sendable {
    let installation: T3Installation
    let isModelWarm: Bool
    let isCleanupReady: Bool
    let backend: String
}

/// Serializes all `SpeechPipeline` work (discovery, Metal/ONNX warming, live streaming, batch
/// transcription, config file watching, and unloading) off the main thread without actor contention.
private final class PipelineWorker: @unchecked Sendable {
    private let pipeline = SpeechPipeline()
    private let queue = DispatchQueue(label: "dev.scream-choke.speech.pipeline", qos: .userInitiated)
    private let tokenLock = NSLock()

    private var currentRecordingToken: UInt64 = 0
    /// Accessed exclusively on `queue`.
    private var activeStreamToken: UInt64?
    /// Accessed exclusively on `queue`.
    private var isConfigWatcherStarted = false
    /// Accessed exclusively on `queue`.
    private var didShutdown = false

    func bootstrap(
        onConfigChange: @escaping @Sendable (PipelineSnapshot) -> Void,
        completion: @escaping @Sendable (Result<PipelineSnapshot, Error>) -> Void
    ) {
        queue.async { [weak self] in
            guard let self, !self.didShutdown else { return }
            do {
                let inst = try self.pipeline.initialize(warmModel: true)
                let snap = self.makeSnapshot(inst)
                self.startConfigWatcherIfNeededLocked(onChange: onConfigChange)
                completion(.success(snap))
            } catch {
                self.startConfigWatcherIfNeededLocked(onChange: onConfigChange)
                completion(.failure(error))
            }
        }
    }

    func sync(
        onConfigChange: @escaping @Sendable (PipelineSnapshot) -> Void,
        completion: @escaping @Sendable (Result<PipelineSnapshot, Error>) -> Void
    ) {
        queue.async { [weak self] in
            guard let self, !self.didShutdown else { return }
            do {
                let inst: T3Installation
                if self.pipeline.installation == nil {
                    inst = try self.pipeline.initialize(warmModel: true)
                } else {
                    inst = try self.pipeline.refreshFromT3Code()
                }
                let snap = self.makeSnapshot(inst)
                self.startConfigWatcherIfNeededLocked(onChange: onConfigChange)
                completion(.success(snap))
            } catch {
                completion(.failure(error))
            }
        }
    }

    func unloadModel(completion: @escaping @Sendable (Bool) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            self.pipeline.unloadModel()
            completion(self.pipeline.isModelWarm)
        }
    }

    func setRecordingToken(_ token: UInt64) {
        tokenLock.withLock {
            currentRecordingToken = token
        }
    }

    func beginStreaming(
        token: UInt64,
        onPartial: @escaping @Sendable (String) -> Void
    ) {
        queue.async { [weak self] in
            guard let self, !self.didShutdown else { return }
            let stillActive = self.tokenLock.withLock { self.currentRecordingToken == token }
            guard stillActive else { return }
            let started = self.pipeline.beginStreamingSession(onPartial: onPartial)
            self.activeStreamToken = started ? token : nil
        }
    }

    func feedAudioChunk(_ chunk: [Float]) {
        let token = tokenLock.withLock { currentRecordingToken }
        guard token != 0 else { return }
        queue.async { [weak self] in
            guard let self, !self.didShutdown, self.activeStreamToken == token else { return }
            self.pipeline.feedStreamingAudio(chunk)
        }
    }

    func finishAndTranscribe(
        token: UInt64,
        samples: [Float],
        completion: @escaping @Sendable (Result<(DictationOutput, PipelineSnapshot?), Error>) -> Void
    ) {
        queue.async { [weak self] in
            guard let self, !self.didShutdown else { return }
            do {
                let output: DictationOutput
                if self.activeStreamToken == token {
                    self.activeStreamToken = nil
                    output = try self.pipeline.finishStreamingSession(fallbackSamples: samples)
                } else {
                    output = try self.pipeline.transcribe(samples: samples)
                }
                let snap = self.pipeline.installation.map { self.makeSnapshot($0, backendOverride: output.backend) }
                completion(.success((output, snap)))
            } catch {
                completion(.failure(error))
            }
        }
    }

    func cancelStreaming(token: UInt64?) {
        setRecordingToken(0)
        queue.async { [weak self] in
            guard let self else { return }
            if token == nil || self.activeStreamToken == token || self.activeStreamToken != nil {
                if self.activeStreamToken != nil {
                    self.activeStreamToken = nil
                    self.pipeline.cancelStreamingSession()
                }
            }
        }
    }

    func shutdown() {
        setRecordingToken(0)
        pipeline.stopWatchingT3Config()
        queue.sync {
            guard !self.didShutdown else { return }
            self.didShutdown = true
            if self.activeStreamToken != nil {
                self.activeStreamToken = nil
                self.pipeline.cancelStreamingSession()
            }
            self.pipeline.unloadModel()
            self.isConfigWatcherStarted = false
        }
    }

    private func startConfigWatcherIfNeededLocked(
        onChange: @escaping @Sendable (PipelineSnapshot) -> Void
    ) {
        guard !isConfigWatcherStarted else { return }
        isConfigWatcherStarted = true
        pipeline.startWatchingT3Config { [weak self] updatedInst in
            guard let self else { return }
            onChange(self.makeSnapshot(updatedInst))
        }
    }

    private func makeSnapshot(_ inst: T3Installation, backendOverride: String? = nil) -> PipelineSnapshot {
        PipelineSnapshot(
            installation: inst,
            isModelWarm: pipeline.isModelWarm,
            isCleanupReady: pipeline.isCleanupTaggerReady,
            backend: backendOverride ?? pipeline.activeBackend
        )
    }
}

// MARK: - AppController

@MainActor
final class AppController: ObservableObject {
    @Published private(set) var status: AppStatus = .initializing
    @Published private(set) var installation: T3Installation?
    @Published private(set) var isModelWarm: Bool = false
    @Published private(set) var isCleanupTaggerReady: Bool = false
    @Published private(set) var activeBackend: String = "unknown"
    @Published private(set) var hotkeyTapActive: Bool = false
    @Published private(set) var hotkeyTapMode: HotkeyTapMode = .inactive
    @Published private(set) var recentDictations: [RecentDictation] = []
    @Published private(set) var launchAtLogin: Bool = false
    @Published private(set) var launchAtLoginNote: String?

    @Published var selectedPreset: HotkeyPreset {
        didSet {
            UserDefaults.standard.set(selectedPreset.rawValue, forKey: DefaultsKey.hotkeyPreset)
            hotkeyManager.preset = selectedPreset
        }
    }

    @Published var restoreClipboard: Bool {
        didSet {
            UserDefaults.standard.set(restoreClipboard, forKey: DefaultsKey.restoreClipboard)
        }
    }

    @Published var soundCuesEnabled: Bool {
        didSet {
            UserDefaults.standard.set(soundCuesEnabled, forKey: DefaultsKey.soundCues)
        }
    }

    @Published var showFloatingHUD: Bool {
        didSet {
            UserDefaults.standard.set(showFloatingHUD, forKey: DefaultsKey.showFloatingHUD)
            hud.setEnabled(showFloatingHUD)
        }
    }

    @Published var liveStreamingPreview: Bool {
        didSet {
            UserDefaults.standard.set(liveStreamingPreview, forKey: DefaultsKey.liveStreamingPreview)
        }
    }

    @Published var askModel: AskModel {
        didSet { UserDefaults.standard.set(askModel.id, forKey: DefaultsKey.askModel) }
    }
    @Published private(set) var askModels = AskModel.all

    let permissions = PermissionsManager()

    private let worker = PipelineWorker()
    private let audioRecorder = AudioRecorder()
    private let hotkeyManager = HotkeyManager()
    private let hud = FloatingHUDController()
    private let askPanel = AskPanelController()
    private var askSession: AskSession?
    private var askAppURL: URL?
    /// The recording under way is a question, not something to paste.
    private var isAsking = false

    private var cancellables = Set<AnyCancellable>()
    private var activeSessionToken: UInt64 = 0
    private var lastNonTransientStatus: AppStatus = .initializing

    private lazy var startSound: NSSound? = Self.makeSubtleSound(named: "Tink", volume: 0.22)
    private lazy var stopSound: NSSound? = Self.makeSubtleSound(named: "Pop", volume: 0.22)
    private lazy var cancelSound: NSSound? = Self.makeSubtleSound(named: "Bottle", volume: 0.16)

    private enum DefaultsKey {
        static let hotkeyPreset = "scream-choke.hotkeyPreset"
        static let restoreClipboard = "scream-choke.restoreClipboard"
        static let soundCues = "scream-choke.soundCues"
        static let showFloatingHUD = "scream-choke.showFloatingHUD"
        static let liveStreamingPreview = "scream-choke.liveStreamingPreview"
        static let askModel = "scream-choke.ask.model"
        static let recentDictations = "scream-choke.recentDictations"
    }

    init() {
        let defaults = UserDefaults.standard
        if let rawPreset = defaults.string(forKey: DefaultsKey.hotkeyPreset),
           let preset = HotkeyPreset(rawValue: rawPreset) {
            self.selectedPreset = preset
        } else {
            self.selectedPreset = .rightOption
        }

        self.restoreClipboard = defaults.object(forKey: DefaultsKey.restoreClipboard) as? Bool ?? true
        self.soundCuesEnabled = defaults.object(forKey: DefaultsKey.soundCues) as? Bool ?? true
        self.showFloatingHUD = defaults.object(forKey: DefaultsKey.showFloatingHUD) as? Bool ?? true
        self.liveStreamingPreview = defaults.object(forKey: DefaultsKey.liveStreamingPreview) as? Bool ?? true
        self.recentDictations = Self.loadRecentDictations()
        let savedModel = defaults.string(forKey: DefaultsKey.askModel)
        self.askModel = AskModel.all.first { $0.id == savedModel } ?? .default

        hud.setEnabled(showFloatingHUD)
        hotkeyManager.preset = selectedPreset

        refreshLaunchAtLoginStatus()
        wireCallbacks()
        observePermissions()
        observeTermination()
        bootstrapPipeline()
    }

    // MARK: - Computed Properties

    var menuBarSymbolName: String {
        switch status {
        case .recording:
            return "waveform.circle.fill"
        case .transcribing:
            return "ellipsis.circle.fill"
        case .error, .needsT3Code, .needsModel:
            return "exclamationmark.triangle"
        case .initializing, .ready:
            return "waveform"
        }
    }

    var canRecord: Bool {
        guard installation?.isReady == true else { return false }
        switch status {
        case .ready, .error:
            return true
        default:
            return false
        }
    }

    var displayBackend: String {
        let lower = activeBackend.lowercased()
        if lower.contains("metal") { return "Metal" }
        if lower.contains("cpu") { return "CPU" }
        if installation?.config.acceleration == "cpu" { return "CPU" }
        #if arch(arm64)
        return "Metal"
        #else
        return "CPU"
        #endif
    }

    var canConfigureLaunchAtLogin: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    // MARK: - Wiring

    private func wireCallbacks() {
        let worker = self.worker

        audioRecorder.onAudioLevel = { [weak self] level in
            Task { @MainActor in
                self?.hud.updateAudioLevel(level)
            }
        }

        audioRecorder.onAudioChunk = { chunk in
            worker.feedAudioChunk(chunk)
        }

        // Five minutes is the cap. Transcribe what we have instead of quietly dropping the rest.
        audioRecorder.onLimitReached = { [weak self] in
            Task { @MainActor in
                self?.stopRecordingAndTranscribe()
            }
        }

        hotkeyManager.onStartRecording = { [weak self] locked in
            Task { @MainActor in
                self?.startRecording(locked: locked)
            }
        }
        hotkeyManager.onStopRecording = { [weak self] in
            Task { @MainActor in
                self?.stopRecordingAndTranscribe()
            }
        }
        hotkeyManager.onCancelRecording = { [weak self] in
            Task { @MainActor in
                self?.cancelRecording()
            }
        }
        hotkeyManager.onAskHeld = { [weak self] in
            Task { @MainActor in
                self?.beginAsking()
            }
        }
        hotkeyManager.onCycleAskModel = { [weak self] step in
            Task { @MainActor in
                self?.cycleAskModel(step)
            }
        }
        hotkeyManager.onTapStatusChanged = { [weak self] active in
            Task { @MainActor in
                self?.hotkeyTapActive = active
            }
        }
        hotkeyManager.onTapModeChanged = { [weak self] mode in
            Task { @MainActor in
                self?.hotkeyTapMode = mode
            }
        }

        hud.onTapToFinish = { [weak self] in
            self?.stopRecordingAndTranscribe()
        }
        hud.onCancel = { [weak self] in
            self?.cancelRecording()
        }

        hud.onCycleModel = { [weak self] step in
            self?.cycleAskModel(step)
        }
        askPanel.onVisibilityChanged = { [weak self] visible in
            self?.hotkeyManager.onDismissAnswer = visible ? { self?.askPanel.dismiss() } : nil
        }
        askPanel.onOpenThread = { [weak self] link in
            self?.openInT3Code(link)
        }

        _ = hotkeyManager.start()
    }

    private func observePermissions() {
        Publishers.CombineLatest(permissions.$accessibilityGranted, permissions.$inputMonitoringGranted)
            .dropFirst()
            // @Published fires before the value changes, and the retry reads the new one.
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _ in
                self?.retryHotkeyTapIfPossible()
            }
            .store(in: &cancellables)
    }

    private func observeTermination() {
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in
                self?.cleanupForExit()
            }
            .store(in: &cancellables)
    }

    private func cleanupForExit() {
        hotkeyManager.stop()
        audioRecorder.cancel()
        hud.hideImmediately()
        worker.shutdown()
    }

    func retryHotkeyTapIfPossible() {
        // Retry if inactive, or upgrade from passive .listenOnly to full .activeIntercept once Accessibility is granted.
        let needsStart = !hotkeyTapActive
        let canUpgrade = (hotkeyTapMode == .listenOnly && permissions.accessibilityGranted)
        if needsStart || canUpgrade {
            _ = hotkeyManager.start()
        }
    }

    func relaunchApp() {
        permissions.relaunchApp { [weak self] in
            self?.cleanupForExit()
        }
    }

    // MARK: - Pipeline Initialization & Live Sync

    private func makeConfigChangeHandler() -> @Sendable (PipelineSnapshot) -> Void {
        { [weak self] snapshot in
            Task { @MainActor in
                self?.applySnapshot(snapshot)
            }
        }
    }

    private func bootstrapPipeline() {
        status = .initializing
        worker.bootstrap(onConfigChange: makeConfigChangeHandler()) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .success(let snapshot):
                    self.applySnapshot(snapshot)
                case .failure(let error):
                    self.applySyncError(error)
                }
            }
        }
    }

    func syncFromT3Code() {
        worker.sync(onConfigChange: makeConfigChangeHandler()) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .success(let snapshot):
                    self.applySnapshot(snapshot)
                case .failure(let error):
                    self.applySyncError(error)
                }
            }
        }
    }

    private func applySnapshot(_ snapshot: PipelineSnapshot) {
        self.installation = snapshot.installation
        self.isModelWarm = snapshot.isModelWarm
        self.isCleanupTaggerReady = snapshot.isCleanupReady
        self.activeBackend = snapshot.backend

        let resolved: AppStatus = snapshot.installation.isReady ? .ready : .needsModel
        self.lastNonTransientStatus = resolved

        // Don't clobber an active recording/transcription session when background sync fires.
        switch self.status {
        case .recording, .transcribing:
            break
        default:
            self.status = resolved
        }
    }

    private func applySyncError(_ error: Error) {
        if let discoveryErr = error as? T3DiscoveryError {
            self.installation = nil
            self.isModelWarm = false
            self.isCleanupTaggerReady = false
            let title: String
            switch discoveryErr {
            case .t3CodeAppNotFound: title = "T3 Code not found"
            case .transcribeDylibNotFound: title = "T3 Code has changed"
            }
            self.status = .needsT3Code(title: title, detail: discoveryErr.localizedDescription)
            self.lastNonTransientStatus = self.status
        } else {
            self.status = .error(error.localizedDescription)
            // Nothing is loaded yet, so there is no working state to go back to.
            if installation == nil {
                self.lastNonTransientStatus = self.status
            }
        }
    }

    func unloadModel() {
        worker.unloadModel { [weak self] warm in
            Task { @MainActor in
                self?.isModelWarm = warm
            }
        }
    }

    // MARK: - Recording & Transcription Flow

    func toggleRecordingFromUI() {
        if case .recording = status {
            stopRecordingAndTranscribe()
        } else {
            startRecording(locked: true)
        }
    }

    func startRecording(locked: Bool) {
        if case .recording(let currentlyLocked) = status {
            if locked && !currentlyLocked {
                status = .recording(locked: true)
                hud.updateListeningMode(locked: true)
            }
            return
        }

        if case .transcribing = status {
            hotkeyManager.externalDidStop()
            return
        }

        if case .initializing = status {
            hud.showError("Still loading the model. Try again in a second.")
            hotkeyManager.externalDidStop()
            return
        }

        permissions.refresh()
        guard permissions.microphoneGranted else {
            permissions.requestMicrophone()
            let msg = "Allow microphone access: click the menu bar icon."
            hud.showError(msg)
            status = .error(msg)
            hotkeyManager.externalDidStop()
            return
        }

        guard installation?.isReady == true else {
            let msg = installation == nil
                ? "Can’t load T3 Code. Click the menu bar icon for details."
                : "No speech model. Download one in T3 Code → Settings → Speech."
            hud.showError(msg)
            hotkeyManager.externalDidStop()
            return
        }

        isAsking = false
        activeSessionToken &+= 1
        let token = activeSessionToken
        let wantsStreaming = liveStreamingPreview && (installation?.config.streaming ?? true)
        worker.setRecordingToken(wantsStreaming ? token : 0)

        if wantsStreaming {
            // Enqueue stream initialization BEFORE starting audio capture so chunk #0
            // can never reach `PipelineWorker.queue` before `activeStreamToken` is set.
            worker.beginStreaming(token: token) { [weak self] partial in
                Task { @MainActor in
                    guard let self,
                          self.activeSessionToken == token,
                          case .recording = self.status else { return }
                    self.hud.updatePartialTranscript(partial)
                }
            }
        }

        do {
            try audioRecorder.start()
            status = .recording(locked: locked)
            playCue(startSound)
            hud.showListening(locked: locked)
        } catch {
            if wantsStreaming {
                worker.cancelStreaming(token: token)
            } else {
                worker.setRecordingToken(0)
            }
            hotkeyManager.externalDidStop()
            let msg = error.localizedDescription
            status = .error(msg)
            hud.showError(msg)
        }
    }

    func stopRecordingAndTranscribe() {
        guard case .recording = status else { return }
        hotkeyManager.externalDidStop()

        let token = activeSessionToken
        let samples = audioRecorder.stop()
        worker.setRecordingToken(0)
        playCue(stopSound)

        // Too short (< ~80ms) — ignore accidental tap silently.
        if samples.count < 1_280 {
            worker.cancelStreaming(token: token)
            status = lastNonTransientStatus
            hud.hideAnimated()
            return
        }

        status = .transcribing
        hud.showTranscribing(backend: displayBackend)

        worker.finishAndTranscribe(token: token, samples: samples) { [weak self] result in
            Task { @MainActor in
                guard let self, self.activeSessionToken == token else { return }
                switch result {
                case .success(let (output, snapshot)):
                    if let snapshot {
                        self.installation = snapshot.installation
                        self.isModelWarm = snapshot.isModelWarm
                        self.isCleanupTaggerReady = snapshot.isCleanupReady
                        self.activeBackend = snapshot.backend
                    }
                    if self.isAsking {
                        self.sendQuestion(output)
                    } else {
                        self.handleDictationOutput(output)
                    }
                case .failure(let error):
                    let msg = error.localizedDescription
                    self.status = .error(msg)
                    self.hud.showError(msg)
                }
            }
        }
    }

    func cancelRecording() {
        guard case .recording = status else { return }
        let cancelledToken = activeSessionToken
        activeSessionToken &+= 1
        hotkeyManager.externalDidStop()
        audioRecorder.cancel()
        worker.cancelStreaming(token: cancelledToken)
        playCue(cancelSound)
        status = lastNonTransientStatus
        hud.hideAnimated()
    }

    // MARK: - Asking T3 Code

    private func beginAsking() {
        guard case .recording = status, let installation else { return }
        isAsking = true
        askPanel.dismiss()
        askModels = AskModel.available(
            in: installation.userDataDir.deletingLastPathComponent().appendingPathComponent("caches", isDirectory: true)
        )
        if !askModels.contains(askModel) { askModel = askModels[0] }
        hud.showAsking(modelName: askModel.name)
    }

    private func cycleAskModel(_ step: Int) {
        guard isAsking, case .recording = status else { return }
        askModel = AskModel.neighbour(of: askModel, step: step, in: askModels)
        hud.showAsking(modelName: askModel.name)
    }

    private func sendQuestion(_ output: DictationOutput) {
        isAsking = false
        status = .ready
        lastNonTransientStatus = .ready
        hud.hideAnimated()

        let text = output.cleanedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let installation else { return }
        if askSession == nil || askAppURL != installation.appBundleURL {
            askAppURL = installation.appBundleURL
            askSession = AskSession(client: T3CommandLineClient(
                appURL: installation.appBundleURL,
                userDataDir: installation.userDataDir,
                projectDir: URL.applicationSupportDirectory.appending(path: "scream-choke/Ask", directoryHint: .isDirectory)
            ))
        }
        guard let askSession else { return }
        askSession.ask(text, model: askModel)
        askPanel.show(askSession)
    }

    private func openInT3Code(_ link: URL?) {
        guard let link, let appURL = installation?.appBundleURL else { return openT3Code() }
        // Handing the link to the app itself skips the browser page that would ask where to open it.
        NSWorkspace.shared.open([link], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
    }

    private func handleDictationOutput(_ output: DictationOutput) {
        status = .ready
        lastNonTransientStatus = .ready

        let text = output.cleanedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            // VAD filtered silence or no intelligible speech — hide quietly without pasting.
            hud.hideAnimated()
            return
        }

        let pasted = TextInjector.inject(text, restoreClipboard: restoreClipboard)
        recordRecentDictation(
            text: text,
            latencyMs: output.totalMs,
            backend: output.backend,
            usedCleanup: output.usedMLCleanup
        )
        hud.showDone(
            preview: text,
            latencyMs: output.totalMs,
            backend: output.backend,
            usedCleanup: output.usedMLCleanup,
            copiedOnly: !pasted
        )
    }

    // MARK: - Recent Dictations & Clipboard

    private func recordRecentDictation(
        text: String,
        latencyMs: Double,
        backend: String,
        usedCleanup: Bool
    ) {
        let entry = RecentDictation(
            id: UUID(),
            text: text,
            timestamp: Date(),
            latencyMs: latencyMs,
            backend: backend,
            usedCleanup: usedCleanup
        )
        recentDictations.insert(entry, at: 0)
        if recentDictations.count > 15 {
            recentDictations = Array(recentDictations.prefix(15))
        }
        saveRecentDictations()
    }

    func clearRecentDictations() {
        recentDictations.removeAll()
        saveRecentDictations()
    }

    func copyToClipboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    private static func loadRecentDictations() -> [RecentDictation] {
        guard let data = UserDefaults.standard.data(forKey: DefaultsKey.recentDictations),
              let decoded = try? JSONDecoder().decode([RecentDictation].self, from: data) else {
            return []
        }
        return Array(decoded.prefix(15))
    }

    private func saveRecentDictations() {
        if let data = try? JSONEncoder().encode(recentDictations) {
            UserDefaults.standard.set(data, forKey: DefaultsKey.recentDictations)
        }
    }

    // MARK: - Launch at Login

    private func refreshLaunchAtLoginStatus() {
        guard canConfigureLaunchAtLogin else {
            launchAtLogin = false
            launchAtLoginNote = "Run ./scripts/install.sh to enable Open at Login"
            return
        }
        let service = SMAppService.mainApp
        launchAtLogin = (service.status == .enabled)
        if service.status == .requiresApproval {
            launchAtLoginNote = "Approve scream-choke in System Settings → Login Items"
        } else {
            launchAtLoginNote = nil
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        guard canConfigureLaunchAtLogin else {
            launchAtLogin = false
            launchAtLoginNote = "Run ./scripts/install.sh to enable Open at Login"
            return
        }
        let service = SMAppService.mainApp
        do {
            if enabled {
                try service.register()
            } else {
                try service.unregister()
            }
            refreshLaunchAtLoginStatus()
        } catch {
            refreshLaunchAtLoginStatus()
            launchAtLoginNote = "Couldn’t change Open at Login: \(error.localizedDescription)"
        }
    }

    // MARK: - Helpers

    func dismissError() {
        guard installation != nil else {
            status = .initializing
            syncFromT3Code()
            return
        }
        status = lastNonTransientStatus
    }

    func openT3Code() {
        if let appURL = installation?.appBundleURL {
            NSWorkspace.shared.openApplication(
                at: appURL,
                configuration: NSWorkspace.OpenConfiguration(),
                completionHandler: nil
            )
        } else {
            openApplicationsFolder()
        }
    }

    func openApplicationsFolder() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications", isDirectory: true))
    }

    func quitApp() {
        cleanupForExit()
        NSApp.terminate(nil)
    }

    private func playCue(_ sound: NSSound?) {
        guard soundCuesEnabled, let sound else { return }
        if sound.isPlaying {
            sound.stop()
        }
        sound.play()
    }

    private static func makeSubtleSound(named name: String, volume: Float) -> NSSound? {
        guard let sound = NSSound(named: NSSound.Name(name)) else { return nil }
        sound.volume = volume
        return sound
    }
}
