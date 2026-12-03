import Testing
@testable import WhisperFlow

@Suite("FloatingPillTests")
struct FloatingPillTests {
    @Test("Resolves hidden when idle with no error")
    @MainActor
    func resolvesHiddenWhenIdle() {
        let content = FloatingPillController.resolveContent(
            phase: .idle,
            processingState: nil,
            audioLevel: 0,
            transientError: nil
        )
        #expect(content == .hidden)
    }

    @Test("Resolves listening with audio level during hold or toggle recording")
    @MainActor
    func resolvesListeningDuringRecording() {
        let holdContent = FloatingPillController.resolveContent(
            phase: .recordingHold(startedAt: 1.0),
            processingState: nil,
            audioLevel: 0.42,
            transientError: nil
        )
        #expect(holdContent == .listening(audioLevel: 0.42))

        let toggleContent = FloatingPillController.resolveContent(
            phase: .recordingToggle,
            processingState: nil,
            audioLevel: 0.75,
            transientError: nil
        )
        #expect(toggleContent == .listening(audioLevel: 0.75))
    }

    @Test("Resolves transcribing and polishing states during processing")
    @MainActor
    func resolvesProcessingStates() {
        let transcribing = FloatingPillController.resolveContent(
            phase: .processing,
            processingState: .transcribing,
            audioLevel: 0,
            transientError: nil
        )
        #expect(transcribing == .transcribing)

        let polishing = FloatingPillController.resolveContent(
            phase: .processing,
            processingState: .polishing,
            audioLevel: 0,
            transientError: nil
        )
        #expect(polishing == .polishing)
    }

    @Test("Transient error takes precedence over idle or processing")
    @MainActor
    func transientErrorTakesPrecedence() {
        let content = FloatingPillController.resolveContent(
            phase: .idle,
            processingState: nil,
            audioLevel: 0,
            transientError: "Worker crashed"
        )
        #expect(content == .error(message: "Worker crashed"))
    }
}
