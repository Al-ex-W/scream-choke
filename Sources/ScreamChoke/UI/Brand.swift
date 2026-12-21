import AppKit
import SwiftUI

/// The app icon's colors, used sparingly so the UI reads as related to it.
/// Keep in step with `waveform` in scripts/generate-icon.swift.
enum Brand {
    static let babyBlue = Color(red: 0.60, green: 0.83, blue: 0.97)
    static let sky = Color(red: 0.36, green: 0.65, blue: 0.88)
    static let deepBlue = Color(red: 0.20, green: 0.44, blue: 0.70)

    /// Supporting text on the marble, brighter than the system's secondary so it holds up on a vein.
    static let subdued = Color.white.opacity(0.74)

    /// For small text: baby blue on dark, a deeper blue on light.
    static let accent = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.64, green: 0.85, blue: 0.98, alpha: 1)
            : NSColor(srgbRed: 0.10, green: 0.37, blue: 0.60, alpha: 1)
    })
}

/// The panel's background: an opaque piece of the icon's black marble, cut to whatever size the
/// panel is. The stone is rendered once at build time by scripts/generate-icon.swift.
struct MarbleSlab: View {
    private static let stone = Bundle.main.url(forResource: "marble", withExtension: "jpg")
        .flatMap(NSImage.init(contentsOf:))

    var body: some View {
        Color(red: 0.05, green: 0.05, blue: 0.06)
            .overlay(alignment: .top) {
                if let stone = Self.stone {
                    Image(nsImage: stone)
                        .resizable()
                        .scaledToFill()
                }
            }
            .clipped()
            // Light catching the polished top edge.
            .overlay(alignment: .top) { Color.white.opacity(0.22).frame(height: 1) }
            .accessibilityHidden(true)
    }
}

/// A divider cut into the stone: a dark channel with light on its lower lip.
struct Groove: View {
    var body: some View {
        VStack(spacing: 0) {
            Color.black.opacity(0.85)
            Color.white.opacity(0.20)
        }
        .frame(height: 2)
        .accessibilityHidden(true)
    }
}

/// Keeps the panel's window exactly as tall as its content. MenuBarExtra grows its window when
/// content grows but doesn't reliably shrink it again.
struct FitWindowHeight: NSViewRepresentable {
    let height: CGFloat

    func makeNSView(context: Context) -> FittingView { FittingView() }

    func updateNSView(_ view: FittingView, context: Context) {
        view.height = height
        view.scheduleFit()
    }

    final class FittingView: NSView {
        var height: CGFloat = 0

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // Black stone needs light controls, whatever the system appearance.
            window?.appearance = NSAppearance(named: .darkAqua)
            scheduleFit()
        }

        func scheduleFit() {
            // After SwiftUI's own layout pass, which would otherwise overwrite the frame.
            DispatchQueue.main.async { [weak self] in self?.fit() }
        }

        private func fit() {
            guard let window, let content = window.contentView, height > 0 else { return }
            let excess = content.frame.height - (height + content.safeAreaInsets.top + content.safeAreaInsets.bottom)
            guard abs(excess) > 0.5 else { return }
            var frame = window.frame
            frame.origin.y += excess
            frame.size.height -= excess
            window.setFrame(frame, display: true)
        }
    }
}
