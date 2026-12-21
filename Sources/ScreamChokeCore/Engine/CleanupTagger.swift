// Ported from T3 Code (apps/server/src/speech/cleanup), Copyright (c) 2026 T3 Tools Inc., and
// Hex, Copyright (c) 2026 Christopher Langton. Both MIT; see THIRD_PARTY_NOTICES.md.

import Foundation
import CBridge

/// Native ONNX Runtime implementation of T3 Code's `HexCleanupTagger v3` (`jhu-clsp/ettin-encoder-32m`).
/// Removes filler words, false starts, and self-corrections, repairs punctuation/casing via CRF + 131-dim
/// punctuation-pair projection, enforces T3 Code's full linguistic safety guards, respects protected technical
/// terms, and supports regex fallback.
public final class CleanupTagger: @unchecked Sendable {
    private struct DecodeParams {
        let keepBias: Double
        let minSpanProb: Double
        let minPunctEditProb: Double
        let minNonseamPunctEditProb: Double
        let minCaseEditProb: Double
        let deleteOpeners: Bool
    }

    private struct ActionCRF {
        let start: [Double]    // 15
        let end: [Double]      // 15
        let trans: [[Double]]  // 15x15
    }

    private struct PunctPair {
        let weight: [[Float]]  // 9x131
        let bias: [Float]      // 9
    }

    private struct RuntimeConfig {
        let maxSeqLen: Int
        let prefixTokens: Bool
        let actionCRF: ActionCRF
        let punctPair: PunctPair
        let defaultDecode: DecodeParams
        let decodeByAsr: [String: DecodeParams]

        func decode(for asr: String) -> DecodeParams {
            decodeByAsr[asr] ?? defaultDecode
        }
    }

    private struct Atom {
        let core: String
        let trailingSep: String
    }

    private struct AtomizedLine {
        let leading: String
        let items: [Atom]
    }

    private struct TokenScores {
        let action: [Double]    // 15
        let left: [Float]       // 64
        let right: [Float]      // 64
        let caseLogits: [Float] // 4
    }

    internal enum ActionKind {
        case keep, opener, filler, restart, correction
    }

    private var ortLib = t3_ort_lib()
    private var ortLibLoaded = false
    private var sessionCtx = t3_ort_session_ctx()
    private var sessionLoaded = false

    private var tokenizer: BPETokenizer?
    private var config: RuntimeConfig?
    private var prefixTokenMap: [String: Int64] = [:]

    private let queue = DispatchQueue(label: "dev.scream-choke.cleanup.tagger", qos: .userInitiated)
    private static let negBig = -1e9

    // MARK: - Linguistic Guard Vocabularies (matched to T3 Code HexCleanupTagger v3)

    private static let quotativePrev: Set<String> = [
        "am", "is", "are", "was", "were", "be", "been",
        "i'm", "he's", "she's", "it's", "we're", "they're", "you're",
        "say", "says", "said", "go", "goes", "went"
    ]
    private static let quotativeNext: Set<String> = [
        "i", "we", "you", "he", "she", "they", "it", "let's",
        "wait", "stop", "hey", "wow", "oh", "what", "why", "how"
    ]
    private static let subordinateIMeanPrev: Set<String> = [
        "when", "whenever", "what", "whatever", "if"
    ]
    private static let verbLikeSubjects: Set<String> = [
        "i", "you", "we", "they", "who"
    ]
    private static let verbLikeExcludedGerunds: Set<String> = [
        "anything", "everything", "nothing", "something"
    ]
    private static let verbLikeObjects: Set<String> = [
        "the", "this", "that", "these", "those",
        "it", "them", "him", "her", "us", "me", "you",
        "my", "our", "your", "his", "its", "their"
    ]
    private static let verbLikeExcludedDoPrev: Set<String> = [
        "to", "let's", "lets", "can", "could", "will", "would",
        "shall", "should", "may", "might", "must"
    ]
    private static let clauseRepeatExcludedPrev: Set<String> = [
        "and", "but", "or", "nor", "so", "yet", "if", "when", "whenever",
        "while", "because", "since", "although", "though", "unless", "until",
        "whereas", "whether", "where", "i", "you", "he", "she", "we", "they",
        "who", "the", "a", "an", "am", "is", "are", "was", "were"
    ]
    private static let clauseRepeatLeadingPreps: Set<String> = [
        "at", "by", "for", "from", "in", "of", "on", "to", "with"
    ]
    private static let clauseRepeatExcludedNext: Set<String> = [
        "i", "you", "he", "she", "we", "they", "the", "a", "an",
        "my", "our", "your", "his", "her", "their"
    ]
    private static let pairedNoDisallowedNext: Set<String> = [
        "what", "why", "how", "where", "who", "when"
    ]
    private static let pairedCorrectionCues: Set<String> = [
        "wait", "sorry", "mean", "meant", "instead", "rather"
    ]
    private static let negations: Set<String> = [
        "no", "not", "never", "none", "nothing", "nobody",
        "cannot", "neither", "nor", "without"
    ]
    private static let danglingPrepositions: Set<String> = [
        "about", "against", "among", "at", "between", "by", "despite", "during",
        "for", "from", "in", "into", "of", "on", "onto", "through", "to",
        "toward", "towards", "under", "upon", "via", "with", "within", "without"
    ]
    private static let danglingAuxiliaries: Set<String> = [
        "am", "is", "are", "was", "were", "be",
        "isn't", "aren't", "wasn't", "weren't",
        "do", "does", "did", "don't", "doesn't", "didn't",
        "have", "has", "had", "haven't", "hasn't", "hadn't",
        "can", "can't", "cannot", "could", "couldn't",
        "should", "shouldn't", "would", "wouldn't",
        "will", "won't", "shall", "may", "might", "must"
    ]
    private static let whWords: Set<String> = [
        "what", "which", "who", "whom", "where", "whatever", "whichever"
    ]
    private static let lowercaseCliTools: Set<String> = [
        "bunx", "chmod", "chown", "journalctl", "kubectl", "mkdir",
        "npm", "npx", "pnpm", "podman", "pytest", "rustc", "rustup",
        "sudo", "systemctl"
    ]
    private static let lowercaseSubcommands: Set<String> = [
        "branch", "build", "check", "checkout", "clippy", "clone", "commit",
        "diff", "fetch", "fmt", "install", "log", "merge", "nextest",
        "pull", "push", "rebase", "run", "stash", "status", "test"
    ]

    public init() {}

    deinit {
        queue.sync {
            if sessionLoaded {
                t3_ort_session_destroy(&sessionCtx)
                sessionLoaded = false
            }
            if ortLibLoaded {
                t3_ort_lib_unload(&ortLib)
                ortLibLoaded = false
            }
        }
    }

    public var isReady: Bool {
        queue.sync { sessionLoaded && tokenizer != nil && config != nil }
    }

    public var ortVersion: String {
        queue.sync {
            guard ortLibLoaded, let ptr = ortLib.version else { return "unloaded" }
            return String(cString: ptr)
        }
    }

    public func load(ortDylibURL: URL, taggerDir: URL) throws {
        try queue.sync {
            if sessionLoaded { return }

            if !ortLibLoaded {
                try LibrarySignature.verify(ortDylibURL)

                var errBuf = [CChar](repeating: 0, count: 512)
                let ok = ortDylibURL.path.withCString { path in
                    t3_ort_lib_load(path, &ortLib, &errBuf, errBuf.count)
                }
                guard ok else {
                    throw NSError(domain: "scream-choke.CleanupTagger", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: "Failed to load libonnxruntime: \(String(cString: errBuf))"
                    ])
                }
                ortLibLoaded = true
            }

            let tok = try BPETokenizer(tokenizerURL: taggerDir.appendingPathComponent("tokenizer.json"))
            let cfg = try Self.parseRuntimeConfig(url: taggerDir.appendingPathComponent("runtime.json"))

            var pMap: [String: Int64] = [:]
            if cfg.prefixTokens {
                for key in ["<asr:qwen3>", "<asr:parakeet>", "<asr:apple>", "<style:prose>", "<style:casual>"] {
                    if let id = tok.prefixId(for: key) {
                        pMap[key] = id
                    }
                }
            }

            let onnxPath = taggerDir.appendingPathComponent("cleanup_tagger_v3.int8.onnx").path
            var errBuf = [CChar](repeating: 0, count: 512)
            let ok = onnxPath.withCString { cPath in
                t3_ort_session_create(&ortLib, cPath, &sessionCtx, &errBuf, errBuf.count)
            }
            guard ok else {
                throw NSError(domain: "scream-choke.CleanupTagger", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "Failed to load cleanup_tagger_v3.int8.onnx: \(String(cString: errBuf))"
                ])
            }

            self.tokenizer = tok
            self.config = cfg
            self.prefixTokenMap = pMap
            self.sessionLoaded = true
        }
    }

    /// Cleans raw ASR output using HexCleanupTagger v3 (for English) or falls back to regex filler cleanup.
    public func clean(
        text: String,
        asrTag: String = "parakeet",
        language: String = "en",
        protectedTerms: [String] = [],
        correctionCueWord: String = "",
        removeFillerWords: Bool = true
    ) -> String {
        cleanDetailed(
            text: text,
            asrTag: asrTag,
            language: language,
            protectedTerms: protectedTerms,
            correctionCueWord: correctionCueWord,
            removeFillerWords: removeFillerWords
        ).text
    }

    /// Detailed variant returning both cleaned text and whether ONNX HexCleanupTagger v3 actually ran.
    public func cleanDetailed(
        text: String,
        asrTag: String = "parakeet",
        language: String = "en",
        protectedTerms: [String] = [],
        correctionCueWord: String = "",
        removeFillerWords: Bool = true
    ) -> (text: String, usedML: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, removeFillerWords else { return (trimmed, false) }

        let langPrefix = language.split(whereSeparator: { $0 == "-" || $0 == "_" }).first?.lowercased() ?? "en"
        let isEnglish = langPrefix == "en" || langPrefix == "auto" || langPrefix.isEmpty

        if isEnglish {
            let mlResult: String? = queue.sync {
                guard sessionLoaded, let tok = tokenizer, let cfg = config else { return nil }
                return cleanWithModelLocked(
                    text: trimmed,
                    asrTag: asrTag,
                    protectedTerms: protectedTerms + (correctionCueWord.isEmpty ? [] : [correctionCueWord]),
                    tokenizer: tok,
                    config: cfg
                )
            }
            if let ml = mlResult, !ml.isEmpty {
                return (ml.trimmingCharacters(in: .whitespacesAndNewlines), true)
            }
        }

        return (Self.regexRemoveFillerWords(trimmed, cueWord: correctionCueWord), false)
    }

    /// Applies T3 Code custom word / spoken form replacements cleanly in a single longest-first pass,
    /// supporting symbol-bearing terms like `C++`, `C#`, `.NET`, `@types`, and multi-word spoken forms.
    public static func applyCustomWords(_ text: String, customWords: [T3SpeechConfig.CustomWord]) -> String {
        guard !text.isEmpty, !customWords.isEmpty else { return text }

        struct Rule {
            let spoken: String
            let replacement: String
        }

        var rules: [Rule] = []
        var seenSpoken = Set<String>()
        for entry in customWords {
            let term = entry.term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty else { continue }
            let candidates = entry.spokenForms.isEmpty ? [term] : entry.spokenForms
            for rawSpoken in candidates {
                let spoken = rawSpoken.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !spoken.isEmpty else { continue }
                let key = spoken.lowercased()
                if seenSpoken.insert(key).inserted {
                    rules.append(Rule(spoken: spoken, replacement: term))
                }
            }
        }
        guard !rules.isEmpty else { return text }

        // Sort longest spoken forms first so multi-word/longer matches win over prefixes.
        rules.sort {
            if $0.spoken.count != $1.spoken.count {
                return $0.spoken.count > $1.spoken.count
            }
            return $0.spoken < $1.spoken
        }

        // Build single-pass alternation regex with smart Unicode word-boundary lookarounds so
        // symbol-bearing terms (C++, C#, .NET, @foo) match cleanly and replacements never cascade.
        var patterns: [String] = []
        var replacementByLower: [String: String] = [:]
        for rule in rules {
            let escaped = NSRegularExpression.escapedPattern(for: rule.spoken)
            let startsWord = rule.spoken.first.map(Self.isWordChar) ?? false
            let endsWord = rule.spoken.last.map(Self.isWordChar) ?? false
            let leftAnchor = startsWord ? "(?<![\\p{L}\\p{N}_])" : "(?<!\\S)"
            let rightAnchor = endsWord ? "(?![\\p{L}\\p{N}_])" : "(?!\\S)"
            patterns.append("\(leftAnchor)\(escaped)\(rightAnchor)")
            replacementByLower[rule.spoken.lowercased()] = rule.replacement
        }

        let combined = patterns.joined(separator: "|")
        guard let regex = try? NSRegularExpression(pattern: combined, options: [.caseInsensitive]) else {
            return text
        }

        let ns = text as NSString
        let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }

        var result = ""
        result.reserveCapacity(text.count)
        var cursor = 0
        for match in matches {
            let range = match.range
            if range.location < cursor { continue }
            if range.location > cursor {
                result += ns.substring(with: NSRange(location: cursor, length: range.location - cursor))
            }
            let matchedText = ns.substring(with: range)
            result += replacementByLower[matchedText.lowercased()] ?? matchedText
            cursor = range.location + range.length
        }
        if cursor < ns.length {
            result += ns.substring(with: NSRange(location: cursor, length: ns.length - cursor))
        }
        return result
    }

    // MARK: - Core ONNX + CRF Pipeline

    private func cleanWithModelLocked(
        text: String,
        asrTag: String,
        protectedTerms: [String],
        tokenizer: BPETokenizer,
        config: RuntimeConfig
    ) -> String? {
        let lines = text.components(separatedBy: "\n")
        let protected = ProtectedTerms(terms: protectedTerms)
        let prefix: [Int64]
        if config.prefixTokens,
           let asrId = prefixTokenMap["<asr:\(asrTag)>"] ?? prefixTokenMap["<asr:parakeet>"],
           let styleId = prefixTokenMap["<style:prose>"] {
            prefix = [asrId, styleId]
        } else {
            prefix = []
        }

        var outputLines: [String] = []
        outputLines.reserveCapacity(lines.count)

        for line in lines {
            let atomized = Self.atomize(line)
            if atomized.items.isEmpty {
                outputLines.append(line)
                continue
            }
            let modelWords = atomized.items.map { $0.core + Self.trimTrailingWhitespace($0.trailingSep) }
            let windows = tokenizer.overlapping(
                words: modelWords,
                maxSeqLen: min(config.maxSeqLen, 256),
                prefix: prefix,
                stride: 16
            )
            guard let scores = scoreWindowsLocked(windows: windows, atomCount: atomized.items.count) else {
                return nil
            }
            let rendered = decodeAndRender(
                atomized: atomized,
                scores: scores,
                config: config,
                asrTag: asrTag,
                protected: protected
            )
            outputLines.append(rendered)
        }
        return outputLines.joined(separator: "\n")
    }

    private func scoreWindowsLocked(windows: [BPETokenizer.Window], atomCount: Int) -> [TokenScores]? {
        var scores = [TokenScores?](repeating: nil, count: atomCount)
        var bestMargin = [Int](repeating: 0, count: atomCount)

        for w in windows {
            var heads = (
                t3_ort_head_output(), t3_ort_head_output(), t3_ort_head_output(),
                t3_ort_head_output(), t3_ort_head_output()
            )
            var errBuf = [CChar](repeating: 0, count: 256)
            let ok: Bool = w.inputIds.withUnsafeBufferPointer { idBuf in
                withUnsafeMutablePointer(to: &heads) { hTuplePtr in
                    hTuplePtr.withMemoryRebound(to: t3_ort_head_output.self, capacity: 5) { hPtr in
                        t3_ort_run_cleanup_tagger(&sessionCtx, idBuf.baseAddress, idBuf.count, hPtr, &errBuf, errBuf.count)
                    }
                }
            }
            defer {
                withUnsafeMutablePointer(to: &heads) { hTuplePtr in
                    hTuplePtr.withMemoryRebound(to: t3_ort_head_output.self, capacity: 5) { hPtr in
                        t3_ort_free_heads(hPtr)
                    }
                }
            }
            guard ok else { return nil }

            let seqLen = w.inputIds.count
            guard heads.0.count == seqLen * 15,
                  heads.1.count == seqLen * 64,
                  heads.2.count == seqLen * 64,
                  heads.3.count == seqLen * 4,
                  let actionPtr = heads.0.data,
                  let leftPtr = heads.1.data,
                  let rightPtr = heads.2.data,
                  let casePtr = heads.3.data else {
                return nil
            }

            for (offset, tokenPos) in w.firstTokenIndices.enumerated() {
                let atomIdx = w.start + offset
                guard atomIdx >= 0, atomIdx < atomCount, tokenPos >= 0, tokenPos < seqLen else {
                    return nil
                }
                let margin = min(offset, w.firstTokenIndices.count - 1 - offset) + 1
                if margin <= bestMargin[atomIdx] { continue }
                bestMargin[atomIdx] = margin

                var act = [Double](repeating: 0, count: 15)
                for k in 0..<15 {
                    let v = Double(actionPtr[tokenPos * 15 + k])
                    guard v.isFinite else { return nil }
                    act[k] = v
                }

                var left = [Float](repeating: 0, count: 64)
                for k in 0..<64 {
                    let v = leftPtr[tokenPos * 64 + k]
                    guard v.isFinite else { return nil }
                    left[k] = v
                }

                var right = [Float](repeating: 0, count: 64)
                for k in 0..<64 {
                    let v = rightPtr[tokenPos * 64 + k]
                    guard v.isFinite else { return nil }
                    right[k] = v
                }

                var cLogits = [Float](repeating: 0, count: 4)
                for k in 0..<4 {
                    let v = casePtr[tokenPos * 4 + k]
                    guard v.isFinite else { return nil }
                    cLogits[k] = v
                }

                scores[atomIdx] = TokenScores(action: act, left: left, right: right, caseLogits: cLogits)
            }
        }

        var unwrapped: [TokenScores] = []
        unwrapped.reserveCapacity(atomCount)
        for s in scores {
            guard let s else { return nil }
            unwrapped.append(s)
        }
        return unwrapped
    }

    private func decodeAndRender(
        atomized: AtomizedLine,
        scores: [TokenScores],
        config: RuntimeConfig,
        asrTag: String,
        protected: ProtectedTerms
    ) -> String {
        let decode = config.decode(for: asrTag)
        let n = atomized.items.count
        let emissions = scores.map { s -> [Double] in
            var arr = s.action
            if !decode.deleteOpeners {
                arr[1] = Self.negBig
                arr[2] = Self.negBig
            }
            return arr
        }

        let crf = Self.constrainedActionCRF(config.actionCRF, keepBias: decode.keepBias)
        let states = Self.gatedViterbi(crf: crf, emissions: emissions, minSpanProb: decode.minSpanProb)
        var actions: [ActionKind] = states.map(Self.actionOf)
        let isCorrectionState = states.map { $0 >= 11 }
        let cores = atomized.items.map(\.core)

        // Apply full T3 Code enforce() linguistic safety guards
        Self.enforceGuards(
            cores: cores,
            actions: &actions,
            isCorrectionState: isCorrectionState,
            protected: protected
        )

        // Render kept atoms with punctuation-pair projection + casing edits + safety guards
        let keptIndices = actions.enumerated().compactMap { $0.element == .keep ? $0.offset : nil }
        let nonParakeet = asrTag != "parakeet"
        var out = atomized.leading
        var atSentenceStart = true
        var afterTerminal = true
        var hasWhWord = false
        var prevKept: Int? = nil

        for (kPos, atomIdx) in keptIndices.enumerated() {
            let item = atomized.items[atomIdx]
            if Self.whWords.contains(Self.norm(item.core)) {
                hasWhWord = true
            }

            let nextKept: Int? = (kPos + 1 < keptIndices.count) ? keptIndices[kPos + 1] : nil
            let nextCore: String? = nextKept.map { atomized.items[$0].core }
            let spanEnd = nextKept ?? n
            let isSeam = spanEnd > atomIdx + 1

            // 131-dim punctuation pair feature vector
            var feat = [Float](repeating: 0, count: 131)
            for j in 0..<64 { feat[j] = scores[atomIdx].left[j] }
            if let nx = nextKept {
                for j in 0..<64 { feat[64 + j] = scores[nx].right[j] }
            }
            feat[128] = isSeam ? 1.0 : 0.0
            feat[129] = (item.core.hasSuffix(",") || item.trailingSep.contains("\u{2014}") || item.trailingSep.contains("\u{2013}") || item.trailingSep.contains("--")) ? 1.0 : 0.0
            let deletedHadTerminal = ((atomIdx + 1)..<spanEnd).contains { i in
                Self.endsWithTerminalPunct(atomized.items[i].core)
            }
            feat[130] = deletedHadTerminal ? 1.0 : 0.0

            let hasRawPunct = Self.hasRawPunct(core: item.core, trailingSep: item.trailingSep)
            var punctLogits = [Float](repeating: -.infinity, count: 9)
            for cls in 0..<9 {
                let allowed: Bool
                if cls == 0 {
                    allowed = true
                } else if nonParakeet {
                    allowed = (isSeam || hasRawPunct) && cls >= 1 && cls <= 4
                } else {
                    allowed = isSeam || (!hasRawPunct && cls >= 2 && cls <= 4)
                }
                if allowed && (nextKept != nil || (cls != 7 && cls != 8)) {
                    var dot: Float = 0
                    let wRow = config.punctPair.weight[cls]
                    for j in 0..<131 { dot += wRow[j] * feat[j] }
                    punctLogits[cls] = config.punctPair.bias[cls] + dot
                }
            }

            let punctThreshold = (nonParakeet && !isSeam) ? decode.minNonseamPunctEditProb : decode.minPunctEditProb
            var punctEdit = Self.surfaceLocked(item.core)
                ? 0
                : Self.winner(punctLogits, minProb: punctThreshold)

            // Guard: danglingNonseamTerminal prevents inserting "." or "?" after articles or prepositions before auxiliaries
            if !isSeam, !hasRawPunct, (punctEdit == 3 || punctEdit == 4),
               let nextCore,
               Self.danglingNonseamTerminal(
                   core: item.core,
                   atSentenceStart: atSentenceStart,
                   nextCore: nextCore,
                   hasWhWord: hasWhWord
               ) {
                punctEdit = 0
            }

            var caseEdit = 0
            if !Self.caseLocked(item.core) && !protected.contains(item.core) {
                caseEdit = Self.winner(scores[atomIdx].caseLogits, minProb: decode.minCaseEditProb)
                let preserveLower = Self.preservesLowercaseSentenceStart(core: item.core, nextCore: nextCore)
                if (!atSentenceStart || preserveLower) && caseEdit == 1 {
                    caseEdit = 0
                }
                let deletedStart = prevKept.map { $0 + 1 } ?? 0
                if afterTerminal && deletedStart < atomIdx && caseEdit != 3 && !preserveLower {
                    let deletedHadCap = (deletedStart..<atomIdx).contains { i in
                        Self.startsWithUppercase(atomized.items[i].core)
                    }
                    if deletedHadCap { caseEdit = 1 }
                }
            }

            let sep = (nextKept == nil && isSeam) ? atomized.items[n - 1].trailingSep : item.trailingSep
            let cased = Self.applyCasing(item.core, edit: caseEdit)
            let (finalCore, finalSep) = Self.applyPunctuation(core: cased, sep: sep, edit: punctEdit, nextCore: nextCore)

            afterTerminal = finalSep.contains("\n") || Self.endsWithTerminalPunct(finalCore)
            atSentenceStart = afterTerminal || finalCore.hasSuffix(":") || finalCore.hasSuffix("\u{FF1A}")
            if atSentenceStart {
                hasWhWord = false
            }
            prevKept = atomIdx
            out += finalCore + finalSep
        }

        return out
    }

    // MARK: - T3 Code Linguistic Safety Guards (exposed internal for direct unit testing)

    internal static func enforceGuards(
        cores: [String],
        actions: inout [ActionKind],
        isCorrectionState: [Bool],
        protected: ProtectedTerms
    ) {
        let n = actions.count
        var idx = 0
        while idx < n {
            if actions[idx] == .keep {
                idx += 1
                continue
            }
            let kind = actions[idx]
            var end = idx + 1
            if kind == .filler || kind == .opener {
                while end < n && actions[end] == kind { end += 1 }
            } else {
                while end < n && actions[end] != .keep { end += 1 }
            }

            // Guard against deleting across a mid-sentence terminal boundary unless repeated identically after.
            var prevKeep = idx - 1
            while prevKeep >= 0 && actions[prevKeep] != .keep { prevKeep -= 1 }
            if prevKeep >= 0 && !endsWithTerminalPunct(cores[prevKeep]) {
                var termPos = idx
                while termPos < end && !endsWithTerminalPunct(cores[termPos]) { termPos += 1 }
                if termPos < end && !actions[idx...termPos].allSatisfy({ $0 == .filler }) {
                    let spanLen = termPos + 1 - idx
                    let isRepeatedWithTerminal =
                        end + spanLen <= n &&
                        actions[end..<(end + spanLen)].allSatisfy({ $0 == .keep }) &&
                        sameWords(Array(cores[idx...termPos]), Array(cores[end..<(end + spanLen)])) &&
                        endsWithTerminalPunct(cores[end + spanLen - 1]) &&
                        !(spanLen == 1 && ["no", "not", "never"].contains(norm(cores[idx])))
                    if !isRepeatedWithTerminal {
                        for i in idx...termPos { actions[i] = .keep }
                        idx = termPos + 1
                        continue
                    }
                }
            }

            let allowPaired = (idx == 0) || !isCorrectionState[idx - 1] || actions[idx - 1] != .keep
            let repeated = repeatedMask(cores: cores, actions: actions, start: idx, end: end)
            var mustKeep = clauseFinalActually(cores: cores, actions: actions, start: idx, end: end)
                || clauseBoundaryRepeat(cores: cores, start: idx, end: end)

            var i = idx
            while i < end && !mustKeep {
                if ((quotative(cores, at: i) || grammaticalVerbLike(cores, at: i)) && actions[i] != .keep)
                    || idiomaticLaLa(cores, at: i)
                    || (!repeated[i - idx] && isProtectedToken(cores[i], protected: protected)
                        && !(allowPaired && isCorrectionState[i] && pairedReplacementAllows(cores: cores, spanStart: idx, spanEnd: end, tokenIdx: i, protected: protected))) {
                    mustKeep = true
                }
                i += 1
            }

            if mustKeep {
                for j in idx..<end { actions[j] = .keep }
            } else {
                for j in idx..<end {
                    if subordinateIMean(cores: cores, actions: actions, at: j) {
                        actions[j] = .keep
                        actions[j + 1] = .keep
                    }
                }
            }
            idx = end
        }

        if !actions.contains(.keep) {
            actions = [ActionKind](repeating: .keep, count: n)
        }
    }

    internal static func quotative(_ cores: [String], at index: Int) -> Bool {
        guard index > 0, index + 1 < cores.count, norm(cores[index]) == "like" else { return false }
        let prev = apostrophe(cores[index - 1])
        let next = apostrophe(cores[index + 1])
        guard quotativePrev.contains(prev) else { return false }
        if let first = cores[index + 1].first, "\"\u{201C}\u{2018}".contains(first) {
            return true
        }
        return quotativeNext.contains(next)
    }

    internal static func subordinateIMean(cores: [String], actions: [ActionKind], at index: Int) -> Bool {
        guard index > 0, index + 1 < cores.count else { return false }
        return actions[index] == .filler
            && actions[index + 1] == .filler
            && norm(cores[index]) == "i"
            && norm(cores[index + 1]) == "mean"
            && endsWord(cores[index - 1])
            && subordinateIMeanPrev.contains(norm(cores[index - 1]))
    }

    internal static func grammaticalVerbLike(_ cores: [String], at index: Int) -> Bool {
        guard index > 0, index + 1 < cores.count,
              norm(cores[index]) == "like",
              endsWordOrApostrophe(cores[index - 1]) else {
            return false
        }
        let prev = apostrophe(cores[index - 1])
        let next = apostrophe(cores[index + 1])
        let isGerundOrDefinite =
            (next.count >= 5 && next.hasSuffix("ing") && !verbLikeExcludedGerunds.contains(next))
            || verbLikeObjects.contains(next)
        let isObject = isGerundOrDefinite || next == "a" || next == "an"

        if verbLikeSubjects.contains(prev) {
            return isObject && endsWord(cores[index])
        }
        let prev2: String? = (index >= 2 && endsWordOrApostrophe(cores[index - 2])) ? apostrophe(cores[index - 2]) : nil
        switch prev {
        case "don't", "doesn't", "didn't":
            return isObject
        case "do", "does", "did":
            guard let prev2 else { return false }
            return isGerundOrDefinite && !verbLikeExcludedDoPrev.contains(prev2)
        case "actually", "really":
            guard let prev2 else { return false }
            return isObject && verbLikeSubjects.contains(prev2)
        default:
            return false
        }
    }

    internal static func preservesLowercaseSentenceStart(core: String, nextCore: String?) -> Bool {
        let leadTrim = CharacterSet(charactersIn: "([{\"'\u{201C}\u{2018}\u{00AB}")
        let trailTrim = CharacterSet(charactersIn: ",?!;:\"\u{201D})]")
        let stripped = trimEndChars(trimStartChars(core, leadTrim), trailTrim)
        let withoutSinglePeriod: String
        if stripped.hasSuffix(".") {
            let prefix = String(stripped.dropLast())
            withoutSinglePeriod = prefix.contains(".") ? stripped : prefix
        } else {
            withoutSinglePeriod = stripped
        }
        if withoutSinglePeriod == "etc" || withoutSinglePeriod == "vs" || lowercaseCliTools.contains(withoutSinglePeriod) {
            return true
        }
        if (withoutSinglePeriod == "git" || withoutSinglePeriod == "cargo"), let nextCore {
            let cleanNext = trimEndChars(trimEndChars(nextCore, trailTrim), CharacterSet(charactersIn: "."))
            if cleanNext.hasPrefix("-") || lowercaseSubcommands.contains(cleanNext) {
                return true
            }
        }
        return false
    }

    internal static func danglingNonseamTerminal(
        core: String,
        atSentenceStart: Bool,
        nextCore: String,
        hasWhWord: Bool
    ) -> Bool {
        let lower = norm(core)
        if lower == "the" || lower == "an" || core == "a" || (atSentenceStart && core == "A") {
            return true
        }
        let nextNorm = norm(nextCore).replacingOccurrences(of: "\u{2019}", with: "'")
        return !hasWhWord && danglingPrepositions.contains(lower) && danglingAuxiliaries.contains(nextNorm)
    }

    private static func idiomaticLaLa(_ cores: [String], at index: Int) -> Bool {
        guard norm(cores[index]) == "la" else { return false }
        let nextIsLa = index + 1 < cores.count && norm(cores[index + 1]) == "la"
        let prevIsLa = index > 0 && norm(cores[index - 1]) == "la"
        return nextIsLa || prevIsLa
    }

    private static func clauseBoundaryRepeat(cores: [String], start: Int, end: Int) -> Bool {
        guard end - start == 1, start > 0, end + 1 < cores.count else { return false }
        let cur = cores[start]
        guard cur.hasSuffix(",") else { return false }
        let curNorm = norm(cur)
        guard ["it", "that", "this"].contains(curNorm), norm(cores[end]) == curNorm else { return false }
        let prev = cores[start - 1]
        guard endsWord(prev) else { return false }
        let prevNorm = norm(prev)
        if clauseRepeatExcludedPrev.contains(prevNorm)
            || (start == 1 && clauseRepeatLeadingPreps.contains(prevNorm)) {
            return false
        }
        return !clauseRepeatExcludedNext.contains(apostrophe(cores[end + 1]))
    }

    private static func clauseFinalActually(cores: [String], actions: [ActionKind], start: Int, end: Int) -> Bool {
        guard end - start >= 2,
              actions[start..<end].contains(.correction),
              norm(cores[end - 1]) == "actually" else {
            return false
        }
        if end == cores.count || endsWithTerminalPunct(cores[end - 1]) {
            return true
        }
        let trimmed = trimEndChars(cores[end - 1], CharacterSet(charactersIn: "\"'\u{201D}\u{2019})]}"))
        return trimmed.last.map { ";:".contains($0) } ?? false
    }

    private static func pairedReplacementAllows(
        cores: [String],
        spanStart: Int,
        spanEnd: Int,
        tokenIdx: Int,
        protected: ProtectedTerms
    ) -> Bool {
        guard spanEnd < cores.count else { return false }
        let oldTok = cores[tokenIdx]
        let oldApos = apostrophe(oldTok)
        let newTok = cores[spanEnd]
        let newApos = apostrophe(newTok)

        let oldIsNeg = isNegation(oldApos)
        let newIsNeg = isNegation(newApos)
        if oldIsNeg && !newIsNeg {
            if oldApos != "no"
                || pairedNoDisallowedNext.contains(newApos)
                || !cores[spanStart..<spanEnd].contains(where: { pairedCorrectionCues.contains(norm($0)) }) {
                return false
            }
        }
        if oldTok.contains(where: \.isNumber) && !newTok.contains(where: \.isNumber) {
            return false
        }
        if oldTok.contains(where: isCjk) && !newTok.contains(where: isCjk) {
            return false
        }
        let bothCap = startsWithUppercase(oldTok) && startsWithUppercase(newTok)
        if (surfaceLocked(oldTok) || oldTok.contains("-")) && !surfaceLocked(newTok) && !newTok.contains("-") && !bothCap {
            return false
        }
        if protected.contains(oldTok) && !protected.contains(newTok) && !surfaceLocked(newTok) && !bothCap {
            return false
        }
        return true
    }

    private static func sameWord(_ a: String, _ b: String) -> Bool {
        let na = norm(a)
        guard !na.isEmpty else { return false }
        if caseLocked(a) || caseLocked(b) {
            return bareCase(a) == bareCase(b)
        }
        return na == norm(b)
    }

    private static func sameWords(_ a: [String], _ b: [String]) -> Bool {
        guard a.count == b.count else { return false }
        for i in 0..<a.count {
            if !sameWord(a[i], b[i]) { return false }
        }
        return true
    }

    private static func repeatedMask(cores: [String], actions: [ActionKind], start: Int, end: Int) -> [Bool] {
        let len = end - start
        var dp = [Bool](repeating: false, count: len + 1)
        var step = [(next: Int, repeated: Bool)?](repeating: nil, count: len)
        dp[len] = true

        for s in stride(from: len - 1, through: 0, by: -1) {
            let c = start + s
            if actions[c] == .filler && dp[s + 1] {
                dp[s] = true
                step[s] = (s + 1, false)
            } else {
                for l in stride(from: len, through: s + 1, by: -1) {
                    if !dp[l] { continue }
                    let span = l - s
                    if end + span <= cores.count,
                       actions[end..<(end + span)].allSatisfy({ $0 == .keep }),
                       sameWords(Array(cores[c..<(start + l)]), Array(cores[end..<(end + span)])),
                       !(span == 1 && ["no", "not", "never"].contains(norm(cores[c]))) {
                        dp[s] = true
                        step[s] = (l, true)
                        break
                    }
                }
            }
        }

        var mask = [Bool](repeating: false, count: len)
        if var cur = dp.prefix(len).firstIndex(of: true) {
            while cur < len, let info = step[cur] {
                if info.repeated {
                    for k in cur..<info.next { mask[k] = true }
                }
                cur = info.next
            }
        }
        return mask
    }

    // MARK: - CRF Viterbi & Forward-Backward

    private static func beginsAction(_ state: Int) -> Bool {
        switch state {
        case 0, 1, 3, 4, 7, 8, 11: return true
        default: return false
        }
    }

    private static func actionAllowed(from a: Int, to b: Int) -> Bool {
        switch a {
        case 4, 5: return b == 5 || b == 6
        case 8, 9: return b == 9 || b == 10
        case 11, 12: return b == 12 || b == 13
        case 1, 2: return b == 2 || beginsAction(b)
        case 13, 14: return b == 14 || beginsAction(b)
        default: return beginsAction(b)
        }
    }

    private static func constrainedActionCRF(_ base: ActionCRF, keepBias: Double) -> ActionCRF {
        let k = 15
        var start = [Double](repeating: negBig, count: k)
        var end = [Double](repeating: negBig, count: k)
        var trans = [[Double]](repeating: [Double](repeating: negBig, count: k), count: k)
        let badEnd: Set<Int> = [4, 5, 8, 9, 11, 12]

        for i in 0..<k {
            if beginsAction(i) {
                start[i] = base.start[i] - (i == 0 ? 0.0 : keepBias)
            }
            if !badEnd.contains(i) {
                end[i] = base.end[i]
            }
            for j in 0..<k where actionAllowed(from: i, to: j) {
                trans[i][j] = base.trans[i][j] - ((i == 0 && j != 0) ? keepBias : 0.0)
            }
        }
        return ActionCRF(start: start, end: end, trans: trans)
    }

    private static func lse(_ vals: [Double]) -> Double {
        var m = -Double.infinity
        for v in vals where v > m { m = v }
        if !m.isFinite { return -Double.infinity }
        var sum = 0.0
        for v in vals { sum += exp(v - m) }
        return m + log(sum)
    }

    private static func forwardStep(_ crf: ActionCRF, emit: [Double], prev: [Double], forbidZero: Bool) -> [Double] {
        let k = crf.start.count
        var next = [Double](repeating: negBig, count: k)
        for j in 0..<k {
            if forbidZero && j == 0 { continue }
            var acc = [Double](repeating: negBig, count: k)
            for i in 0..<k {
                acc[i] = prev[i] + crf.trans[i][j] + emit[j]
            }
            next[j] = lse(acc)
        }
        return next
    }

    private static func gatedViterbi(crf: ActionCRF, emissions: [[Double]], minSpanProb: Double) -> [Int] {
        let n = emissions.count
        guard n > 0 else { return [] }
        let k = crf.start.count

        // Viterbi decode
        var dp = [[Double]](repeating: [Double](repeating: negBig, count: k), count: n)
        var back = [[Int]](repeating: [Int](repeating: 0, count: k), count: n)
        for j in 0..<k { dp[0][j] = crf.start[j] + emissions[0][j] }
        for t in 1..<n {
            for j in 0..<k {
                var bestVal = -Double.infinity
                var bestPrev = 0
                for i in 0..<k {
                    let v = dp[t - 1][i] + crf.trans[i][j] + emissions[t][j]
                    if v > bestVal {
                        bestVal = v
                        bestPrev = i
                    }
                }
                dp[t][j] = bestVal
                back[t][j] = bestPrev
            }
        }
        var bestLastVal = -Double.infinity
        var bestLast = 0
        for j in 0..<k {
            let v = dp[n - 1][j] + crf.end[j]
            if v > bestLastVal {
                bestLastVal = v
                bestLast = j
            }
        }
        var path = [Int](repeating: 0, count: n)
        path[n - 1] = bestLast
        for t in stride(from: n - 2, through: 0, by: -1) {
            path[t] = back[t + 1][path[t + 1]]
        }

        // Forward-backward posteriors for span gating
        var alpha = [[Double]](repeating: [Double](repeating: negBig, count: k), count: n)
        for j in 0..<k { alpha[0][j] = crf.start[j] + emissions[0][j] }
        for t in 1..<n {
            alpha[t] = forwardStep(crf, emit: emissions[t], prev: alpha[t - 1], forbidZero: false)
        }
        var beta = [[Double]](repeating: [Double](repeating: negBig, count: k), count: n)
        beta[n - 1] = crf.end
        for t in stride(from: n - 2, through: 0, by: -1) {
            for i in 0..<k {
                var acc = [Double](repeating: negBig, count: k)
                for j in 0..<k { acc[j] = crf.trans[i][j] + emissions[t + 1][j] + beta[t + 1][j] }
                beta[t][i] = lse(acc)
            }
        }
        var zTerms = [Double](repeating: negBig, count: k)
        for j in 0..<k { zTerms[j] = alpha[n - 1][j] + crf.end[j] }
        let z = lse(zTerms)
        guard z.isFinite else { return [Int](repeating: 0, count: n) }

        var s = 0
        while s < n {
            if path[s] == 0 { s += 1; continue }
            var e = s
            while e < n && path[e] != 0 { e += 1 }
            var cur = alpha[s]
            cur[0] = negBig
            for t in (s + 1)..<e {
                cur = forwardStep(crf, emit: emissions[t], prev: cur, forbidZero: true)
            }
            let spanMass = lse((1..<k).map { cur[$0] + beta[e - 1][$0] })
            if exp(spanMass - z) < minSpanProb {
                for t in s..<e { path[t] = 0 }
            }
            s = e
        }
        return path
    }

    // MARK: - Helpers

    private static func actionOf(_ state: Int) -> ActionKind {
        if state == 0 { return .keep }
        if state <= 2 { return .opener }
        if state <= 6 { return .filler }
        if state <= 10 { return .restart }
        return .correction
    }

    private static func winner(_ logits: [Float], minProb: Double) -> Int {
        var maxVal: Float = -.infinity
        var bestIdx = 0
        for (i, v) in logits.enumerated() where v > maxVal {
            maxVal = v
            bestIdx = i
        }
        guard maxVal.isFinite else { return 0 }
        var denom = 0.0
        for v in logits where v.isFinite {
            denom += exp(Double(v - maxVal))
        }
        return (1.0 / denom) >= minProb ? bestIdx : 0
    }

    internal static func applyCasing(_ core: String, edit: Int) -> String {
        guard !core.isEmpty else { return "" }
        switch edit {
        case 1, 2:
            let leadingOpen = CharacterSet(charactersIn: "\"'([{\u{201C}\u{2018}\u{00AB}")
            var idx = core.startIndex
            while idx < core.endIndex && core[idx].unicodeScalars.allSatisfy({ leadingOpen.contains($0) }) {
                idx = core.index(after: idx)
            }
            guard idx < core.endIndex else { return core }
            let nextIdx = core.index(after: idx)
            let prefix = core[..<idx]
            let target = String(core[idx])
            let transformed = (edit == 1) ? target.uppercased() : target.lowercased()
            return prefix + transformed + core[nextIdx...]
        case 3:
            return core.uppercased()
        default:
            return core
        }
    }

    private static func applyPunctuation(core: String, sep: String, edit: Int, nextCore: String?) -> (String, String) {
        if edit == 0 || (nextCore == nil && (edit == 7 || edit == 8)) {
            return (core, sep)
        }
        let closingSet = CharacterSet(charactersIn: "\"'\u{201D}\u{2019})]}")
        let punctSet = CharacterSet(charactersIn: ",.?!;:\u{2014}\u{2013}")

        var coreEnd = core.endIndex
        while coreEnd > core.startIndex {
            let prev = core.index(before: coreEnd)
            if core[prev].unicodeScalars.allSatisfy({ closingSet.contains($0) }) {
                coreEnd = prev
            } else { break }
        }
        let suffix = String(core[coreEnd...])
        var stem = String(core[..<coreEnd])
        while let last = stem.last, last.unicodeScalars.allSatisfy({ punctSet.contains($0) }) {
            stem.removeLast()
        }
        let insertMap = ["", "", ",", ".", "?", "!", ":"]
        let inserted = edit < insertMap.count ? insertMap[edit] : ""
        let newCore = stem + inserted + suffix

        var newSep = String(sep.filter { $0 != "\u{2014}" && $0 != "\u{2013}" && $0 != "-" })
        if edit == 7 {
            newSep = "\n"
        } else if edit == 8 {
            newSep = "\n- "
        } else if newSep.isEmpty && !sep.isEmpty, let nextCore {
            let nextIsCjk = nextCore.first.map(isCjk) ?? false
            let stemEndsCjk = stem.last.map(isCjk) ?? false
            if !nextIsCjk && !stemEndsCjk {
                newSep = " "
            }
        }
        return (newCore, newSep)
    }

    /// Faithfully matches T3 Code's atomizer: keeps URLs/emails/`--flags` intact, splits CJK per-char,
    /// and puts whitespace + em-dash/en-dash/`--` separators into `trailingSep`.
    private static func atomize(_ line: String) -> AtomizedLine {
        let chars = Array(line)
        let count = chars.count
        var t = 0
        while t < count && chars[t].isWhitespace {
            t += 1
        }
        let leading = String(chars[0..<t])
        var items: [Atom] = []
        var r = t
        var wordEnd = t
        var isSpecialToken = false

        while r < count {
            let coreStart = r
            if r >= wordEnd {
                wordEnd = r
                while wordEnd < count && !chars[wordEnd].isWhitespace {
                    wordEnd += 1
                }
                let wordStr = String(chars[r..<wordEnd])
                isSpecialToken = wordStr.contains("://") || wordStr.contains("@")
            }

            if isSpecialToken || (r + 1 < wordEnd && chars[r] == "-" && chars[r + 1] == "-") {
                r = wordEnd
            } else {
                let firstChar = chars[r]
                r += 1
                if !isCjk(firstChar) {
                    while r < wordEnd {
                        let ch = chars[r]
                        if isCjk(ch) || isDash(ch) || (r + 1 < wordEnd && ch == "-" && chars[r + 1] == "-") {
                            break
                        }
                        r += 1
                    }
                }
            }

            let sepStart = r
            while r < count {
                let ch = chars[r]
                if ch.isWhitespace || isDash(ch) {
                    r += 1
                } else if r == sepStart && r + 1 < count && ch == "-" && chars[r + 1] == "-" {
                    r += 2
                } else {
                    break
                }
            }

            items.append(Atom(
                core: String(chars[coreStart..<sepStart]),
                trailingSep: String(chars[sepStart..<r])
            ))
        }
        return AtomizedLine(leading: leading, items: items)
    }

    private static func isDash(_ ch: Character) -> Bool {
        ch == "\u{2014}" || ch == "\u{2013}"
    }

    private static func isWordChar(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber || ch == "_"
    }

    private static func isCjk(_ ch: Character) -> Bool {
        for scalar in ch.unicodeScalars {
            let v = scalar.value
            if (v >= 0x3040 && v <= 0x30FF)
                || (v >= 0x3400 && v <= 0x4DBF)
                || (v >= 0x4E00 && v <= 0x9FFF)
                || (v >= 0xAC00 && v <= 0xD7AF)
                || (v >= 0xF900 && v <= 0xFAFF)
                || (v >= 0xFF66 && v <= 0xFF9F) {
                return true
            }
        }
        return false
    }

    private static func norm(_ s: String) -> String {
        s.lowercased()
            .precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
    }

    private static func apostrophe(_ s: String) -> String {
        let normalized = s.lowercased()
            .precomposedStringWithCanonicalMapping
            .replacingOccurrences(of: "\u{2019}", with: "'")
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "'"))
        return normalized.trimmingCharacters(in: allowed.inverted)
    }

    private static func bareCase(_ s: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_$#%+"))
        return s.precomposedStringWithCanonicalMapping.trimmingCharacters(in: allowed.inverted)
    }

    private static func endsWord(_ s: String) -> Bool {
        guard let last = s.last else { return false }
        return last.isLetter || last.isNumber
    }

    private static func endsWordOrApostrophe(_ s: String) -> Bool {
        guard let last = s.last else { return false }
        return last.isLetter || last.isNumber || last == "'" || last == "\u{2019}"
    }

    private static func trimStartChars(_ s: String, _ set: CharacterSet) -> String {
        var idx = s.startIndex
        while idx < s.endIndex && s[idx].unicodeScalars.allSatisfy({ set.contains($0) }) {
            idx = s.index(after: idx)
        }
        return String(s[idx...])
    }

    private static func trimEndChars(_ s: String, _ set: CharacterSet) -> String {
        var idx = s.endIndex
        while idx > s.startIndex {
            let prev = s.index(before: idx)
            if s[prev].unicodeScalars.allSatisfy({ set.contains($0) }) {
                idx = prev
            } else {
                break
            }
        }
        return String(s[..<idx])
    }

    private static func trimTrailingWhitespace(_ s: String) -> String {
        var end = s.endIndex
        while end > s.startIndex && s[s.index(before: end)].isWhitespace {
            end = s.index(before: end)
        }
        return String(s[..<end])
    }

    private static func endsWithTerminalPunct(_ core: String) -> Bool {
        let trimmed = trimEndChars(core, CharacterSet(charactersIn: "\"'\u{201D}\u{2019})]}\u{00BB}"))
        guard let last = trimmed.last else { return false }
        return ".?!\u{3002}\u{FF1F}\u{FF01}".contains(last)
    }

    private static func hasRawPunct(core: String, trailingSep: String) -> Bool {
        let trimmed = trimEndChars(core, CharacterSet(charactersIn: "\"'\u{201D}\u{2019})]}"))
        if let last = trimmed.last, ",.?!;:".contains(last) { return true }
        return trailingSep.contains("\u{2014}") || trailingSep.contains("\u{2013}") || trailingSep.contains("--")
    }

    private static func startsWithUppercase(_ core: String) -> Bool {
        let trimmed = trimStartChars(core, CharacterSet(charactersIn: "\"'([{\u{201C}\u{2018}\u{00AB}"))
        return trimmed.first?.isUppercase == true
    }

    private static func surfaceLocked(_ core: String) -> Bool {
        if core.contains(where: { "@/\\_`".contains($0) }) || core.hasPrefix("--") { return true }
        // camelCase check
        let chars = Array(core)
        for i in 0..<max(0, chars.count - 1) {
            if chars[i].isLowercase && chars[i + 1].isUppercase { return true }
        }
        // dotted identifier like foo.bar
        let dotParts = core.split(separator: ".").filter { $0.contains(where: { $0.isLetter || $0.isNumber }) }
        if core.contains(".") && dotParts.count > 1 { return true }
        return false
    }

    private static func caseLocked(_ core: String) -> Bool {
        surfaceLocked(core) || core.contains(where: { $0.isNumber })
    }

    private static func isNegation(_ aposLower: String) -> Bool {
        negations.contains(aposLower) || aposLower.hasSuffix("n't")
    }

    private static func isProtectedToken(_ core: String, protected: ProtectedTerms) -> Bool {
        let apos = apostrophe(core)
        if protected.contains(core) { return true }
        if caseLocked(core) || core.contains(where: isCjk) || core.contains("-") { return true }
        if isNegation(apos) { return true }
        return false
    }

    internal struct ProtectedTerms {
        private let words: Set<String>
        init(terms: [String]) {
            var set = Set<String>()
            for t in terms {
                for part in t.split(whereSeparator: { $0.isWhitespace }) {
                    let b = Self.bare(String(part))
                    if b.count >= 2 { set.insert(b) }
                }
            }
            self.words = set
        }
        func contains(_ word: String) -> Bool {
            words.contains(Self.bare(word))
        }
        private static func bare(_ s: String) -> String {
            s.lowercased().precomposedStringWithCanonicalMapping
                .trimmingCharacters(in: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_$#%+")).inverted)
        }
    }

    public static func regexRemoveFillerWords(_ text: String, cueWord: String = "") -> String {
        let fillers = ["um", "uh", "uhm", "umm", "erm", "er", "ah", "hmm", "hm"]
        var result = text
        for f in fillers {
            if !cueWord.isEmpty && f.caseInsensitiveCompare(cueWord) == .orderedSame { continue }
            if let rx = try? NSRegularExpression(pattern: "(?i)(?:^|\\s)\(f)[,.]?(?=\\s|$)") {
                let range = NSRange(result.startIndex..., in: result)
                result = rx.stringByReplacingMatches(in: result, range: range, withTemplate: " ")
            }
        }
        return result
            .replacingOccurrences(of: "  +", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseRuntimeConfig(url: URL) throws -> RuntimeConfig {
        let data = try Data(contentsOf: url)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let crfDict = root["action_crf"] as? [String: Any],
              let startArr = crfDict["start"] as? [NSNumber],
              let endArr = crfDict["end"] as? [NSNumber],
              let transArr = crfDict["trans"] as? [[NSNumber]],
              let ppDict = root["punct_pair"] as? [String: Any],
              let ppW = ppDict["weight"] as? [[NSNumber]],
              let ppB = ppDict["bias"] as? [NSNumber] else {
            throw NSError(domain: "scream-choke.CleanupTagger", code: 3, userInfo: [NSLocalizedDescriptionKey: "Invalid runtime.json"])
        }

        // Validate exact tensor shapes so malformed or future schema versions cannot trap out-of-bounds.
        guard startArr.count == 15,
              endArr.count == 15,
              transArr.count == 15,
              transArr.allSatisfy({ $0.count == 15 }),
              ppW.count == 9,
              ppW.allSatisfy({ $0.count == 131 }),
              ppB.count == 9 else {
            throw NSError(domain: "scream-choke.CleanupTagger", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "Unexpected cleanup tagger runtime.json tensor dimensions"
            ])
        }

        func parseDecode(_ d: [String: Any]?) -> DecodeParams {
            DecodeParams(
                keepBias: (d?["keep_bias"] as? NSNumber)?.doubleValue ?? 0.2,
                minSpanProb: (d?["min_span_prob"] as? NSNumber)?.doubleValue ?? 0.5,
                minPunctEditProb: (d?["min_punct_edit_prob"] as? NSNumber)?.doubleValue ?? 0.95,
                minNonseamPunctEditProb: (d?["min_nonseam_punct_edit_prob"] as? NSNumber)?.doubleValue ?? 0.85,
                minCaseEditProb: (d?["min_case_edit_prob"] as? NSNumber)?.doubleValue ?? 0.95,
                deleteOpeners: (d?["delete_openers"] as? Bool) ?? false
            )
        }

        let defaultDecode = parseDecode(root["decode"] as? [String: Any])
        var byAsr: [String: DecodeParams] = [:]
        if let map = root["decode_by_asr"] as? [String: [String: Any]] {
            for (k, v) in map { byAsr[k] = parseDecode(v) }
        }

        return RuntimeConfig(
            maxSeqLen: max(16, (root["max_seq_len"] as? NSNumber)?.intValue ?? 512),
            prefixTokens: (root["prefix_tokens"] as? Bool) ?? true,
            actionCRF: ActionCRF(
                start: startArr.map(\.doubleValue),
                end: endArr.map(\.doubleValue),
                trans: transArr.map { $0.map(\.doubleValue) }
            ),
            punctPair: PunctPair(
                weight: ppW.map { $0.map(\.floatValue) },
                bias: ppB.map(\.floatValue)
            ),
            defaultDecode: defaultDecode,
            decodeByAsr: byAsr
        )
    }
}
