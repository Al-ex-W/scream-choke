// Ported from T3 Code (apps/server/src/speech/cleanup/bpe.ts), Copyright (c) 2026 T3 Tools Inc.
// MIT; see THIRD_PARTY_NOTICES.md.

import Foundation

/// ByteLevel BPE tokenizer faithfully matching T3 Code's `loadBpe` for `jhu-clsp/ettin-encoder-32m`.
public final class BPETokenizer: @unchecked Sendable {
    public struct Window {
        public let start: Int
        public let end: Int
        public let inputIds: [Int64]
        public let firstTokenIndices: [Int]
    }

    private struct MergeRule {
        let rank: Int
        let merged: Int64
    }

    private struct AddedToken {
        let content: String
        let id: Int64
        let byteLength: Int
    }

    private let byteTokenIds: [Int64?] // 256 entries
    private let merges: [UInt64: MergeRule]
    private let clsId: Int64
    private let sepId: Int64
    private let addedTokens: [AddedToken]
    private let prefixIds: [String: Int64]
    private let preTokenRegex: NSRegularExpression

    public init(tokenizerURL: URL) throws {
        let data = try Data(contentsOf: tokenizerURL)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let model = root["model"] as? [String: Any],
              (model["type"] as? String) == "BPE",
              let vocabRaw = model["vocab"] as? [String: Any],
              let mergesRaw = model["merges"] as? [Any] else {
            throw NSError(domain: "scream-choke.BPETokenizer", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unsupported tokenizer.json format"])
        }

        var vocab: [String: Int64] = [:]
        vocab.reserveCapacity(vocabRaw.count)
        for (k, v) in vocabRaw {
            if let num = v as? NSNumber {
                vocab[k] = num.int64Value
            }
        }

        let bChars = Self.byteChars()
        self.byteTokenIds = bChars.map { vocab[$0] }

        var mergeMap: [UInt64: MergeRule] = [:]
        mergeMap.reserveCapacity(mergesRaw.count)
        for (rank, entry) in mergesRaw.enumerated() {
            let left: String
            let right: String
            if let s = entry as? String, let spaceIdx = s.firstIndex(of: " ") {
                left = String(s[..<spaceIdx])
                right = String(s[s.index(after: spaceIdx)...])
            } else if let pair = entry as? [String], pair.count == 2 {
                left = pair[0]
                right = pair[1]
            } else {
                continue
            }
            guard let a = vocab[left], let b = vocab[right], let merged = vocab[left + right] else {
                continue
            }
            let key = Self.pairKey(a, b)
            if mergeMap[key] == nil {
                mergeMap[key] = MergeRule(rank: rank, merged: merged)
            }
        }
        self.merges = mergeMap

        let addedRaw = root["added_tokens"] as? [[String: Any]] ?? []
        var specialMap: [String: Int64] = [:]
        var sortedAdded: [AddedToken] = []
        for item in addedRaw {
            guard let content = item["content"] as? String,
                  let idNum = item["id"] as? NSNumber else { continue }
            let id = idNum.int64Value
            specialMap[content] = id
            if !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                sortedAdded.append(AddedToken(content: content, id: id, byteLength: content.utf8.count))
            }
        }
        sortedAdded.sort { $0.byteLength > $1.byteLength }
        self.addedTokens = sortedAdded
        self.prefixIds = specialMap

        guard let cls = specialMap["[CLS]"], let sep = specialMap["[SEP]"] else {
            throw NSError(domain: "scream-choke.BPETokenizer", code: 2, userInfo: [NSLocalizedDescriptionKey: "Tokenizer missing [CLS] or [SEP]"])
        }
        self.clsId = cls
        self.sepId = sep

        // Same pre-tokenizer pattern as T3 Code's bpe.ts
        let pattern = "'s|'t|'re|'ve|'m|'ll|'d| ?\\p{L}+| ?\\p{N}+| ?[^\\p{White_Space}\\p{L}\\p{N}]+|\\p{White_Space}+"
        self.preTokenRegex = try NSRegularExpression(pattern: pattern, options: [])
    }

    public func prefixId(for token: String) -> Int64? {
        prefixIds[token]
    }

    public func encodeWord(_ raw: String) -> [Int64] {
        var out: [Int64] = []
        var remaining = raw.precomposedStringWithCanonicalMapping // NFC

        while !remaining.isEmpty {
            var bestMatch: (range: Range<String.Index>, token: AddedToken)?
            for tok in addedTokens {
                if let r = remaining.range(of: tok.content) {
                    if let cur = bestMatch {
                        if r.lowerBound < cur.range.lowerBound ||
                            (r.lowerBound == cur.range.lowerBound && tok.byteLength > cur.token.byteLength) {
                            bestMatch = (r, tok)
                        }
                    } else {
                        bestMatch = (r, tok)
                    }
                }
            }
            guard let match = bestMatch else {
                encodePlain(remaining, into: &out)
                break
            }
            if match.range.lowerBound > remaining.startIndex {
                encodePlain(String(remaining[..<match.range.lowerBound]), into: &out)
            }
            out.append(match.token.id)
            remaining = String(remaining[match.range.upperBound...])
        }
        return out
    }

    /// Encodes a list of word strings into overlapping token windows matching T3 Code's `overlapping()`.
    public func overlapping(
        words: [String],
        maxSeqLen: Int,
        prefix: [Int64],
        stride: Int = 16
    ) -> [Window] {
        let budget = max(maxSeqLen - 2 - prefix.count, 1)
        let encodedWords: [[Int64]] = words.map { w in
            let ids = encodeWord(w)
            if ids.count > budget {
                return Array(ids.prefix(budget))
            }
            return ids
        }

        var windows: [Window] = []
        var start = 0
        while start < words.count {
            var ids: [Int64] = [clsId]
            ids.append(contentsOf: prefix)
            var firstIndices: [Int] = []
            var end = start
            var used = 0
            while end < words.count && used + encodedWords[end].count <= budget {
                firstIndices.append(ids.count)
                ids.append(contentsOf: encodedWords[end])
                used += encodedWords[end].count
                end += 1
            }
            ids.append(sepId)
            windows.append(Window(start: start, end: end, inputIds: ids, firstTokenIndices: firstIndices))
            if end == words.count { break }
            let overlap = min(stride, max(end - start - 1, 0))
            start = max(end - overlap, start + 1)
        }
        return windows
    }

    private func encodePlain(_ text: String, into out: inout [Int64]) {
        let ns = text as NSString
        let matches = preTokenRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        for m in matches {
            let piece = ns.substring(with: m.range)
            encodePiece(piece, into: &out)
        }
    }

    private func encodePiece(_ piece: String, into out: inout [Int64]) {
        var ids: [Int64] = []
        ids.reserveCapacity(piece.utf8.count)
        for b in piece.utf8 {
            if let tid = byteTokenIds[Int(b)] {
                ids.append(tid)
            }
        }
        while ids.count >= 2 {
            var bestRank = Int.max
            var bestMerged: Int64 = 0
            var bestAt = -1
            for i in 0..<(ids.count - 1) {
                if let rule = merges[Self.pairKey(ids[i], ids[i + 1])], rule.rank < bestRank {
                    bestRank = rule.rank
                    bestMerged = rule.merged
                    bestAt = i
                }
            }
            if bestAt < 0 { break }
            ids[bestAt] = bestMerged
            ids.remove(at: bestAt + 1)
        }
        out.append(contentsOf: ids)
    }

    @inline(__always)
    private static func pairKey(_ a: Int64, _ b: Int64) -> UInt64 {
        (UInt64(UInt32(truncatingIfNeeded: a)) << 32) | UInt64(UInt32(truncatingIfNeeded: b))
    }

    private static func byteChars() -> [String] {
        var result: [String] = []
        result.reserveCapacity(256)
        var extra = 256
        for n in 0..<256 {
            let printable = (n >= 33 && n <= 126) || (n >= 161 && n <= 172) || n >= 174
            let scalarVal: Int
            if printable {
                scalarVal = n
            } else {
                scalarVal = extra
                extra += 1
            }
            result.append(String(UnicodeScalar(scalarVal)!))
        }
        return result
    }
}
