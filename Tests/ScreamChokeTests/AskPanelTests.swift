import AppKit
import XCTest
@testable import ScreamChoke
@testable import ScreamChokeCore

private struct InstantT3: T3ThreadClient {
    var mode = "approval-required"
    func start(message: String, title: String, model: AskModel) async throws -> String { "t" }
    func configure(thread: String, model: AskModel) async throws {}
    func send(thread: String, message: String) async throws -> String { "r" }
    func show(thread: String, messages: Int) async throws -> T3ThreadSnapshot {
        T3ThreadSnapshot(
            thread: .init(threadId: "t", link: nil, status: "completed", latestRunId: "r", activeRunId: nil,
                          providerInstanceId: AskModel.default.provider, model: AskModel.default.slug,
                          runtimeMode: mode, itemCount: 1, pendingRequestCount: 0, archived: false),
            messages: [.init(role: "assistant", runId: "r", text: "Yes.")], error: nil
        )
    }
}

/// Shows the real panel for a moment.
@MainActor
final class AskPanelTests: XCTestCase {
    private func show(_ client: InstantT3) async throws -> (visibleAt1: Bool, visibleAt4: Bool) {
        let suite = "scream-choke-tests-panel"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        var timing = AskSession.Timing()
        timing.poll = .milliseconds(5)
        let session = AskSession(client: client, defaults: UserDefaults(suiteName: suite)!, timing: timing)
        let controller = AskPanelController()
        var visible = false
        controller.onVisibilityChanged = { visible = $0 }
        session.ask("Is it?", model: .default)
        controller.show(session)
        try await Task.sleep(for: .seconds(1))
        let early = visible
        try await Task.sleep(for: .seconds(3))
        let late = visible
        controller.dismiss()
        return (early, late)
    }

    func testShortAnswerLeavesByItself() async throws {
        let seen = try await show(InstantT3())
        XCTAssertTrue(seen.visibleAt1)
        XCTAssertFalse(seen.visibleAt4)
    }

    func testAProblemStaysUp() async throws {
        let seen = try await show(InstantT3(mode: "full-access"))
        XCTAssertTrue(seen.visibleAt1 && seen.visibleAt4)
    }
}
