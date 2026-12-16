import XCTest
import NanoFlowCore

final class HotkeyStateMachineTests: XCTestCase {
    func testHoldToTalkStartsImmediatelyAndStopsOnRelease() {
        var machine = HotkeyStateMachine()

        XCTAssertEqual(machine.state, .idle)

        let downActions = machine.handle(.rightOptionDown(at: 1.0))
        XCTAssertEqual(downActions, [.startRecording(locked: false)])
        XCTAssertEqual(machine.state, .holding(downAt: 1.0))

        let upActions = machine.handle(.rightOptionUp(at: 1.5))
        XCTAssertEqual(upActions, [.stopRecordingAndTranscribe])
        XCTAssertEqual(machine.state, .idle)
    }

    func testHoldExactTapMaxDurationBoundaryCountsAsHold() {
        var machine = HotkeyStateMachine()

        _ = machine.handle(.rightOptionDown(at: 2.0))
        let upActions = machine.handle(.rightOptionUp(at: 2.28))

        XCTAssertEqual(upActions, [.stopRecordingAndTranscribe])
        XCTAssertEqual(machine.state, .idle)
    }

    func testShortSingleTapCancelsAndEntersAwaitingSecondTap() {
        var machine = HotkeyStateMachine()

        XCTAssertEqual(machine.handle(.rightOptionDown(at: 1.0)), [.startRecording(locked: false)])

        let upActions = machine.handle(.rightOptionUp(at: 1.15))
        XCTAssertEqual(upActions, [.cancelRecording])
        XCTAssertEqual(machine.state, .awaitingSecondTap(firstUpAt: 1.15))

        // Early timer does not expire the double-tap window.
        XCTAssertEqual(machine.handle(.timerFired(at: 1.30)), [])
        XCTAssertEqual(machine.state, .awaitingSecondTap(firstUpAt: 1.15))

        // Timer at/after window returns cleanly to idle.
        XCTAssertEqual(machine.handle(.timerFired(at: 1.50)), [])
        XCTAssertEqual(machine.state, .idle)
    }

    func testDoubleTapLocksRecordingAndSingleTapStopsCleanly() {
        var machine = HotkeyStateMachine()

        // First quick tap.
        XCTAssertEqual(machine.handle(.rightOptionDown(at: 0.0)), [.startRecording(locked: false)])
        XCTAssertEqual(machine.handle(.rightOptionUp(at: 0.10)), [.cancelRecording])
        XCTAssertEqual(machine.state, .awaitingSecondTap(firstUpAt: 0.10))

        // Second tap down within doubleTapWindow (0.35s) starts locked recording.
        XCTAssertEqual(machine.handle(.rightOptionDown(at: 0.30)), [.startRecording(locked: true)])
        XCTAssertEqual(machine.state, .lockedRecording)

        // Releasing the second tap does not stop locked recording.
        XCTAssertEqual(machine.handle(.rightOptionUp(at: 0.40)), [])
        XCTAssertEqual(machine.state, .lockedRecording)

        // Pressing other keys during locked dictation does not cancel recording.
        XCTAssertEqual(machine.handle(.otherKeyPressed(at: 1.0)), [])
        XCTAssertEqual(machine.state, .lockedRecording)

        // Pressing Right Option down again stops and suppresses until release.
        XCTAssertEqual(machine.handle(.rightOptionDown(at: 5.0)), [.stopRecordingAndTranscribe])
        XCTAssertEqual(machine.state, .suppressedUntilRelease)

        // Releasing Right Option returns cleanly to idle without re-triggering.
        XCTAssertEqual(machine.handle(.rightOptionUp(at: 5.12)), [])
        XCTAssertEqual(machine.state, .idle)
    }

    func testDoubleTapAtExactWindowBoundaryLocksRecording() {
        var machine = HotkeyStateMachine()

        _ = machine.handle(.rightOptionDown(at: 0.0))
        _ = machine.handle(.rightOptionUp(at: 0.10))

        let secondDownActions = machine.handle(.rightOptionDown(at: 0.45))
        XCTAssertEqual(secondDownActions, [.startRecording(locked: true)])
        XCTAssertEqual(machine.state, .lockedRecording)
    }

    func testExpiredDoubleTapWindowFollowedByHoldTreatsAsFreshHold() {
        var machine = HotkeyStateMachine()

        _ = machine.handle(.rightOptionDown(at: 0.0))
        _ = machine.handle(.rightOptionUp(at: 0.10))
        XCTAssertEqual(machine.state, .awaitingSecondTap(firstUpAt: 0.10))

        // Next press arrives after doubleTapWindow (0.35s) without timer firing first.
        let freshDownActions = machine.handle(.rightOptionDown(at: 0.60))
        XCTAssertEqual(freshDownActions, [.startRecording(locked: false)])
        XCTAssertEqual(machine.state, .holding(downAt: 0.60))

        let freshUpActions = machine.handle(.rightOptionUp(at: 1.20))
        XCTAssertEqual(freshUpActions, [.stopRecordingAndTranscribe])
        XCTAssertEqual(machine.state, .idle)
    }

    func testChordGuardCancelsRecordingAndSuppressesUntilRelease() {
        var machine = HotkeyStateMachine()

        XCTAssertEqual(machine.handle(.rightOptionDown(at: 1.0)), [.startRecording(locked: false)])

        // User presses Option + LeftArrow.
        XCTAssertEqual(machine.handle(.otherKeyPressed(at: 1.05)), [.cancelRecording])
        XCTAssertEqual(machine.state, .suppressedUntilRelease)

        // Additional keys while still holding Right Option do nothing.
        XCTAssertEqual(machine.handle(.otherKeyPressed(at: 1.10)), [])
        XCTAssertEqual(machine.handle(.rightOptionDown(at: 1.15)), [])
        XCTAssertEqual(machine.state, .suppressedUntilRelease)

        // Releasing Right Option returns to idle without emitting actions.
        XCTAssertEqual(machine.handle(.rightOptionUp(at: 1.40)), [])
        XCTAssertEqual(machine.state, .idle)
    }

    func testEscapeCancelsWhileHoldingAndSuppressesUntilRelease() {
        var machine = HotkeyStateMachine()

        XCTAssertEqual(machine.handle(.rightOptionDown(at: 1.0)), [.startRecording(locked: false)])
        XCTAssertEqual(machine.handle(.escapePressed(at: 1.2)), [.cancelRecording])
        XCTAssertEqual(machine.state, .suppressedUntilRelease)

        XCTAssertEqual(machine.handle(.rightOptionUp(at: 1.5)), [])
        XCTAssertEqual(machine.state, .idle)
    }

    func testEscapeCancelsWhileLockedAndReturnsToIdle() {
        var machine = HotkeyStateMachine()

        _ = machine.handle(.rightOptionDown(at: 0.0))
        _ = machine.handle(.rightOptionUp(at: 0.1))
        _ = machine.handle(.rightOptionDown(at: 0.2))
        _ = machine.handle(.rightOptionUp(at: 0.3))
        XCTAssertEqual(machine.state, .lockedRecording)

        XCTAssertEqual(machine.handle(.escapePressed(at: 2.0)), [.cancelRecording])
        XCTAssertEqual(machine.state, .idle)
    }

    func testEdgeCasesDuplicateDownStrayUpAndReset() {
        var machine = HotkeyStateMachine()

        // Stray events while idle are ignored.
        XCTAssertEqual(machine.handle(.rightOptionUp(at: 0.1)), [])
        XCTAssertEqual(machine.handle(.otherKeyPressed(at: 0.2)), [])
        XCTAssertEqual(machine.handle(.escapePressed(at: 0.3)), [])
        XCTAssertEqual(machine.handle(.timerFired(at: 0.4)), [])
        XCTAssertEqual(machine.state, .idle)

        // Duplicate key-down while holding is ignored and keeps original downAt timestamp.
        XCTAssertEqual(machine.handle(.rightOptionDown(at: 1.0)), [.startRecording(locked: false)])
        XCTAssertEqual(machine.handle(.rightOptionDown(at: 1.2)), [])
        XCTAssertEqual(machine.state, .holding(downAt: 1.0))

        // Reset returns immediately to idle.
        machine.reset()
        XCTAssertEqual(machine.state, .idle)
    }
}
