import AppKit
import Carbon.HIToolbox
import XCTest
@testable import ScreamChoke

/// Feeds made-up key events straight to the manager. Nothing is posted to the system.
@MainActor
final class HotkeyGestureTests: XCTestCase {
    private var manager: HotkeyManager!
    private var log: [String] = []

    override func setUp() async throws {
        log = []
        manager = HotkeyManager()
        manager.onStartRecording = { self.log.append($0 ? "start-locked" : "start-held") }
        manager.onStopRecording = { self.log.append("stop") }
        manager.onCancelRecording = { self.log.append("cancel") }
        manager.onAskHeld = { self.log.append("ask") }
        manager.onCycleAskModel = { self.log.append("model\($0)") }
    }

    @discardableResult
    private func option(down: Bool) -> Bool {
        send(.flagsChanged, key: kVK_RightOption, flags: down ? [.maskAlternate, CGEventFlags(rawValue: 0x40)] : [])
    }

    /// Returns whether the event was let through to other apps.
    @discardableResult
    private func send(_ type: CGEventType, key: Int, flags: CGEventFlags = []) -> Bool {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(key), keyDown: type != .keyUp)!
        event.type = type
        event.flags = flags
        return manager.handleEvent(type: type, event: event) != nil
    }

    private func wait(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    private func doubleTapAndKeepHolding() async {
        option(down: true); await wait(0.04)
        option(down: false); await wait(0.06)
        option(down: true)
    }

    func testHoldStillDictates() async {
        option(down: true); await wait(0.35)
        option(down: false); await wait(0.05)
        XCTAssertEqual(log, ["start-held", "stop"])
    }

    func testDoubleTapAndReleaseStaysHandsFree() async {
        await doubleTapAndKeepHolding(); await wait(0.1)
        option(down: false); await wait(0.5)
        XCTAssertEqual(log, ["start-locked"], "must keep recording and never turn into a question")
        option(down: true); await wait(0.05)
        option(down: false); await wait(0.05)
        XCTAssertEqual(log, ["start-locked", "stop"])
    }

    func testDoubleTapAndHoldAsksAndSendsOnRelease() async {
        await doubleTapAndKeepHolding(); await wait(0.45)
        XCTAssertEqual(log, ["start-locked", "ask"])
        option(down: false); await wait(0.05)
        XCTAssertEqual(log, ["start-locked", "ask", "stop"])
        // And the key works normally again.
        await wait(0.4)
        option(down: true); await wait(0.35)
        option(down: false); await wait(0.05)
        XCTAssertEqual(log.suffix(2), ["start-held", "stop"])
    }

    func testArrowsSwitchModelWithoutReachingOtherApps() async {
        await doubleTapAndKeepHolding(); await wait(0.45)
        XCTAssertFalse(send(.keyDown, key: kVK_RightArrow, flags: .maskAlternate))
        XCTAssertFalse(send(.keyUp, key: kVK_RightArrow, flags: .maskAlternate))
        XCTAssertFalse(send(.keyDown, key: kVK_LeftArrow, flags: .maskAlternate))
        option(down: false); await wait(0.05)
        XCTAssertEqual(log, ["start-locked", "ask", "model1", "model-1", "stop"])
        XCTAssertTrue(send(.keyDown, key: kVK_RightArrow), "arrows must work normally afterwards")
    }

    func testEscapeCancelsAQuestion() async {
        await doubleTapAndKeepHolding(); await wait(0.45)
        XCTAssertFalse(send(.keyDown, key: kVK_Escape))
        option(down: false); await wait(0.05)
        XCTAssertEqual(log, ["start-locked", "ask", "cancel"])
    }

    func testAnotherShortcutCancelsAQuestion() async {
        await doubleTapAndKeepHolding(); await wait(0.45)
        XCTAssertTrue(send(.keyDown, key: kVK_ANSI_E, flags: .maskAlternate))
        option(down: false); await wait(0.05)
        XCTAssertEqual(log, ["start-locked", "ask", "cancel"])
    }

    func testClickingThePanelKeepsAsking() async {
        await doubleTapAndKeepHolding(); await wait(0.45)
        send(.leftMouseDown, key: 0)
        option(down: false); await wait(0.05)
        XCTAssertEqual(log, ["start-locked", "ask", "stop"])
    }

    func testStoppingFromOutsideEndsTheQuestion() async {
        await doubleTapAndKeepHolding(); await wait(0.45)
        manager.externalDidStop()
        option(down: false); await wait(0.05)
        XCTAssertEqual(log, ["start-locked", "ask"], "release must not stop a recording that already ended")
    }

    func testEscapeClosesAnAnswerOnlyWhileOneIsShown() async {
        XCTAssertTrue(send(.keyDown, key: kVK_Escape))
        manager.onDismissAnswer = { self.log.append("dismiss") }
        XCTAssertFalse(send(.keyDown, key: kVK_Escape)); await wait(0.05)
        manager.onDismissAnswer = nil
        XCTAssertTrue(send(.keyDown, key: kVK_Escape))
        XCTAssertEqual(log, ["dismiss"])
    }
}
