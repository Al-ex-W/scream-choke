import AppKit
import SwiftUI

enum HUDPhase: Equatable {
    case hidden
    case listening(locked: Bool)
    case transcribing(backend: String)
    case done(preview: String, latencyMs: Double, backend: String, usedCleanup: Bool, copiedOnly: Bool)
    case error(String)
}

@MainActor
final class FloatingHUDModel: ObservableObject {
    static let barCount = 24

    @Published var phase: HUDPhase = .hidden
    /// Recent microphone levels (0...1), oldest first.
    @Published var levels = [CGFloat](repeating: 0, count: barCount)
    @Published var partialTranscript: String = ""
    /// Set while the recording is a question for T3 Code.
    @Published var askModelName: String?

    func resetLevels() {
        levels = [CGFloat](repeating: 0, count: Self.barCount)
    }

    func pushAudioLevel(_ rawLevel: Float) {
        // Perceptual curve so a normal speaking voice uses most of the height.
        let level = pow(CGFloat(max(0, min(1, rawLevel))), 0.72)
        levels = levels.dropFirst() + [level]
    }
}

final class NonActivatingHUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Shows a small non-activating recording indicator at the bottom center of the
/// screen containing the cursor.
@MainActor
final class FloatingHUDController {
    let model = FloatingHUDModel()

    var onTapToFinish: (() -> Void)?
    var onCancel: (() -> Void)?
    var onCycleModel: ((Int) -> Void)?

    private var panel: NonActivatingHUDPanel?
    private var hostingView: NSHostingView<FloatingHUDView>?
    private var hideWorkItem: DispatchWorkItem?
    private var visibilityGeneration: UInt64 = 0
    private var isEnabled: Bool = true

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        if !enabled {
            hideImmediately()
        }
    }

    func showListening(locked: Bool) {
        guard isEnabled else { return }
        cancelPendingHide()
        model.partialTranscript = ""
        model.askModelName = nil
        model.resetLevels()
        model.phase = .listening(locked: locked)
        present(interactive: locked)
    }

    func updateListeningMode(locked: Bool) {
        guard isEnabled else { return }
        if case .listening = model.phase {
            model.phase = .listening(locked: locked)
            panel?.ignoresMouseEvents = !locked
            relayoutPanel(animated: true)
        }
    }

    /// Turns the recording on screen into a question, or shows a newly picked model.
    func showAsking(modelName: String) {
        guard isEnabled, case .listening = model.phase else { return }
        model.askModelName = modelName
        relayoutPanel(animated: false)
        DispatchQueue.main.async { [weak self] in
            self?.relayoutPanel(animated: false)
        }
    }

    func updateAudioLevel(_ level: Float) {
        guard case .listening = model.phase else { return }
        model.pushAudioLevel(level)
    }

    func updatePartialTranscript(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != model.partialTranscript else { return }
        model.partialTranscript = trimmed
        if panel?.isVisible == true {
            relayoutPanel(animated: false)
            DispatchQueue.main.async { [weak self] in
                self?.relayoutPanel(animated: false)
            }
        }
    }

    func showTranscribing(backend: String) {
        guard isEnabled else { return }
        cancelPendingHide()
        model.phase = .transcribing(backend: backend)
        present(interactive: false)
    }

    func showDone(
        preview: String,
        latencyMs: Double,
        backend: String,
        usedCleanup: Bool,
        copiedOnly: Bool
    ) {
        guard isEnabled else { return }
        cancelPendingHide()
        model.partialTranscript = ""
        model.phase = .done(
            preview: preview,
            latencyMs: latencyMs,
            backend: backend,
            usedCleanup: usedCleanup,
            copiedOnly: copiedOnly
        )
        present(interactive: false)
        scheduleAutoHide(after: copiedOnly ? 2.4 : 1.0)
    }

    func showError(_ message: String) {
        guard isEnabled else { return }
        cancelPendingHide()
        model.partialTranscript = ""
        model.phase = .error(message)
        present(interactive: false)
        scheduleAutoHide(after: 3.2)
    }

    func hideImmediately() {
        cancelPendingHide()
        visibilityGeneration &+= 1
        model.phase = .hidden
        model.partialTranscript = ""
        guard let panel else { return }
        panel.orderOut(nil)
    }

    func hideAnimated() {
        cancelPendingHide()
        visibilityGeneration &+= 1
        let gen = visibilityGeneration
        guard let panel, panel.isVisible else {
            model.phase = .hidden
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.visibilityGeneration == gen else { return }
                panel.orderOut(nil)
                self.model.phase = .hidden
                self.model.partialTranscript = ""
            }
        })
    }

    // MARK: - Panel lifecycle

    private func ensurePanel() -> NonActivatingHUDPanel {
        if let existing = panel {
            return existing
        }

        let rootView = FloatingHUDView(
            model: model,
            onTapToFinish: { [weak self] in self?.onTapToFinish?() },
            onCancel: { [weak self] in self?.onCancel?() },
            onCycleModel: { [weak self] in self?.onCycleModel?($0) }
        )
        let host = NSHostingView(rootView: rootView)
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor

        let p = NonActivatingHUDPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 64),
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.hidesOnDeactivate = false
        p.isFloatingPanel = true
        p.becomesKeyOnlyIfNeeded = true
        p.isMovable = false
        p.isReleasedWhenClosed = false
        p.contentView = host

        self.hostingView = host
        self.panel = p
        return p
    }

    private func present(interactive: Bool) {
        visibilityGeneration &+= 1
        let p = ensurePanel()
        p.ignoresMouseEvents = !interactive

        let wasVisible = p.isVisible && p.alphaValue > 0.05
        relayoutPanel(animated: wasVisible)
        DispatchQueue.main.async { [weak self] in
            self?.relayoutPanel(animated: false)
        }

        if !wasVisible {
            p.alphaValue = 0
            p.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                p.animator().alphaValue = 1
            }
        } else {
            p.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.08
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                p.animator().alphaValue = 1
            }
        }
    }

    private func relayoutPanel(animated: Bool) {
        guard let p = panel, let host = hostingView else { return }
        host.invalidateIntrinsicContentSize()
        host.layoutSubtreeIfNeeded()
        let fit = host.fittingSize
        let width = min(540, ceil(fit.width))
        let height = min(180, ceil(fit.height))

        let targetFrame = computeTargetFrame(width: width, height: height)
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.15
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                p.animator().setFrame(targetFrame, display: true)
            }
        } else {
            p.setFrame(targetFrame, display: true)
        }
    }

    private func computeTargetFrame(width: CGFloat, height: CGFloat) -> NSRect {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens.first

        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let x = round(visible.midX - width / 2.0)
        let y = round(visible.minY + 28.0 - HUDMetrics.shadowRoom)
        return NSRect(x: x, y: y, width: width, height: height)
    }

    private func scheduleAutoHide(after seconds: TimeInterval) {
        cancelPendingHide()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.hideWorkItem = nil
                self.hideAnimated()
            }
        }
        hideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    private func cancelPendingHide() {
        hideWorkItem?.cancel()
        hideWorkItem = nil
    }
}

// MARK: - Content

private enum HUDMetrics {
    /// Transparent space around the capsule so its shadow is never cut off.
    static let shadowRoom: CGFloat = 26
    static let controlHeight: CGFloat = 24
    static let textWidth: CGFloat = 320
    static let liveTextMaxHeight: CGFloat = 32
}

/// Live text sits above the controls. The panel is anchored at the bottom, so the
/// controls stay put while the text grows upward.
struct FloatingHUDView: View {
    @ObservedObject var model: FloatingHUDModel
    let onTapToFinish: () -> Void
    let onCancel: () -> Void
    let onCycleModel: (Int) -> Void

    var body: some View {
        content
            .font(.system(size: 13))
            .foregroundStyle(.white)
            .modifier(HUDSurface())
            .padding(HUDMetrics.shadowRoom)
            .fixedSize()
            .environment(\.colorScheme, .dark)
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .hidden:
            EmptyView()

        case .listening(let locked):
            VStack(spacing: 8) {
                liveText
                if let modelName = model.askModelName {
                    HStack(spacing: 8) {
                        modelButton("chevron.left", step: -1, label: "Previous model")
                        Text(modelName)
                            .fontWeight(.medium)
                            .foregroundStyle(Brand.accent)
                        modelButton("chevron.right", step: 1, label: "Next model")
                        LevelMeter(levels: model.levels)
                            .padding(.leading, 4)
                    }
                    .frame(height: HUDMetrics.controlHeight)
                } else if locked {
                    HStack(spacing: 12) {
                        cancelButton
                        LevelMeter(levels: model.levels)
                        stopButton
                    }
                } else {
                    HStack(spacing: 10) {
                        Circle()
                            .fill(.red)
                            .frame(width: 8, height: 8)
                        LevelMeter(levels: model.levels)
                    }
                    .frame(height: HUDMetrics.controlHeight)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Recording")
                }
            }

        case .transcribing:
            VStack(spacing: 8) {
                liveText
                Text("Transcribing…")
                    .foregroundStyle(.white.opacity(0.7))
                    .frame(height: HUDMetrics.controlHeight)
            }

        case .done(_, _, _, _, let copiedOnly):
            message(copiedOnly ? "Copied. Press ⌘V. Allow Accessibility to auto-paste." : "Pasted", symbol: "checkmark")

        case .error(let text):
            message(text, symbol: "exclamationmark.triangle.fill", tint: .yellow)
        }
    }

    @ViewBuilder
    private var liveText: some View {
        if !model.partialTranscript.isEmpty {
            Text(model.partialTranscript)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: HUDMetrics.textWidth, alignment: .leading)
                // Show the newest two lines; older ones scroll off the top.
                .frame(maxHeight: HUDMetrics.liveTextMaxHeight, alignment: .bottom)
                .clipped()
                .padding(.top, 4)
        }
    }

    private func message(_ text: String, symbol: String, tint: Color = .white) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(text)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: HUDMetrics.textWidth, alignment: .leading)
        }
        .frame(minHeight: HUDMetrics.controlHeight)
    }

    private func modelButton(_ symbol: String, step: Int, label: String) -> some View {
        Button { onCycleModel(step) } label: {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.white.opacity(0.7))
                .frame(width: 16, height: HUDMetrics.controlHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private var cancelButton: some View {
        Button(action: onCancel) {
            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: HUDMetrics.controlHeight, height: HUDMetrics.controlHeight)
                .background(.white.opacity(0.16), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help("Cancel (Esc)")
        .accessibilityLabel("Cancel recording")
    }

    private var stopButton: some View {
        Button(action: onTapToFinish) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(.white)
                .frame(width: 9, height: 9)
                .frame(width: HUDMetrics.controlHeight, height: HUDMetrics.controlHeight)
                .background(.red, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help("Finish and paste")
        .accessibilityLabel("Finish recording")
    }
}

/// Solid dark surface that stays readable over any app. No blur.
struct HUDSurface: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        content
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color(red: 0.085, green: 0.09, blue: 0.105), in: shape)
            .overlay(shape.strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.28), radius: 9, y: 4)
    }
}

/// The last second or so of real microphone level, newest on the right.
/// Redraws only when a new level arrives.
private struct LevelMeter: View {
    let levels: [CGFloat]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(levels.indices, id: \.self) { index in
                Capsule()
                    .frame(width: 2, height: max(2, 20 * levels[index]))
            }
        }
        .frame(height: HUDMetrics.controlHeight)
        // The icon's gradient, lightened to stay crisp at this size.
        .foregroundStyle(LinearGradient(
            colors: [Color(red: 0.86, green: 0.95, blue: 1.0), Color(red: 0.60, green: 0.83, blue: 0.97)],
            startPoint: .leading,
            endPoint: .trailing
        ))
        .animation(.linear(duration: 0.08), value: levels)
        .accessibilityHidden(true)
    }
}
