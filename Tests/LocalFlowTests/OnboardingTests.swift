import AVFoundation
import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import LocalFlow

@MainActor
final class OnboardingTests: XCTestCase {
    private var defaultsToRemove: [String] = []

    override func tearDown() {
        for name in defaultsToRemove {
            UserDefaults.standard.removePersistentDomain(forName: name)
        }
        defaultsToRemove.removeAll()
        super.tearDown()
    }

    // MARK: - OnboardingLaunchPolicy

    func testFreshInstallPresentsOnboarding() {
        XCTAssertTrue(
            OnboardingLaunchPolicy.shouldPresentOnLaunch(
                onboardingCompleted: false,
                loginItemSetupDone: false,
                hasMicrophonePermission: false,
                hasAccessibilityPermission: false
            )
        )
        XCTAssertFalse(
            OnboardingLaunchPolicy.shouldMarkCompletedSilently(
                onboardingCompleted: false,
                loginItemSetupDone: false,
                hasMicrophonePermission: false,
                hasAccessibilityPermission: false
            )
        )
    }

    func testFreshInstallWithoutLoginItemSetupStillPresentsOnboarding() {
        XCTAssertTrue(
            OnboardingLaunchPolicy.shouldPresentOnLaunch(
                onboardingCompleted: false,
                loginItemSetupDone: false,
                hasMicrophonePermission: true,
                hasAccessibilityPermission: true
            )
        )
        XCTAssertFalse(
            OnboardingLaunchPolicy.shouldMarkCompletedSilently(
                onboardingCompleted: false,
                loginItemSetupDone: false,
                hasMicrophonePermission: true,
                hasAccessibilityPermission: true
            )
        )
    }

    func testCompletedOnboardingNeverPresents() {
        for loginDone in [false, true] {
            for mic in [false, true] {
                for ax in [false, true] {
                    XCTAssertFalse(
                        OnboardingLaunchPolicy.shouldPresentOnLaunch(
                            onboardingCompleted: true,
                            loginItemSetupDone: loginDone,
                            hasMicrophonePermission: mic,
                            hasAccessibilityPermission: ax
                        )
                    )
                    XCTAssertFalse(
                        OnboardingLaunchPolicy.shouldMarkCompletedSilently(
                            onboardingCompleted: true,
                            loginItemSetupDone: loginDone,
                            hasMicrophonePermission: mic,
                            hasAccessibilityPermission: ax
                        )
                    )
                }
            }
        }
    }

    func testUpgradingUserWithBothPermissionsGrantedSkipsOnboardingAndMarksSilently() {
        XCTAssertFalse(
            OnboardingLaunchPolicy.shouldPresentOnLaunch(
                onboardingCompleted: false,
                loginItemSetupDone: true,
                hasMicrophonePermission: true,
                hasAccessibilityPermission: true
            )
        )
        XCTAssertTrue(
            OnboardingLaunchPolicy.shouldMarkCompletedSilently(
                onboardingCompleted: false,
                loginItemSetupDone: true,
                hasMicrophonePermission: true,
                hasAccessibilityPermission: true
            )
        )
    }

    func testUpgradingUserMissingAccessibilityOrMicrophonePresentsOnboarding() {
        XCTAssertTrue(
            OnboardingLaunchPolicy.shouldPresentOnLaunch(
                onboardingCompleted: false,
                loginItemSetupDone: true,
                hasMicrophonePermission: true,
                hasAccessibilityPermission: false
            )
        )
        XCTAssertFalse(
            OnboardingLaunchPolicy.shouldMarkCompletedSilently(
                onboardingCompleted: false,
                loginItemSetupDone: true,
                hasMicrophonePermission: true,
                hasAccessibilityPermission: false
            )
        )

        XCTAssertTrue(
            OnboardingLaunchPolicy.shouldPresentOnLaunch(
                onboardingCompleted: false,
                loginItemSetupDone: true,
                hasMicrophonePermission: false,
                hasAccessibilityPermission: true
            )
        )
        XCTAssertFalse(
            OnboardingLaunchPolicy.shouldMarkCompletedSilently(
                onboardingCompleted: false,
                loginItemSetupDone: true,
                hasMicrophonePermission: false,
                hasAccessibilityPermission: true
            )
        )

        XCTAssertTrue(
            OnboardingLaunchPolicy.shouldPresentOnLaunch(
                onboardingCompleted: false,
                loginItemSetupDone: true,
                hasMicrophonePermission: false,
                hasAccessibilityPermission: false
            )
        )
    }

    // MARK: - OnboardingModel

    func testMicrophoneRequestUpdatesStatusToAuthorized() {
        var requestCount = 0
        var openMicSettingsCount = 0
        let model = OnboardingModel(
            checkMicrophone: { .notDetermined },
            requestMicrophone: { completion in
                requestCount += 1
                completion(true)
            },
            checkAccessibility: { false },
            openMicrophoneSettings: { openMicSettingsCount += 1 },
            openAccessibilitySettings: {}
        )

        XCTAssertEqual(model.microphoneStatus, .notDetermined)
        XCTAssertEqual(model.step, .microphone)

        model.requestMicrophoneAccess()

        XCTAssertEqual(requestCount, 1)
        XCTAssertEqual(openMicSettingsCount, 0)
        XCTAssertEqual(model.microphoneStatus, .authorized)
        XCTAssertFalse(model.isRequestingMicrophone)
        XCTAssertEqual(model.step, .accessibility)

        // Already authorized: tapping again should neither re-request nor open Settings.
        model.requestMicrophoneAccess()
        XCTAssertEqual(requestCount, 1)
        XCTAssertEqual(openMicSettingsCount, 0)
    }

    func testMicrophoneRequestDeniedUpdatesStatusAndLaterOpensSystemSettings() {
        var requestCount = 0
        var openMicSettingsCount = 0
        let model = OnboardingModel(
            checkMicrophone: { .notDetermined },
            requestMicrophone: { completion in
                requestCount += 1
                completion(false)
            },
            checkAccessibility: { false },
            openMicrophoneSettings: { openMicSettingsCount += 1 },
            openAccessibilitySettings: {}
        )

        model.requestMicrophoneAccess()

        XCTAssertEqual(requestCount, 1)
        XCTAssertEqual(model.microphoneStatus, .denied)
        XCTAssertEqual(openMicSettingsCount, 0)

        // Once denied, action opens System Settings rather than prompting again.
        model.requestMicrophoneAccess()
        XCTAssertEqual(requestCount, 1)
        XCTAssertEqual(openMicSettingsCount, 1)
    }

    func testMicrophoneRequestHandlesBackgroundCallback() {
        let granted = expectation(description: "microphone status updated on main actor")
        let model = OnboardingModel(
            checkMicrophone: { .notDetermined },
            requestMicrophone: { completion in
                DispatchQueue.global().async {
                    completion(true)
                }
            },
            checkAccessibility: { false },
            openMicrophoneSettings: {},
            openAccessibilitySettings: {}
        )

        model.requestMicrophoneAccess()
        XCTAssertTrue(model.isRequestingMicrophone)

        let poll = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            MainActor.assumeIsolated {
                if model.microphoneStatus == .authorized && !model.isRequestingMicrophone {
                    timer.invalidate()
                    granted.fulfill()
                }
            }
        }
        defer { poll.invalidate() }

        wait(for: [granted], timeout: 1.0)
        XCTAssertEqual(model.microphoneStatus, .authorized)
        XCTAssertEqual(model.step, .accessibility)
    }

    func testAccessibilityRefreshFlipsGrantedLiveAndOpensSettings() {
        var accessibilityGranted = false
        var openAccessibilityCount = 0
        let model = OnboardingModel(
            checkMicrophone: { .authorized },
            requestMicrophone: { $0(true) },
            checkAccessibility: { accessibilityGranted },
            openMicrophoneSettings: {},
            openAccessibilitySettings: { openAccessibilityCount += 1 }
        )

        XCTAssertFalse(model.accessibilityGranted)
        XCTAssertEqual(model.step, .accessibility)

        model.openAccessibility()
        XCTAssertEqual(openAccessibilityCount, 1)

        accessibilityGranted = true
        model.refreshPermissions()

        XCTAssertTrue(model.accessibilityGranted)
        XCTAssertEqual(model.step, .model)
    }

    func testPollingUpdatesPermissionsLiveAndStopsCleanly() {
        var micState: MicrophonePermissionState = .denied
        var axGranted = false
        var pollCount = 0
        let updated = expectation(description: "polling refreshed permissions")

        let model = OnboardingModel(
            pollInterval: 0.02,
            checkMicrophone: {
                pollCount += 1
                return micState
            },
            requestMicrophone: { $0(true) },
            checkAccessibility: { axGranted },
            openMicrophoneSettings: {},
            openAccessibilitySettings: {}
        )
        defer { model.stopPolling() }

        XCTAssertFalse(model.isPolling)
        model.startPolling()
        XCTAssertTrue(model.isPolling)

        micState = .authorized
        axGranted = true

        let watcher = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { timer in
            MainActor.assumeIsolated {
                if model.microphoneStatus == .authorized && model.accessibilityGranted {
                    timer.invalidate()
                    updated.fulfill()
                }
            }
        }
        defer { watcher.invalidate() }

        wait(for: [updated], timeout: 1.0)
        XCTAssertEqual(model.microphoneStatus, .authorized)
        XCTAssertTrue(model.accessibilityGranted)

        model.stopPolling()
        XCTAssertFalse(model.isPolling)
        let pollsAfterStop = pollCount
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertEqual(pollCount, pollsAfterStop)
    }

    func testSelectingModelInvokesCallbackUpdatesSelectedIDAndSetsLoading() {
        var selectedModels: [String] = []
        let model = OnboardingModel(
            selectedModelID: TranscriptionModel.defaultID,
            modelStatus: .ready,
            checkMicrophone: { .authorized },
            requestMicrophone: { $0(true) },
            checkAccessibility: { true },
            openMicrophoneSettings: {},
            openAccessibilitySettings: {},
            onSelectModel: { selectedModels.append($0) }
        )

        model.selectModel(TranscriptionModel.parakeetV3ID)

        XCTAssertEqual(model.selectedModelID, TranscriptionModel.parakeetV3ID)
        XCTAssertEqual(model.modelStatus, .loading)
        XCTAssertEqual(selectedModels, [TranscriptionModel.parakeetV3ID])

        // Re-selecting the same model is a no-op.
        model.selectModel(TranscriptionModel.parakeetV3ID)
        XCTAssertEqual(selectedModels, [TranscriptionModel.parakeetV3ID])

        // External sync updates selectedModelID without firing onSelectModel.
        model.syncModelSelection(TranscriptionModel.defaultID)
        XCTAssertEqual(model.selectedModelID, TranscriptionModel.defaultID)
        XCTAssertEqual(selectedModels, [TranscriptionModel.parakeetV3ID])
    }

    func testModelReadinessTransitions() {
        let model = OnboardingModel(
            selectedModelID: TranscriptionModel.defaultID,
            modelStatus: .loading,
            checkMicrophone: { .authorized },
            requestMicrophone: { $0(true) },
            checkAccessibility: { true },
            openMicrophoneSettings: {},
            openAccessibilitySettings: {}
        )

        XCTAssertEqual(model.modelStatus, .loading)
        XCTAssertFalse(model.isAllReady)

        model.updateModelStatus(.ready)
        XCTAssertEqual(model.modelStatus, .ready)
        XCTAssertTrue(model.isAllReady)

        model.updateModelStatus(.failed("Offline"))
        XCTAssertEqual(model.modelStatus, .failed("Offline"))
        XCTAssertFalse(model.isAllReady)

        model.updateModelStatus(.loading)
        XCTAssertEqual(model.modelStatus, .loading)
        model.updateModelStatus(.ready)
        XCTAssertEqual(model.modelStatus, .ready)
        XCTAssertTrue(model.isAllReady)
    }

    func testCompleteStopsPollingAndInvokesCompletionCallback() {
        var completedCount = 0
        let model = OnboardingModel(
            pollInterval: 0.05,
            checkMicrophone: { .notDetermined },
            requestMicrophone: { $0(true) },
            checkAccessibility: { false },
            openMicrophoneSettings: {},
            openAccessibilitySettings: {},
            onComplete: { completedCount += 1 }
        )

        model.startPolling()
        XCTAssertTrue(model.isPolling)

        model.complete()

        XCTAssertFalse(model.isPolling)
        XCTAssertEqual(completedCount, 1)
    }

    func testMicrophonePermissionStateMappingAndSettingsURLs() {
        XCTAssertEqual(MicrophonePermissionState(authorizationStatus: .notDetermined), .notDetermined)
        XCTAssertEqual(MicrophonePermissionState(authorizationStatus: .authorized), .authorized)
        XCTAssertEqual(MicrophonePermissionState(authorizationStatus: .denied), .denied)
        XCTAssertEqual(MicrophonePermissionState(authorizationStatus: .restricted), .denied)
        XCTAssertEqual(
            OnboardingModel.accessibilitySettingsURL.absoluteString,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        )
        XCTAssertEqual(
            OnboardingModel.microphoneSettingsURL.absoluteString,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        )
    }

    func testWindowControllerForwardsStateAndStopsPollingOnComplete() {
        var selectedModels: [String] = []
        var completedCount = 0
        let controller = OnboardingWindowController(
            selectedModelID: TranscriptionModel.defaultID,
            modelStatus: .loading,
            hotkeyLabel: HotkeyManager.Key.rightOption.label,
            checkMicrophone: { .authorized },
            requestMicrophone: { $0(true) },
            checkAccessibility: { true },
            openMicrophoneSettings: {},
            openAccessibilitySettings: {},
            onSelectModel: { selectedModels.append($0) },
            onComplete: { completedCount += 1 }
        )

        controller.updateModelStatus(.ready)
        XCTAssertEqual(controller.model.modelStatus, .ready)

        controller.syncModelSelection(TranscriptionModel.parakeetV3ID)
        XCTAssertEqual(controller.model.selectedModelID, TranscriptionModel.parakeetV3ID)
        XCTAssertTrue(selectedModels.isEmpty)

        controller.updateHotkeyLabel(HotkeyManager.Key.rightCommand.label)
        XCTAssertEqual(controller.model.hotkeyLabel, HotkeyManager.Key.rightCommand.label)

        controller.model.startPolling()
        XCTAssertTrue(controller.model.isPolling)

        controller.model.complete()
        XCTAssertFalse(controller.model.isPolling)
        XCTAssertEqual(completedCount, 1)
    }

    func testTrialConfirmsOnlyWhenDeliveredDictationIsInTheField() {
        let model = makeReadyModel()
        XCTAssertTrue(model.isAllReady)

        model.trialText = "typed by hand"
        XCTAssertFalse(model.trialInsertionConfirmed)

        // Delivery to another app does not confirm the field.
        model.noteDictationDelivered("Hello from Flo. ")
        XCTAssertFalse(model.trialInsertionConfirmed)

        // Text arriving after the delivery note confirms.
        model.trialText += " Hello from Flo. "
        XCTAssertTrue(model.trialInsertionConfirmed)

        // Removing the dictated text removes the success state.
        model.trialText = "typed by hand"
        XCTAssertFalse(model.trialInsertionConfirmed)

        // Text arriving before the delivery note also confirms.
        model.trialText = "Second try"
        model.noteDictationDelivered("Second try")
        XCTAssertTrue(model.trialInsertionConfirmed)
    }

    func testTrialIgnoresDeliveriesBeforeSetupIsReadyAndBlankText() {
        let model = OnboardingModel(
            modelStatus: .loading,
            checkMicrophone: { .authorized },
            requestMicrophone: { $0(true) },
            checkAccessibility: { true },
            openMicrophoneSettings: {},
            openAccessibilitySettings: {}
        )
        XCTAssertFalse(model.isAllReady)

        model.noteDictationDelivered("Early words")
        model.updateModelStatus(.ready)
        model.trialText = "Early words"
        XCTAssertFalse(model.trialInsertionConfirmed)

        model.noteDictationDelivered("  \n")
        XCTAssertFalse(model.trialInsertionConfirmed)
    }

    func testWindowControllerClearsTrialStateWhenGuideCloses() {
        let controller = OnboardingWindowController(
            selectedModelID: TranscriptionModel.defaultID,
            modelStatus: .ready,
            checkMicrophone: { .authorized },
            requestMicrophone: { $0(true) },
            checkAccessibility: { true },
            openMicrophoneSettings: {},
            openAccessibilitySettings: {},
            onSelectModel: { _ in },
            onComplete: {}
        )

        controller.noteDictationDelivered("Testing one two")
        controller.model.trialText = "Testing one two"
        XCTAssertFalse(controller.model.trialInsertionConfirmed)
        controller.model.noteDictationDelivered("Testing one two")
        XCTAssertTrue(controller.model.trialInsertionConfirmed)

        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        XCTAssertEqual(controller.model.trialText, "")
        XCTAssertFalse(controller.model.trialInsertionConfirmed)
        // Earlier deliveries are forgotten, so retyping the same words is not success.
        controller.model.trialText = "Testing one two"
        XCTAssertFalse(controller.model.trialInsertionConfirmed)

        controller.model.noteDictationDelivered("Again")
        controller.model.trialText = "Again"
        XCTAssertTrue(controller.model.trialInsertionConfirmed)
        controller.close()
        XCTAssertEqual(controller.model.trialText, "")
        XCTAssertFalse(controller.model.trialInsertionConfirmed)
    }

    func testTrialFieldGrowsSetupViewInsteadOfClipping() {
        let model = OnboardingModel(
            modelStatus: .loading,
            checkMicrophone: { .authorized },
            requestMicrophone: { $0(true) },
            checkAccessibility: { true },
            openMicrophoneSettings: {},
            openAccessibilitySettings: {}
        )
        let host = NSHostingView(rootView: OnboardingView(model: model))
        let loadingSize = host.fittingSize

        model.updateModelStatus(.ready)
        host.layoutSubtreeIfNeeded()
        let readySize = host.fittingSize

        XCTAssertEqual(readySize.width, 480)
        XCTAssertGreaterThan(readySize.height, loadingSize.height)
    }

    private func makeReadyModel() -> OnboardingModel {
        OnboardingModel(
            modelStatus: .ready,
            checkMicrophone: { .authorized },
            requestMicrophone: { $0(true) },
            checkAccessibility: { true },
            openMicrophoneSettings: {},
            openAccessibilitySettings: {}
        )
    }

    // MARK: - Settings.onboardingCompleted persistence

    func testOnboardingCompletedPersistenceInIsolatedDefaults() {
        let defaults = makeDefaults()

        XCTAssertFalse(Settings.loadOnboardingCompleted(from: defaults))

        Settings.storeOnboardingCompleted(true, in: defaults)
        XCTAssertTrue(Settings.loadOnboardingCompleted(from: defaults))
        XCTAssertEqual(defaults.object(forKey: Settings.Key.onboardingCompleted) as? Bool, true)

        Settings.storeOnboardingCompleted(false, in: defaults)
        XCTAssertFalse(Settings.loadOnboardingCompleted(from: defaults))
        XCTAssertEqual(defaults.object(forKey: Settings.Key.onboardingCompleted) as? Bool, false)
    }

    func testSettingsOnboardingCompletedStandardDefaultsRoundTrip() {
        let defaults = UserDefaults.standard
        let key = Settings.Key.onboardingCompleted
        let previous = defaults.object(forKey: key)
        defer {
            if let previous {
                defaults.set(previous, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }

        defaults.removeObject(forKey: key)
        XCTAssertFalse(Settings.onboardingCompleted)

        Settings.onboardingCompleted = true
        XCTAssertTrue(Settings.onboardingCompleted)
        XCTAssertEqual(defaults.object(forKey: key) as? Bool, true)

        Settings.onboardingCompleted = false
        XCTAssertFalse(Settings.onboardingCompleted)
        XCTAssertEqual(defaults.object(forKey: key) as? Bool, false)
    }

    private func makeDefaults() -> UserDefaults {
        let name = "LocalFlow.OnboardingTests.\(UUID().uuidString)"
        defaultsToRemove.append(name)
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }
}
