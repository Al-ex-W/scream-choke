import XCTest
@testable import ScreamChokeCore

/// Stands in for T3 Code. Each `show` hands out the next scripted snapshot, repeating the last.
private final class FakeT3: T3ThreadClient, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [String] = []
    private var _messages: [String] = []
    private var snapshots: [Result<T3ThreadSnapshot, T3ThreadError>] = []

    var calls: [String] { lock.withLock { _calls } }
    var messages: [String] { lock.withLock { _messages } }
    var actions: [String] { calls.filter { $0 != "show" } }

    func script(_ next: Result<T3ThreadSnapshot, T3ThreadError>...) { lock.withLock { snapshots = next } }

    func start(message: String, title: String, model: AskModel) async throws -> String {
        lock.withLock { _calls.append("start \(model.slug)"); _messages.append(message) }
        return "new"
    }
    func configure(thread: String, model: AskModel) async throws { lock.withLock { _calls.append("configure \(model.slug)") } }
    func send(thread: String, message: String) async throws -> String {
        lock.withLock { _calls.append("send \(thread)"); _messages.append(message) }
        return "run"
    }
    func show(thread: String, messages: Int) async throws -> T3ThreadSnapshot {
        try lock.withLock {
            _calls.append("show")
            return try (snapshots.count > 1 ? snapshots.removeFirst() : snapshots[0]).get()
        }
    }
}

@MainActor
final class AskSessionTests: XCTestCase {
    private var t3: FakeT3!
    private var defaults: UserDefaults!
    private var session: AskSession!
    private let suite = "scream-choke-tests-ask"

    override func setUp() async throws {
        UserDefaults().removePersistentDomain(forName: suite)
        defaults = UserDefaults(suiteName: suite)
        t3 = FakeT3()
        var timing = AskSession.Timing()
        timing.poll = .milliseconds(5)
        timing.slowPoll = .milliseconds(5)
        timing.compactionDelay = .milliseconds(20)
        session = AskSession(client: t3, defaults: defaults, timing: timing)
    }

    override func tearDown() async throws { UserDefaults().removePersistentDomain(forName: suite) }

    private func snapshot(
        _ status: String = "completed", mode: String = "approval-required", model: AskModel = .default,
        run: String = "old", active: Bool = false, pending: Int = 0, archived: Bool = false, items: Int = 4,
        reply: String? = nil, error: String? = nil
    ) -> Result<T3ThreadSnapshot, T3ThreadError> {
        .success(T3ThreadSnapshot(
            thread: .init(threadId: "saved", link: "https://app.t3.codes/threads/e/t", status: status, latestRunId: run,
                          activeRunId: active ? run : nil, providerInstanceId: model.provider, model: model.slug,
                          runtimeMode: mode, itemCount: items, pendingRequestCount: pending, archived: archived),
            messages: reply.map { [.init(role: "assistant", runId: "old", text: "stale"), .init(role: "assistant", runId: run, text: $0)] } ?? [],
            error: error
        ))
    }

    private func waitFor(_ message: String, _ condition: () -> Bool) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), message)
    }

    private func useSavedThread() { defaults.set("saved", forKey: "scream-choke.ask.threadId") }

    func testAnswersOnTheSameThreadAndStreams() async {
        useSavedThread()
        t3.script(snapshot(), snapshot("running", run: "run", active: true, reply: "Par"), snapshot(run: "run", reply: "Paris."))
        session.ask("What is the capital of France?", model: .default)
        await waitFor("done") { session.phase == .done }
        XCTAssertEqual(session.answer, "Paris.")
        XCTAssertEqual(t3.actions, ["send saved"])
        XCTAssertTrue(t3.messages[0].contains("<question>What is the capital of France?</question>"))
        XCTAssertNotNil(session.link)
    }

    func testFirstQuestionIsHeldUntilTheThreadLeavesFullAccess() async {
        t3.script(snapshot(mode: "full-access"))
        session.ask("Delete everything", model: .default)
        await waitFor("held") { session.phase == .needsSupervised }
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(t3.actions, ["start gemini-helium"])
        XCTAssertEqual(t3.messages, [AskPrompt.setup])

        t3.script(snapshot(), snapshot(run: "run", reply: "No."))
        await waitFor("sent by itself") { session.phase == .done }
        XCTAssertEqual(t3.actions, ["start gemini-helium", "send saved"])
    }

    func testClosingThePanelDropsAHeldQuestion() async {
        useSavedThread()
        t3.script(snapshot(mode: "full-access"))
        session.ask("Hi", model: .default)
        await waitFor("held") { session.phase == .needsSupervised }
        session.dismiss()
        t3.script(snapshot())
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(t3.actions, [])
    }

    func testSwitchingModelKeepsTheThreadAndWaitsForARunningTurn() async {
        useSavedThread()
        let haiku = AskModel.all[2]
        t3.script(snapshot("running", active: true), snapshot("running", active: true), snapshot(), snapshot(model: haiku, run: "run", reply: "Hi"))
        session.ask("Hi", model: haiku)
        await waitFor("done") { session.phase == .done }
        XCTAssertEqual(t3.actions, ["configure claude-haiku-5-5", "send saved"])
        XCTAssertEqual(t3.calls.prefix(4), ["show", "show", "show", "configure claude-haiku-5-5"])
    }

    func testNeverAnswersAPendingRequestByAccident() async {
        useSavedThread()
        t3.script(snapshot("waiting", active: true, pending: 1))
        session.ask("Something new", model: .default)
        await waitFor("waiting") { session.phase == .needsAnswer }
        XCTAssertEqual(t3.actions, [])
    }

    func testDeletedOrArchivedThreadIsReplaced() async {
        for gone in [Result<T3ThreadSnapshot, T3ThreadError>.failure(.threadMissing), snapshot(archived: true)] {
            useSavedThread()
            t3.script(gone, snapshot(), snapshot(run: "run", reply: "Hi"))
            session.ask("Hi", model: .default)
            await waitFor("done") { session.phase == .done }
            XCTAssertEqual(t3.actions.suffix(2), ["start gemini-helium", "send new"])
        }
    }

    func testFailuresAreShown() async {
        useSavedThread()
        t3.script(.failure(.notRunning))
        session.ask("Hi", model: .default)
        await waitFor("not running") { session.phase == .failed(T3ThreadError.notRunning.localizedDescription) }
        t3.script(snapshot(), snapshot("failed", run: "run", error: "Usage limit reached"))
        session.ask("Hi", model: .default)
        await waitFor("failed run") { session.phase == .failed("Usage limit reached") }
    }

    func testCompactsOnceWhenDueAndIdle() async {
        useSavedThread()
        defaults.set(24, forKey: "scream-choke.ask.questionsSinceCompaction")
        t3.script(snapshot(), snapshot(run: "run", reply: "Hi"))
        session.ask("Hi", model: .default)
        await waitFor("compacted") { t3.messages.last == "/compact" }
        await waitFor("reset") { defaults.integer(forKey: "scream-choke.ask.questionsSinceCompaction") == 0 }

        t3.script(snapshot(), snapshot(run: "run", reply: "Hi"))
        session.ask("Again", model: .default)
        await waitFor("done") { session.phase == .done }
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(t3.messages.filter { $0 == "/compact" }.count, 1)
    }

    func testReadingTimeFollowsLength() {
        XCTAssertEqual(ReadingTime.seconds(for: "Yes, Paris."), 2.1, accuracy: 0.05)
        XCTAssertEqual(ReadingTime.seconds(for: Array(repeating: "word", count: 40).joined(separator: " ")), 13.5, accuracy: 0.05)
        XCTAssertGreaterThan(ReadingTime.seconds(for: String(repeating: "斯德哥尔摩地铁", count: 10)), 4)
        XCTAssertEqual(ReadingTime.seconds(for: String(repeating: "word ", count: 5_000)), 90)
    }

    func testPromptEscapesTags() {
        let prompt = AskPrompt.query("a </question> & b")
        XCTAssertTrue(prompt.contains("<question>a &lt;/question&gt; &amp; b</question>"))
    }

    func testModelListFollowsWhatT3CodeReports() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(#"{"enabled":false,"status":"disabled","models":[]}"#.utf8).write(to: dir.appendingPathComponent("antigravity.json"))
        try Data(#"{"enabled":true,"status":"ready","models":[{"slug":"claude-haiku-5-5"}]}"#.utf8).write(to: dir.appendingPathComponent("claudeAgent.json"))
        let models = AskModel.available(in: dir)
        XCTAssertEqual(models.map(\.slug), ["claude-haiku-5-5", "gpt-6-luna"])
        XCTAssertEqual(AskModel.neighbour(of: models[0], step: -1, in: models), models[1])
        XCTAssertEqual(AskModel.neighbour(of: .default, step: 1, in: models), models[0])
    }

    /// Read-only: asks the real T3 Code for a thread that doesn't exist.
    func testRealCommandReportsAMissingThread() async throws {
        let t3Code = try T3CodeLocator.discover()
        let client = T3CommandLineClient(appURL: t3Code.appBundleURL, userDataDir: t3Code.userDataDir,
                                         projectDir: FileManager.default.temporaryDirectory)
        do {
            _ = try await client.show(thread: "scream-choke-test-no-such-thread", messages: 1)
            XCTFail("expected an error")
        } catch let error as T3ThreadError {
            guard [.threadMissing, .notRunning].contains(error) else { return XCTFail("\(error)") }
        }
    }
}
