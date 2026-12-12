import CoreGraphics
import XCTest
@testable import LocalFlow

/// The push-to-talk key enum. Keycodes are matched against live flagsChanged
/// events, so a silent change here would break hotkey detection.
final class HotkeyManagerTests: XCTestCase {

    @MainActor
    func testShiftIsSampledAtPressAndClearedBetweenHolds() async {
        let manager = HotkeyManager()
        var presses: [Bool] = []
        let delivered = expectation(description: "Both hotkey presses delivered")
        manager.onPress = { [weak manager] in
            presses.append(manager?.callbackShiftHeld == true)
            if presses.count == 2 { delivered.fulfill() }
        }
        manager.processTransition(pressed: true, at: 1, shiftHeld: true)
        manager.processTransition(pressed: false, at: 2)
        manager.processTransition(pressed: true, at: 3)
        await fulfillment(of: [delivered], timeout: 1)
        XCTAssertEqual(presses, [true, false])
    }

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

    // MARK: - Startup and health-check probes

    func testStartupProbeCompletesImmediatelyAndCancelsTimeout() {
        var createdOptions: [CGEventTapOptions] = []
        var tearDownCount = 0
        var scheduledDelays: [TimeInterval] = []
        var scheduledWorkItems: [DispatchWorkItem] = []
        var deliverProbe: (() -> Void)?

        let manager = HotkeyManager(driver: .init(
            createTap: { option, deliver in
                createdOptions.append(option)
                deliverProbe = deliver
                return true
            },
            tearDownTap: { tearDownCount += 1 },
            postProbe: { deliverProbe?() },
            scheduleTimeout: { delay, work in
                scheduledDelays.append(delay)
                scheduledWorkItems.append(work)
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            }
        ))
        defer { manager.stop() }

        let verifiedExpectation = expectation(description: "startup probe verified immediately")
        let startedAt = DispatchTime.now().uptimeNanoseconds
        var completedOnMain = false
        var verifiedResult: Bool?

        manager.start { verified in
            completedOnMain = Thread.isMainThread
            verifiedResult = verified
            verifiedExpectation.fulfill()
        }

        wait(for: [verifiedExpectation], timeout: 0.4)
        let elapsedSeconds = Double(DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000_000

        XCTAssertEqual(verifiedResult, true)
        XCTAssertTrue(completedOnMain)
        XCTAssertLessThan(elapsedSeconds, 0.3)
        XCTAssertEqual(createdOptions, [.defaultTap])
        XCTAssertEqual(tearDownCount, 0)
        XCTAssertEqual(scheduledDelays, [0.8])
        XCTAssertEqual(scheduledWorkItems.count, 1)
        XCTAssertTrue(scheduledWorkItems[0].isCancelled)
    }

    func testStartupProbeTimeoutFallsBackToListenOnlyAndIgnoresStaleTapProbe() {
        var createdOptions: [CGEventTapOptions] = []
        var deliverProbes: [() -> Void] = []
        var tearDownCount = 0
        var postCount = 0
        var scheduledDelays: [TimeInterval] = []
        var scheduledWorkItems: [DispatchWorkItem] = []

        let manager = HotkeyManager(driver: .init(
            createTap: { option, deliver in
                createdOptions.append(option)
                deliverProbes.append(deliver)
                return true
            },
            tearDownTap: { tearDownCount += 1 },
            postProbe: { postCount += 1 },
            scheduleTimeout: { delay, work in
                scheduledDelays.append(delay)
                scheduledWorkItems.append(work)
            }
        ))
        defer { manager.stop() }

        var results: [Bool] = []
        manager.start { results.append($0) }

        XCTAssertEqual(createdOptions, [.defaultTap])
        XCTAssertEqual(postCount, 1)
        XCTAssertEqual(tearDownCount, 0)
        XCTAssertEqual(scheduledDelays, [0.8])
        XCTAssertEqual(scheduledWorkItems.count, 1)
        XCTAssertTrue(results.isEmpty)

        // Timeout on .defaultTap tears down the stale tap and falls back to .listenOnly.
        scheduledWorkItems[0].perform()

        XCTAssertEqual(tearDownCount, 1)
        XCTAssertEqual(createdOptions, [.defaultTap, .listenOnly])
        XCTAssertEqual(postCount, 2)
        XCTAssertEqual(scheduledDelays, [0.8, 0.8])
        XCTAssertEqual(scheduledWorkItems.count, 2)
        XCTAssertTrue(results.isEmpty)

        // A late probe from the torn-down .defaultTap must not falsely verify .listenOnly.
        deliverProbes[0]()
        drainMainQueue()
        XCTAssertTrue(results.isEmpty)
        XCTAssertFalse(scheduledWorkItems[1].isCancelled)

        // Once .listenOnly observes its probe, verification succeeds immediately and cancels its timer.
        deliverProbes[1]()
        drainMainQueue()
        XCTAssertEqual(results, [true])
        XCTAssertTrue(scheduledWorkItems[1].isCancelled)
    }

    func testStartupProbeTimeoutAcrossAllOptionsReportsFailure() {
        var createdOptions: [CGEventTapOptions] = []
        var tearDownCount = 0
        var postCount = 0

        let manager = HotkeyManager(driver: .init(
            createTap: { option, _ in
                createdOptions.append(option)
                return true
            },
            tearDownTap: { tearDownCount += 1 },
            postProbe: { postCount += 1 },
            probeTimeout: 0.03
        ))
        defer { manager.stop() }

        let failedExpectation = expectation(description: "startup fails after all options time out")
        var result: Bool?
        manager.start { verified in
            result = verified
            failedExpectation.fulfill()
        }

        wait(for: [failedExpectation], timeout: 1.0)
        XCTAssertEqual(result, false)
        XCTAssertEqual(createdOptions, [.defaultTap, .listenOnly])
        XCTAssertEqual(tearDownCount, 2)
        XCTAssertEqual(postCount, 2)
    }

    func testStopCancelsPendingStartupProbeCleanly() {
        var createdOptions: [CGEventTapOptions] = []
        var tearDownCount = 0
        var scheduledWorkItems: [DispatchWorkItem] = []
        var deliverProbe: (() -> Void)?

        let manager = HotkeyManager(driver: .init(
            createTap: { option, deliver in
                createdOptions.append(option)
                deliverProbe = deliver
                return true
            },
            tearDownTap: { tearDownCount += 1 },
            postProbe: {},
            probeTimeout: 0.05,
            scheduleTimeout: { delay, work in
                scheduledWorkItems.append(work)
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            }
        ))

        var results: [Bool] = []
        manager.start { results.append($0) }
        XCTAssertEqual(scheduledWorkItems.count, 1)

        manager.stop()
        XCTAssertTrue(scheduledWorkItems[0].isCancelled)
        XCTAssertEqual(tearDownCount, 1)

        // Neither a late probe nor the elapsed timeout window may complete or fall back.
        deliverProbe?()
        let settled = expectation(description: "wait past cancelled timeout")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { settled.fulfill() }
        wait(for: [settled], timeout: 1.0)

        XCTAssertTrue(results.isEmpty)
        XCTAssertEqual(createdOptions, [.defaultTap])
    }

    func testSupersededStartInvalidatesStaleProbeAndTimeout() {
        var deliverProbes: [() -> Void] = []
        var tearDownCount = 0
        var scheduledWorkItems: [DispatchWorkItem] = []

        let manager = HotkeyManager(driver: .init(
            createTap: { _, deliver in
                deliverProbes.append(deliver)
                return true
            },
            tearDownTap: { tearDownCount += 1 },
            postProbe: {},
            scheduleTimeout: { _, work in
                scheduledWorkItems.append(work)
            }
        ))
        defer { manager.stop() }

        var firstResults: [Bool] = []
        var secondResults: [Bool] = []

        manager.start { firstResults.append($0) }
        XCTAssertEqual(scheduledWorkItems.count, 1)

        // Starting again cancels the first attempt's timer and tears down its tap.
        manager.start { secondResults.append($0) }
        XCTAssertEqual(tearDownCount, 1)
        XCTAssertEqual(scheduledWorkItems.count, 2)
        XCTAssertTrue(scheduledWorkItems[0].isCancelled)
        XCTAssertFalse(scheduledWorkItems[1].isCancelled)

        // Stale probe from generation 1 is ignored.
        deliverProbes[0]()
        drainMainQueue()
        XCTAssertTrue(firstResults.isEmpty)
        XCTAssertTrue(secondResults.isEmpty)
        XCTAssertFalse(scheduledWorkItems[1].isCancelled)

        // Probe from generation 2 completes generation 2 immediately.
        deliverProbes[1]()
        drainMainQueue()
        XCTAssertTrue(firstResults.isEmpty)
        XCTAssertEqual(secondResults, [true])
        XCTAssertTrue(scheduledWorkItems[1].isCancelled)
    }

    func testHealthCheckProbeCompletesImmediatelyCancelsTimeoutAndResetsMissedCount() {
        var deliverProbe: (() -> Void)?
        var scheduledWorkItems: [DispatchWorkItem] = []
        var onTapDiedCount = 0

        let manager = HotkeyManager(driver: .init(
            createTap: { _, deliver in
                deliverProbe = deliver
                return true
            },
            postProbe: {},
            scheduleTimeout: { _, work in
                scheduledWorkItems.append(work)
            }
        ))
        defer { manager.stop() }
        manager.onTapDied = { onTapDiedCount += 1 }

        var started = false
        manager.start { started = $0 }
        deliverProbe?()
        drainMainQueue()
        XCTAssertTrue(started)
        XCTAssertEqual(scheduledWorkItems.count, 1)
        XCTAssertTrue(scheduledWorkItems[0].isCancelled)

        // First missed health check increments missedProbes to 1/2 without firing onTapDied.
        manager.checkHealth()
        XCTAssertEqual(scheduledWorkItems.count, 2)
        scheduledWorkItems[1].perform()
        XCTAssertEqual(onTapDiedCount, 0)

        // Next health check observes its probe immediately, cancels its timeout, and resets missedProbes to 0.
        manager.checkHealth()
        XCTAssertEqual(scheduledWorkItems.count, 3)
        XCTAssertFalse(scheduledWorkItems[2].isCancelled)
        deliverProbe?()
        drainMainQueue()
        XCTAssertTrue(scheduledWorkItems[2].isCancelled)
        XCTAssertEqual(onTapDiedCount, 0)

        // A single subsequent miss is back at 1/2; a second consecutive miss triggers onTapDied.
        manager.checkHealth()
        scheduledWorkItems[3].perform()
        XCTAssertEqual(onTapDiedCount, 0)

        manager.checkHealth()
        scheduledWorkItems[4].perform()
        XCTAssertEqual(onTapDiedCount, 1)
    }

    func testStopCancelsPendingHealthCheckProbe() {
        var deliverProbe: (() -> Void)?
        var scheduledWorkItems: [DispatchWorkItem] = []
        var onTapDiedCount = 0

        let manager = HotkeyManager(driver: .init(
            createTap: { _, deliver in
                deliverProbe = deliver
                return true
            },
            postProbe: {},
            scheduleTimeout: { _, work in
                scheduledWorkItems.append(work)
            }
        ))
        manager.onTapDied = { onTapDiedCount += 1 }

        manager.start { _ in }
        deliverProbe?()
        drainMainQueue()

        // Prime missedProbes to 1/2, then start a second health check and stop before it resolves.
        manager.checkHealth()
        scheduledWorkItems[1].perform()
        XCTAssertEqual(onTapDiedCount, 0)

        manager.checkHealth()
        XCTAssertEqual(scheduledWorkItems.count, 3)
        XCTAssertFalse(scheduledWorkItems[2].isCancelled)

        manager.stop()
        XCTAssertTrue(scheduledWorkItems[2].isCancelled)

        deliverProbe?()
        drainMainQueue()
        XCTAssertEqual(onTapDiedCount, 0)
    }

    private func drainMainQueue() {
        let drained = expectation(description: "drain main queue")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 2.0)
    }
}
