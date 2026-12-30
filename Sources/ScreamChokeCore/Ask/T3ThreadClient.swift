import Foundation

/// A thread as `t3 thread show --json` reports it.
public struct T3ThreadSnapshot: Decodable, Equatable, Sendable {
    public struct Thread: Decodable, Equatable, Sendable {
        public var threadId: String
        public var link: String?
        public var status: String
        public var latestRunId: String?
        public var activeRunId: String?
        public var providerInstanceId: String?
        public var model: String?
        public var runtimeMode: String
        public var itemCount: Int?
        public var pendingRequestCount: Int?
        public var archived: Bool?
    }

    public struct Message: Decodable, Equatable, Sendable {
        public var role: String
        public var runId: String?
        public var text: String?
    }

    public var thread: Thread
    public var messages: [Message]
    public var error: String?

    public var isBusy: Bool { thread.activeRunId != nil }
    public var needsAnswer: Bool { (thread.pendingRequestCount ?? 0) > 0 }
}

public enum T3ThreadError: LocalizedError, Equatable {
    case notRunning
    case threadMissing
    case commandMissing
    case timedOut
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .notRunning: return "T3 Code isn’t running. Open it and ask again."
        case .threadMissing: return "The Ask thread is gone from T3 Code."
        case .commandMissing: return "This T3 Code has no thread command. Update it and ask again."
        case .timedOut: return "T3 Code didn’t respond. Try again."
        case .failed(let detail): return detail
        }
    }

    init(output: String) {
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.contains("No running T3 Code server") || text.contains("Could not reach the T3 Code server") {
            self = .notRunning
        } else if text.hasPrefix("Thread "), text.contains("was not found") {
            self = .threadMissing
        } else if text.contains("Unknown subcommand") {
            self = .commandMissing
        } else {
            self = .failed(text.isEmpty ? "T3 Code returned an error." : String(text.prefix(300)))
        }
    }
}

public protocol T3ThreadClient: Sendable {
    /// Creates the thread with its setup message and returns its id.
    func start(message: String, title: String, model: AskModel) async throws -> String
    func configure(thread: String, model: AskModel) async throws
    /// Returns the id of the run that will answer.
    func send(thread: String, message: String) async throws -> String
    func show(thread: String, messages: Int) async throws -> T3ThreadSnapshot
}

/// Talks to the running T3 Code through the `t3` command inside its own app bundle, so the command
/// always matches the server's version.
public final class T3CommandLineClient: T3ThreadClient, @unchecked Sendable {
    private let appURL: URL
    private let userDataDir: URL
    private let projectDir: URL
    private let queue = DispatchQueue(label: "dev.scream-choke.t3-command", qos: .userInitiated, attributes: .concurrent)
    private let lock = NSLock()
    private var isVerified = false

    /// `projectDir` is an empty folder of our own that the thread runs in.
    public init(appURL: URL, userDataDir: URL, projectDir: URL) {
        self.appURL = appURL
        self.userDataDir = userDataDir
        self.projectDir = projectDir
    }

    public func start(message: String, title: String, model: AskModel) async throws -> String {
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        do {
            _ = try await run(["project", "add", projectDir.path, "--title", "scream-choke"])
        } catch T3ThreadError.failed(let detail) where detail.contains("already exists") {
            // Made for an earlier Ask thread.
        }
        struct Started: Decodable { let threadId: String }
        let data = try await run([
            "thread", "start", projectDir.path, "-", "--local", "--json", "--title", title,
            "--provider", model.provider, "--model", model.slug, "--option", model.option,
        ], input: message)
        return try decode(Started.self, data).threadId
    }

    public func configure(thread: String, model: AskModel) async throws {
        _ = try await run([
            "thread", "configure", thread, "--json",
            "--provider", model.provider, "--model", model.slug, "--option", model.option,
        ])
    }

    public func send(thread: String, message: String) async throws -> String {
        struct Sent: Decodable { let runId: String }
        return try decode(Sent.self, try await run(["thread", "send", thread, "-", "--json"], input: message)).runId
    }

    public func show(thread: String, messages: Int) async throws -> T3ThreadSnapshot {
        try decode(T3ThreadSnapshot.self, try await run(["thread", "show", thread, "--json", "--messages", "\(messages)"]))
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw T3ThreadError.failed("T3 Code changed how its thread command answers. Look for a scream-choke update.")
        }
    }

    private func run(_ arguments: [String], input: String? = nil, timeout: TimeInterval = 30) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try self.runBlocking(arguments, input: input, timeout: timeout) })
            }
        }
    }

    private func runBlocking(_ arguments: [String], input: String?, timeout: TimeInterval) throws -> Data {
        guard let executable = Bundle(url: appURL)?.executableURL else { throw T3ThreadError.commandMissing }
        // The child process counts as scream-choke to macOS privacy checks, so hold it to the same
        // standard as the libraries.
        try lock.withLock {
            guard !isVerified else { return }
            try LibrarySignature.verify(executable)
            isVerified = true
        }

        let process = Process()
        process.executableURL = executable
        process.arguments = [
            appURL.appendingPathComponent("Contents/Resources/app.asar/apps/server/dist/bin.mjs").path,
        ] + arguments
        var environment = ProcessInfo.processInfo.environment
        environment["ELECTRON_RUN_AS_NODE"] = "1"
        environment["T3CODE_HOME"] = userDataDir.deletingLastPathComponent().path
        process.environment = environment
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser

        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr

        let finished = DispatchGroup()
        finished.enter()
        process.terminationHandler = { _ in finished.leave() }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            throw T3ThreadError.commandMissing
        }

        // Read both pipes while it runs, so a long answer can't fill one and stall the command.
        var output = Data(), errors = Data()
        let reading = DispatchGroup()
        queue.async(group: reading) { output = stdout.fileHandleForReading.readDataToEndOfFile() }
        queue.async(group: reading) { errors = stderr.fileHandleForReading.readDataToEndOfFile() }

        let writer = stdin.fileHandleForWriting
        // A command that quits before reading its input must not take scream-choke down with SIGPIPE.
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        if let input { try? writer.write(contentsOf: Data(input.utf8)) }
        try? writer.close()

        if finished.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            throw T3ThreadError.timedOut
        }
        reading.wait()
        guard process.terminationStatus == 0 else {
            let text = [errors, output].map { String(decoding: $0, as: UTF8.self) }
                .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? ""
            throw T3ThreadError(output: text)
        }
        return output
    }
}
