import Foundation

public enum RecordingPhase: Equatable, Sendable {
    case idle
    case recordingHold(startedAt: TimeInterval)
    case recordingToggle
    case processing

    public var isRecording: Bool {
        switch self {
        case .recordingHold, .recordingToggle:
            return true
        case .idle, .processing:
            return false
        }
    }
}

public enum HotkeyInput: Equatable, Sendable {
    case holdDown(now: TimeInterval)
    case holdUp(now: TimeInterval)
    case togglePressed
    case enterPressed
    case escapePressed
    case processingFinished
}

public enum HotkeyAction: Equatable, Sendable {
    case startRecording
    case stopRecording
    case cancelRecording
    case pasteLast
    case none
}

public struct HotkeyTransition: Equatable, Sendable {
    public let action: HotkeyAction
    public let swallowEvent: Bool

    public init(action: HotkeyAction, swallowEvent: Bool) {
        self.action = action
        self.swallowEvent = swallowEvent
    }
}

public struct HotkeyStateMachine: Equatable, Sendable {
    public static let defaultMinimumHoldDuration: TimeInterval = 0.2

    public private(set) var phase: RecordingPhase
    public let minimumHoldDuration: TimeInterval

    public init(
        phase: RecordingPhase = .idle,
        minimumHoldDuration: TimeInterval = HotkeyStateMachine.defaultMinimumHoldDuration
    ) {
        self.phase = phase
        self.minimumHoldDuration = minimumHoldDuration
    }

    public mutating func reset() {
        phase = .idle
    }

    public mutating func handle(_ input: HotkeyInput) -> HotkeyTransition {
        switch (phase, input) {
        case (.idle, .holdDown(let now)):
            phase = .recordingHold(startedAt: now)
            return HotkeyTransition(action: .startRecording, swallowEvent: false)

        case (.idle, .togglePressed):
            phase = .recordingToggle
            return HotkeyTransition(action: .startRecording, swallowEvent: true)

        case (.idle, .holdUp),
             (.idle, .enterPressed),
             (.idle, .escapePressed),
             (.idle, .processingFinished):
            return HotkeyTransition(action: .none, swallowEvent: false)

        case (.recordingHold(let startedAt), .holdUp(let now)):
            if (now - startedAt) < minimumHoldDuration {
                phase = .idle
                return HotkeyTransition(action: .cancelRecording, swallowEvent: false)
            }
            phase = .processing
            return HotkeyTransition(action: .stopRecording, swallowEvent: false)

        case (.recordingHold, .escapePressed):
            phase = .idle
            return HotkeyTransition(action: .cancelRecording, swallowEvent: true)

        case (.recordingHold, .holdDown),
             (.recordingHold, .togglePressed),
             (.recordingHold, .enterPressed),
             (.recordingHold, .processingFinished):
            return HotkeyTransition(action: .none, swallowEvent: false)

        case (.recordingToggle, .togglePressed),
             (.recordingToggle, .enterPressed):
            phase = .processing
            return HotkeyTransition(action: .stopRecording, swallowEvent: true)

        case (.recordingToggle, .escapePressed):
            phase = .idle
            return HotkeyTransition(action: .cancelRecording, swallowEvent: true)

        case (.recordingToggle, .holdDown),
             (.recordingToggle, .holdUp),
             (.recordingToggle, .processingFinished):
            return HotkeyTransition(action: .none, swallowEvent: false)

        case (.processing, .processingFinished):
            phase = .idle
            return HotkeyTransition(action: .none, swallowEvent: false)

        case (.processing, .holdDown),
             (.processing, .holdUp),
             (.processing, .togglePressed),
             (.processing, .enterPressed),
             (.processing, .escapePressed):
            return HotkeyTransition(action: .none, swallowEvent: false)
        }
    }
}
