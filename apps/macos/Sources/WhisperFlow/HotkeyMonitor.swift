import CoreGraphics
import Foundation

public final class HotkeyMonitor: @unchecked Sendable {
    private static let enterKeyCodes: Set<UInt16> = [36, 76]
    private static let escapeKeyCode: UInt16 = 53
    private static let relevantModifierMask: UInt64 =
        KeyCombo.fnModifierMask
        | KeyCombo.controlModifierMask
        | KeyCombo.shiftModifierMask
        | KeyCombo.optionModifierMask
        | KeyCombo.commandModifierMask

    private let lock = NSLock()
    private let callbackQueue: DispatchQueue

    private var stateMachine: HotkeyStateMachine
    private var holdBinding: KeyCombo
    private var toggleBinding: KeyCombo
    private var pasteLastBinding: KeyCombo
    private var isHoldPressed = false
    private var isToggleModifierPressed = false

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var _onAction: (@Sendable (HotkeyAction) -> Void)?

    public var onAction: (@Sendable (HotkeyAction) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onAction
        }
        set {
            lock.lock()
            _onAction = newValue
            lock.unlock()
        }
    }

    public var currentPhase: RecordingPhase {
        lock.lock()
        defer { lock.unlock() }
        return stateMachine.phase
    }

    public init(
        hold: KeyCombo = .defaultHold,
        toggle: KeyCombo = .defaultToggle,
        pasteLast: KeyCombo = .defaultPasteLast,
        minimumHoldDuration: TimeInterval = HotkeyStateMachine.defaultMinimumHoldDuration,
        callbackQueue: DispatchQueue = .main
    ) {
        self.holdBinding = hold
        self.toggleBinding = toggle
        self.pasteLastBinding = pasteLast
        self.stateMachine = HotkeyStateMachine(minimumHoldDuration: minimumHoldDuration)
        self.callbackQueue = callbackQueue
    }

    deinit {
        stop()
    }

    @discardableResult
    public func start() -> Bool {
        lock.lock()
        if eventTap != nil {
            lock.unlock()
            return true
        }

        let mask: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue)
            | (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: HotkeyMonitor.eventTapCallback,
            userInfo: userInfo
        ) else {
            lock.unlock()
            return false
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            lock.unlock()
            return false
        }

        eventTap = tap
        runLoopSource = source
        lock.unlock()

        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    public func stop() {
        lock.lock()
        let tap = eventTap
        let source = runLoopSource
        eventTap = nil
        runLoopSource = nil
        isHoldPressed = false
        isToggleModifierPressed = false
        lock.unlock()

        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let tap {
            CFMachPortInvalidate(tap)
        }
    }

    public func updateBindings(
        hold: KeyCombo,
        toggle: KeyCombo,
        pasteLast: KeyCombo = .defaultPasteLast
    ) {
        lock.lock()
        holdBinding = hold
        toggleBinding = toggle
        pasteLastBinding = pasteLast
        isHoldPressed = false
        isToggleModifierPressed = false
        lock.unlock()
    }

    public func notifyProcessingFinished() {
        lock.lock()
        _ = stateMachine.handle(.processingFinished)
        lock.unlock()
    }

    public func resetToIdle() {
        lock.lock()
        stateMachine.reset()
        isHoldPressed = false
        isToggleModifierPressed = false
        lock.unlock()
    }

    internal func processEvent(
        type: CGEventType,
        keyCode: UInt16?,
        flagsRawValue: UInt64,
        isAutoRepeat: Bool,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> HotkeyTransition {
        lock.lock()
        defer { lock.unlock() }

        let activeModifiers = flagsRawValue & Self.relevantModifierMask

        switch type {
        case .flagsChanged:
            return handleFlagsChangedLocked(activeModifiers: activeModifiers, now: now)

        case .keyDown:
            guard !isAutoRepeat, let keyCode else {
                return HotkeyTransition(action: .none, swallowEvent: false)
            }
            return handleKeyDownLocked(keyCode: keyCode, activeModifiers: activeModifiers, now: now)

        case .keyUp:
            guard let keyCode else {
                return HotkeyTransition(action: .none, swallowEvent: false)
            }
            return handleKeyUpLocked(keyCode: keyCode, now: now)

        default:
            return HotkeyTransition(action: .none, swallowEvent: false)
        }
    }

    private func handleFlagsChangedLocked(activeModifiers: UInt64, now: TimeInterval) -> HotkeyTransition {
        if holdBinding.isModifierOnly {
            let required = holdBinding.modifierFlagsRawValue & Self.relevantModifierMask
            if required != 0 {
                if !isHoldPressed && activeModifiers == required {
                    isHoldPressed = true
                    return stateMachine.handle(.holdDown(now: now))
                } else if isHoldPressed && (activeModifiers & required) != required {
                    isHoldPressed = false
                    return stateMachine.handle(.holdUp(now: now))
                }
            }
        }

        if toggleBinding.isModifierOnly {
            let required = toggleBinding.modifierFlagsRawValue & Self.relevantModifierMask
            if required != 0 {
                if !isToggleModifierPressed && activeModifiers == required {
                    isToggleModifierPressed = true
                    return stateMachine.handle(.togglePressed)
                } else if isToggleModifierPressed && (activeModifiers & required) != required {
                    isToggleModifierPressed = false
                }
            }
        }

        return HotkeyTransition(action: .none, swallowEvent: false)
    }

    private func handleKeyDownLocked(
        keyCode: UInt16,
        activeModifiers: UInt64,
        now: TimeInterval
    ) -> HotkeyTransition {
        if !toggleBinding.isModifierOnly,
           toggleBinding.keyCode == keyCode,
           (toggleBinding.modifierFlagsRawValue & Self.relevantModifierMask) == activeModifiers
        {
            return stateMachine.handle(.togglePressed)
        }

        if !holdBinding.isModifierOnly,
           holdBinding.keyCode == keyCode,
           (holdBinding.modifierFlagsRawValue & Self.relevantModifierMask) == activeModifiers
        {
            if !isHoldPressed {
                isHoldPressed = true
                return stateMachine.handle(.holdDown(now: now))
            }
            return HotkeyTransition(action: .none, swallowEvent: false)
        }

        if stateMachine.phase == .idle,
           !pasteLastBinding.isModifierOnly,
           pasteLastBinding.keyCode == keyCode,
           (pasteLastBinding.modifierFlagsRawValue & Self.relevantModifierMask) == activeModifiers
        {
            return HotkeyTransition(action: .pasteLast, swallowEvent: true)
        }

        if Self.enterKeyCodes.contains(keyCode) {
            return stateMachine.handle(.enterPressed)
        }

        if keyCode == Self.escapeKeyCode {
            return stateMachine.handle(.escapePressed)
        }

        return HotkeyTransition(action: .none, swallowEvent: false)
    }

    private func handleKeyUpLocked(keyCode: UInt16, now: TimeInterval) -> HotkeyTransition {
        if !holdBinding.isModifierOnly,
           isHoldPressed,
           holdBinding.keyCode == keyCode
        {
            isHoldPressed = false
            return stateMachine.handle(.holdUp(now: now))
        }

        return HotkeyTransition(action: .none, swallowEvent: false)
    }

    private func reEnableTap() {
        lock.lock()
        let tap = eventTap
        lock.unlock()

        if let tap {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }

    private func dispatchActionIfNeeded(_ action: HotkeyAction) {
        guard action != .none else { return }
        callbackQueue.async { [weak self] in
            self?.onAction?(action)
        }
    }

    private static let eventTapCallback: CGEventTapCallBack = { _, type, event, userInfo in
        guard let userInfo else {
            return Unmanaged.passUnretained(event)
        }

        let monitor = Unmanaged<HotkeyMonitor>.fromOpaque(userInfo).takeUnretainedValue()

        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            monitor.reEnableTap()
            return Unmanaged.passUnretained(event)
        }

        let keyCode: UInt16?
        let isAutoRepeat: Bool
        if type == .keyDown || type == .keyUp {
            keyCode = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
            isAutoRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        } else {
            keyCode = nil
            isAutoRepeat = false
        }

        let transition = monitor.processEvent(
            type: type,
            keyCode: keyCode,
            flagsRawValue: event.flags.rawValue,
            isAutoRepeat: isAutoRepeat
        )

        monitor.dispatchActionIfNeeded(transition.action)

        if transition.swallowEvent {
            return nil
        }
        return Unmanaged.passUnretained(event)
    }
}
