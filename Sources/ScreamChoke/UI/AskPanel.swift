import AppKit
import Combine
import SwiftUI
import ScreamChokeCore

/// Shows the answer to a spoken question. It floats above the recording indicator, so dictating
/// still works while an answer is up. A finished answer leaves after the time it takes to read;
/// anything that needs the user stays.
@MainActor
final class AskPanelController {
    var onVisibilityChanged: ((Bool) -> Void)?
    var onOpenThread: ((URL?) -> Void)?

    private var panel: NonActivatingHUDPanel?
    private var session: AskSession?
    private var phaseObserver: AnyCancellable?
    private var hideTask: Task<Void, Never>?

    func show(_ session: AskSession) {
        self.session = session
        let host = NSHostingView(rootView: AskPanelView(
            session: session,
            onDismiss: { [weak self] in self?.dismiss() },
            onOpenThread: { [weak self] in self?.onOpenThread?(session.link) },
            onHeightChange: { [weak self] in self?.layout(height: $0) }
        ))
        let panel = self.panel ?? makePanel()
        self.panel = panel
        panel.contentView = host
        host.layoutSubtreeIfNeeded()
        layout(height: host.fittingSize.height)
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        onVisibilityChanged?(true)
        // @Published fires before the value changes, so work from the phase it hands over.
        phaseObserver = session.$phase.removeDuplicates().sink { [weak self, weak session] phase in
            guard let self, let session else { return }
            self.hideTask?.cancel()
            if phase == .done { self.hideOnceRead(session.answer) }
        }
    }

    private func hideOnceRead(_ answer: String) {
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(ReadingTime.seconds(for: answer)))
            // Pointing at the panel means it's still being read, scrolled or copied from.
            while let self, !Task.isCancelled, self.isPointedAt {
                try? await Task.sleep(for: .seconds(1))
            }
            guard let self, !Task.isCancelled, let panel = self.panel else { return }
            await NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.25
                panel.animator().alphaValue = 0
            }
            guard !Task.isCancelled else { return }
            self.dismiss()
        }
    }

    private var isPointedAt: Bool {
        guard let panel else { return false }
        let room = AskPanelView.shadowRoom
        return panel.frame.insetBy(dx: room, dy: room).contains(NSEvent.mouseLocation)
    }

    func dismiss() {
        hideTask?.cancel()
        phaseObserver = nil
        guard let panel, panel.isVisible else { return }
        panel.orderOut(nil)
        panel.contentView = nil
        session?.dismiss()
        onVisibilityChanged?(false)
    }

    private func makePanel() -> NonActivatingHUDPanel {
        let panel = NonActivatingHUDPanel(
            contentRect: NSRect(x: 0, y: 0, width: AskPanelView.outerWidth, height: 120),
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        return panel
    }

    /// Grows upward from a fixed bottom edge, clear of the recording indicator.
    private func layout(height: CGFloat) {
        guard let panel, height > 0 else { return }
        let screen = (panel.isVisible ? panel.screen : nil)
            ?? NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let width = AskPanelView.outerWidth
        panel.setFrame(
            NSRect(x: round(visible.midX - width / 2), y: round(visible.minY + 84), width: width, height: ceil(height)),
            display: true
        )
    }
}

struct AskPanelView: View {
    static let textWidth: CGFloat = 380
    static let shadowRoom: CGFloat = 26
    static let outerWidth: CGFloat = textWidth + 28 + shadowRoom * 2
    private static let maxAnswerHeight: CGFloat = 300

    @ObservedObject var session: AskSession
    let onDismiss: () -> Void
    let onOpenThread: () -> Void
    let onHeightChange: (CGFloat) -> Void

    @State private var answerHeight: CGFloat = 0
    @State private var showsCopied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(session.question)
                    .font(.system(size: 12))
                    .foregroundStyle(Brand.subdued)
                    .lineLimit(2)
                Spacer(minLength: 0)
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white.opacity(0.7))
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .help("Close (Esc)")
                .accessibilityLabel("Close answer")
            }

            if !session.answer.isEmpty {
                ScrollView(.vertical) {
                    Text(session.answer)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { answerHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(max(answerHeight, 16), Self.maxAnswerHeight))
            }

            if let status {
                Text(status)
                    .foregroundStyle(isProblem ? Color.yellow : Brand.subdued)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if showsButtons {
                HStack(spacing: 14) {
                    if !session.answer.isEmpty {
                        Button(showsCopied ? "Copied" : "Copy", action: copy)
                    }
                    Button("Open in T3 Code", action: onOpenThread)
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Brand.accent)
            }
        }
        .buttonStyle(.plain)
        .font(.system(size: 13))
        .foregroundStyle(.white)
        .frame(width: Self.textWidth, alignment: .leading)
        .padding(.vertical, 4)
        .modifier(HUDSurface())
        .padding(Self.shadowRoom)
        .fixedSize()
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onHeightChange($0) }
        .environment(\.colorScheme, .dark)
    }

    private var status: String? {
        switch session.phase {
        case .idle, .done: return nil
        case .sending: return "Sending…"
        case .answering: return session.answer.isEmpty ? "Thinking…" : nil
        case .needsSupervised:
            return "This thread is in Full access, so a misheard word could run a command. Open it, switch it to Supervised, and your question goes out by itself."
        case .needsAnswer: return "T3 Code needs your OK before it goes on."
        case .failed(let message): return message
        }
    }

    private var isProblem: Bool {
        switch session.phase {
        case .needsSupervised, .needsAnswer, .failed: return true
        default: return false
        }
    }

    private var showsButtons: Bool { isProblem || session.phase == .done }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(session.answer, forType: .string)
        showsCopied = true
        Task {
            try? await Task.sleep(for: .seconds(1.4))
            showsCopied = false
        }
    }
}
