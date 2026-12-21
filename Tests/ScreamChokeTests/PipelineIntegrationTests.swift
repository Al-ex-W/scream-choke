import XCTest
import Foundation
@testable import ScreamChokeCore

final class PipelineIntegrationTests: XCTestCase {
    private final class LockedBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: T

        init(_ initial: T) { self.storage = initial }

        func withValue<R>(_ body: (inout T) -> R) -> R {
            lock.withLock { body(&storage) }
        }
    }

    // Shared warm pipeline across integration tests to avoid reloading 730MB GGUF multiple times.
    private static var sharedPipeline: SpeechPipeline?

    override class func tearDown() {
        sharedPipeline?.unloadModel()
        sharedPipeline = nil
        super.tearDown()
    }

    private func getWarmPipeline() throws -> SpeechPipeline {
        if let existing = Self.sharedPipeline {
            return existing
        }
        let pipeline = SpeechPipeline()
        try pipeline.initialize(warmModel: true)
        Self.sharedPipeline = pipeline
        return pipeline
    }

    // MARK: - Audio Synthesis Helper (/usr/bin/say + /usr/bin/afconvert -> 16 kHz mono Float32 PCM)

    private func synthesizeSpeechPCM(text: String, rate: Int = 185) throws -> [Float] {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("scream-choke-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let aiffURL = tmpDir.appendingPathComponent("speech.aiff")
        let wavURL = tmpDir.appendingPathComponent("speech.wav")

        let sayProc = Process()
        sayProc.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        sayProc.arguments = ["-r", "\(rate)", "-o", aiffURL.path, text]
        try sayProc.run()
        sayProc.waitUntilExit()
        XCTAssertEqual(sayProc.terminationStatus, 0, "/usr/bin/say failed")

        let wavProc = Process()
        wavProc.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
        wavProc.arguments = [
            "-f", "WAVE",
            "-d", "LEF32@16000",
            "-c", "1",
            aiffURL.path,
            wavURL.path
        ]
        try wavProc.run()
        wavProc.waitUntilExit()
        XCTAssertEqual(wavProc.terminationStatus, 0, "/usr/bin/afconvert WAVE failed")

        let data = try Data(contentsOf: wavURL)
        return try extractFloat32PCMFromWave(data)
    }

    private func extractFloat32PCMFromWave(_ data: Data) throws -> [Float] {
        guard data.count >= 44 else {
            throw NSError(domain: "ScreamChokeTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "WAV too short"])
        }
        // Scan RIFF chunks to find the exact "data" chunk payload
        var offset = 12
        while offset + 8 <= data.count {
            let chunkID = String(data: data[offset..<(offset + 4)], encoding: .ascii) ?? ""
            let chunkSize = Int(data.withUnsafeBytes { raw in
                raw.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self)
            })
            let payloadStart = offset + 8
            let payloadEnd = min(data.count, payloadStart + chunkSize)
            if chunkID == "data" {
                let sampleCount = (payloadEnd - payloadStart) / MemoryLayout<Float>.size
                var samples = [Float](repeating: 0, count: sampleCount)
                _ = samples.withUnsafeMutableBytes { dst in
                    data.copyBytes(to: dst, from: payloadStart..<(payloadStart + sampleCount * MemoryLayout<Float>.size))
                }
                // Pad with 250ms of leading & trailing silence for natural VAD framing
                let pad = [Float](repeating: 0, count: 4000)
                return pad + samples + pad
            }
            offset = payloadStart + chunkSize + (chunkSize % 2)
        }
        throw NSError(domain: "ScreamChokeTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "WAV missing data chunk"])
    }

    // MARK: - 1. T3 Code Discovery Test

    func testDiscoverRealT3CodeInstallation() throws {
        let inst = try T3CodeLocator.discover()
        print("[Discovery] App: \(inst.appName) at \(inst.appBundleURL.path)")
        print("[Discovery] libtranscribe: \(inst.transcribeDylibURL.path)")
        print("[Discovery] libonnxruntime: \(inst.onnxRuntimeDylibURL?.path ?? "none")")
        print("[Discovery] Active model: \(inst.activeModel?.filename ?? "none")")
        print("[Discovery] Silero VAD: \(inst.vadModelURL?.lastPathComponent ?? "none")")
        print("[Discovery] Cleanup Tagger dir: \(inst.cleanupTaggerDir?.path ?? "none")")

        XCTAssertTrue(FileManager.default.fileExists(atPath: inst.transcribeDylibURL.path))
        XCTAssertNotNil(inst.onnxRuntimeDylibURL, "Expected libonnxruntime.1.dylib in T3 Code app bundle")
        XCTAssertNotNil(inst.activeModel, "Expected an active GGUF speech model installed")
        XCTAssertEqual(inst.activeModel?.filename, "parakeet-unified-en-0.6b-Q8_0.gguf")
        XCTAssertNotNil(inst.vadModelURL, "Expected silero-vad-v6.2-F32.gguf installed")
        XCTAssertTrue(inst.hasCleanupTagger, "Expected HexCleanupTagger v3 files installed")
        XCTAssertTrue(inst.isReady)
    }

    // MARK: - 2. Real End-to-End Batch Pipeline (Metal Parakeet + Silero VAD + ONNX HexCleanupTagger v3)

    func testBatchEndToEndSpeechAndCleanup() throws {
        let pipeline = try getWarmPipeline()
        XCTAssertTrue(pipeline.isModelWarm)
        XCTAssertTrue(pipeline.isCleanupTaggerReady, "HexCleanupTagger v3 ONNX should be loaded")
        XCTAssertTrue(
            pipeline.activeBackend.lowercased().contains("metal"),
            "Expected Metal GPU backend on Apple Silicon, got: \(pipeline.activeBackend)"
        )

        let phrase = "Um, uh, please refactor the TypeScript API."
        let samples = try synthesizeSpeechPCM(text: phrase)
        XCTAssertGreaterThan(samples.count, 16_000, "Synthesized audio should be > 1s")

        let output = try pipeline.transcribe(
            samples: samples,
            overrideRemoveFillers: true,
            overrideSilenceFiltering: true
        )

        print(String(
            format: "[Batch E2E] backend=%@ audio=%.2fs speech=%.2fs metal=%.1fms onnx=%.1fms total=%.1fms",
            output.backend, output.audioSeconds, output.speechSeconds,
            output.transcribeMs, output.cleanupMs, output.totalMs
        ))
        print("[Batch E2E] raw    : \"\(output.rawText)\"")
        print("[Batch E2E] cleaned: \"\(output.cleanedText)\"")

        XCTAssertTrue(output.backend.lowercased().contains("metal"))
        XCTAssertTrue(output.usedMLCleanup, "Expected HexCleanupTagger v3 ML cleanup to run")
        XCTAssertGreaterThan(output.speechSeconds, 0.5)
        XCTAssertFalse(output.cleanedText.isEmpty)

        let lower = output.cleanedText.lowercased()
        XCTAssertTrue(lower.contains("refactor"), "Expected 'refactor' in '\(output.cleanedText)'")
        XCTAssertTrue(
            lower.contains("typescript") || lower.contains("type script"),
            "Expected 'TypeScript' in '\(output.cleanedText)'"
        )
        XCTAssertTrue(lower.contains("api"), "Expected 'API' in '\(output.cleanedText)'")

        // Verify filler words "um" / "uh" were removed
        let tokens = lower.split { !$0.isLetter }.map(String.init)
        XCTAssertFalse(tokens.contains("um"), "Filler 'um' should be removed: '\(output.cleanedText)'")
        XCTAssertFalse(tokens.contains("uh"), "Filler 'uh' should be removed: '\(output.cleanedText)'")
    }

    // MARK: - 3. Silero VAD Pure Silence Rejection (Zero Hallucination)

    func testSileroVADRejectsPureSilenceWithoutHallucination() throws {
        let pipeline = try getWarmPipeline()

        // 2.5 seconds of pure digital silence
        let pureSilence = [Float](repeating: 0.0, count: 40_000)
        let silentOut = try pipeline.transcribe(
            samples: pureSilence,
            overrideRemoveFillers: true,
            overrideSilenceFiltering: true
        )
        print(String(
            format: "[Silence VAD] text=\"%@\" speech=%.2fs latency=%.1fms",
            silentOut.cleanedText, silentOut.speechSeconds, silentOut.transcribeMs
        ))
        XCTAssertEqual(silentOut.rawText, "")
        XCTAssertEqual(silentOut.cleanedText, "")
        XCTAssertEqual(silentOut.speechSeconds, 0)
        XCTAssertFalse(silentOut.usedMLCleanup)

        // Sub-50ms audio blip (< 800 samples)
        let blip = [Float](repeating: 0.01, count: 400)
        let blipOut = try pipeline.transcribe(samples: blip)
        XCTAssertEqual(blipOut.cleanedText, "")
        XCTAssertEqual(blipOut.speechSeconds, 0)
    }

    // MARK: - 4. Live Streaming Transcription End-to-End

    func testLiveStreamingEndToEnd() throws {
        let pipeline = try getWarmPipeline()

        let phrase = "Um, please deploy the production server and run the integration tests."
        let samples = try synthesizeSpeechPCM(text: phrase)

        let partialsBox = LockedBox<[String]>([])

        let started = pipeline.beginStreamingSession { partial in
            partialsBox.withValue { $0.append(partial) }
        }
        XCTAssertTrue(started, "Parakeet Unified 0.6B should support live streaming")

        // Feed audio in realistic 160ms chunks (2,560 samples) matching AudioRecorder.onAudioChunk,
        // intentionally withholding the last ~320ms tail to verify `finishStreamingSession` feeds
        // `fallbackSamples[streamTotalSamples...]` before finalizing so final syllables are never lost!
        let chunkSize = 2560
        let withholdTailSamples = min(5120, samples.count / 4)
        let streamedEnd = max(0, samples.count - withholdTailSamples)
        var offset = 0
        while offset < streamedEnd {
            let end = min(streamedEnd, offset + chunkSize)
            pipeline.feedStreamingAudio(Array(samples[offset..<end]))
            offset = end
        }

        let output = try pipeline.finishStreamingSession(
            fallbackSamples: samples,
            overrideRemoveFillers: true,
            overrideSilenceFiltering: true
        )

        let capturedPartials = partialsBox.withValue { $0 }
        print(String(
            format: "[Stream E2E] backend=%@ partials=%d finalize=%.1fms onnx=%.1fms total=%.1fms",
            output.backend, capturedPartials.count, output.transcribeMs, output.cleanupMs, output.totalMs
        ))
        print("[Stream E2E] partials: \(capturedPartials)")
        print("[Stream E2E] raw     : \"\(output.rawText)\"")
        print("[Stream E2E] cleaned : \"\(output.cleanedText)\"")

        XCTAssertGreaterThan(capturedPartials.count, 0, "Expected at least one live streaming partial update")
        XCTAssertTrue(output.backend.lowercased().contains("metal"))
        XCTAssertTrue(output.usedMLCleanup)
        XCTAssertFalse(output.cleanedText.isEmpty)

        let lower = output.cleanedText.lowercased()
        XCTAssertTrue(lower.contains("deploy"), "Expected 'deploy' in '\(output.cleanedText)'")
        XCTAssertTrue(lower.contains("server") || lower.contains("production"), "Expected 'production server' in '\(output.cleanedText)'")
        XCTAssertTrue(lower.contains("tests") || lower.contains("test"), "Expected 'tests' in '\(output.cleanedText)'")
        let tokens = lower.split { !$0.isLetter }.map(String.init)
        XCTAssertFalse(tokens.contains("um"), "Filler 'um' should be removed in streaming mode")
    }

    func testStreamingCancelAndSilentStream() throws {
        let pipeline = try getWarmPipeline()

        // 1. Start and immediately cancel a stream after feeding audio
        let started = pipeline.beginStreamingSession { _ in }
        XCTAssertTrue(started)
        pipeline.feedStreamingAudio([Float](repeating: 0.0, count: 2560))
        pipeline.cancelStreamingSession()

        // 2. Pure silence through streaming session should return empty without hallucination
        let started2 = pipeline.beginStreamingSession { _ in }
        XCTAssertTrue(started2)
        let silence = [Float](repeating: 0.0, count: 32_000)
        pipeline.feedStreamingAudio(silence)
        let silentOut = try pipeline.finishStreamingSession(
            fallbackSamples: silence,
            overrideRemoveFillers: true,
            overrideSilenceFiltering: true
        )
        XCTAssertEqual(silentOut.cleanedText, "")
        XCTAssertEqual(silentOut.speechSeconds, 0)
    }

    // MARK: - 5. HexCleanupTagger v3 Direct ONNX + T3 Code Linguistic Safety Guards

    func testCleanupTaggerMLDirectAndTechnicalTerms() throws {
        let pipeline = try getWarmPipeline()
        XCTAssertTrue(pipeline.isCleanupTaggerReady)

        // Filler removal + technical term preservation
        let t0 = CFAbsoluteTimeGetCurrent()
        let cleaned1 = pipeline.cleanTextOnly("Um, uh, please refactor the TypeScript API.", protectedTerms: ["TypeScript", "API"])
        let ms1 = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        print(String(format: "[ONNX Direct] (%.1fms) -> \"%@\"", ms1, cleaned1))
        XCTAssertTrue(cleaned1.contains("TypeScript"))
        XCTAssertTrue(cleaned1.contains("API"))
        XCTAssertTrue(cleaned1.contains("refactor"))
        XCTAssertFalse(cleaned1.lowercased().contains("um,"))
        XCTAssertFalse(cleaned1.lowercased().contains("uh,"))

        // Lowercase CLI command at sentence start after removed filler
        let cleaned2 = pipeline.cleanTextOnly("Um, npm install typescript")
        print("[ONNX CLI] -> \"\(cleaned2)\"")
        XCTAssertTrue(cleaned2.hasPrefix("npm "), "Expected lowercase 'npm' preserved at sentence start, got: '\(cleaned2)'")

        // Negation and camelCase preservation
        let cleaned3 = pipeline.cleanTextOnly("Uh, do not rename parseUserToken in main.swift.")
        print("[ONNX Tech] -> \"\(cleaned3)\"")
        XCTAssertTrue(cleaned3.contains("not"))
        XCTAssertTrue(cleaned3.contains("parseUserToken"))
        XCTAssertTrue(cleaned3.contains("main.swift"))
    }

    func testCleanupTaggerSafetyGuardsUnit() {
        // 1. quotative like
        XCTAssertTrue(CleanupTagger.quotative(["He", "was", "like", "wait", "what"], at: 2))
        XCTAssertTrue(CleanupTagger.quotative(["She's", "like", "\"hello\""], at: 1))
        XCTAssertFalse(CleanupTagger.quotative(["It", "is", "like", "totally", "fine"], at: 2))

        // 2. grammaticalVerbLike
        XCTAssertTrue(CleanupTagger.grammaticalVerbLike(["I", "like", "the", "API"], at: 1))
        XCTAssertTrue(CleanupTagger.grammaticalVerbLike(["I", "really", "like", "the", "TypeScript", "API"], at: 2))
        XCTAssertTrue(CleanupTagger.grammaticalVerbLike(["I", "don't", "like", "running", "tests"], at: 2))
        XCTAssertFalse(CleanupTagger.grammaticalVerbLike(["I", "like,", "literally", "ran"], at: 1))

        // 3. subordinateIMean
        XCTAssertTrue(
            CleanupTagger.subordinateIMean(
                cores: ["Say", "what", "I", "mean"],
                actions: [.keep, .keep, .filler, .filler],
                at: 2
            )
        )
        XCTAssertFalse(
            CleanupTagger.subordinateIMean(
                cores: ["Well", "I", "mean", "sure"],
                actions: [.keep, .filler, .filler, .keep],
                at: 1
            )
        )

        // 4. preservesLowercaseSentenceStart
        XCTAssertTrue(CleanupTagger.preservesLowercaseSentenceStart(core: "npm", nextCore: "install"))
        XCTAssertTrue(CleanupTagger.preservesLowercaseSentenceStart(core: "git", nextCore: "commit"))
        XCTAssertTrue(CleanupTagger.preservesLowercaseSentenceStart(core: "cargo", nextCore: "--release"))
        XCTAssertFalse(CleanupTagger.preservesLowercaseSentenceStart(core: "git", nextCore: "is"))
        XCTAssertFalse(CleanupTagger.preservesLowercaseSentenceStart(core: "please", nextCore: "run"))

        // 5. danglingNonseamTerminal
        XCTAssertTrue(CleanupTagger.danglingNonseamTerminal(core: "the", atSentenceStart: false, nextCore: "API", hasWhWord: false))
        XCTAssertTrue(CleanupTagger.danglingNonseamTerminal(core: "in", atSentenceStart: false, nextCore: "is", hasWhWord: false))
        XCTAssertFalse(CleanupTagger.danglingNonseamTerminal(core: "in", atSentenceStart: false, nextCore: "is", hasWhWord: true))
        XCTAssertFalse(CleanupTagger.danglingNonseamTerminal(core: "done", atSentenceStart: false, nextCore: "Now", hasWhWord: false))

        // 6. applyCasing with leading quotes/parens
        XCTAssertEqual(CleanupTagger.applyCasing("\"hello", edit: 1), "\"Hello")
        XCTAssertEqual(CleanupTagger.applyCasing("(world)", edit: 1), "(World)")
        XCTAssertEqual(CleanupTagger.applyCasing("api", edit: 3), "API")

        // 7. applyCustomWords with normal + symbol-bearing + overlapping terms
        let customWords: [T3SpeechConfig.CustomWord] = [
            .init(term: "TypeScript", spokenForms: ["type script", "typescript"]),
            .init(term: "TypeScript API", spokenForms: ["type script api"]),
            .init(term: "C++", spokenForms: ["c plus plus", "c++"]),
            .init(term: ".NET", spokenForms: ["dot net", ".net"]),
            .init(term: "@types/node", spokenForms: ["at types node"])
        ]
        let replaced = CleanupTagger.applyCustomWords(
            "Build the type script api using c plus plus and .net with at types node.",
            customWords: customWords
        )
        XCTAssertEqual(replaced, "Build the TypeScript API using C++ and .NET with @types/node.")
    }

    // MARK: - 6. Live Config File Watcher (Isolated Temp Dir — Never Touches Real ~/.t3/userdata)

    func testConfigFileWatcherDetectsAtomicUpdates() throws {
        let tmpUserData = FileManager.default.temporaryDirectory
            .appendingPathComponent("scream-choke-watcher-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpUserData, withIntermediateDirectories: true)
        defer {
            unsetenv("SCREAM_CHOKE_T3_USERDATA")
            try? FileManager.default.removeItem(at: tmpUserData)
        }

        let clientSettingsURL = tmpUserData.appendingPathComponent("client-settings.json")
        let initialJSON = #"{"speechRemoveFillerWords": true, "speechCustomWords": []}"#
        try initialJSON.write(to: clientSettingsURL, atomically: true, encoding: .utf8)

        setenv("SCREAM_CHOKE_T3_USERDATA", tmpUserData.path, 1)

        let watcherPipeline = SpeechPipeline()
        let initial = try watcherPipeline.refreshFromT3Code()
        XCTAssertTrue(initial.config.removeFillerWords)
        XCTAssertTrue(initial.config.customWords.isEmpty)

        let exp = expectation(description: "Config watcher receives updated T3Installation")
        let receivedBox = LockedBox<T3Installation?>(nil)

        watcherPipeline.startWatchingT3Config { updated in
            let shouldFulfill: Bool = receivedBox.withValue { cur in
                guard cur == nil, !updated.config.removeFillerWords else { return false }
                cur = updated
                return true
            }
            if shouldFulfill {
                exp.fulfill()
            }
        }
        defer { watcherPipeline.stopWatchingT3Config() }

        // Simulate Electron atomic write-temp-then-rename update to client-settings.json
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) {
            let updatedJSON = #"{"speechRemoveFillerWords": false, "speechCustomWords": [{"term": "scream-choke", "spokenForms": ["scream choke"]}]}"#
            try? updatedJSON.write(to: clientSettingsURL, atomically: true, encoding: .utf8)
        }

        wait(for: [exp], timeout: 3.0)

        let updated = receivedBox.withValue { $0 }
        XCTAssertNotNil(updated)
        XCTAssertEqual(updated?.config.removeFillerWords, false)
        XCTAssertEqual(updated?.config.customWords.first?.term, "scream-choke")
    }

    /// T3 Code only creates speech/models with the first download.
    func testConfigFileWatcherFindsFirstModel() throws {
        let userData = FileManager.default.temporaryDirectory
            .appendingPathComponent("scream-choke-first-model-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: userData, withIntermediateDirectories: true)
        setenv("SCREAM_CHOKE_T3_USERDATA", userData.path, 1)
        defer {
            unsetenv("SCREAM_CHOKE_T3_USERDATA")
            try? FileManager.default.removeItem(at: userData)
        }

        let filename = "parakeet-ultra-Q8_0.gguf"
        let pipeline = SpeechPipeline()
        try pipeline.refreshFromT3Code()
        let exp = expectation(description: "Watcher finds a model in a folder that didn't exist at launch")
        exp.assertForOverFulfill = false
        pipeline.startWatchingT3Config { updated in
            if updated.installedModels.contains(where: { $0.path.path.contains(userData.lastPathComponent) }) { exp.fulfill() }
        }
        defer { pipeline.stopWatchingT3Config() }

        let models = userData.appendingPathComponent("speech/models", isDirectory: true)
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        // Long enough for the watcher to have reacted to the empty folder first.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.6) {
            try? Data(count: 1024).write(to: models.appendingPathComponent(filename))
        }
        wait(for: [exp], timeout: 3.0)
    }
}
