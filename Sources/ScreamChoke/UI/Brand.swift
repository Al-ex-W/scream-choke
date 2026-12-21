import AppKit
import SwiftUI

/// The app icon's colors, used sparingly so the UI reads as related to it.
/// Keep in step with `waveform` in scripts/generate-icon.swift.
enum Brand {
    static let babyBlue = Color(red: 0.60, green: 0.83, blue: 0.97)
    static let sky = Color(red: 0.36, green: 0.65, blue: 0.88)
    static let deepBlue = Color(red: 0.20, green: 0.44, blue: 0.70)

    /// For small text: baby blue on dark, a deeper blue on light.
    static let accent = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.64, green: 0.85, blue: 0.98, alpha: 1)
            : NSColor(srgbRed: 0.10, green: 0.37, blue: 0.60, alpha: 1)
    })
}

/// A faint wash over the system panel, running the same diagonal as the icon's waveform.
/// Static, so it costs nothing while the panel is open.
struct BrandWash: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        ZStack {
            // Settle dark mode toward the icon's black stone.
            if isDark { Color.black.opacity(0.36) }
            LinearGradient(
                colors: [
                    Brand.babyBlue.opacity(isDark ? 0.06 : 0.09),
                    Brand.deepBlue.opacity(isDark ? 0.08 : 0.06)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }
}
