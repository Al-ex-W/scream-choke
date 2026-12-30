import Foundation

public enum ReadingTime {
    /// Seconds to keep an answer on screen: a moment to look over at it, then an easy reading pace.
    public static func seconds(for text: String) -> Double {
        let words = text.split(whereSeparator: \.isWhitespace).count
        // Some languages don't put spaces between words.
        let units = max(Double(words), Double(text.count) / 7)
        return min(1.5 + units * 0.3, 90)
    }
}
