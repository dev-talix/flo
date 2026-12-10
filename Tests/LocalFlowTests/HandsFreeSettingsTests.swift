import Foundation
import XCTest
@testable import LocalFlow

@MainActor
final class HandsFreeSettingsTests: XCTestCase {
    private static let turboModel = "openai_whisper-large-v3-v20240930_turbo"

    private final class FakeLiveSystem {
        var handsFreeChanges: [Bool] = []
    }

    private var defaultsToRemove: [String] = []

    override func tearDown() {
        for name in defaultsToRemove {
            UserDefaults.standard.removePersistentDomain(forName: name)
        }
        defaultsToRemove.removeAll()
        super.tearDown()
    }

    func testHandsFreeDoubleTapDefaultsOnAndRepairsMalformedValuesWithoutFiringEffects() {
        let freshDefaults = makeDefaults()
        let freshSystem = FakeLiveSystem()
        let fresh = makeApplication(defaults: freshDefaults, system: freshSystem)
        XCTAssertTrue(fresh.values.handsFreeDoubleTap)
        XCTAssertEqual(freshDefaults.object(forKey: Settings.Key.handsFreeDoubleTap) as? Bool, true)
        XCTAssertTrue(freshSystem.handsFreeChanges.isEmpty)

        let malformedDefaults = makeDefaults()
        malformedDefaults.set("sometimes", forKey: Settings.Key.handsFreeDoubleTap)
        let malformedSystem = FakeLiveSystem()
        let repaired = makeApplication(defaults: malformedDefaults, system: malformedSystem)
        XCTAssertTrue(repaired.values.handsFreeDoubleTap)
        XCTAssertEqual(malformedDefaults.object(forKey: Settings.Key.handsFreeDoubleTap) as? Bool, true)
        XCTAssertTrue(malformedSystem.handsFreeChanges.isEmpty)
    }

    func testHandsFreeDoubleTapPersistsInInjectedSuiteAndRoutesThroughSettingsModelOncePerChange() {
        let firstDefaults = makeDefaults()
        let secondDefaults = makeDefaults()
        let system = FakeLiveSystem()
        let application = makeApplication(defaults: firstDefaults, system: system)
        let model = SettingsModel(settingsApplication: application)

        XCTAssertTrue(model.handsFreeDoubleTap)
        XCTAssertTrue(system.handsFreeChanges.isEmpty)

        // Setting the current value is a no-op.
        model.handsFreeDoubleTap = true
        XCTAssertTrue(system.handsFreeChanges.isEmpty)

        // Toggling off persists and fires the live effect once.
        model.handsFreeDoubleTap = false
        model.handsFreeDoubleTap = false
        XCTAssertEqual(system.handsFreeChanges, [false])
        XCTAssertFalse(application.values.handsFreeDoubleTap)
        XCTAssertEqual(firstDefaults.object(forKey: Settings.Key.handsFreeDoubleTap) as? Bool, false)

        // Reloading from the same suite restores false; another suite stays default true.
        let reloaded = makeApplication(defaults: firstDefaults, system: FakeLiveSystem())
        XCTAssertFalse(reloaded.values.handsFreeDoubleTap)
        XCTAssertFalse(SettingsModel(settingsApplication: reloaded).handsFreeDoubleTap)
        XCTAssertTrue(makeApplication(defaults: secondDefaults, system: FakeLiveSystem()).values.handsFreeDoubleTap)

        // Applying through SettingsModel.apply(.handsFreeDoubleTap(_)) synchronizes and fires once.
        let result = model.apply(.handsFreeDoubleTap(true))
        if case .failure(let error) = result {
            XCTFail("Expected success, got \(error)")
        }
        XCTAssertTrue(model.handsFreeDoubleTap)
        XCTAssertTrue(application.values.handsFreeDoubleTap)
        XCTAssertEqual(firstDefaults.object(forKey: Settings.Key.handsFreeDoubleTap) as? Bool, true)
        XCTAssertEqual(system.handsFreeChanges, [false, true])
    }

    private func makeDefaults() -> UserDefaults {
        let name = "LocalFlow.HandsFreeSettingsTests.\(UUID().uuidString)"
        defaultsToRemove.append(name)
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private func makeApplication(
        defaults: UserDefaults,
        system: FakeLiveSystem
    ) -> SettingsApplication {
        SettingsApplication(
            defaults: defaults,
            supportedWhisperModels: [Self.turboModel],
            defaultWhisperModel: Self.turboModel,
            effects: .init(
                applyHotkey: { _ in },
                reloadWhisperModel: { _ in },
                selectMicrophone: { _ in },
                applyAutomaticUpdates: { _ in },
                applyHandsFreeDoubleTap: { system.handsFreeChanges.append($0) }
            ),
            loginItem: .init(
                isEnabled: { false },
                setEnabled: { _ in }
            )
        )
    }
}
