import AppKit
import Carbon.HIToolbox
import Foundation

enum HotkeyPreset: String, CaseIterable, Identifiable {
    case rightOption = "right_option"
    case fnKey = "fn"
    case rightCommand = "right_command"
    case rightControl = "right_control"
    case optionSpace = "option_space"

    var id: String { rawValue }

    var isModifierOnly: Bool {
        self != .optionSpace
    }
}

enum HotkeyTapMode: Equatable {
    case inactive
    case listenOnly
    case activeIntercept

    var isActive: Bool { self != .inactive }
}

/// Global macOS hotkey manager using `CGEventTap`:
/// - **Hold** to talk, **release** to transcribe & paste
/// - **Double-tap** quickly to lock hands-free recording; tap again to finish
/// - **Double-tap and hold** to ask T3 Code; release to send, left and right arrows switch model
/// - **Escape** while recording cancels immediately without pasting
///
/// Automatically uses `.defaultTap` when Accessibility is granted (allowing `Esc` and `⌥Space` interception),
/// and falls back to `.listenOnly` if only Input Monitoring is granted so modifier hold-to-talk still works.
final class HotkeyManager {
    // Device-dependent modifier bitmasks from IOKit/hidsystem/IOLLEvent.h
    private static let leftControlDeviceMask: UInt64 = 0x0000_0001
    private static let rightControlDeviceMask: UInt64 = 0x0000_2000
    private static let leftCommandDeviceMask: UInt64 = 0x0000_0008
    private static let rightCommandDeviceMask: UInt64 = 0x0000_0010
    private static let leftAlternateDeviceMask: UInt64 = 0x0000_0020
    private static let rightAlternateDeviceMask: UInt64 = 0x0000_0040
    /// External Apple Silicon / HID keyboards may report Globe as 179 in addition to `kVK_Function` (63).
    private static let globeSecondaryKeyCode: Int = 179

    var preset: HotkeyPreset = .rightOption {
        didSet {
            guard oldValue != preset else { return }
            let wasRecording = isRecording
            resetState()
            if wasRecording {
                DispatchQueue.main.async { self.onCancelRecording?() }
            }
        }
    }

    var onStartRecording: ((_ locked: Bool) -> Void)?
    var onStopRecording: (() -> Void)?
    var onCancelRecording: (() -> Void)?
    /// The second tap of a double-tap is still held: the recording under way is a question.
    var onAskHeld: (() -> Void)?
    var onCycleAskModel: ((_ step: Int) -> Void)?
    /// Set while an answer is on screen, so Escape closes it.
    var onDismissAnswer: (() -> Void)?
    var onTapStatusChanged: ((_ active: Bool) -> Void)?
    var onTapModeChanged: ((_ mode: HotkeyTapMode) -> Void)?

    private(set) var tapMode: HotkeyTapMode = .inactive

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var wakeRestartWorkItem: DispatchWorkItem?
    private var pendingHoldStartWorkItem: DispatchWorkItem?
    private var pendingHoldToken: UInt64 = 0
    private var pendingAskWorkItem: DispatchWorkItem?
    private var isStarted = false

    private var isKeyDown = false
    private var isRecording = false
    private var isLocked = false
    private var isAsking = false
    private var keyDownTimestamp: CFAbsoluteTime = 0
    private var lastTapTimestamp: CFAbsoluteTime = 0
    private var otherKeyPressedDuringHold = false

    private let doubleTapWindow: CFAbsoluteTime = 0.35
    private let minHoldDuration: CFAbsoluteTime = 0.22
    /// Short arming grace period prevents mic/HUD flicker during double-taps or quick Option+Tab/Arrow combos.
    private let holdArmDelay: TimeInterval = 0.085
    /// How long the second tap is held before it means "ask" and not "go hands-free".
    private let askHoldDelay: TimeInterval = 0.3

    deinit {
        stop()
    }

    func start() -> Bool {
        stop()
        isStarted = true
        installWakeObservers()
        let ok = installEventTap()
        if !ok {
            removeWakeObservers()
            isStarted = false
        }
        return ok
    }

    func stop() {
        isStarted = false
        wakeRestartWorkItem?.cancel()
        wakeRestartWorkItem = nil
        removeWakeObservers()
        teardownEventTap()
        resetState()
    }

    func externalDidStop() {
        cancelPendingHoldStart()
        endAsk()
        isRecording = false
        isLocked = false
    }

    private func installEventTap() -> Bool {
        teardownEventTap()

        let mask: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue)

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let callback: CGEventTapCallBack = { proxy, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let mgr = Unmanaged<HotkeyManager>.fromOpaque(userInfo).takeUnretainedValue()
            return mgr.handleEvent(type: type, event: event)
        }

        // Prefer .defaultTap (requires Accessibility; lets us swallow Esc and Option+Space cleanly).
        // If unavailable, fall back to .listenOnly (works with Input Monitoring alone for modifier keys).
        var chosenMode: HotkeyTapMode = .inactive
        var createdTap: CFMachPort?

        if let activeTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: refcon
        ) {
            createdTap = activeTap
            chosenMode = .activeIntercept
        } else if let passiveTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: refcon
        ) {
            createdTap = passiveTap
            chosenMode = .listenOnly
        }

        guard let tap = createdTap else {
            self.tapMode = .inactive
            DispatchQueue.main.async {
                self.onTapStatusChanged?(false)
                self.onTapModeChanged?(.inactive)
            }
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.eventTap = tap
        self.runLoopSource = source
        self.tapMode = chosenMode
        DispatchQueue.main.async {
            self.onTapStatusChanged?(true)
            self.onTapModeChanged?(chosenMode)
        }
        return true
    }

    private func teardownEventTap() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
        tapMode = .inactive
    }

    private func installWakeObservers() {
        removeWakeObservers()
        let nc = NSWorkspace.shared.notificationCenter
        let names: [Notification.Name] = [
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification
        ]
        for name in names {
            let token = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.scheduleTapRecoveryAfterWake()
            }
            workspaceObservers.append(token)
        }
    }

    private func removeWakeObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        for token in workspaceObservers {
            nc.removeObserver(token)
        }
        workspaceObservers.removeAll()
    }

    private func scheduleTapRecoveryAfterWake() {
        guard isStarted else { return }
        wakeRestartWorkItem?.cancel()

        // Clear any stuck modifier/recording state from before sleep
        if isRecording {
            isRecording = false
            isLocked = false
            DispatchQueue.main.async { self.onCancelRecording?() }
        }
        resetState()

        // Allow WindowServer a moment to settle HID taps after macOS wake before recreating the tap.
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isStarted else { return }
            _ = self.installEventTap()
        }
        wakeRestartWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: item)
    }

    private func resetState() {
        cancelPendingHoldStart()
        endAsk()
        isKeyDown = false
        isRecording = false
        isLocked = false
        lastTapTimestamp = 0
        otherKeyPressedDuringHold = false
    }

    private func cancelPendingHoldStart() {
        pendingHoldToken &+= 1
        pendingHoldStartWorkItem?.cancel()
        pendingHoldStartWorkItem = nil
    }

    func handleEvent(
        type: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
                if !CGEvent.tapIsEnabled(tap: tap) && isStarted {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.isStarted else { return }
                        _ = self.installEventTap()
                    }
                }
            }
            return Unmanaged.passUnretained(event)
        }

        // Mouse click while holding a modifier (e.g. Option-click) is a normal gesture, not dictation.
        if type == .leftMouseDown || type == .rightMouseDown {
            // While asking, a click can be on the panel's own model buttons.
            if isKeyDown && !isAsking {
                markInterruptedCombo()
            }
            return Unmanaged.passUnretained(event)
        }

        let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags

        // Escape cancels active or armed recording
        if type == .keyDown && keyCode == kVK_Escape && (isRecording || pendingHoldStartWorkItem != nil) {
            let wasRecording = isRecording
            cancelPendingHoldStart()
            endAsk()
            isRecording = false
            isLocked = false
            if wasRecording {
                DispatchQueue.main.async { self.onCancelRecording?() }
            }
            return nil
        }

        if type == .keyDown && keyCode == kVK_Escape, let onDismissAnswer {
            DispatchQueue.main.async { onDismissAnswer() }
            return nil
        }

        if preset == .optionSpace {
            return handleOptionSpace(type: type, keyCode: keyCode, flags: flags, event: event)
        } else {
            return handleModifierPreset(type: type, keyCode: keyCode, flags: flags, event: event)
        }
    }

    private func handleOptionSpace(
        type: CGEventType,
        keyCode: Int,
        flags: CGEventFlags,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        let disallowed: CGEventFlags = [.maskCommand, .maskControl, .maskShift]
        if type == .keyDown,
           keyCode == kVK_Space,
           flags.contains(.maskAlternate),
           flags.intersection(disallowed).isEmpty {
            if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
                return nil
            }
            if isRecording {
                isRecording = false
                isLocked = false
                DispatchQueue.main.async { self.onStopRecording?() }
            } else {
                isRecording = true
                isLocked = true
                DispatchQueue.main.async { self.onStartRecording?(true) }
            }
            return nil // swallow Option+Space so it doesn't type a non-breaking space
        }
        return Unmanaged.passUnretained(event)
    }

    private func handleModifierPreset(
        type: CGEventType,
        keyCode: Int,
        flags: CGEventFlags,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        // Any regular key pressed while holding our modifier (e.g. Option+Tab, Option+Arrow, Fn+F)
        // means this is a keyboard shortcut, not push-to-talk dictation.
        if isAsking && (keyCode == kVK_LeftArrow || keyCode == kVK_RightArrow) && (type == .keyDown || type == .keyUp) {
            if type == .keyDown {
                let step = keyCode == kVK_RightArrow ? 1 : -1
                DispatchQueue.main.async { self.onCycleAskModel?(step) }
            }
            return nil
        }
        if type == .keyDown && isKeyDown {
            markInterruptedCombo()
            return Unmanaged.passUnretained(event)
        }

        guard type == .flagsChanged else {
            return Unmanaged.passUnretained(event)
        }

        let evaluation = evaluateModifierFlags(keyCode: keyCode, flags: flags)

        // Another modifier key pressed/released while holding our trigger key (e.g. Option+Cmd, Option+Shift)
        guard evaluation.matchesKey else {
            if isKeyDown && evaluation.hasIncompatibleModifiers {
                markInterruptedCombo()
            }
            return Unmanaged.passUnretained(event)
        }

        let pressedNow = evaluation.pressedNow
        let now = CFAbsoluteTimeGetCurrent()

        if pressedNow && !isKeyDown {
            // If another modifier (or opposite-side twin modifier) is already held, this is a shortcut chord.
            if evaluation.hasIncompatibleModifiers {
                return Unmanaged.passUnretained(event)
            }

            isKeyDown = true
            otherKeyPressedDuringHold = false
            keyDownTimestamp = now

            if isRecording && isLocked {
                // Tap again while locked -> finish!
                cancelPendingHoldStart()
                isRecording = false
                isLocked = false
                DispatchQueue.main.async { self.onStopRecording?() }
            } else if now - lastTapTimestamp <= doubleTapWindow {
                // Double-tap -> hands-free locked mode immediately!
                cancelPendingHoldStart()
                lastTapTimestamp = 0
                isRecording = true
                isLocked = true
                DispatchQueue.main.async { self.onStartRecording?(true) }
                schedulePendingAsk()
            } else if !isRecording {
                // Arm hold-to-talk after a brief 85ms grace window so fast chords (Option+Tab)
                // and double-tap tap #1 never flicker the mic or HUD.
                schedulePendingHoldStart()
            }
        } else if !pressedNow && isKeyDown {
            isKeyDown = false
            let heldFor = now - keyDownTimestamp
            let wasPendingStart = (pendingHoldStartWorkItem != nil)
            cancelPendingHoldStart()

            let wasAsking = isAsking
            endAsk()
            if wasAsking && isRecording {
                isRecording = false
                isLocked = false
                otherKeyPressedDuringHold = false
                DispatchQueue.main.async { self.onStopRecording?() }
                return Unmanaged.passUnretained(event)
            }

            if otherKeyPressedDuringHold {
                otherKeyPressedDuringHold = false
                return Unmanaged.passUnretained(event)
            }

            if wasPendingStart && !isRecording {
                // Fast clean single tap (< 85ms) -> arm double-tap without ever starting audio
                lastTapTimestamp = now
                return Unmanaged.passUnretained(event)
            }

            if isRecording && !isLocked {
                if heldFor < minHoldDuration {
                    // Short tap -> cancel accidental blip & arm double-tap window
                    lastTapTimestamp = now
                    isRecording = false
                    DispatchQueue.main.async { self.onCancelRecording?() }
                } else {
                    // Normal hold-to-talk release -> stop & transcribe!
                    isRecording = false
                    DispatchQueue.main.async { self.onStopRecording?() }
                }
            }
        }

        return Unmanaged.passUnretained(event)
    }

    private func schedulePendingHoldStart() {
        cancelPendingHoldStart()
        let token = pendingHoldToken
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard self.pendingHoldToken == token,
                  self.isKeyDown,
                  !self.otherKeyPressedDuringHold,
                  !self.isRecording else {
                return
            }
            self.pendingHoldStartWorkItem = nil
            self.isRecording = true
            self.isLocked = false
            self.onStartRecording?(false)
        }
        pendingHoldStartWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + holdArmDelay, execute: item)
    }

    /// The second tap already started a hands-free recording, so nothing said is lost while this
    /// waits to see whether the key stays down.
    private func schedulePendingAsk() {
        endAsk()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isKeyDown, self.isRecording, !self.otherKeyPressedDuringHold else { return }
            self.pendingAskWorkItem = nil
            self.isAsking = true
            self.onAskHeld?()
        }
        pendingAskWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + askHoldDelay, execute: item)
    }

    private func endAsk() {
        pendingAskWorkItem?.cancel()
        pendingAskWorkItem = nil
        isAsking = false
    }

    private func markInterruptedCombo() {
        if isAsking {
            // Some other shortcut was meant. Don't send half a question.
            endAsk()
            isRecording = false
            isLocked = false
            DispatchQueue.main.async { self.onCancelRecording?() }
        }
        endAsk()
        otherKeyPressedDuringHold = true
        lastTapTimestamp = 0
        cancelPendingHoldStart()
        if isRecording && !isLocked {
            isRecording = false
            DispatchQueue.main.async { self.onCancelRecording?() }
        }
    }

    private struct ModifierEvaluation {
        let matchesKey: Bool
        let pressedNow: Bool
        let hasIncompatibleModifiers: Bool
    }

    private func evaluateModifierFlags(keyCode: Int, flags: CGEventFlags) -> ModifierEvaluation {
        let raw = flags.rawValue
        switch preset {
        case .rightOption:
            let matches = (keyCode == kVK_RightOption)
            let pressed = Self.isRightModifierPressed(
                flags: flags,
                genericMask: .maskAlternate,
                rightDeviceMask: Self.rightAlternateDeviceMask,
                leftDeviceMask: Self.leftAlternateDeviceMask
            )
            let otherFlags: CGEventFlags = [.maskCommand, .maskControl, .maskShift, .maskSecondaryFn]
            let leftTwinHeld = (raw & Self.leftAlternateDeviceMask) != 0
            return ModifierEvaluation(
                matchesKey: matches,
                pressedNow: pressed,
                hasIncompatibleModifiers: !flags.intersection(otherFlags).isEmpty || leftTwinHeld
            )

        case .fnKey:
            let matches = (keyCode == kVK_Function || keyCode == Self.globeSecondaryKeyCode)
            let pressed = flags.contains(.maskSecondaryFn)
            let otherFlags: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
            return ModifierEvaluation(
                matchesKey: matches,
                pressedNow: pressed,
                hasIncompatibleModifiers: !flags.intersection(otherFlags).isEmpty
            )

        case .rightCommand:
            let matches = (keyCode == kVK_RightCommand)
            let pressed = Self.isRightModifierPressed(
                flags: flags,
                genericMask: .maskCommand,
                rightDeviceMask: Self.rightCommandDeviceMask,
                leftDeviceMask: Self.leftCommandDeviceMask
            )
            let otherFlags: CGEventFlags = [.maskAlternate, .maskControl, .maskShift, .maskSecondaryFn]
            let leftTwinHeld = (raw & Self.leftCommandDeviceMask) != 0
            return ModifierEvaluation(
                matchesKey: matches,
                pressedNow: pressed,
                hasIncompatibleModifiers: !flags.intersection(otherFlags).isEmpty || leftTwinHeld
            )

        case .rightControl:
            let matches = (keyCode == kVK_RightControl)
            let pressed = Self.isRightModifierPressed(
                flags: flags,
                genericMask: .maskControl,
                rightDeviceMask: Self.rightControlDeviceMask,
                leftDeviceMask: Self.leftControlDeviceMask
            )
            let otherFlags: CGEventFlags = [.maskCommand, .maskAlternate, .maskShift, .maskSecondaryFn]
            let leftTwinHeld = (raw & Self.leftControlDeviceMask) != 0
            return ModifierEvaluation(
                matchesKey: matches,
                pressedNow: pressed,
                hasIncompatibleModifiers: !flags.intersection(otherFlags).isEmpty || leftTwinHeld
            )

        case .optionSpace:
            return ModifierEvaluation(matchesKey: false, pressedNow: false, hasIncompatibleModifiers: false)
        }
    }

    /// Uses IOKit device-dependent right-modifier bitmasks when present (Apple Silicon built-in & Magic Keyboards),
    /// falling back to generic flags for synthetic or remapped keyboards that omit device bits.
    private static func isRightModifierPressed(
        flags: CGEventFlags,
        genericMask: CGEventFlags,
        rightDeviceMask: UInt64,
        leftDeviceMask: UInt64
    ) -> Bool {
        let raw = flags.rawValue
        let hasDeviceBits = (raw & (rightDeviceMask | leftDeviceMask)) != 0
        if hasDeviceBits {
            return (raw & rightDeviceMask) != 0
        }
        return flags.contains(genericMask)
    }
}
