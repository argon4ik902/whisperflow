import Foundation
import Testing
@testable import WhisperFlow

@Suite("HotkeyStateMachineTests")
struct HotkeyStateMachineTests {
    @Test("Hold mode normal dictation")
    func testHoldModeNormalDictation() {
        var sm = HotkeyStateMachine()
        #expect(sm.phase == .idle)

        let down = sm.handle(.holdDown(now: 10.0))
        #expect(down == HotkeyTransition(action: .startRecording, swallowEvent: false))
        #expect(sm.phase == .recordingHold(startedAt: 10.0))

        let up = sm.handle(.holdUp(now: 10.5))
        #expect(up == HotkeyTransition(action: .stopRecording, swallowEvent: false))
        #expect(sm.phase == .processing)

        let finished = sm.handle(.processingFinished)
        #expect(finished == HotkeyTransition(action: .none, swallowEvent: false))
        #expect(sm.phase == .idle)
    }

    @Test("Short hold tap under 200ms cancels silently")
    func testShortHoldTapUnder200msCancelsSilently() {
        var sm = HotkeyStateMachine()

        let down = sm.handle(.holdDown(now: 0.0))
        #expect(down == HotkeyTransition(action: .startRecording, swallowEvent: false))
        #expect(sm.phase == .recordingHold(startedAt: 0.0))

        let up = sm.handle(.holdUp(now: 0.15))
        #expect(up == HotkeyTransition(action: .cancelRecording, swallowEvent: false))
        #expect(sm.phase == .idle)

        _ = sm.handle(.holdDown(now: 0.0))
        let boundaryUp = sm.handle(.holdUp(now: 0.2))
        #expect(boundaryUp == HotkeyTransition(action: .stopRecording, swallowEvent: false))
        #expect(sm.phase == .processing)
    }

    @Test("Toggle mode stops by toggle or enter")
    func testToggleModeStopByToggleOrEnter() {
        var sm = HotkeyStateMachine()

        let startByToggle = sm.handle(.togglePressed)
        #expect(startByToggle == HotkeyTransition(action: .startRecording, swallowEvent: true))
        #expect(sm.phase == .recordingToggle)

        let stopByEnter = sm.handle(.enterPressed)
        #expect(stopByEnter == HotkeyTransition(action: .stopRecording, swallowEvent: true))
        #expect(sm.phase == .processing)

        _ = sm.handle(.processingFinished)
        #expect(sm.phase == .idle)

        _ = sm.handle(.togglePressed)
        #expect(sm.phase == .recordingToggle)

        let stopByToggle = sm.handle(.togglePressed)
        #expect(stopByToggle == HotkeyTransition(action: .stopRecording, swallowEvent: true))
        #expect(sm.phase == .processing)
    }

    @Test("Enter and Escape pass through when idle or processing")
    func testEnterAndEscapePassthroughWhenIdleOrProcessing() {
        var sm = HotkeyStateMachine()

        #expect(sm.handle(.enterPressed) == HotkeyTransition(action: .none, swallowEvent: false))
        #expect(sm.handle(.escapePressed) == HotkeyTransition(action: .none, swallowEvent: false))
        #expect(sm.phase == .idle)

        _ = sm.handle(.togglePressed)
        _ = sm.handle(.enterPressed)
        #expect(sm.phase == .processing)

        #expect(sm.handle(.enterPressed) == HotkeyTransition(action: .none, swallowEvent: false))
        #expect(sm.handle(.escapePressed) == HotkeyTransition(action: .none, swallowEvent: false))
        #expect(sm.phase == .processing)
    }

    @Test("Escape cancels and swallows during recording")
    func testEscapeCancelsAndSwallowsDuringRecording() {
        var holdSM = HotkeyStateMachine()
        _ = holdSM.handle(.holdDown(now: 1.0))
        let holdEsc = holdSM.handle(.escapePressed)
        #expect(holdEsc == HotkeyTransition(action: .cancelRecording, swallowEvent: true))
        #expect(holdSM.phase == .idle)

        var toggleSM = HotkeyStateMachine()
        _ = toggleSM.handle(.togglePressed)
        let toggleEsc = toggleSM.handle(.escapePressed)
        #expect(toggleEsc == HotkeyTransition(action: .cancelRecording, swallowEvent: true))
        #expect(toggleSM.phase == .idle)
    }

    @Test("Hotkeys ignored while processing")
    func testHotkeysIgnoredWhileProcessing() {
        var sm = HotkeyStateMachine()
        _ = sm.handle(.togglePressed)
        _ = sm.handle(.togglePressed)
        #expect(sm.phase == .processing)

        #expect(sm.handle(.holdDown(now: 5.0)) == HotkeyTransition(action: .none, swallowEvent: false))
        #expect(sm.handle(.holdUp(now: 5.5)) == HotkeyTransition(action: .none, swallowEvent: false))
        #expect(sm.handle(.togglePressed) == HotkeyTransition(action: .none, swallowEvent: false))
        #expect(sm.phase == .processing)
    }
}
