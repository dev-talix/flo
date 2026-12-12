import Foundation
import XCTest
@testable import LocalFlow

@MainActor
final class SettingsModelCorrectionTests: XCTestCase {
    private static let turboModel = "openai_whisper-large-v3-v20240930_turbo"

    private final class FakeLiveSystem {
        var decoderVocabulary: [String] = []
    }

    private var defaultsToRemove: [String] = []

    override func tearDown() {
        for name in defaultsToRemove {
            UserDefaults.standard.removePersistentDomain(forName: name)
        }
        defaultsToRemove.removeAll()
        super.tearDown()
    }

    func testLiteralFormattingDefaultsOffAndPersistsThroughModelAndApplication() {
        let defaults = makeDefaults()
        let application = makeApplication(defaults: defaults, system: FakeLiveSystem())
        let model = SettingsModel(settingsApplication: application)
        XCTAssertFalse(application.values.literalFormatting)
        XCTAssertFalse(model.literalFormatting)
        XCTAssertEqual(defaults.object(forKey: Settings.Key.literalFormatting) as? Bool, false)

        model.literalFormatting = true
        XCTAssertTrue(application.values.literalFormatting)
        XCTAssertEqual(defaults.object(forKey: Settings.Key.literalFormatting) as? Bool, true)
        let restored = makeApplication(defaults: defaults, system: FakeLiveSystem())
        XCTAssertTrue(SettingsModel(settingsApplication: restored).literalFormatting)
        XCTAssertFalse(makeApplication(defaults: makeDefaults(), system: FakeLiveSystem()).values.literalFormatting)

        restored.apply(.literalFormatting(false))
        XCTAssertFalse(makeApplication(defaults: defaults, system: FakeLiveSystem()).values.literalFormatting)
    }

    func testEditingAnOlderDictationOnlyLearnsApprovedChanges() {
        let system = FakeLiveSystem()
        let model = SettingsModel(settingsApplication: makeApplication(defaults: makeDefaults(), system: system),
                                  copyToPasteboard: { _ in XCTFail("Editing must leave the clipboard alone") })
        let first = RecentDictation(text: "Open get hub actions.", styleProfile: .code)
        let latest = RecentDictation(text: "Send the draft to talex.")
        model.recentDictations = [latest, first]
        model.editRecent(latest, text: "Send the draft to Talix.", learn: false)
        XCTAssertTrue(model.corrections.isEmpty)
        model.editRecent(first, text: "Open GitHub actions.", learn: true)
        XCTAssertEqual(model.recentDictations.map(\.text), ["Send the draft to Talix.", "Open GitHub actions."])
        XCTAssertEqual(model.recentDictations.last?.id, first.id)
        XCTAssertEqual(model.recentDictations.last?.styleProfile, .code)
        XCTAssertEqual(model.corrections.map(\.wrong), ["get hub"])
        XCTAssertEqual(system.decoderVocabulary, ["GitHub"])
    }

    func testHistoryExpiryDefaultsOffAndRunsOnlyAfterSelection() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let writer = DictationHistoryWriter(folder: folder)
        writer.record("Old entry", at: Date(timeIntervalSince1970: 0))
        writer.record("Today")
        let defaults = makeDefaults()
        let model = SettingsModel(settingsApplication: makeApplication(defaults: defaults, system: FakeLiveSystem()),
                                  historyWriter: writer)
        XCTAssertEqual(model.historyRetentionDays, 0)
        model.pruneHistory()
        let before = await writer.search(query: "")
        XCTAssertEqual(before.count, 2)
        model.setHistoryRetention(30)
        let after = await writer.search(query: "")
        XCTAssertEqual(after.map(\.text), ["Today"])
        XCTAssertEqual(makeApplication(defaults: defaults, system: FakeLiveSystem()).values.historyRetentionDays, 30)
        model.setHistoryRetention(0)
        XCTAssertEqual(defaults.integer(forKey: Settings.Key.historyRetentionDays), 0)
    }

    func testReplacingCorrectionAppliesOnlyTheFinalCorrectionsValue() {
        let defaults = makeDefaults()
        defaults.set("LocalFlow", forKey: Settings.Key.customVocabulary)
        defaults.set(["talex\tOld Talix"], forKey: Settings.Key.corrections)
        let system = FakeLiveSystem()
        let application = makeApplication(defaults: defaults, system: system)
        let model = SettingsModel(settingsApplication: application)

        model.addCorrection(wrong: "talex", right: "Talix")

        XCTAssertEqual(
            application.values.corrections,
            [SettingsApplication.Correction(wrong: "talex", right: "Talix")]
        )
        XCTAssertEqual(defaults.stringArray(forKey: Settings.Key.corrections), ["talex\tTalix"])
        XCTAssertEqual(system.decoderVocabulary, ["LocalFlow, Talix"])
    }

    func testSynchronizingAnUnrelatedChangePreservesCorrectionIdentityAndRemoval() {
        let defaults = makeDefaults()
        defaults.set("LocalFlow", forKey: Settings.Key.customVocabulary)
        defaults.set(["talex\tTalix"], forKey: Settings.Key.corrections)
        let system = FakeLiveSystem()
        let application = makeApplication(defaults: defaults, system: system)
        let model = SettingsModel(settingsApplication: application)
        let correctionID = model.corrections[0].id

        model.automaticUpdates = false

        XCTAssertEqual(model.corrections[0].id, correctionID)
        XCTAssertTrue(system.decoderVocabulary.isEmpty)

        model.removeCorrection(correctionID)

        XCTAssertTrue(model.corrections.isEmpty)
        XCTAssertTrue(application.values.corrections.isEmpty)
        XCTAssertEqual(defaults.stringArray(forKey: Settings.Key.corrections), [])
        XCTAssertEqual(system.decoderVocabulary, ["LocalFlow"])
    }

    private func makeDefaults() -> UserDefaults {
        let name = "LocalFlow.SettingsModelCorrectionTests.\(UUID().uuidString)"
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
                refreshDecoderVocabulary: { system.decoderVocabulary.append($0) }
            ),
            loginItem: .init(
                isEnabled: { false },
                setEnabled: { _ in }
            )
        )
    }
}
