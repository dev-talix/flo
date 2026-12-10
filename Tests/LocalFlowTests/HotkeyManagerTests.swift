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
        wait(for: [drained], timeout: 1.0)
    }
}
