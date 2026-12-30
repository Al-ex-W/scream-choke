import AppKit
import SwiftUI
import ScreamChokeCore

/// The menu bar popover. Three parts, in the order people need them:
/// what to press, what you said recently, and a menu for everything set once.
///
/// System fonts and controls, set on a slab of the icon's marble.
struct MenuBarView: View {
    @ObservedObject var controller: AppController
    @ObservedObject var permissions: PermissionsManager

    @State private var contentHeight: CGFloat = 0

    private var needsPermissions: Bool {
        !permissions.allGranted || !controller.hotkeyTapActive
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, Metrics.margin)
                .padding(.vertical, 14)

            if needsPermissions {
                separator
                permissionsSection
                    .padding(.horizontal, Metrics.margin)
                    .padding(.vertical, 12)
            }

            if !controller.recentDictations.isEmpty {
                separator
                recentList
            } else if controller.status == .ready && !needsPermissions {
                separator
                Text("Nothing here yet. “Mr. Watson, come here” has been done.")
                    .foregroundStyle(Brand.subdued)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, Metrics.margin)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
            }

            separator
            footer
                .padding(.leading, Metrics.margin)
                .padding(.trailing, 11)
                .padding(.vertical, 8)
        }
        .frame(width: Metrics.width)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        // If the window is ever taller than the content, the extra is stone, not empty glass.
        .frame(maxHeight: .infinity, alignment: .top)
        .background { FitWindowHeight(height: contentHeight) }
        .background { MarbleSlab().ignoresSafeArea() }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .onAppear {
            permissions.refresh()
            controller.retryHotkeyTapIfPossible()
        }
    }

    private var separator: some View {
        Groove()
    }

    // MARK: - Header

    @ViewBuilder
    private var header: some View {
        switch controller.status {
        case .initializing:
            HeaderRow(title: "Starting…", detail: "Loading the speech model") {
                recordButton
            }

        case .ready:
            if controller.hotkeyTapActive {
                HeaderRow(
                    title: controller.selectedPreset.startInstruction,
                    detail: controller.selectedPreset.secondaryInstruction
                ) { recordButton }
            } else {
                HeaderRow(
                    title: "Shortcut is off",
                    detail: "Allow access below to turn it on"
                ) { recordButton }
            }

        case .recording(let locked):
            HeaderRow(
                title: "Recording",
                detail: locked
                    ? "Press \(controller.selectedPreset.spokenName) to finish"
                    : "Release \(controller.selectedPreset.spokenName) to finish"
            ) {
                Button("Cancel") { controller.cancelRecording() }
                Button("Stop") { controller.stopRecordingAndTranscribe() }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
            }

        case .transcribing:
            HeaderRow(title: "Transcribing…", detail: "This only takes a moment") {
                recordButton
            }

        case .needsT3Code(let title, let detail):
            HeaderMessage(title: title, detail: detail) {
                Button("Try Again") { controller.syncFromT3Code() }
                Button("Open Applications") { controller.openApplicationsFolder() }
            }

        case .needsModel:
            HeaderMessage(
                title: "No speech model yet",
                detail: "Download one in T3 Code under Settings → Speech. It’s picked up automatically. Right now this is an emulator with no BIOS."
            ) {
                Button("Open T3 Code") { controller.openT3Code() }
                Button("Check Again") { controller.syncFromT3Code() }
            }

        case .error(let message):
            HeaderMessage(title: "Something went wrong", detail: message) {
                Button(controller.installation == nil ? "Try Again" : "Dismiss") { controller.dismissError() }
            }
        }
    }

    private var recordButton: some View {
        Button("Record") { controller.toggleRecordingFromUI() }
            .disabled(!controller.canRecord)
            .help("Start a hands-free recording")
    }

    // MARK: - Permissions

    private var permissionsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !permissions.microphoneGranted {
                PermissionRow(
                    title: "Microphone",
                    detail: "Your audio stays on this Mac.",
                    buttonTitle: permissions.microphoneState == .denied ? "Open Settings" : "Allow"
                ) { permissions.requestMicrophone() }
            }

            if !permissions.accessibilityGranted {
                PermissionRow(
                    title: "Accessibility",
                    detail: "For the shortcut, and to paste for you.",
                    buttonTitle: "Allow"
                ) { permissions.requestAccessibility() }
            } else if !controller.hotkeyTapActive {
                PermissionRow(
                    title: "Input Monitoring",
                    detail: "The shortcut is still blocked without this.",
                    buttonTitle: "Allow"
                ) { permissions.requestInputMonitoring() }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Already allowed? Relaunch scream-choke. If it isn’t in the list, drag it in from Finder.")
                    .font(.subheadline)
                    .foregroundStyle(Brand.subdued)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    Button("Relaunch") { controller.relaunchApp() }
                    Button("Show in Finder") { permissions.revealAppInFinder() }
                }
                .controlSize(.small)
            }
        }
    }

    // MARK: - Recent dictations

    private var recentList: some View {
        let rows = controller.recentDictations.map(RecentRowModel.init)
        // MenuBarExtra collapses a ScrollView without an explicit height. Row heights are
        // measured, so this matches the content exactly until it reaches the cap.
        let contentHeight = rows.reduce(Metrics.listPadding * 2) { $0 + $1.height }

        return ScrollView(.vertical) {
            VStack(spacing: 0) {
                ForEach(rows) { row in
                    RecentRow(model: row) { controller.copyToClipboard(row.item.text) }
                }
            }
            .padding(Metrics.listPadding)
        }
        .frame(height: min(contentHeight, Metrics.maxListHeight))
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 8) {
            if let installation = controller.installation {
                Text(installation.activeModel?.name ?? "No speech model")
                    .font(.subheadline)
                    .foregroundStyle(Brand.subdued)
                    .lineLimit(1)
                    .help(engineSummary(installation))
            }

            Spacer(minLength: 0)
            settingsMenu
        }
    }

    /// Engine details people occasionally want, kept in a tooltip.
    private func engineSummary(_ installation: T3Installation) -> String {
        let config = installation.config
        let silence = installation.vadModelURL != nil && config.silenceFiltering
        let fillers = controller.isCleanupTaggerReady && config.removeFillerWords
        return [
            "\(controller.isModelWarm ? "Model loaded" : "Model not loaded"), runs on \(controller.displayBackend)",
            "Silence filtering: \(silence ? "on" : "off")",
            "Filler word removal: \(fillers ? "on" : "off")",
            "Custom words: \(config.customWords.count)",
            "Synced from \(installation.appName)"
        ].joined(separator: "\n")
    }

    private var settingsMenu: some View {
        Menu {
            Picker("Shortcut", selection: $controller.selectedPreset) {
                ForEach(HotkeyPreset.allCases) { preset in
                    Text(preset.spokenName).tag(preset)
                }
            }
            .pickerStyle(.menu)
            Picker("Ask With", selection: $controller.askModel) {
                ForEach(controller.askModels) { Text($0.name).tag($0) }
            }
            .pickerStyle(.menu)

            Divider()

            Toggle("Show Recording Indicator", isOn: $controller.showFloatingHUD)
            Toggle("Show Text While Speaking", isOn: $controller.liveStreamingPreview)
                .disabled(!controller.showFloatingHUD)
            Toggle("Play Sounds", isOn: $controller.soundCuesEnabled)
            Toggle("Restore Clipboard After Pasting", isOn: $controller.restoreClipboard)
            Toggle("Open at Login", isOn: Binding(
                get: { controller.launchAtLogin },
                set: { controller.setLaunchAtLogin($0) }
            ))
            .disabled(!controller.canConfigureLaunchAtLogin)
            if let note = controller.launchAtLoginNote {
                Text(note)
            }

            Divider()

            Button("Clear Recent Dictations") { controller.clearRecentDictations() }
                .disabled(controller.recentDictations.isEmpty)
            Button("Sync from T3 Code") { controller.syncFromT3Code() }
            Button("Unload Speech Model") { controller.unloadModel() }
                .disabled(!controller.isModelWarm)
            if controller.installation != nil {
                Button("Open T3 Code") { controller.openT3Code() }
            }

            Divider()

            Button("Quit scream-choke") { controller.quitApp() }
                .keyboardShortcut("q")
        } label: {
            Image(systemName: "gearshape")
                .accessibilityLabel("Settings")
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Settings")
    }
}

// MARK: - Metrics

private enum Metrics {
    static let width: CGFloat = 360
    static let margin: CGFloat = 16

    static let listPadding: CGFloat = 6
    static let maxListHeight: CGFloat = 268
    static let rowInsetX: CGFloat = margin - listPadding
    static let rowInsetY: CGFloat = 7
    static let rowSpacing: CGFloat = 8
    static let timeWidth: CGFloat = 42
    static let lineHeight: CGFloat = 16
    static let rowTextWidth = width - margin * 2 - rowSpacing - timeWidth
}

// MARK: - Header layouts

/// Title and detail with trailing controls.
private struct HeaderRow<Controls: View>: View {
    let title: String
    let detail: String
    @ViewBuilder let controls: Controls

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(Brand.subdued)
            }
            .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)
            controls
        }
    }
}

/// Something needs attention: a full-width explanation with the fix underneath.
private struct HeaderMessage<Controls: View>: View {
    let title: String
    let detail: String
    @ViewBuilder let controls: Controls

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.headline)
                Text(detail)
                    .foregroundStyle(Brand.subdued)
                    .textSelection(.enabled)
            }
            .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) { controls }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct PermissionRow: View {
    let title: String
    let detail: String
    let buttonTitle: String
    let action: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(Brand.subdued)
            }
            .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)
            Button(buttonTitle, action: action)
        }
    }
}

// MARK: - Recent row

private struct RecentRowModel: Identifiable {
    let item: RecentDictation
    let displayText: String
    let lineCount: Int

    var id: UUID { item.id }
    var textHeight: CGFloat { CGFloat(lineCount) * Metrics.lineHeight }
    var height: CGFloat { textHeight + Metrics.rowInsetY * 2 }

    init(_ item: RecentDictation) {
        self.item = item
        displayText = item.text
            .split(whereSeparator: \.isNewline)
            .joined(separator: " ")
        let width = (displayText as NSString)
            .size(withAttributes: [.font: NSFont.preferredFont(forTextStyle: .body)])
            .width
        lineCount = width <= Metrics.rowTextWidth ? 1 : 2
    }

    var timeLabel: String {
        let elapsed = max(0, Date().timeIntervalSince(item.timestamp))
        if elapsed < 60 { return "Now" }
        if elapsed < 3_600 { return "\(Int(elapsed / 60))m" }
        if elapsed < 86_400 { return "\(Int(elapsed / 3_600))h" }
        return item.timestamp.formatted(.dateTime.month(.abbreviated).day())
    }
}

/// Click anywhere on the row to copy it.
private struct RecentRow: View {
    let model: RecentRowModel
    let copy: () -> Void

    @State private var isHovered = false
    @State private var copyCount = 0
    @State private var showsCopied = false

    var body: some View {
        Button {
            copy()
            copyCount += 1
            showsCopied = true
            AccessibilityNotification.Announcement("Copied").post()
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: Metrics.rowSpacing) {
                Text(model.displayText)
                    .lineLimit(model.lineCount)
                    .multilineTextAlignment(.leading)
                    .frame(width: Metrics.rowTextWidth, height: model.textHeight, alignment: .topLeading)

                Text(trailingLabel)
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(isHovered || showsCopied ? AnyShapeStyle(Brand.accent) : AnyShapeStyle(Brand.subdued))
                    .lineLimit(1)
                    .frame(width: Metrics.timeWidth, alignment: .trailing)
            }
        }
        .buttonStyle(RecentRowButtonStyle(isHovered: isHovered))
        .onHover { isHovered = $0 }
        .help("\(model.item.text)\n\n\(model.item.timestamp.formatted(date: .abbreviated, time: .shortened))\nTranscribed in \(max(1, Int(model.item.latencyMs.rounded()))) ms")
        .accessibilityLabel(model.displayText)
        .accessibilityHint("Copies this dictation")
        .task(id: copyCount) {
            guard copyCount > 0 else { return }
            try? await Task.sleep(for: .seconds(1.4))
            if !Task.isCancelled { showsCopied = false }
        }
    }

    private var trailingLabel: String {
        if showsCopied { return "Copied" }
        return isHovered ? "Copy" : model.timeLabel
    }
}

private struct RecentRowButtonStyle: ButtonStyle {
    let isHovered: Bool

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        configuration.label
            .padding(.horizontal, Metrics.rowInsetX)
            .padding(.vertical, Metrics.rowInsetY)
            .background(
                Brand.sky.opacity(configuration.isPressed ? 0.28 : (isHovered ? 0.16 : 0)),
                in: shape
            )
            .contentShape(shape)
    }
}

// MARK: - Shortcut wording

private extension HotkeyPreset {
    var spokenName: String {
        switch self {
        case .rightOption: return "Right Option"
        case .fnKey: return "Fn (Globe)"
        case .rightCommand: return "Right Command"
        case .rightControl: return "Right Control"
        case .optionSpace: return "Option-Space"
        }
    }

    var startInstruction: String {
        isModifierOnly ? "Hold \(spokenName) to dictate" : "Press \(spokenName) to dictate"
    }

    var secondaryInstruction: String {
        isModifierOnly ? "Double-tap to go hands-free, or keep holding to ask" : "Press it again to finish"
    }
}
