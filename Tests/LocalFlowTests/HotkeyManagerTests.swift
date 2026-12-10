import CoreGraphics
import XCTest
@testable import LocalFlow

/// The push-to-talk key enum. Keycodes are matched against live flagsChanged
/// events, so a silent change here would break hotkey detection.
final class HotkeyManagerTests: XCTestCase {

    func testKeyCodesAreStable() {
        XCTAssertEqual(HotkeyManager.Key.rightOption.keyCode, 61)
        XCTAssertEqual(HotkeyManager.Key.rightCommand.keyCode, 54)
        XCTAssertEqual(HotkeyManager.Key.fn.keyCode, 63)
    }

    func testRawValuesRoundTrip() {
        for key in HotkeyManager.Key.allCases {
            XCTAssertEqual(HotkeyManager.Key(rawValue: key.rawValue), key)
        }
    }

    func testAllCasesCovered() {
        XCTAssertEqual(HotkeyManager.Key.allCases.count, 3)
    }

    func testLabelsAreNonEmpty() {
        for key in HotkeyManager.Key.allCases {
            XCTAssertFalse(key.label.isEmpty)
        }
    }

    func testDeviceSpecificFlagMeansPressed() {
        for key in HotkeyManager.Key.allCases {
            XCTAssertTrue(HotkeyManager.pressedState(
                flags: key.deviceMask.union(key.genericMask), key: key, wasDown: false
            ))
            XCTAssertTrue(HotkeyManager.pressedState(
                flags: key.deviceMask.union(key.genericMask), key: key, wasDown: true
            ))
        }
    }

    func testMissingGenericFlagMeansReleased() {
        for key in HotkeyManager.Key.allCases {
            XCTAssertFalse(HotkeyManager.pressedState(flags: [], key: key, wasDown: false))
            XCTAssertFalse(HotkeyManager.pressedState(flags: [], key: key, wasDown: true))
        }
    }

    func testGenericOnlyModifierAlternatesForRemappedKeys() {
        for key in [HotkeyManager.Key.rightOption, .rightCommand] {
            XCTAssertTrue(HotkeyManager.pressedState(
                flags: key.genericMask, key: key, wasDown: false
            ))
            XCTAssertFalse(HotkeyManager.pressedState(
                flags: key.genericMask, key: key, wasDown: true
            ))
        }
    }

    // MARK: - HandsFreeGesture state machine

    func testNormalPushToTalkHoldDoesNotLock() {
        var gesture = HandsFreeGesture()

        XCTAssertEqual(
            gesture.transition(pressed: true, at: 10.0, enabled: true),
            .init(press: true)
        )
        XCTAssertEqual(
            gesture.transition(pressed: false, at: 10.50, enabled: true),
            .init(release: true)
        )
        XCTAssertEqual(gesture.phase, .idle)
        XCTAssertFalse(gesture.isLocked)

        // Pressing again immediately after a long hold must stay normal push-to-talk.
        XCTAssertEqual(
            gesture.transition(pressed: true, at: 10.60, enabled: true),
            .init(press: true)
        )
        XCTAssertFalse(gesture.isLocked)
        XCTAssertEqual(
            gesture.transition(pressed: false, at: 11.20, enabled: true),
            .init(release: true)
        )
        XCTAssertEqual(gesture.phase, .idle)
    }

    func testSlowDoubleTapBeyondWindowStaysPushToTalk() {
        var gesture = HandsFreeGesture()

        // Quick Tap 1 (0.10s <= 0.25s)
        XCTAssertEqual(gesture.transition(pressed: true, at: 1.00, enabled: true), .init(press: true))
        XCTAssertEqual(gesture.transition(pressed: false, at: 1.10, enabled: true), .init(release: true))
        XCTAssertEqual(gesture.phase, .awaitingSecondTap(releasedAt: 1.10))

        // Tap 2 arrives after doubleTapWindow (0.40s > 0.35s) — stays push-to-talk.
        XCTAssertEqual(gesture.transition(pressed: true, at: 1.50, enabled: true), .init(press: true))
        XCTAssertFalse(gesture.isLocked)
        XCTAssertEqual(gesture.transition(pressed: false, at: 2.00, enabled: true), .init(release: true))
        XCTAssertEqual(gesture.phase, .idle)
    }

    func testSlowSecondTapThatIsQuickCanBeginANewDoubleTap() {
        var gesture = HandsFreeGesture()

        // Quick Tap 1, then pause beyond window.
        _ = gesture.transition(pressed: true, at: 1.00, enabled: true)
        _ = gesture.transition(pressed: false, at: 1.10, enabled: true)

        // Quick Tap 2 outside window acts as a fresh Tap 1.
        XCTAssertEqual(gesture.transition(pressed: true, at: 2.00, enabled: true), .init(press: true))
        XCTAssertFalse(gesture.isLocked)
        XCTAssertEqual(gesture.transition(pressed: false, at: 2.12, enabled: true), .init(release: true))
        XCTAssertEqual(gesture.phase, .awaitingSecondTap(releasedAt: 2.12))

        // Quick Tap 3 within window of Tap 2 locks hands-free.
        XCTAssertEqual(
            gesture.transition(pressed: true, at: 2.30, enabled: true),
            .init(press: true, lockChanged: true)
        )
        XCTAssertTrue(gesture.isLocked)
    }

    func testFastDoubleTapLocksRecordingAndIgnoresTap2Release() {
        var gesture = HandsFreeGesture()

        // Quick Tap 1 (0.12s <= 0.25s)
        XCTAssertEqual(gesture.transition(pressed: true, at: 10.00, enabled: true), .init(press: true))
        XCTAssertEqual(gesture.transition(pressed: false, at: 10.12, enabled: true), .init(release: true))

        // Tap 2 press within 0.35s enters locked hands-free recording.
        XCTAssertEqual(
            gesture.transition(pressed: true, at: 10.30, enabled: true),
            .init(press: true, lockChanged: true)
        )
        XCTAssertTrue(gesture.isLocked)

        // Releasing Tap 2 must NOT fire onRelease and must stay locked.
        XCTAssertEqual(gesture.transition(pressed: false, at: 10.42, enabled: true), .none)
        XCTAssertTrue(gesture.isLocked)
        XCTAssertEqual(gesture.phase, .locked(ignoringTapRelease: false))
    }

    func testExactTimingBoundariesLock() {
        // Use exact binary fractions so boundary arithmetic has zero IEEE-754 drift.
        var gesture = HandsFreeGesture(tapMaxDuration: 0.25, doubleTapWindow: 0.375)

        XCTAssertEqual(gesture.transition(pressed: true, at: 1.0, enabled: true), .init(press: true))
        XCTAssertEqual(gesture.transition(pressed: false, at: 1.25, enabled: true), .init(release: true))
        XCTAssertEqual(
            gesture.transition(pressed: true, at: 1.625, enabled: true),
            .init(press: true, lockChanged: true)
        )
        XCTAssertTrue(gesture.isLocked)

        // Default timing constants also lock right inside their 0.25s / 0.35s windows.
        var defaults = HandsFreeGesture()
        XCTAssertEqual(defaults.transition(pressed: true, at: 0.0, enabled: true), .init(press: true))
        XCTAssertEqual(defaults.transition(pressed: false, at: 0.25, enabled: true), .init(release: true))
        XCTAssertEqual(
            defaults.transition(pressed: true, at: 0.60, enabled: true),
            .init(press: true, lockChanged: true)
        )
        XCTAssertTrue(defaults.isLocked)
    }

    func testTap3EndsLockedRecordingAndIgnoresStopRelease() {
        var gesture = HandsFreeGesture()

        // Lock via double-tap.
        _ = gesture.transition(pressed: true, at: 1.00, enabled: true)
        _ = gesture.transition(pressed: false, at: 1.10, enabled: true)
        _ = gesture.transition(pressed: true, at: 1.20, enabled: true)
        _ = gesture.transition(pressed: false, at: 1.30, enabled: true)
        XCTAssertTrue(gesture.isLocked)

        // Tap 3 press unlocks and fires release.
        XCTAssertEqual(
            gesture.transition(pressed: true, at: 15.00, enabled: true),
            .init(release: true, lockChanged: false)
        )
        XCTAssertFalse(gesture.isLocked)
        XCTAssertEqual(gesture.phase, .ignoringStopRelease)

        // Tap 3 release is ignored and does not enter awaitingSecondTap.
        XCTAssertEqual(gesture.transition(pressed: false, at: 15.08, enabled: true), .none)
        XCTAssertEqual(gesture.phase, .idle)

        // An immediate subsequent press starts a fresh hold rather than locking.
        XCTAssertEqual(
            gesture.transition(pressed: true, at: 15.15, enabled: true),
            .init(press: true)
        )
        XCTAssertFalse(gesture.isLocked)
    }

    func testCancelClearsLockedAndPendingDoubleTapState() {
        var gesture = HandsFreeGesture()

        // Cancel while awaiting second tap clears pending state without lockChanged.
        _ = gesture.transition(pressed: true, at: 1.00, enabled: true)
        _ = gesture.transition(pressed: false, at: 1.10, enabled: true)
        XCTAssertEqual(gesture.cancel(), .none)
        XCTAssertEqual(gesture.phase, .idle)
        XCTAssertEqual(gesture.transition(pressed: true, at: 1.20, enabled: true), .init(press: true))
        XCTAssertFalse(gesture.isLocked)

        // Cancel while holding clears hold without release or lockChanged.
        XCTAssertEqual(gesture.cancel(), .none)
        XCTAssertEqual(gesture.phase, .idle)

        // Cancel while locked notifies lockChanged(false) without firing release.
        _ = gesture.transition(pressed: true, at: 2.00, enabled: true)
        _ = gesture.transition(pressed: false, at: 2.08, enabled: true)
        _ = gesture.transition(pressed: true, at: 2.18, enabled: true)
        _ = gesture.transition(pressed: false, at: 2.25, enabled: true)
        XCTAssertTrue(gesture.isLocked)

        XCTAssertEqual(gesture.cancel(), .init(lockChanged: false))
        XCTAssertFalse(gesture.isLocked)
        XCTAssertEqual(gesture.phase, .idle)
    }

    func testHandsFreeDisabledNeverLocks() {
        var gesture = HandsFreeGesture()

        XCTAssertEqual(gesture.transition(pressed: true, at: 1.00, enabled: false), .init(press: true))
        XCTAssertEqual(gesture.transition(pressed: false, at: 1.05, enabled: false), .init(release: true))
        XCTAssertEqual(gesture.phase, .idle)

        XCTAssertEqual(gesture.transition(pressed: true, at: 1.10, enabled: false), .init(press: true))
        XCTAssertFalse(gesture.isLocked)
        XCTAssertEqual(gesture.transition(pressed: false, at: 1.15, enabled: false), .init(release: true))
        XCTAssertEqual(gesture.phase, .idle)
    }

    func testDisablingHandsFreeMidLockEndsRecordingCleanly() {
        var gesture = HandsFreeGesture()

        // Lock and lift Tap 2, then disable hands-free.
        _ = gesture.transition(pressed: true, at: 1.00, enabled: true)
        _ = gesture.transition(pressed: false, at: 1.08, enabled: true)
        _ = gesture.transition(pressed: true, at: 1.18, enabled: true)
        _ = gesture.transition(pressed: false, at: 1.25, enabled: true)

        XCTAssertEqual(gesture.setEnabled(false), .init(release: true, lockChanged: false))
        XCTAssertEqual(gesture.phase, .idle)

        // Lock while Tap 2 is still physically held, then disable hands-free.
        _ = gesture.transition(pressed: true, at: 2.00, enabled: true)
        _ = gesture.transition(pressed: false, at: 2.08, enabled: true)
        _ = gesture.transition(pressed: true, at: 2.18, enabled: true)
        XCTAssertEqual(gesture.setEnabled(false), .init(release: true, lockChanged: false))
        XCTAssertEqual(gesture.phase, .ignoringStopRelease)
        // Releasing Tap 2 afterward must not fire a second release.
        XCTAssertEqual(gesture.transition(pressed: false, at: 2.30, enabled: false), .none)
        XCTAssertEqual(gesture.phase, .idle)

        // Disabling while awaiting Tap 2 clears pending double-tap.
        _ = gesture.transition(pressed: true, at: 3.00, enabled: true)
        _ = gesture.transition(pressed: false, at: 3.08, enabled: true)
        XCTAssertEqual(gesture.setEnabled(false), .none)
        XCTAssertEqual(gesture.phase, .idle)
    }

    func testEndActiveHoldReleasesLockAndClearsPendingState() {
        var gesture = HandsFreeGesture()

        _ = gesture.transition(pressed: true, at: 1.00, enabled: true)
        _ = gesture.transition(pressed: false, at: 1.08, enabled: true)
        _ = gesture.transition(pressed: true, at: 1.18, enabled: true)
        _ = gesture.transition(pressed: false, at: 1.25, enabled: true)
        XCTAssertTrue(gesture.isLocked)

        XCTAssertEqual(gesture.endActiveHold(), .init(release: true, lockChanged: false))
        XCTAssertEqual(gesture.phase, .idle)

        // Normal hold also releases cleanly.
        _ = gesture.transition(pressed: true, at: 2.00, enabled: true)
        XCTAssertEqual(gesture.endActiveHold(), .init(release: true))
        XCTAssertEqual(gesture.phase, .idle)
    }

    // MARK: - HotkeyManager hands-free wiring

    private enum ManagerEvent: Equatable {
        case press
        case release
        case lockChanged(Bool)
    }

    func testHotkeyManagerDefaultsHandsFreeDisabled() {
        let manager = HotkeyManager()
        XCTAssertFalse(manager.handsFreeEnabled)

        var events: [ManagerEvent] = []
        manager.onPress = { events.append(.press) }
        manager.onRelease = { events.append(.release) }
        manager.onLockChanged = { events.append(.lockChanged($0)) }

        manager.processTransition(pressed: true, at: 1.00)
        manager.processTransition(pressed: false, at: 1.08)
        manager.processTransition(pressed: true, at: 1.18)
        manager.processTransition(pressed: false, at: 1.25)
        drainMainQueue()

        XCTAssertEqual(events, [.press, .release, .press, .release])
    }

    func testHotkeyManagerDoubleTapLocksAndTap3ReleasesInOrder() {
        let manager = HotkeyManager()
        manager.handsFreeEnabled = true

        var events: [ManagerEvent] = []
        manager.onPress = { events.append(.press) }
        manager.onRelease = { events.append(.release) }
        manager.onLockChanged = { events.append(.lockChanged($0)) }

        // Tap 1 + Tap 2 (lock) + Tap 2 release (ignored) + Tap 3 (stop) + Tap 3 release (ignored)
        manager.processTransition(pressed: true, at: 1.00)
        manager.processTransition(pressed: false, at: 1.08)
        manager.processTransition(pressed: true, at: 1.20)
        manager.processTransition(pressed: false, at: 1.28)
        manager.processTransition(pressed: true, at: 5.00)
        manager.processTransition(pressed: false, at: 5.08)
        drainMainQueue()

        XCTAssertEqual(events, [
            .press,
            .release,
            .press,
            .lockChanged(true),
            .lockChanged(false),
            .release,
        ])
    }

    func testHotkeyManagerCancelHoldClearsLockWithoutFiringRelease() {
        let manager = HotkeyManager()
        manager.handsFreeEnabled = true

        var events: [ManagerEvent] = []
        manager.onPress = { events.append(.press) }
        manager.onRelease = { events.append(.release) }
        manager.onLockChanged = { events.append(.lockChanged($0)) }

        manager.processTransition(pressed: true, at: 1.00)
        manager.processTransition(pressed: false, at: 1.08)
        manager.processTransition(pressed: true, at: 1.20)
        manager.processTransition(pressed: false, at: 1.28)
        manager.cancelHold()
        // Next press after cancel starts fresh push-to-talk.
        manager.processTransition(pressed: true, at: 1.40)
        manager.processTransition(pressed: false, at: 2.00)
        drainMainQueue()

        XCTAssertEqual(events, [
            .press,
            .release,
            .press,
            .lockChanged(true),
            .lockChanged(false),
            .press,
            .release,
        ])
    }

    func testHotkeyManagerKeyChangeMidLockReleasesCleanly() {
        let manager = HotkeyManager()
        manager.handsFreeEnabled = true

        var events: [ManagerEvent] = []
        manager.onPress = { events.append(.press) }
        manager.onRelease = { events.append(.release) }
        manager.onLockChanged = { events.append(.lockChanged($0)) }

        manager.processTransition(pressed: true, at: 1.00)
        manager.processTransition(pressed: false, at: 1.08)
        manager.processTransition(pressed: true, at: 1.20)
        manager.processTransition(pressed: false, at: 1.28)

        manager.key = .rightCommand
        drainMainQueue()

        XCTAssertEqual(events, [
            .press,
            .release,
            .press,
            .lockChanged(true),
            .lockChanged(false),
            .release,
        ])

        // Re-assigning the same key is a no-op.
        events.removeAll()
        manager.key = .rightCommand
        drainMainQueue()
        XCTAssertTrue(events.isEmpty)
    }

    func testHotkeyManagerDisablingHandsFreeMidLockReleasesCleanly() {
        let manager = HotkeyManager()
        manager.handsFreeEnabled = true

        var events: [ManagerEvent] = []
        manager.onPress = { events.append(.press) }
        manager.onRelease = { events.append(.release) }
        manager.onLockChanged = { events.append(.lockChanged($0)) }

        manager.processTransition(pressed: true, at: 1.00)
        manager.processTransition(pressed: false, at: 1.08)
        manager.processTransition(pressed: true, at: 1.20)
        manager.processTransition(pressed: false, at: 1.28)

        manager.handsFreeEnabled = false
        drainMainQueue()

        XCTAssertEqual(events, [
            .press,
            .release,
            .press,
            .lockChanged(true),
            .lockChanged(false),
            .release,
        ])

        // Subsequent rapid double-tap stays push-to-talk.
        events.removeAll()
        manager.processTransition(pressed: true, at: 2.00)
        manager.processTransition(pressed: false, at: 2.05)
        manager.processTransition(pressed: true, at: 2.10)
        manager.processTransition(pressed: false, at: 2.15)
        drainMainQueue()

        XCTAssertEqual(events, [.press, .release, .press, .release])
    }

    private func drainMainQueue() {
        let flushed = expectation(description: "main queue drained")
        DispatchQueue.main.async { flushed.fulfill() }
        wait(for: [flushed], timeout: 2)
    }
}
