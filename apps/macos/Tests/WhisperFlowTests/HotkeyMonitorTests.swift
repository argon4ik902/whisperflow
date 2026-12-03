import CoreGraphics
import Foundation
import Testing
@testable import WhisperFlow

@Suite("HotkeyMonitorTests")
struct HotkeyMonitorTests {
    @Test("Default Fn hold via flagsChanged starts, stops, and resets after processing")
    func testFnHoldLifecycle() {
        let monitor = HotkeyMonitor()
        #expect(monitor.currentPhase == .idle)

        let down = monitor.processEvent(
            type: .flagsChanged,
            keyCode: nil,
            flagsRawValue: KeyCombo.fnModifierMask,
            isAutoRepeat: false,
            now: 1.0
        )
        #expect(down == HotkeyTransition(action: .startRecording, swallowEvent: false))
        #expect(monitor.currentPhase == .recordingHold(startedAt: 1.0))

        let up = monitor.processEvent(
            type: .flagsChanged,
            keyCode: nil,
            flagsRawValue: 0,
            isAutoRepeat: false,
            now: 1.5
        )
        #expect(up == HotkeyTransition(action: .stopRecording, swallowEvent: false))
        #expect(monitor.currentPhase == .processing)

        monitor.notifyProcessingFinished()
        #expect(monitor.currentPhase == .idle)
    }

    @Test("Default Ctrl+Space toggle swallows keyDown and Enter/Esc behave per phase")
    func testToggleSwallowAndEnterEsc() {
        let monitor = HotkeyMonitor()

        let idleEnter = monitor.processEvent(
            type: .keyDown,
            keyCode: 36,
            flagsRawValue: 0,
            isAutoRepeat: false
        )
        #expect(idleEnter == HotkeyTransition(action: .none, swallowEvent: false))

        let idleEsc = monitor.processEvent(
            type: .keyDown,
            keyCode: 53,
            flagsRawValue: 0,
            isAutoRepeat: false
        )
        #expect(idleEsc == HotkeyTransition(action: .none, swallowEvent: false))

        let toggleStart = monitor.processEvent(
            type: .keyDown,
            keyCode: 49,
            flagsRawValue: KeyCombo.controlModifierMask,
            isAutoRepeat: false
        )
        #expect(toggleStart == HotkeyTransition(action: .startRecording, swallowEvent: true))
        #expect(monitor.currentPhase == .recordingToggle)

        let autoRepeatIgnored = monitor.processEvent(
            type: .keyDown,
            keyCode: 49,
            flagsRawValue: KeyCombo.controlModifierMask,
            isAutoRepeat: true
        )
        #expect(autoRepeatIgnored == HotkeyTransition(action: .none, swallowEvent: false))
        #expect(monitor.currentPhase == .recordingToggle)

        let numpadEnterStop = monitor.processEvent(
            type: .keyDown,
            keyCode: 76,
            flagsRawValue: 0,
            isAutoRepeat: false
        )
        #expect(numpadEnterStop == HotkeyTransition(action: .stopRecording, swallowEvent: true))
        #expect(monitor.currentPhase == .processing)

        monitor.resetToIdle()
        #expect(monitor.currentPhase == .idle)

        _ = monitor.processEvent(
            type: .keyDown,
            keyCode: 49,
            flagsRawValue: KeyCombo.controlModifierMask,
            isAutoRepeat: false
        )
        let escCancel = monitor.processEvent(
            type: .keyDown,
            keyCode: 53,
            flagsRawValue: 0,
            isAutoRepeat: false
        )
        #expect(escCancel == HotkeyTransition(action: .cancelRecording, swallowEvent: true))
        #expect(monitor.currentPhase == .idle)
    }

    @Test("Custom key-based hold binding works across keyDown and keyUp")
    func testCustomKeyBasedHoldBinding() {
        let monitor = HotkeyMonitor()
        monitor.updateBindings(
            hold: KeyCombo(keyCode: 49, modifierFlagsRawValue: KeyCombo.optionModifierMask),
            toggle: .defaultToggle
        )

        let down = monitor.processEvent(
            type: .keyDown,
            keyCode: 49,
            flagsRawValue: KeyCombo.optionModifierMask,
            isAutoRepeat: false,
            now: 10.0
        )
        #expect(down == HotkeyTransition(action: .startRecording, swallowEvent: false))
        #expect(monitor.currentPhase == .recordingHold(startedAt: 10.0))

        let up = monitor.processEvent(
            type: .keyUp,
            keyCode: 49,
            flagsRawValue: KeyCombo.optionModifierMask,
            isAutoRepeat: false,
            now: 10.4
        )
        #expect(up == HotkeyTransition(action: .stopRecording, swallowEvent: false))
        #expect(monitor.currentPhase == .processing)
    }
}
