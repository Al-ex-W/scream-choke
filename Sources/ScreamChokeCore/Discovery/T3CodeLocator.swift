import Foundation

/// Mirrors T3 Code's speech settings from `~/.t3/userdata/client-settings.json` and `settings.json`.
public struct T3SpeechConfig: Equatable, Sendable {
    public struct CustomWord: Equatable, Sendable {
        public let term: String
        public let spokenForms: [String]

        public init(term: String, spokenForms: [String] = []) {
            self.term = term
            self.spokenForms = spokenForms
        }
    }

    public var modelId: String
    public var language: String
    public var translateToEnglish: Bool
    public var customWords: [CustomWord]
    public var silenceFiltering: Bool
    public var streaming: Bool
    public var removeFillerWords: Bool
    public var correctionWord: String
    public var acceleration: String // "auto" | "cpu"
    public var unloadTimeoutSeconds: TimeInterval? // nil = never

    public init(
        modelId: String = "handy-computer/parakeet-unified-en-0.6b-gguf",
        language: String = "auto",
        translateToEnglish: Bool = false,
        customWords: [CustomWord] = [],
        silenceFiltering: Bool = true,
        streaming: Bool = true,
        removeFillerWords: Bool = true,
        correctionWord: String = "",
        acceleration: String = "auto",
        unloadTimeoutSeconds: TimeInterval? = 900
    ) {
        self.modelId = modelId
        self.language = language
        self.translateToEnglish = translateToEnglish
        self.customWords = customWords
        self.silenceFiltering = silenceFiltering
        self.streaming = streaming
        self.removeFillerWords = removeFillerWords
        self.correctionWord = correctionWord
        self.acceleration = acceleration
        self.unloadTimeoutSeconds = unloadTimeoutSeconds
    }

    public static let `default` = T3SpeechConfig()
}

public struct T3ModelInfo: Equatable, Sendable {
    public let id: String
    public let name: String
    public let filename: String
    public let path: URL
    public let sizeBytes: Int64
    public let asrTag: String // "parakeet" | "qwen3"
}

public struct T3Installation: Equatable, Sendable {
    public let appBundleURL: URL
    public let appName: String
    public let transcribeDylibURL: URL
    public let onnxRuntimeDylibURL: URL?
    public let userDataDir: URL
    public let modelsDir: URL
    public let activeModel: T3ModelInfo?
    public let installedModels: [T3ModelInfo]
    public let vadModelURL: URL?
    public let cleanupTaggerDir: URL?
    public let config: T3SpeechConfig

    public var hasCleanupTagger: Bool {
        guard let dir = cleanupTaggerDir, onnxRuntimeDylibURL != nil else { return false }
        let fm = FileManager.default
        return fm.fileExists(atPath: dir.appendingPathComponent("cleanup_tagger_v3.int8.onnx").path)
            && fm.fileExists(atPath: dir.appendingPathComponent("tokenizer.json").path)
            && fm.fileExists(atPath: dir.appendingPathComponent("runtime.json").path)
    }

    public var isReady: Bool {
        activeModel != nil
    }
}

public enum T3DiscoveryError: LocalizedError {
    case t3CodeAppNotFound
    case transcribeDylibNotFound(URL)

    public var errorDescription: String? {
        switch self {
        case .t3CodeAppNotFound:
            return "No T3 Code in /Applications or ~/Applications. The speech engine lives in there, so this is a Game Boy with no cartridge. Install T3 Code, then click Try Again. Installed elsewhere? See the README."
        case .transcribeDylibNotFound(let appURL):
            return "\(appURL.lastPathComponent) has no libtranscribe.dylib where scream-choke looks. An update probably moved it, the jailbreak tweak experience. Update scream-choke (git pull, ./scripts/install.sh) or reinstall T3 Code."
        }
    }
}

/// Discovers T3 Code's installed native libraries, GGUF models, cleanup tagger, and live settings.
public enum T3CodeLocator {
    private struct KnownModelSpec {
        let id: String
        let name: String
        let filename: String
    }

    private static let knownModels: [KnownModelSpec] = [
        .init(id: "handy-computer/parakeet-unified-en-0.6b-gguf", name: "Parakeet Unified English 0.6B", filename: "parakeet-unified-en-0.6b-Q8_0.gguf"),
        .init(id: "handy-computer/parakeet-ultra-gguf", name: "Parakeet Ultra", filename: "parakeet-ultra-Q8_0.gguf"),
        .init(id: "handy-computer/parakeet-tdt-0.6b-v3-gguf", name: "Parakeet TDT 0.6B v3", filename: "parakeet-tdt-0.6b-v3-Q8_0.gguf"),
        .init(id: "handy-computer/parakeet-tdt-0.6b-v2-gguf", name: "Parakeet TDT 0.6B v2", filename: "parakeet-tdt-0.6b-v2-Q8_0.gguf"),
        .init(id: "handy-computer/parakeet-tdt_ctc-110m-gguf", name: "Parakeet TDT-CTC 110M", filename: "parakeet-tdt_ctc-110m-Q8_0.gguf"),
        .init(id: "handy-computer/nemotron-3.5-asr-streaming-0.6b-gguf", name: "Nemotron Streaming 3.5", filename: "nemotron-3.5-asr-streaming-0.6b-Q8_0.gguf"),
        .init(id: "handy-computer/Voxtral-Mini-4B-Realtime-2602-gguf", name: "Voxtral Mini 4B Realtime", filename: "Voxtral-Mini-4B-Realtime-2602-Q8_0.gguf"),
        .init(id: "handy-computer/Voxtral-Mini-3B-2507-gguf", name: "Voxtral Mini 3B", filename: "Voxtral-Mini-3B-2507-Q8_0.gguf"),
        .init(id: "handy-computer/Qwen3-ASR-1.7B-gguf", name: "Qwen3-ASR 1.7B", filename: "Qwen3-ASR-1.7B-Q8_0.gguf"),
        .init(id: "handy-computer/Qwen3-ASR-0.6B-gguf", name: "Qwen3-ASR 0.6B", filename: "Qwen3-ASR-0.6B-Q8_0.gguf"),
        .init(id: "handy-computer/canary-qwen-2.5b-gguf", name: "Canary-Qwen 2.5B", filename: "canary-qwen-2.5b-Q8_0.gguf"),
        .init(id: "handy-computer/canary-1b-v2-gguf", name: "Canary 1B v2", filename: "canary-1b-v2-Q8_0.gguf"),
        .init(id: "handy-computer/canary-180m-flash-gguf", name: "Canary 180M Flash", filename: "canary-180m-flash-Q8_0.gguf"),
        .init(id: "handy-computer/cohere-transcribe-03-2026-gguf", name: "Cohere Transcribe", filename: "cohere-transcribe-03-2026-Q8_0.gguf"),
        .init(id: "handy-computer/granite-speech-5.0-470m-turboctc-gguf", name: "Granite Speech 5.0 470M TurboCTC", filename: "granite-speech-5.0-470m-turboctc-Q8_0.gguf"),
        .init(id: "handy-computer/granite-speech-4.1-2b-gguf", name: "Granite Speech 4.1 2B", filename: "granite-speech-4.1-2b-Q8_0.gguf"),
        .init(id: "handy-computer/whisper-large-v3-turbo-gguf", name: "Whisper Large v3 Turbo", filename: "whisper-large-v3-turbo-Q8_0.gguf"),
        .init(id: "handy-computer/whisper-medium-gguf", name: "Whisper Medium", filename: "whisper-medium-Q8_0.gguf"),
        .init(id: "handy-computer/whisper-small-gguf", name: "Whisper Small", filename: "whisper-small-Q8_0.gguf"),
        .init(id: "handy-computer/Fun-ASR-MLT-Nano-2512-gguf", name: "Fun-ASR Nano Multilingual", filename: "Fun-ASR-MLT-Nano-2512-Q8_0.gguf"),
        .init(id: "handy-computer/Fun-ASR-Nano-2512-gguf", name: "Fun-ASR Nano", filename: "Fun-ASR-Nano-2512-Q8_0.gguf"),
        .init(id: "handy-computer/SenseVoiceSmall-gguf", name: "SenseVoice Small", filename: "SenseVoiceSmall-Q8_0.gguf"),
    ]

    public static func defaultUserDataDir() -> URL {
        #if DEBUG
        if let env = ProcessInfo.processInfo.environment["SCREAM_CHOKE_T3_USERDATA"], !env.isEmpty {
            return URL(fileURLWithPath: (env as NSString).expandingTildeInPath)
        }
        #endif
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".t3/userdata", isDirectory: true)
    }

    public static func discover() throws -> T3Installation {
        let fm = FileManager.default
        let appURL = try findT3CodeApp(fm: fm)
        let transcribeDylib = try findTranscribeDylib(in: appURL, fm: fm)
        let ortDylib = findOnnxRuntimeDylib(in: appURL, fm: fm)

        let userDataDir = defaultUserDataDir()
        let config = loadSpeechConfig(from: userDataDir)

        let modelsDir = userDataDir.appendingPathComponent("speech/models", isDirectory: true)
        let handyModelsDir = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/com.pais.handy/models", isDirectory: true)

        let installedModels = discoverInstalledModels(
            in: [modelsDir, handyModelsDir],
            fm: fm
        )

        let activeModel = selectActiveModel(
            preferredId: config.modelId,
            installed: installedModels
        )

        let vadCandidates = [
            modelsDir.appendingPathComponent("silero-vad-v6.2-F32.gguf"),
            handyModelsDir.appendingPathComponent("silero-vad-v6.2-F32.gguf")
        ]
        let vadURL = vadCandidates.first { fm.fileExists(atPath: $0.path) }

        let cleanupDir = userDataDir.appendingPathComponent("speech/cleanup/tagger-3", isDirectory: true)
        let hasCleanupDir = fm.fileExists(atPath: cleanupDir.appendingPathComponent("cleanup_tagger_v3.int8.onnx").path)

        return T3Installation(
            appBundleURL: appURL,
            appName: appURL.deletingPathExtension().lastPathComponent,
            transcribeDylibURL: transcribeDylib,
            onnxRuntimeDylibURL: ortDylib,
            userDataDir: userDataDir,
            modelsDir: modelsDir,
            activeModel: activeModel,
            installedModels: installedModels,
            vadModelURL: vadURL,
            cleanupTaggerDir: hasCleanupDir ? cleanupDir : nil,
            config: config
        )
    }

    public static func loadSpeechConfig(from userDataDir: URL) -> T3SpeechConfig {
        var cfg = T3SpeechConfig.default

        if let settings = readJSON(userDataDir.appendingPathComponent("settings.json")) {
            if let modelId = settings["speechModelId"] as? String, !modelId.isEmpty {
                cfg.modelId = modelId
            }
            if let accel = settings["speechAcceleration"] as? String, !accel.isEmpty {
                cfg.acceleration = accel
            }
            if let timeout = settings["speechModelUnloadTimeout"] as? String {
                cfg.unloadTimeoutSeconds = parseUnloadTimeout(timeout)
            }
        }

        if let client = readJSON(userDataDir.appendingPathComponent("client-settings.json")) {
            if let lang = client["speechLanguage"] as? String, !lang.isEmpty {
                cfg.language = lang
            }
            if let trans = client["speechTranslateToEnglish"] as? Bool {
                cfg.translateToEnglish = trans
            }
            if let vad = client["speechSilenceFiltering"] as? Bool {
                cfg.silenceFiltering = vad
            }
            if let streaming = client["speechStreaming"] as? Bool {
                cfg.streaming = streaming
            }
            if let filler = client["speechRemoveFillerWords"] as? Bool {
                cfg.removeFillerWords = filler
            }
            if let cue = client["speechCorrectionWord"] as? String {
                cfg.correctionWord = cue
            }
            if let rawWords = client["speechCustomWords"] as? [Any] {
                cfg.customWords = parseCustomWords(rawWords)
            }
        }

        return cfg
    }

    private static func findT3CodeApp(fm: FileManager) throws -> URL {
        var candidates: [URL] = []
        if let env = ProcessInfo.processInfo.environment["SCREAM_CHOKE_T3CODE_APP"], !env.isEmpty {
            candidates.append(URL(fileURLWithPath: (env as NSString).expandingTildeInPath))
        }
        let homeApps = fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        let appNames = [
            "T3 Code.app",
            "T3 Code (Beta).app",
            "T3 Code (Nightly).app",
            "T3 Code (Alpha).app"
        ]
        for dir in [URL(fileURLWithPath: "/Applications", isDirectory: true), homeApps] {
            for name in appNames {
                candidates.append(dir.appendingPathComponent(name, isDirectory: true))
            }
        }

        for url in candidates {
            if fm.fileExists(atPath: url.appendingPathComponent("Contents/Resources/app.asar.unpacked").path) {
                return url
            }
        }
        throw T3DiscoveryError.t3CodeAppNotFound
    }

    private static func findTranscribeDylib(in appURL: URL, fm: FileManager) throws -> URL {
        let base = appURL
            .appendingPathComponent("Contents/Resources/app.asar.unpacked/node_modules/@transcribe-cpp", isDirectory: true)
        #if arch(arm64)
        let archDirs = ["darwin-arm64-metal", "darwin-arm64-cpu"]
        #else
        let archDirs = ["darwin-x64-cpu", "darwin-arm64-metal"]
        #endif
        for sub in archDirs {
            let candidate = base.appendingPathComponent("\(sub)/libtranscribe.dylib")
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        throw T3DiscoveryError.transcribeDylibNotFound(appURL)
    }

    private static func findOnnxRuntimeDylib(in appURL: URL, fm: FileManager) -> URL? {
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x64"
        #endif
        let binDir = appURL
            .appendingPathComponent("Contents/Resources/app.asar.unpacked/node_modules/onnxruntime-node/bin", isDirectory: true)
        guard let rawNapiVersions = try? fm.contentsOfDirectory(at: binDir, includingPropertiesForKeys: nil) else {
            return nil
        }
        // Deterministically prefer newest napi version (e.g. napi-v6 over napi-v3).
        let napiVersions = rawNapiVersions.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedDescending
        }
        for napi in napiVersions {
            let archDir = napi.appendingPathComponent("darwin/\(arch)", isDirectory: true)
            let direct = archDir.appendingPathComponent("libonnxruntime.1.dylib")
            if fm.fileExists(atPath: direct.path) {
                return direct
            }
            if let files = try? fm.contentsOfDirectory(at: archDir, includingPropertiesForKeys: nil) {
                let sortedFiles = files.sorted {
                    $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedDescending
                }
                if let match = sortedFiles.first(where: { $0.lastPathComponent.hasPrefix("libonnxruntime") && $0.pathExtension == "dylib" }) {
                    return match
                }
            }
        }
        return nil
    }

    private static func discoverInstalledModels(in dirs: [URL], fm: FileManager) -> [T3ModelInfo] {
        var foundByFilename: [String: T3ModelInfo] = [:]
        let specByFilename = Dictionary(uniqueKeysWithValues: knownModels.map { ($0.filename, $0) })

        for dir in dirs {
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else {
                continue
            }
            for file in files where file.pathExtension == "gguf" {
                let name = file.lastPathComponent
                if name.lowercased().contains("silero-vad") { continue }
                if foundByFilename[name] != nil { continue }
                let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
                let spec = specByFilename[name]
                let id = spec?.id ?? name.replacingOccurrences(of: ".gguf", with: "")
                let displayName = spec?.name ?? prettyModelName(from: name)
                let asrTag = id.lowercased().contains("parakeet") ? "parakeet" : "qwen3"
                foundByFilename[name] = T3ModelInfo(
                    id: id,
                    name: displayName,
                    filename: name,
                    path: file,
                    sizeBytes: size,
                    asrTag: asrTag
                )
            }
        }

        // Preserve catalog ordering first, then alphabetical for unknown GGUFs.
        let order = Dictionary(uniqueKeysWithValues: knownModels.enumerated().map { ($0.element.filename, $0.offset) })
        return foundByFilename.values.sorted { a, b in
            let oa = order[a.filename] ?? Int.max
            let ob = order[b.filename] ?? Int.max
            if oa != ob { return oa < ob }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    private static func selectActiveModel(preferredId: String, installed: [T3ModelInfo]) -> T3ModelInfo? {
        if let exact = installed.first(where: { $0.id == preferredId }) {
            return exact
        }
        if let parakeet = installed.first(where: { $0.id.contains("parakeet-unified") }) {
            return parakeet
        }
        return installed.first
    }

    private static func prettyModelName(from filename: String) -> String {
        filename
            .replacingOccurrences(of: ".gguf", with: "")
            .replacingOccurrences(of: "-Q8_0", with: "")
            .replacingOccurrences(of: "-", with: " ")
    }

    private static func parseUnloadTimeout(_ raw: String) -> TimeInterval? {
        switch raw {
        case "immediately": return 30
        case "min_2": return 120
        case "min_5": return 300
        case "min_10": return 600
        case "min_15": return 900
        case "hour_1": return 3600
        case "never": return nil
        default: return 900
        }
    }

    private static func parseCustomWords(_ raw: [Any]) -> [T3SpeechConfig.CustomWord] {
        var result: [T3SpeechConfig.CustomWord] = []
        for item in raw {
            if let s = item as? String {
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { result.append(.init(term: trimmed)) }
            } else if let dict = item as? [String: Any], let term = dict["term"] as? String {
                let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let rawAliases = (dict["aliases"] as? [String]) ?? (dict["spokenForms"] as? [String]) ?? []
                let spoken = rawAliases
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                result.append(.init(term: trimmed, spokenForms: spoken))
            }
        }
        return result
    }

    private static func readJSON(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj
    }
}
