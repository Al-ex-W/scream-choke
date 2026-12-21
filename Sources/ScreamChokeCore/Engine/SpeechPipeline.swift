import Foundation
import Darwin

public struct DictationOutput: Sendable {
    public let rawText: String
    public let cleanedText: String
    public let modelName: String
    public let backend: String
    public let usedMLCleanup: Bool
    public let audioSeconds: Double
    public let speechSeconds: Double
    public let transcribeMs: Double
    public let cleanupMs: Double

    public var totalMs: Double { transcribeMs + cleanupMs }
}

/// High-level local STT pipeline freeloading directly off T3 Code's installed binaries, models, and config.
public final class SpeechPipeline: @unchecked Sendable {
    private var _installation: T3Installation?
    private let transcribeEngine = TranscribeEngine()
    private let cleanupTagger = CleanupTagger()
    private let lock = NSLock()
    private var unloadTimer: DispatchSourceTimer?

    // Streaming session snapshot (protected by `lock`)
    private var streamingInstallation: T3Installation?

    // Live T3 Code config directory watcher (protected by `lock`)
    private let watcherQueue = DispatchQueue(label: "dev.scream-choke.config.watcher", qos: .utility)
    private var watcherSources: [DispatchSourceFileSystemObject] = []
    private var watchedFolders: [String] = []
    private var watcherDebounceWork: DispatchWorkItem?
    private var watcherCallback: (@Sendable (T3Installation) -> Void)?

    public var installation: T3Installation? {
        lock.withLock { _installation }
    }

    public init() {}

    deinit {
        cancelUnloadTimer()
        stopWatchingT3Config()
    }

    /// Discovers T3 Code, loads libtranscribe.dylib (Metal) & optional libonnxruntime (HexCleanupTagger v3).
    @discardableResult
    public func initialize(warmModel: Bool = true) throws -> T3Installation {
        let inst = try T3CodeLocator.discover()
        try transcribeEngine.loadLibrary(at: inst.transcribeDylibURL)

        if let ortURL = inst.onnxRuntimeDylibURL, let taggerDir = inst.cleanupTaggerDir, inst.hasCleanupTagger {
            try? cleanupTagger.load(ortDylibURL: ortURL, taggerDir: taggerDir)
        }

        lock.withLock { self._installation = inst }

        if warmModel, let model = inst.activeModel {
            try transcribeEngine.prepare(
                modelURL: model.path,
                vadModelURL: inst.vadModelURL,
                forceCPU: inst.config.acceleration == "cpu"
            )
            scheduleUnloadIfNeeded(timeout: inst.config.unloadTimeoutSeconds)
        }
        return inst
    }

    /// Re-reads `~/.t3/userdata/client-settings.json` + `settings.json` + installed models from disk.
    @discardableResult
    public func refreshFromT3Code() throws -> T3Installation {
        let inst = try T3CodeLocator.discover()
        if !transcribeEngine.isLibraryLoaded {
            try? transcribeEngine.loadLibrary(at: inst.transcribeDylibURL)
        }
        if !cleanupTagger.isReady,
           let ortURL = inst.onnxRuntimeDylibURL,
           let taggerDir = inst.cleanupTaggerDir,
           inst.hasCleanupTagger {
            try? cleanupTagger.load(ortDylibURL: ortURL, taggerDir: taggerDir)
        }
        lock.withLock { self._installation = inst }
        return inst
    }

    public var isCleanupTaggerReady: Bool { cleanupTagger.isReady }
    public var transcribeVersion: String { transcribeEngine.versionString }
    public var activeBackend: String { transcribeEngine.activeBackend }
    public var isModelWarm: Bool { transcribeEngine.isLoaded }

    public func unloadModel() {
        cancelUnloadTimer()
        transcribeEngine.unloadAll()
    }

    // MARK: - Live Config Watching

    /// Watches T3 Code's userdata and speech folders via `DispatchSource` so changing models,
    /// custom words, or filler removal in T3 Code updates scream-choke automatically.
    public func startWatchingT3Config(onChange: @escaping @Sendable (T3Installation) -> Void) {
        stopWatchingT3Config()
        lock.withLock { self.watcherCallback = onChange }
        armWatchers()
    }

    /// Points the watchers at whichever folders exist now. T3 Code creates `speech/models` with the first
    /// download, so this runs again after every change.
    private func armWatchers() {
        let userDataDir = installation?.userDataDir ?? T3CodeLocator.defaultUserDataDir()
        let speechDir = userDataDir.appendingPathComponent("speech", isDirectory: true)
        let dirs = [
            userDataDir.deletingLastPathComponent(), userDataDir,
            speechDir, speechDir.appendingPathComponent("models", isDirectory: true)
        ]
        // The inode notices a folder that was deleted and made again.
        let folders = dirs.compactMap { dir -> String? in
            var info = stat()
            guard stat(dir.path, &info) == 0 else { return nil }
            return "\(info.st_ino) \(dir.path)"
        }
        guard lock.withLock({ watcherCallback != nil && watchedFolders != folders }) else { return }

        var sources: [DispatchSourceFileSystemObject] = []
        for dir in dirs {
            let fd = open(dir.path, O_EVTONLY)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .rename, .extend, .attrib, .link, .delete],
                queue: watcherQueue
            )
            source.setEventHandler { [weak self] in
                self?.scheduleConfigRefreshDebounced()
            }
            source.setCancelHandler {
                close(fd)
            }
            source.resume()
            sources.append(source)
        }

        // Swap in the new set, unless watching stopped in the meantime.
        let unused: [DispatchSourceFileSystemObject] = lock.withLock {
            guard watcherCallback != nil else { return sources }
            let old = watcherSources
            watcherSources = sources
            watchedFolders = folders
            return old
        }
        for source in unused {
            source.cancel()
        }
    }

    /// Stops watching `~/.t3/userdata/` and closes all file descriptors cleanly.
    public func stopWatchingT3Config() {
        let (sources, work): ([DispatchSourceFileSystemObject], DispatchWorkItem?) = lock.withLock {
            let s = self.watcherSources
            let w = self.watcherDebounceWork
            self.watcherSources = []
            self.watchedFolders = []
            self.watcherDebounceWork = nil
            self.watcherCallback = nil
            return (s, w)
        }
        work?.cancel()
        for source in sources {
            source.cancel()
        }
    }

    private func scheduleConfigRefreshDebounced() {
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.armWatchers()
            let previous = self.lock.withLock { self._installation }
            guard let updated = try? self.refreshFromT3Code() else { return }
            guard updated != previous else { return }
            let callback = self.lock.withLock { self.watcherCallback }
            callback?(updated)
        }

        lock.withLock {
            watcherDebounceWork?.cancel()
            watcherDebounceWork = work
        }
        watcherQueue.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    // MARK: - Live Streaming Dictation

    /// Starts a live streaming transcription session if T3 Code streaming is enabled and the active model supports it.
    /// Returns `true` if streaming started; `false` to fall back to batch `transcribe(samples:)`.
    public func beginStreamingSession(onPartial: @escaping @Sendable (String) -> Void) -> Bool {
        cancelUnloadTimer()

        guard let inst = (try? refreshFromT3Code()) ?? installation,
              inst.config.streaming,
              let model = inst.activeModel else {
            return false
        }

        if !transcribeEngine.isLibraryLoaded {
            guard (try? transcribeEngine.loadLibrary(at: inst.transcribeDylibURL)) != nil else {
                return false
            }
        }

        let cfg = inst.config
        let started = transcribeEngine.beginStream(
            modelURL: model.path,
            vadModelURL: inst.vadModelURL,
            language: cfg.language,
            translateToEnglish: cfg.translateToEnglish,
            vocabulary: cfg.customWords.map(\.term),
            forceCPU: cfg.acceleration == "cpu",
            onPartial: onPartial
        )
        if started {
            lock.withLock { self.streamingInstallation = inst }
        }
        return started
    }

    /// Feeds live 16 kHz mono Float32 PCM audio chunks into the active streaming session (non-blocking).
    public func feedStreamingAudio(_ samples: [Float]) {
        transcribeEngine.feedStream(samples: samples)
    }

    /// Finalizes the active streaming session, runs Custom Words + HexCleanupTagger v3, and returns `DictationOutput`.
    public func finishStreamingSession(
        fallbackSamples: [Float],
        overrideRemoveFillers: Bool? = nil,
        overrideSilenceFiltering: Bool? = nil
    ) throws -> DictationOutput {
        cancelUnloadTimer()

        let snapshot = lock.withLock { () -> T3Installation? in
            let s = self.streamingInstallation
            self.streamingInstallation = nil
            return s
        }
        let inst = (try? refreshFromT3Code()) ?? snapshot ?? installation
        guard let inst else {
            throw T3DiscoveryError.t3CodeAppNotFound
        }
        guard let model = inst.activeModel else {
            throw TranscribeError.modelNotLoaded
        }

        if !transcribeEngine.isLibraryLoaded {
            try transcribeEngine.loadLibrary(at: inst.transcribeDylibURL)
        }

        let cfg = inst.config
        let customTerms = cfg.customWords.map(\.term)
        let useSilenceFiltering = overrideSilenceFiltering ?? cfg.silenceFiltering
        let useCleanup = overrideRemoveFillers ?? cfg.removeFillerWords

        let asrResult = try transcribeEngine.finishStream(
            fallbackSamples: fallbackSamples,
            modelURL: model.path,
            vadModelURL: inst.vadModelURL,
            language: cfg.language,
            translateToEnglish: cfg.translateToEnglish,
            vocabulary: customTerms,
            silenceFiltering: useSilenceFiltering,
            forceCPU: cfg.acceleration == "cpu"
        )

        scheduleUnloadIfNeeded(timeout: cfg.unloadTimeoutSeconds)
        return postProcess(asrResult: asrResult, model: model, cfg: cfg, useCleanup: useCleanup)
    }

    /// Cancels an in-flight streaming session cleanly.
    public func cancelStreamingSession() {
        lock.withLock { self.streamingInstallation = nil }
        transcribeEngine.cancelStream()
        if let timeout = installation?.config.unloadTimeoutSeconds {
            scheduleUnloadIfNeeded(timeout: timeout)
        }
    }

    // MARK: - Batch Dictation

    /// Runs the full T3 Code pipeline: Silero VAD -> Parakeet/selected GGUF (Metal) -> Custom Words -> HexCleanupTagger v3.
    public func transcribe(
        samples: [Float],
        overrideRemoveFillers: Bool? = nil,
        overrideSilenceFiltering: Bool? = nil
    ) throws -> DictationOutput {
        cancelUnloadTimer()

        // Always refresh lightweight JSON config so changes made in T3 Code apply immediately!
        let inst = (try? refreshFromT3Code()) ?? installation
        guard let inst else {
            throw T3DiscoveryError.t3CodeAppNotFound
        }
        guard let model = inst.activeModel else {
            throw TranscribeError.modelNotLoaded
        }

        if !transcribeEngine.isLibraryLoaded {
            try transcribeEngine.loadLibrary(at: inst.transcribeDylibURL)
        }

        let cfg = inst.config
        let customTerms = cfg.customWords.map(\.term)
        let useSilenceFiltering = overrideSilenceFiltering ?? cfg.silenceFiltering
        let useCleanup = overrideRemoveFillers ?? cfg.removeFillerWords

        let asrResult = try transcribeEngine.transcribe(
            samples: samples,
            modelURL: model.path,
            vadModelURL: inst.vadModelURL,
            language: cfg.language,
            translateToEnglish: cfg.translateToEnglish,
            vocabulary: customTerms,
            silenceFiltering: useSilenceFiltering,
            forceCPU: cfg.acceleration == "cpu"
        )

        scheduleUnloadIfNeeded(timeout: cfg.unloadTimeoutSeconds)
        return postProcess(asrResult: asrResult, model: model, cfg: cfg, useCleanup: useCleanup)
    }

    /// Direct access to cleanup tagger for testing or standalone text polishing.
    public func cleanTextOnly(_ text: String, asrTag: String = "parakeet", protectedTerms: [String] = []) -> String {
        cleanupTagger.clean(text: text, asrTag: asrTag, language: "en", protectedTerms: protectedTerms)
    }

    // MARK: - Private Helpers

    private func postProcess(
        asrResult: TranscribeResult,
        model: T3ModelInfo,
        cfg: T3SpeechConfig,
        useCleanup: Bool
    ) -> DictationOutput {
        let raw = asrResult.text
        if raw.isEmpty {
            return DictationOutput(
                rawText: "",
                cleanedText: "",
                modelName: model.name,
                backend: asrResult.backend,
                usedMLCleanup: false,
                audioSeconds: asrResult.audioSeconds,
                speechSeconds: asrResult.speechSeconds,
                transcribeMs: asrResult.inferenceMs,
                cleanupMs: 0
            )
        }

        let cleanStart = CFAbsoluteTimeGetCurrent()
        let customTerms = cfg.customWords.map(\.term)
        let customReplaced = CleanupTagger.applyCustomWords(raw, customWords: cfg.customWords)
        let detailed = cleanupTagger.cleanDetailed(
            text: customReplaced,
            asrTag: model.asrTag,
            language: cfg.translateToEnglish ? "en" : cfg.language,
            protectedTerms: customTerms,
            correctionCueWord: cfg.correctionWord,
            removeFillerWords: useCleanup
        )
        let cleanupMs = (CFAbsoluteTimeGetCurrent() - cleanStart) * 1000.0

        return DictationOutput(
            rawText: raw,
            cleanedText: detailed.text,
            modelName: model.name,
            backend: asrResult.backend,
            usedMLCleanup: detailed.usedML,
            audioSeconds: asrResult.audioSeconds,
            speechSeconds: asrResult.speechSeconds,
            transcribeMs: asrResult.inferenceMs,
            cleanupMs: cleanupMs
        )
    }

    private func cancelUnloadTimer() {
        lock.withLock {
            unloadTimer?.cancel()
            unloadTimer = nil
        }
    }

    private func scheduleUnloadIfNeeded(timeout: TimeInterval?) {
        lock.withLock {
            unloadTimer?.cancel()
            unloadTimer = nil
            guard let timeout, timeout > 0 else { return }
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            timer.schedule(deadline: .now() + timeout)
            timer.setEventHandler { [weak self] in
                self?.transcribeEngine.unloadModel()
            }
            timer.resume()
            unloadTimer = timer
        }
    }
}
