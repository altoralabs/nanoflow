import Foundation

public struct HotkeyConfig: Equatable, Sendable {
    public var tapMaxDuration: TimeInterval
    public var doubleTapWindow: TimeInterval

    public static let `default` = HotkeyConfig(tapMaxDuration: 0.28, doubleTapWindow: 0.35)

    public init(tapMaxDuration: TimeInterval = 0.28, doubleTapWindow: TimeInterval = 0.35) {
        self.tapMaxDuration = tapMaxDuration
        self.doubleTapWindow = doubleTapWindow
    }
}

public enum HotkeyEvent: Equatable, Sendable {
    case rightOptionDown(at: TimeInterval)
    case rightOptionUp(at: TimeInterval)
    case otherKeyPressed(at: TimeInterval)
    case escapePressed(at: TimeInterval)
    case timerFired(at: TimeInterval)
}

public enum HotkeyAction: Equatable, Sendable {
    case startRecording(locked: Bool)
    case stopRecordingAndTranscribe
    case cancelRecording
}

public enum HotkeyState: Equatable, Sendable {
    case idle
    case holding(downAt: TimeInterval)
    case awaitingSecondTap(firstUpAt: TimeInterval)
    case lockedRecording
    case suppressedUntilRelease
}

public struct HotkeyStateMachine: Sendable {
    public private(set) var state: HotkeyState = .idle
    public let config: HotkeyConfig

    private static let epsilon: TimeInterval = 1e-9

    public init(config: HotkeyConfig = .default) {
        self.config = config
    }

    @discardableResult
    public mutating func handle(_ event: HotkeyEvent) -> [HotkeyAction] {
        switch (state, event) {
        // MARK: - Idle

        case (.idle, .rightOptionDown(let timestamp)):
            state = .holding(downAt: timestamp)
            return [.startRecording(locked: false)]

        case (.idle, .rightOptionUp),
             (.idle, .otherKeyPressed),
             (.idle, .escapePressed),
             (.idle, .timerFired):
            return []

        // MARK: - Holding

        case (.holding, .rightOptionDown):
            // Ignore duplicate key-down while already held.
            return []

        case (.holding(let downAt), .rightOptionUp(let timestamp)):
            let holdDuration = timestamp - downAt
            if holdDuration + Self.epsilon >= config.tapMaxDuration {
                state = .idle
                return [.stopRecordingAndTranscribe]
            } else {
                state = .awaitingSecondTap(firstUpAt: timestamp)
                return [.cancelRecording]
            }

        case (.holding, .otherKeyPressed):
            state = .suppressedUntilRelease
            return [.cancelRecording]

        case (.holding, .escapePressed):
            state = .suppressedUntilRelease
            return [.cancelRecording]

        case (.holding, .timerFired):
            return []

        // MARK: - Awaiting Second Tap

        case (.awaitingSecondTap(let firstUpAt), .rightOptionDown(let timestamp)):
            let elapsed = timestamp - firstUpAt
            if elapsed <= config.doubleTapWindow + Self.epsilon {
                state = .lockedRecording
                return [.startRecording(locked: true)]
            } else {
                state = .holding(downAt: timestamp)
                return [.startRecording(locked: false)]
            }

        case (.awaitingSecondTap(let firstUpAt), .timerFired(let timestamp)):
            if timestamp - firstUpAt + Self.epsilon >= config.doubleTapWindow {
                state = .idle
            }
            return []

        case (.awaitingSecondTap, .otherKeyPressed),
             (.awaitingSecondTap, .escapePressed):
            state = .idle
            return []

        case (.awaitingSecondTap, .rightOptionUp):
            return []

        // MARK: - Locked Recording

        case (.lockedRecording, .rightOptionDown):
            state = .suppressedUntilRelease
            return [.stopRecordingAndTranscribe]

        case (.lockedRecording, .escapePressed):
            state = .idle
            return [.cancelRecording]

        case (.lockedRecording, .rightOptionUp),
             (.lockedRecording, .otherKeyPressed),
             (.lockedRecording, .timerFired):
            return []

        // MARK: - Suppressed Until Release

        case (.suppressedUntilRelease, .rightOptionUp):
            state = .idle
            return []

        case (.suppressedUntilRelease, .rightOptionDown),
             (.suppressedUntilRelease, .otherKeyPressed),
             (.suppressedUntilRelease, .escapePressed),
             (.suppressedUntilRelease, .timerFired):
            return []
        }
    }

    public mutating func reset() {
        state = .idle
    }
}
