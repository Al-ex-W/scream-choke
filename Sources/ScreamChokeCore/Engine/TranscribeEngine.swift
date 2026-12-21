import Foundation
import CBridge

public enum TranscribeError: LocalizedError {
    case libraryLoadFailed(String)
    case backendInitFailed(Int32, String)
    case modelLoadFailed(Int32, String)
    case sessionInitFailed(Int32, String)
    case inferenceFailed(Int32, String)
    case vadFailed(Int32, String)
    case modelNotLoaded

    public var errorDescription: String? {
        switch self {
        case .libraryLoadFailed(let msg): return "Couldn’t load T3 Code’s speech library. Update T3 Code and reopen scream-choke. (\(msg))"
        case .backendInitFailed(let code, let msg): return "Speech engine didn’t start. Quit and reopen scream-choke. (\(code): \(msg))"
        case .modelLoadFailed(let code, let msg): return "Couldn’t load the model. Download it again in T3 Code. (\(code): \(msg))"
        case .sessionInitFailed(let code, let msg): return "Couldn’t start transcribing. Quit and reopen scream-choke. (\(code): \(msg))"
        case .inferenceFailed(let code, let msg): return "Transcription failed. Try again. (\(code): \(msg))"
        case .vadFailed(let code, let msg): return "Silence filter failed. Turn it off in T3 Code’s speech settings. (\(code): \(msg))"
        case .modelNotLoaded: return "No speech model. Download one in T3 Code → Settings → Speech."
        }
    }
}

public struct TranscribeResult: Sendable {
    public let text: String
    public let backend: String
    public let audioSeconds: Double
    public let speechSeconds: Double
    public let inferenceMs: Double
}

/// Native Swift wrapper over T3 Code's `libtranscribe.dylib` (Metal GPU + Silero VAD v6.2 + Live Streaming).
public final class TranscribeEngine: @unchecked Sendable {
    private final class WeakBox {
        weak var value: TranscribeEngine?
        init(_ value: TranscribeEngine) { self.value = value }
    }

    private static let liveLock = NSLock()
    private static var liveEngines: [WeakBox] = []
    private static var atexitRegistered = false

    private static func registerLiveEngine(_ engine: TranscribeEngine) {
        liveLock.withLock {
            liveEngines.removeAll { $0.value == nil || $0.value === engine }
            liveEngines.append(WeakBox(engine))
        }
    }

    private static func unregisterLiveEngine(_ engine: TranscribeEngine) {
        liveLock.withLock {
            liveEngines.removeAll { $0.value == nil || $0.value === engine }
        }
    }

    /// Registers an atexit hook *after* `model_load_file` + `session_init` have constructed
    /// `ggml-metal`'s lazy C++ static device singleton so LIFO exit cleanup frees all Metal
    /// resource sets *before* `libggml-metal`'s destructor runs (avoiding `GGML_ASSERT([rsets->data count] == 0)`).
    private static func registerMetalExitCleanupIfNeeded() {
        let shouldRegister: Bool = liveLock.withLock {
            if atexitRegistered { return false }
            atexitRegistered = true
            return true
        }
        if shouldRegister {
            atexit {
                let engines: [TranscribeEngine] = TranscribeEngine.liveLock.withLock {
                    TranscribeEngine.liveEngines.compactMap(\.value)
                }
                for engine in engines {
                    engine.unloadAllSync()
                }
            }
        }
    }

    private static func normalizeBackendName(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("mtl") || lower.contains("metal") { return "metal" }
        if lower.contains("cpu") { return "cpu" }
        return lower.isEmpty ? "unknown" : raw
    }

    private var lib = t3_transcribe_lib()
    private var libLoaded = false
    private var backendsInitialized = false

    private var model: OpaquePointer?
    private var session: OpaquePointer?
    private var loadedModelPath: String?
    private var loadedBackend: String = "unknown"
    private var loadedForceCPU = false
    private var metalFailedModelPath: String?
    private var supportsVocabulary = false
    private var supportsLongForm = false
    private var supportsStreaming = false

    private var vadModel: OpaquePointer?
    private var vadSession: OpaquePointer?
    private var loadedVadPath: String?

    // Streaming state (mutated only on `queue`)
    private var streamActive = false
    private var streamFailed = false
    private var streamTotalSamples = 0
    private var streamLastText = ""
    private var streamOnPartial: (@Sendable (String) -> Void)?
    private var streamOwnedCStrings: [UnsafeMutablePointer<CChar>] = []

    // Lock for fast cross-thread stream cancellation check before async chunk work starts
    private let cancelLock = NSLock()
    private var streamGeneration: UInt64 = 0
    private var streamCancelled = false

    private let queue = DispatchQueue(label: "dev.scream-choke.transcribe.engine", qos: .userInitiated)
    private let partialCallbackQueue = DispatchQueue(label: "dev.scream-choke.transcribe.partials", qos: .userInitiated)

    public init() {
        Self.registerLiveEngine(self)
    }

    deinit {
        Self.unregisterLiveEngine(self)
        unloadAllSync()
        if libLoaded {
            t3_transcribe_lib_unload(&lib)
            libLoaded = false
            backendsInitialized = false
        }
    }

    public var versionString: String {
        queue.sync {
            guard libLoaded, let fn = lib.version, let ptr = fn() else { return "unloaded" }
            return String(cString: ptr)
        }
    }

    public var activeBackend: String {
        queue.sync { loadedBackend }
    }

    public var isLoaded: Bool {
        queue.sync { model != nil && session != nil }
    }

    public var isLibraryLoaded: Bool {
        queue.sync { libLoaded && backendsInitialized }
    }

    public var modelSupportsStreaming: Bool {
        queue.sync { supportsStreaming }
    }

    public func loadLibrary(at dylibURL: URL) throws {
        try queue.sync {
            if libLoaded && backendsInitialized { return }
            if libLoaded {
                t3_transcribe_lib_unload(&lib)
                libLoaded = false
                backendsInitialized = false
            }

            try LibrarySignature.verify(dylibURL, includingSiblings: true)

            var errBuf = [CChar](repeating: 0, count: 512)
            let ok = dylibURL.path.withCString { cPath in
                t3_transcribe_lib_load(cPath, &lib, &errBuf, errBuf.count)
            }
            guard ok else {
                throw TranscribeError.libraryLoadFailed(String(cString: errBuf))
            }
            t3_transcribe_silence_logs(&lib)

            let st = lib.init_backends_default()
            if st != Int32(TRANSCRIBE_OK) {
                let msg = statusTextUnchecked(st)
                t3_transcribe_lib_unload(&lib)
                throw TranscribeError.backendInitFailed(st, msg)
            }
            libLoaded = true
            backendsInitialized = true
        }
    }

    public func prepare(modelURL: URL, vadModelURL: URL?, forceCPU: Bool = false) throws {
        try queue.sync {
            try ensureModelLoadedLocked(modelURL: modelURL, forceCPU: forceCPU)
            if let vadURL = vadModelURL {
                try? ensureVadLoadedLocked(vadModelURL: vadURL)
            }
        }
    }

    public func unloadModel() {
        queue.sync {
            unloadModelLocked()
        }
    }

    public func unloadAll() {
        unloadAllSync()
    }

    // MARK: - Batch Transcription

    /// Transcribe 16 kHz mono Float32 PCM audio, optionally filtering silence with Silero VAD v6.2.
    public func transcribe(
        samples: [Float],
        modelURL: URL,
        vadModelURL: URL?,
        language: String = "auto",
        translateToEnglish: Bool = false,
        vocabulary: [String] = [],
        silenceFiltering: Bool = true,
        forceCPU: Bool = false
    ) throws -> TranscribeResult {
        try queue.sync {
            if streamActive {
                resetStreamLocked()
            }
            return try transcribeBatchLocked(
                samples: samples,
                modelURL: modelURL,
                vadModelURL: vadModelURL,
                language: language,
                translateToEnglish: translateToEnglish,
                vocabulary: vocabulary,
                silenceFiltering: silenceFiltering,
                forceCPU: forceCPU
            )
        }
    }

    // MARK: - Live Streaming Transcription

    /// Begins a live streaming session if the model supports streaming. Returns `false` to fall back to batch mode.
    public func beginStream(
        modelURL: URL,
        vadModelURL: URL?,
        language: String = "auto",
        translateToEnglish: Bool = false,
        vocabulary: [String] = [],
        forceCPU: Bool = false,
        onPartial: @escaping @Sendable (String) -> Void
    ) -> Bool {
        queue.sync {
            guard libLoaded, backendsInitialized else { return false }
            do {
                try ensureModelLoadedLocked(modelURL: modelURL, forceCPU: forceCPU)
            } catch {
                return false
            }
            if let vadURL = vadModelURL {
                try? ensureVadLoadedLocked(vadModelURL: vadURL)
            }
            guard supportsStreaming, let sess = session else {
                return false
            }

            if streamActive {
                resetStreamLocked()
            }

            var rp = transcribe_run_params()
            lib.run_params_init(&rp)
            rp.timestamps = Int32(TRANSCRIBE_TIMESTAMPS_NONE)
            rp.task = translateToEnglish ? Int32(TRANSCRIBE_TASK_TRANSLATE) : Int32(TRANSCRIBE_TASK_TRANSCRIBE)

            let langStr = (language.isEmpty || language == "auto") ? nil : language
            let targetLangStr = translateToEnglish ? "en" : nil
            let useVocab = supportsVocabulary && !translateToEnglish && !vocabulary.isEmpty

            var owned: [UnsafeMutablePointer<CChar>] = []
            let langC = langStr.flatMap { strdup($0) }
            if let p = langC { owned.append(p) }
            let targetC = targetLangStr.flatMap { strdup($0) }
            if let p = targetC { owned.append(p) }
            var vocabCs: [UnsafeMutablePointer<CChar>?] = []
            if useVocab {
                vocabCs = vocabulary.map { s -> UnsafeMutablePointer<CChar>? in
                    guard let p = strdup(s) else { return nil }
                    owned.append(p)
                    return p
                }
            }

            rp.language = langC.map { UnsafePointer($0) }
            rp.target_language = targetC.map { UnsafePointer($0) }

            var sp = transcribe_stream_params()
            lib.stream_params_init(&sp)

            let constVocabPtrs: [UnsafePointer<CChar>?] = vocabCs.map { $0.map { UnsafePointer($0) } }
            let status: transcribe_status = constVocabPtrs.withUnsafeBufferPointer { vocabBuf in
                if useVocab {
                    rp.vocabulary = vocabBuf.baseAddress
                    rp.n_vocabulary = Int32(vocabBuf.count)
                }
                return lib.stream_begin(sess, &rp, &sp)
            }

            guard status == Int32(TRANSCRIBE_OK) else {
                for p in owned { free(p) }
                return false
            }

            cancelLock.withLock {
                streamGeneration &+= 1
                streamCancelled = false
            }
            streamOwnedCStrings = owned
            streamActive = true
            streamFailed = false
            streamTotalSamples = 0
            streamLastText = ""
            streamOnPartial = onPartial
            return true
        }
    }

    /// Feeds 16 kHz mono Float32 PCM audio chunks asynchronously so real-time audio capture never blocks.
    public func feedStream(samples: [Float]) {
        guard !samples.isEmpty else { return }
        let (gen, isCancelled) = cancelLock.withLock { (streamGeneration, streamCancelled) }
        guard !isCancelled else { return }

        queue.async { [weak self] in
            guard let self else { return }
            let stillValid = self.cancelLock.withLock {
                !self.streamCancelled && self.streamGeneration == gen
            }
            guard stillValid, self.streamActive, !self.streamFailed, let sess = self.session else {
                return
            }

            self.streamTotalSamples += samples.count

            var update = transcribe_stream_update()
            self.lib.stream_update_init(&update)
            let st = samples.withUnsafeBufferPointer { buf in
                self.lib.stream_feed(sess, buf.baseAddress, Int32(buf.count), &update)
            }
            guard st == Int32(TRANSCRIBE_OK) else {
                self.streamFailed = true
                return
            }

            if update.result_changed || update.committed_changed || update.tentative_changed {
                let text = self.readStreamTextLocked(sess)
                if !text.isEmpty && text != self.streamLastText {
                    self.streamLastText = text
                    if let cb = self.streamOnPartial {
                        self.partialCallbackQueue.async {
                            cb(text)
                        }
                    }
                }
            }
        }
    }

    /// Finalizes the active streaming session (draining any queued audio chunks first), falling back to batch if needed.
    public func finishStream(
        fallbackSamples: [Float],
        modelURL: URL,
        vadModelURL: URL?,
        language: String = "auto",
        translateToEnglish: Bool = false,
        vocabulary: [String] = [],
        silenceFiltering: Bool = true,
        forceCPU: Bool = false
    ) throws -> TranscribeResult {
        try queue.sync {
            let finalizeStart = CFAbsoluteTimeGetCurrent()
            let wasActive = streamActive
            let hadFailure = streamFailed
            let fedSamples = streamTotalSamples
            let effectiveSampleCount = fallbackSamples.isEmpty ? fedSamples : fallbackSamples.count
            let totalAudioSeconds = Double(effectiveSampleCount) / 16_000.0

            // If stream never started or failed mid-stream, fall back cleanly to batch transcription.
            if !wasActive || hadFailure || session == nil {
                resetStreamLocked()
                return try transcribeBatchLocked(
                    samples: fallbackSamples,
                    modelURL: modelURL,
                    vadModelURL: vadModelURL,
                    language: language,
                    translateToEnglish: translateToEnglish,
                    vocabulary: vocabulary,
                    silenceFiltering: silenceFiltering,
                    forceCPU: forceCPU
                )
            }

            // Guard pure silence with Silero VAD when fallback samples are provided (fast ~5-15ms CPU check).
            var speechSeconds = totalAudioSeconds
            if silenceFiltering, fallbackSamples.count >= 800, let vadURL = vadModelURL {
                if (try? ensureVadLoadedLocked(vadModelURL: vadURL)) != nil {
                    do {
                        let chunks = try extractSpeechChunksLocked(samples: fallbackSamples)
                        if chunks.isEmpty {
                            resetStreamLocked()
                            let elapsedMs = (CFAbsoluteTimeGetCurrent() - finalizeStart) * 1000.0
                            return TranscribeResult(
                                text: "",
                                backend: loadedBackend,
                                audioSeconds: totalAudioSeconds,
                                speechSeconds: 0,
                                inferenceMs: elapsedMs
                            )
                        }
                        speechSeconds = Double(chunks.reduce(0) { $0 + $1.count }) / 16_000.0
                    } catch {
                        // VAD error: proceed with streaming finalization rather than dropping speech.
                    }
                }
            }

            guard let sess = session else {
                resetStreamLocked()
                throw TranscribeError.modelNotLoaded
            }

            // Feed any trailing audio captured in `fallbackSamples` that was not yet fed to `stream_feed`
            // (e.g. AudioRecorder's final partial <2560-sample chunk or in-flight chunks dropped on stop).
            if fallbackSamples.count > streamTotalSamples {
                let tailSlice = Array(fallbackSamples[streamTotalSamples..<fallbackSamples.count])
                var tailUpdate = transcribe_stream_update()
                lib.stream_update_init(&tailUpdate)
                let tailStatus = tailSlice.withUnsafeBufferPointer { buf in
                    lib.stream_feed(sess, buf.baseAddress, Int32(buf.count), &tailUpdate)
                }
                if tailStatus != Int32(TRANSCRIBE_OK) {
                    resetStreamLocked()
                    return try transcribeBatchLocked(
                        samples: fallbackSamples,
                        modelURL: modelURL,
                        vadModelURL: vadModelURL,
                        language: language,
                        translateToEnglish: translateToEnglish,
                        vocabulary: vocabulary,
                        silenceFiltering: silenceFiltering,
                        forceCPU: forceCPU
                    )
                }
                streamTotalSamples = fallbackSamples.count
            }

            var update = transcribe_stream_update()
            lib.stream_update_init(&update)
            let finStatus = lib.stream_finalize(sess, &update)
            let streamedText = (finStatus == Int32(TRANSCRIBE_OK)) ? readStreamTextLocked(sess) : ""
            resetStreamLocked()

            if finStatus == Int32(TRANSCRIBE_OK), !streamedText.isEmpty {
                let elapsedMs = (CFAbsoluteTimeGetCurrent() - finalizeStart) * 1000.0
                return TranscribeResult(
                    text: streamedText,
                    backend: loadedBackend,
                    audioSeconds: totalAudioSeconds,
                    speechSeconds: speechSeconds,
                    inferenceMs: elapsedMs
                )
            }

            // If streaming produced empty text or finalize errored on non-trivial audio, fall back to batch.
            if fallbackSamples.count >= 800 {
                return try transcribeBatchLocked(
                    samples: fallbackSamples,
                    modelURL: modelURL,
                    vadModelURL: vadModelURL,
                    language: language,
                    translateToEnglish: translateToEnglish,
                    vocabulary: vocabulary,
                    silenceFiltering: silenceFiltering,
                    forceCPU: forceCPU
                )
            }

            let elapsedMs = (CFAbsoluteTimeGetCurrent() - finalizeStart) * 1000.0
            return TranscribeResult(
                text: streamedText,
                backend: loadedBackend,
                audioSeconds: totalAudioSeconds,
                speechSeconds: streamedText.isEmpty ? 0 : speechSeconds,
                inferenceMs: elapsedMs
            )
        }
    }

    /// Cancels an active streaming session immediately, skipping queued audio chunks and resetting C state.
    public func cancelStream() {
        cancelLock.withLock {
            streamCancelled = true
            streamGeneration &+= 1
        }
        queue.sync {
            resetStreamLocked()
        }
    }

    // MARK: - Private (must be called on `queue`)

    private func transcribeBatchLocked(
        samples: [Float],
        modelURL: URL,
        vadModelURL: URL?,
        language: String,
        translateToEnglish: Bool,
        vocabulary: [String],
        silenceFiltering: Bool,
        forceCPU: Bool
    ) throws -> TranscribeResult {
        let startTime = CFAbsoluteTimeGetCurrent()
        let totalAudioSeconds = Double(samples.count) / 16_000.0
        if samples.count < 800 {
            return TranscribeResult(
                text: "",
                backend: loadedBackend,
                audioSeconds: totalAudioSeconds,
                speechSeconds: 0,
                inferenceMs: 0
            )
        }

        try ensureModelLoadedLocked(modelURL: modelURL, forceCPU: forceCPU)

        var audioChunks: [[Float]] = [samples]
        var speechSamples = samples.count

        if (silenceFiltering || !supportsLongForm), let vadURL = vadModelURL {
            if (try? ensureVadLoadedLocked(vadModelURL: vadURL)) != nil {
                do {
                    let filtered = try extractSpeechChunksLocked(samples: samples)
                    if !filtered.isEmpty {
                        audioChunks = filtered
                        speechSamples = filtered.reduce(0) { $0 + $1.count }
                    } else if silenceFiltering {
                        // VAD ran cleanly and detected zero speech -> skip ASR hallucination on pure silence
                        let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
                        return TranscribeResult(
                            text: "",
                            backend: loadedBackend,
                            audioSeconds: totalAudioSeconds,
                            speechSeconds: 0,
                            inferenceMs: elapsedMs
                        )
                    }
                } catch {
                    // VAD threw an error -> fall back to raw audio instead of silently dropping speech.
                }
            }
        }

        var texts: [String] = []
        for chunk in audioChunks {
            guard chunk.count >= 400 else { continue }
            do {
                let t = try runInferenceLocked(
                    samples: chunk,
                    language: language,
                    translateToEnglish: translateToEnglish,
                    vocabulary: vocabulary
                )
                if !t.isEmpty { texts.append(t) }
            } catch {
                // Match T3 Code: automatic CPU fallback if Metal inference fails (and remember to avoid thrashing)
                if !forceCPU && !loadedForceCPU && loadedBackend.lowercased() != "cpu" {
                    metalFailedModelPath = modelURL.path
                    try ensureModelLoadedLocked(modelURL: modelURL, forceCPU: true)
                    let t = try runInferenceLocked(
                        samples: chunk,
                        language: language,
                        translateToEnglish: translateToEnglish,
                        vocabulary: vocabulary
                    )
                    if !t.isEmpty { texts.append(t) }
                } else {
                    throw error
                }
            }
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
        return TranscribeResult(
            text: texts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines),
            backend: loadedBackend,
            audioSeconds: totalAudioSeconds,
            speechSeconds: Double(speechSamples) / 16_000.0,
            inferenceMs: elapsedMs
        )
    }

    private func ensureModelLoadedLocked(modelURL: URL, forceCPU: Bool) throws {
        guard libLoaded, backendsInitialized else {
            throw TranscribeError.libraryLoadFailed("Library not loaded")
        }
        let effectiveForceCPU = forceCPU || (metalFailedModelPath == modelURL.path)
        if model != nil, session != nil, loadedModelPath == modelURL.path, loadedForceCPU == effectiveForceCPU {
            return
        }
        unloadModelLocked()

        var loadParams = transcribe_model_load_params()
        lib.model_load_params_init(&loadParams)
        loadParams.backend = effectiveForceCPU ? Int32(TRANSCRIBE_BACKEND_CPU) : Int32(TRANSCRIBE_BACKEND_AUTO)

        var newModel: OpaquePointer?
        let loadStatus = modelURL.path.withCString { cPath in
            lib.model_load_file(cPath, &loadParams, &newModel)
        }
        guard loadStatus == Int32(TRANSCRIBE_OK), let validModel = newModel else {
            if !effectiveForceCPU {
                // Retry on CPU and remember so we don't thrash on subsequent utterances
                metalFailedModelPath = modelURL.path
                try ensureModelLoadedLocked(modelURL: modelURL, forceCPU: true)
                return
            }
            throw TranscribeError.modelLoadFailed(loadStatus, statusText(loadStatus))
        }

        var sessParams = transcribe_session_params()
        lib.session_params_init(&sessParams)
        sessParams.n_threads = Int32(max(2, min(8, ProcessInfo.processInfo.activeProcessorCount)))

        var newSession: OpaquePointer?
        let sessStatus = lib.session_init(validModel, &sessParams, &newSession)
        guard sessStatus == Int32(TRANSCRIBE_OK), let validSession = newSession else {
            lib.model_free(validModel)
            if !effectiveForceCPU {
                metalFailedModelPath = modelURL.path
                try ensureModelLoadedLocked(modelURL: modelURL, forceCPU: true)
                return
            }
            throw TranscribeError.sessionInitFailed(sessStatus, statusText(sessStatus))
        }

        self.model = validModel
        self.session = validSession
        self.loadedModelPath = modelURL.path
        self.loadedForceCPU = effectiveForceCPU
        if let bPtr = lib.model_backend(validModel) {
            self.loadedBackend = Self.normalizeBackendName(String(cString: bPtr))
        } else {
            self.loadedBackend = effectiveForceCPU ? "cpu" : "metal"
        }
        self.supportsVocabulary = lib.model_supports(validModel, Int32(TRANSCRIBE_FEATURE_VOCABULARY))
        self.supportsLongForm = lib.model_supports(validModel, Int32(TRANSCRIBE_FEATURE_LONG_FORM))

        var caps = transcribe_capabilities()
        lib.capabilities_init(&caps)
        if lib.model_get_capabilities(validModel, &caps) == Int32(TRANSCRIBE_OK) {
            self.supportsStreaming = caps.supports_streaming
        } else {
            self.supportsStreaming = false
        }

        // Register atexit cleanup *after* Metal model + session init so LIFO runs this before ggml-metal teardown.
        Self.registerMetalExitCleanupIfNeeded()
    }

    private func ensureVadLoadedLocked(vadModelURL: URL) throws {
        guard libLoaded, backendsInitialized else { return }
        if vadModel != nil, vadSession != nil, loadedVadPath == vadModelURL.path {
            return
        }
        unloadVadLocked()

        var loadParams = transcribe_model_load_params()
        lib.model_load_params_init(&loadParams)
        loadParams.backend = Int32(TRANSCRIBE_BACKEND_CPU)

        var newModel: OpaquePointer?
        let st = vadModelURL.path.withCString { cPath in
            lib.model_load_file(cPath, &loadParams, &newModel)
        }
        guard st == Int32(TRANSCRIBE_OK), let validModel = newModel else {
            throw TranscribeError.vadFailed(st, statusText(st))
        }

        var vsp = transcribe_vad_session_params()
        lib.vad_session_params_init(&vsp)
        vsp.n_threads = 1

        var newSess: OpaquePointer?
        let vst = lib.vad_session_init(validModel, &vsp, &newSess)
        guard vst == Int32(TRANSCRIBE_OK), let validSess = newSess else {
            lib.model_free(validModel)
            throw TranscribeError.vadFailed(vst, statusText(vst))
        }

        self.vadModel = validModel
        self.vadSession = validSess
        self.loadedVadPath = vadModelURL.path
    }

    private func extractSpeechChunksLocked(samples: [Float]) throws -> [[Float]] {
        guard let vadSess = vadSession else { return [samples] }

        var vp = transcribe_vad_params()
        lib.vad_params_init(&vp)
        vp.threshold = 0.45
        vp.min_speech_ms = 120
        vp.min_silence_ms = 300
        vp.speech_pad_ms = 200
        vp.max_speech_ms = 28_000

        let st = samples.withUnsafeBufferPointer { ptr in
            lib.vad_run(vadSess, ptr.baseAddress, Int32(ptr.count), &vp)
        }
        guard st == Int32(TRANSCRIBE_OK) else {
            throw TranscribeError.vadFailed(st, statusText(st))
        }

        var res = transcribe_vad_result()
        lib.vad_result_init(&res)
        let rst = lib.vad_get_result(vadSess, &res)
        guard rst == Int32(TRANSCRIBE_OK) else {
            throw TranscribeError.vadFailed(rst, statusText(rst))
        }
        if res.n_segments <= 0 {
            return []
        }

        // Merge nearby speech segments into <= 28s chunks with up to 800ms bridged pauses for natural prosody.
        let maxChunkSamples = 28 * 16_000
        let bridgeGapSamples = 800 * 16
        var ranges: [(Int, Int)] = []
        for i in 0..<res.n_segments {
            var seg = transcribe_vad_segment()
            lib.vad_segment_init(&seg)
            if lib.vad_get_segment(vadSess, i, &seg) == Int32(TRANSCRIBE_OK) {
                let s = max(0, min(samples.count, Int(seg.start_sample)))
                let e = max(s, min(samples.count, Int(seg.end_sample)))
                if e > s {
                    if let last = ranges.last, s - last.1 <= bridgeGapSamples, e - last.0 <= maxChunkSamples {
                        ranges[ranges.count - 1] = (last.0, e)
                    } else {
                        ranges.append((s, e))
                    }
                }
            }
        }

        return ranges.map { Array(samples[$0.0..<$0.1]) }
    }

    private func runInferenceLocked(
        samples: [Float],
        language: String,
        translateToEnglish: Bool,
        vocabulary: [String]
    ) throws -> String {
        guard let sess = session else { throw TranscribeError.modelNotLoaded }

        var rp = transcribe_run_params()
        lib.run_params_init(&rp)
        rp.timestamps = Int32(TRANSCRIBE_TIMESTAMPS_NONE)
        rp.task = translateToEnglish ? Int32(TRANSCRIBE_TASK_TRANSLATE) : Int32(TRANSCRIBE_TASK_TRANSCRIBE)

        // Prepare optional C strings with guaranteed lifetime during transcribe_run
        let langStr = (language.isEmpty || language == "auto") ? nil : language
        let targetLangStr = translateToEnglish ? "en" : nil
        let useVocab = supportsVocabulary && !translateToEnglish && !vocabulary.isEmpty

        let langC = langStr.flatMap { strdup($0) }
        let targetC = targetLangStr.flatMap { strdup($0) }
        var vocabCs: [UnsafeMutablePointer<CChar>?] = []
        if useVocab {
            vocabCs = vocabulary.map { strdup($0) }
        }
        defer {
            if let p = langC { free(p) }
            if let p = targetC { free(p) }
            for p in vocabCs { if let p { free(p) } }
        }

        rp.language = langC.map { UnsafePointer($0) }
        rp.target_language = targetC.map { UnsafePointer($0) }

        let constVocabPtrs: [UnsafePointer<CChar>?] = vocabCs.map { $0.map { UnsafePointer($0) } }
        let status: transcribe_status = constVocabPtrs.withUnsafeBufferPointer { vocabBuf in
            if useVocab {
                rp.vocabulary = vocabBuf.baseAddress
                rp.n_vocabulary = Int32(vocabBuf.count)
            }
            return samples.withUnsafeBufferPointer { sampleBuf in
                lib.run(sess, sampleBuf.baseAddress, Int32(sampleBuf.count), &rp)
            }
        }

        guard status == Int32(TRANSCRIBE_OK) else {
            throw TranscribeError.inferenceFailed(status, statusText(status))
        }

        guard let textPtr = lib.full_text(sess) else { return "" }
        return String(cString: textPtr).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func readStreamTextLocked(_ sess: OpaquePointer) -> String {
        var stText = transcribe_stream_text()
        lib.stream_text_init(&stText)
        guard lib.stream_get_text(sess, &stText) == Int32(TRANSCRIBE_OK),
              let ptr = stText.full_text else {
            return ""
        }
        let raw: String
        if stText.full_text_bytes > 0 {
            let bytes = UnsafeRawBufferPointer(start: ptr, count: Int(stText.full_text_bytes))
            raw = String(decoding: bytes, as: UTF8.self)
        } else {
            raw = String(cString: ptr)
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func resetStreamLocked() {
        if streamActive, let sess = session {
            lib.stream_reset(sess)
        }
        streamActive = false
        streamFailed = false
        streamTotalSamples = 0
        streamLastText = ""
        streamOnPartial = nil
        for p in streamOwnedCStrings {
            free(p)
        }
        streamOwnedCStrings.removeAll()
    }

    private func unloadModelLocked() {
        resetStreamLocked()
        if let s = session {
            lib.session_free(s)
            session = nil
        }
        if let m = model {
            lib.model_free(m)
            model = nil
        }
        loadedModelPath = nil
        loadedBackend = "unknown"
        loadedForceCPU = false
        supportsVocabulary = false
        supportsLongForm = false
        supportsStreaming = false
    }

    private func unloadVadLocked() {
        if let s = vadSession {
            lib.vad_session_free(s)
            vadSession = nil
        }
        if let m = vadModel {
            lib.model_free(m)
            vadModel = nil
        }
        loadedVadPath = nil
    }

    private func unloadAllSync() {
        queue.sync {
            unloadModelLocked()
            unloadVadLocked()
        }
    }

    private func statusText(_ status: Int32) -> String {
        guard libLoaded else { return "status \(status)" }
        return statusTextUnchecked(status)
    }

    private func statusTextUnchecked(_ status: Int32) -> String {
        guard let fn = lib.status_string, let ptr = fn(status) else {
            return "status \(status)"
        }
        return String(cString: ptr)
    }
}
