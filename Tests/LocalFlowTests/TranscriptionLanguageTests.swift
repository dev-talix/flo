import Foundation
import WhisperKit
import XCTest
@testable import LocalFlow

final class TranscriptionLanguageTests: XCTestCase {
    private static let turboModel = "openai_whisper-large-v3-v20240930_turbo"

    private var defaultsToRemove: [String] = []

    override func tearDown() {
        for name in defaultsToRemove {
            UserDefaults.standard.removePersistentDomain(forName: name)
        }
        defaultsToRemove.removeAll()
        super.tearDown()
    }

    // MARK: - TranscriptionLanguage mapping

    func testDefaultLanguageIsEnglish() {
        XCTAssertEqual(TranscriptionLanguage.defaultLanguage, .english)
        XCTAssertEqual(TranscriptionLanguage.english.rawValue, "en")
        XCTAssertEqual(TranscriptionLanguage.english.label, "English")
        XCTAssertEqual(TranscriptionLanguage.english.whisperLanguageCode, "en")
        XCTAssertFalse(TranscriptionLanguage.english.usesLanguageDetection)
    }

    func testAutoDetectMapping() {
        XCTAssertEqual(TranscriptionLanguage.auto.rawValue, "auto")
        XCTAssertEqual(TranscriptionLanguage.auto.label, "Auto-detect")
        XCTAssertNil(TranscriptionLanguage.auto.whisperLanguageCode)
        XCTAssertTrue(TranscriptionLanguage.auto.usesLanguageDetection)
    }

    func testCuratedLanguagesHaveValidWhisperCodesAndLabels() {
        let expectedCodes: Set<String> = [
            "en", "auto", "es", "fr", "de", "it", "pt", "nl", "pl", "ru",
            "uk", "ja", "ko", "zh", "hi", "ar", "sv", "da", "no", "fi",
            "tr", "vi", "id", "he", "cs", "ro", "hu", "el",
        ]
        let actualCodes = Set(TranscriptionLanguage.allCases.map(\.rawValue))
        XCTAssertEqual(actualCodes, expectedCodes)
        XCTAssertEqual(actualCodes.count, TranscriptionLanguage.allCases.count)

        for language in TranscriptionLanguage.allCases {
            XCTAssertFalse(language.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if language == .auto {
                XCTAssertNil(language.whisperLanguageCode)
                XCTAssertTrue(language.usesLanguageDetection)
            } else {
                XCTAssertEqual(language.whisperLanguageCode, language.rawValue)
                XCTAssertFalse(language.usesLanguageDetection)
                XCTAssertTrue(
                    Constants.languageCodes.contains(language.rawValue),
                    "WhisperKit Constants.languageCodes does not contain '\(language.rawValue)'"
                )
            }
        }
    }

    func testInvalidRawValueFallsBackToEnglish() {
        let defaults = makeDefaults()
        XCTAssertNil(TranscriptionLanguage(rawValue: "xx"))
        XCTAssertNil(TranscriptionLanguage(rawValue: ""))
        XCTAssertEqual(
            Settings.loadRawValue(from: defaults, key: Settings.Key.speechLanguage, default: TranscriptionLanguage.english),
            .english
        )

        defaults.set("invalid-code", forKey: Settings.Key.speechLanguage)
        XCTAssertEqual(
            Settings.loadRawValue(from: defaults, key: Settings.Key.speechLanguage, default: TranscriptionLanguage.english),
            .english
        )

        defaults.set("auto", forKey: Settings.Key.speechLanguage)
        XCTAssertEqual(
            Settings.loadRawValue(from: defaults, key: Settings.Key.speechLanguage, default: TranscriptionLanguage.english),
            .auto
        )
    }

    // MARK: - WhisperEngine.decodingOptions

    func testDecodingOptionsForEnglishAutoAndExplicitLanguages() {
        let defaultOptions = WhisperEngine.decodingOptions(lowEnergy: false, purpose: .authoritative)
        XCTAssertEqual(defaultOptions.language, "en")
        XCTAssertFalse(defaultOptions.detectLanguage)
        XCTAssertEqual(defaultOptions.temperatureFallbackCount, DecodingOptions().temperatureFallbackCount)

        let english = WhisperEngine.decodingOptions(lowEnergy: false, purpose: .authoritative, language: .english)
        XCTAssertEqual(english.language, "en")
        XCTAssertFalse(english.detectLanguage)
        XCTAssertEqual(english.temperatureFallbackCount, DecodingOptions().temperatureFallbackCount)

        let auto = WhisperEngine.decodingOptions(lowEnergy: false, purpose: .authoritative, language: .auto)
        XCTAssertNil(auto.language)
        XCTAssertTrue(auto.detectLanguage)
        XCTAssertTrue(auto.usePrefillPrompt)
        XCTAssertEqual(auto.temperatureFallbackCount, DecodingOptions().temperatureFallbackCount)

        let spanish = WhisperEngine.decodingOptions(lowEnergy: false, purpose: .authoritative, language: .spanish)
        XCTAssertEqual(spanish.language, "es")
        XCTAssertFalse(spanish.detectLanguage)

        let japanese = WhisperEngine.decodingOptions(lowEnergy: false, purpose: .authoritative, language: .japanese)
        XCTAssertEqual(japanese.language, "ja")
        XCTAssertFalse(japanese.detectLanguage)
    }

    func testDecodingOptionsPreserveFallbackZeroForLowEnergyAndPreviewWithLanguage() {
        let quietAuto = WhisperEngine.decodingOptions(lowEnergy: true, purpose: .authoritative, language: .auto)
        XCTAssertNil(quietAuto.language)
        XCTAssertTrue(quietAuto.detectLanguage)
        XCTAssertEqual(quietAuto.temperatureFallbackCount, 0)

        let previewJapanese = WhisperEngine.decodingOptions(
            lowEnergy: false,
            purpose: .preview(TranscriptionLifetime()),
            language: .japanese
        )
        XCTAssertEqual(previewJapanese.language, "ja")
        XCTAssertFalse(previewJapanese.detectLanguage)
        XCTAssertEqual(previewJapanese.temperatureFallbackCount, 0)

        let previewAuto = WhisperEngine.decodingOptions(
            lowEnergy: false,
            purpose: .preview(TranscriptionLifetime()),
            language: .auto
        )
        XCTAssertNil(previewAuto.language)
        XCTAssertTrue(previewAuto.detectLanguage)
        XCTAssertEqual(previewAuto.temperatureFallbackCount, 0)
    }

    // MARK: - Transcriber language propagation

    func testTranscriberPropagatesLanguageToLoadedAndNewlyLoadedEngines() async throws {
        let firstEngine = LanguageRecordingEngine()
        let secondEngine = LanguageRecordingEngine()
        let transcriber = Transcriber(modelLoader: { model, _ in
            model == "model-a" ? firstEngine : secondEngine
        })

        // Configure before initial load.
        await transcriber.setLanguage(.auto)
        try await transcriber.load(model: "model-a")
        let initialOnFirst = await firstEngine.languages
        XCTAssertEqual(initialOnFirst, [.auto])

        // Update while loaded.
        await transcriber.setLanguage(.japanese)
        let updatedOnFirst = await firstEngine.languages
        XCTAssertEqual(updatedOnFirst, [.auto, .japanese])

        // Replacement engine receives the latest language before publishing.
        try await transcriber.load(model: "model-b")
        let initialOnSecond = await secondEngine.languages
        XCTAssertEqual(initialOnSecond, [.japanese])

        // Subsequent updates reach the replacement engine, not the retired one.
        await transcriber.setLanguage(.french)
        let afterSwitchFirst = await firstEngine.languages
        let afterSwitchSecond = await secondEngine.languages
        XCTAssertEqual(afterSwitchFirst, [.auto, .japanese])
        XCTAssertEqual(afterSwitchSecond, [.japanese, .french])
    }

    func testLanguageChangedDuringLoadIsAppliedBeforeFirstTranscription() async throws {
        let gate = LoadGate()
        let engine = LanguageRecordingEngine()
        let transcriber = Transcriber(modelLoader: { _, _ in
            await gate.wait()
            return engine
        })

        await transcriber.setLanguage(.spanish)
        let load = Task { try await transcriber.load(model: "model-a") }
        for _ in 0..<200 {
            if await gate.isWaiting { break }
            await Task.yield()
        }
        let waiting = await gate.isWaiting
        XCTAssertTrue(waiting)

        await transcriber.setLanguage(.german)
        await gate.resume()
        try await load.value
        _ = try await transcriber.transcribe(samples: [0.2])

        let events = await engine.events
        XCTAssertEqual(events.first, "language: de")
        XCTAssertEqual(events.last, "transcribe")
        XCTAssertFalse(events.contains("language: es"))
    }

    // MARK: - SettingsApplication & SettingsModel persistence and routing

    @MainActor
    func testSpeechLanguagePersistsAndFiresEffectOncePerChange() {
        let firstDefaults = makeDefaults()
        let secondDefaults = makeDefaults()
        var applied: [TranscriptionLanguage] = []
        let application = makeApplication(defaults: firstDefaults) { applied.append($0) }

        XCTAssertEqual(application.values.speechLanguage, .english)
        XCTAssertEqual(firstDefaults.string(forKey: Settings.Key.speechLanguage), "en")
        XCTAssertTrue(applied.isEmpty)

        XCTAssertSuccess(application.apply(.speechLanguage(.english)))
        XCTAssertTrue(applied.isEmpty)

        XCTAssertSuccess(application.apply(.speechLanguage(.auto)))
        XCTAssertSuccess(application.apply(.speechLanguage(.auto)))
        XCTAssertSuccess(application.apply(.speechLanguage(.japanese)))

        XCTAssertEqual(applied, [.auto, .japanese])
        XCTAssertEqual(application.values.speechLanguage, .japanese)
        XCTAssertEqual(firstDefaults.string(forKey: Settings.Key.speechLanguage), "ja")

        var restoredApplied: [TranscriptionLanguage] = []
        let restored = makeApplication(defaults: firstDefaults) { restoredApplied.append($0) }
        XCTAssertEqual(restored.values.speechLanguage, .japanese)
        XCTAssertTrue(restoredApplied.isEmpty)

        let unrelated = makeApplication(defaults: secondDefaults) { _ in }
        XCTAssertEqual(unrelated.values.speechLanguage, .english)
    }

    @MainActor
    func testMalformedStoredSpeechLanguageRepairsToEnglishWithoutEffect() {
        let defaults = makeDefaults()
        defaults.set("not-a-language", forKey: Settings.Key.speechLanguage)
        var applied: [TranscriptionLanguage] = []

        let application = makeApplication(defaults: defaults) { applied.append($0) }

        XCTAssertEqual(application.values.speechLanguage, .english)
        XCTAssertEqual(defaults.string(forKey: Settings.Key.speechLanguage), "en")
        XCTAssertTrue(applied.isEmpty)
    }

    @MainActor
    func testSettingsModelRoutesSpeechLanguageThroughSettingsApplication() {
        let defaults = makeDefaults()
        var applied: [TranscriptionLanguage] = []
        let application = makeApplication(defaults: defaults) { applied.append($0) }
        let model = SettingsModel(settingsApplication: application)

        XCTAssertEqual(model.speechLanguage, .english)
        XCTAssertTrue(applied.isEmpty)

        model.speechLanguage = .french
        model.speechLanguage = .french
        XCTAssertEqual(application.values.speechLanguage, .french)
        XCTAssertEqual(defaults.string(forKey: Settings.Key.speechLanguage), "fr")
        XCTAssertEqual(applied, [.french])

        XCTAssertSuccess(model.apply(.speechLanguage(.auto)))
        XCTAssertEqual(model.speechLanguage, .auto)
        XCTAssertEqual(application.values.speechLanguage, .auto)
        XCTAssertEqual(defaults.string(forKey: Settings.Key.speechLanguage), "auto")
        XCTAssertEqual(applied, [.french, .auto])
    }

    // MARK: - Helpers

    private func makeDefaults() -> UserDefaults {
        let name = "LocalFlow.TranscriptionLanguageTests.\(UUID().uuidString)"
        defaultsToRemove.append(name)
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @MainActor
    private func makeApplication(
        defaults: UserDefaults,
        applySpeechLanguage: @escaping (TranscriptionLanguage) -> Void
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
                applySpeechLanguage: applySpeechLanguage
            ),
            loginItem: .init(
                isEnabled: { false },
                setEnabled: { _ in }
            )
        )
    }

    private func XCTAssertSuccess(
        _ result: Result<Void, SettingsApplication.Failure>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        if case .failure(let error) = result {
            XCTFail("Expected success, got \(error)", file: file, line: line)
        }
    }
}

private actor LanguageRecordingEngine: SpeechEngine {
    private(set) var languages: [TranscriptionLanguage] = []
    private(set) var events: [String] = []

    func setVocabulary(_ terms: String) {}

    func setLanguage(_ language: TranscriptionLanguage) {
        languages.append(language)
        events.append("language: \(language.rawValue)")
    }

    func transcribe(samples: [Float], lowEnergy: Bool) async throws -> EngineTranscription {
        events.append("transcribe")
        return EngineTranscription(
            segments: [EngineSegment(text: "hello", start: 0, end: 1)],
            rawText: "hello",
            decodingFallbacks: 0,
            resultCount: 1
        )
    }
}

private actor LoadGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var resumed = false

    var isWaiting: Bool { continuation != nil }

    func wait() async {
        guard !resumed else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func resume() {
        resumed = true
        continuation?.resume()
        continuation = nil
    }
}
