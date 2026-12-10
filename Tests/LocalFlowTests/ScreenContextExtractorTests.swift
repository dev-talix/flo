import AppKit
import Foundation
import XCTest
@testable import LocalFlow

@MainActor
final class ScreenContextExtractorTests: XCTestCase {
    private static let turboModel = "openai_whisper-large-v3-v20240930_turbo"
    private let speech = [Float](repeating: 0.2, count: Int(AudioRecorder.sampleRate))

    private var defaultsToRemove: [String] = []

    override func tearDown() {
        for name in defaultsToRemove {
            UserDefaults.standard.removePersistentDomain(forName: name)
        }
        defaultsToRemove.removeAll()
        super.tearDown()
    }

    // MARK: - Pure Term Extraction

    func testExtractsIdentifiersAcronymsFilenamesAndProperNouns() {
        let terms = ScreenContextExtractor.extractTerms(
            windowTitle: "AudioRecorder.swift — LocalFlow — Cursor",
            fieldText: """
            The team met with Priya Sharma and Elena Rostova about WhisperKit.
            However, please update getUserProfile(audio_buffer: sample_rate) using gRPC, CoreML, JSON, and VAD.
            Check README.md and Package.swift for v1.13.0 or 500ms timings.
            """
        )

        XCTAssertTrue(terms.contains("AudioRecorder.swift"), "Expected filename, got \(terms)")
        XCTAssertTrue(terms.contains("LocalFlow"), "Expected PascalCase, got \(terms)")
        XCTAssertTrue(terms.contains("Priya Sharma"), "Expected proper-noun phrase, got \(terms)")
        XCTAssertTrue(terms.contains("Elena Rostova"), "Expected proper-noun phrase, got \(terms)")
        XCTAssertTrue(terms.contains("WhisperKit"), "Expected PascalCase, got \(terms)")
        XCTAssertTrue(terms.contains("getUserProfile"), "Expected camelCase, got \(terms)")
        XCTAssertTrue(terms.contains("audio_buffer"), "Expected snake_case, got \(terms)")
        XCTAssertTrue(terms.contains("sample_rate"), "Expected snake_case, got \(terms)")
        XCTAssertTrue(terms.contains("gRPC"), "Expected camelCase acronym, got \(terms)")
        XCTAssertTrue(terms.contains("CoreML"), "Expected PascalCase, got \(terms)")
        XCTAssertTrue(terms.contains("JSON"), "Expected ALL-CAPS acronym, got \(terms)")
        XCTAssertTrue(terms.contains("VAD"), "Expected ALL-CAPS acronym, got \(terms)")
        XCTAssertTrue(terms.contains("README.md"), "Expected filename, got \(terms)")
        XCTAssertTrue(terms.contains("Package.swift"), "Expected filename, got \(terms)")

        // Sentence-initial stopwords and numeric/version noise must be skipped.
        XCTAssertFalse(terms.contains("The"))
        XCTAssertFalse(terms.contains("However"))
        XCTAssertFalse(terms.contains("Check"))
        XCTAssertFalse(terms.contains("v1.13.0"))
        XCTAssertFalse(terms.contains("500ms"))
    }

    func testExtractsDottedMemberIdentifiersAndFilePaths() {
        let terms = ScreenContextExtractor.extractTerms(
            windowTitle: "Sources/LocalFlow/DictationSessionPipeline.swift",
            fieldText: "let res = ScreenContextExtractor.extractTerms(windowTitle: self.currentTitle)"
        )

        XCTAssertTrue(terms.contains("LocalFlow"))
        XCTAssertTrue(terms.contains("DictationSessionPipeline.swift"))
        XCTAssertTrue(terms.contains("ScreenContextExtractor"))
        XCTAssertTrue(terms.contains("extractTerms"))
        XCTAssertTrue(terms.contains("windowTitle"))
        XCTAssertTrue(terms.contains("currentTitle"))
        XCTAssertFalse(terms.contains("Sources"))
        XCTAssertFalse(terms.contains("self"))
    }

    func testFiltersSecretsTokensHashesJWTsURLsAndEmails() {
        let jwt = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U"
        let sha256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        let shortHex20 = "a1b2c3d4e5f60718293a"
        let b64WithPadding = "dGhpcyBpcyBhIHNlY3JldCB0b2tlbg=="
        let b64NoPadding = "c2VjcmV0X3Rva2VuX3ZhbHVl"
        let randomToken = "9xK2mP7qR4sT8vW1yZ3bC6dF"

        let fieldText = """
        OPENAI_KEY=sk-proj-abc123XYZ789secretvalue
        GH_TOKEN="ghp_1234567890abcdef1234567890abcdef1234"
        OAUTH=gho_abcdef1234567890abcdef1234567890abcd
        AWS_ACCESS_KEY=AKIAIOSFODNN7EXAMPLE
        Authorization: Bearer \(jwt)
        Authorization: Bearer shortCamelSecret
        password=CorrectHorseBattery
        hash=\(sha256)
        commit=\(shortHex20)
        blob=\(b64WithPadding)
        raw=\(b64NoPadding)
        opaque=\(randomToken)
        uuid=550e8400-e29b-41d4-a716-446655440000
        mailto:alice.smith+dev@example.com bob@talix.app
        https://api.example.com/v1/callback?code=SecretCode123
        Keep WhisperEngine and AudioRecorder.swift visible.
        """

        let terms = ScreenContextExtractor.extractTerms(
            windowTitle: "Secrets check — priya@company.io",
            fieldText: fieldText
        )

        XCTAssertTrue(terms.contains("WhisperEngine"))
        XCTAssertTrue(terms.contains("AudioRecorder.swift"))

        let forbiddenFragments = [
            "sk-proj", "ghp_", "gho_", "AKIA", "eyJhbG", "dozjg",
            "shortCamelSecret", "CorrectHorseBattery",
            "e3b0c442", "a1b2c3d4", "dGhpcy", "c2VjcmV0", "9xK2mP7",
            "550e8400", "alice.smith", "example.com", "talix.app",
            "priya@", "company.io", "SecretCode123", "Bearer", "Authorization"
        ]
        for term in terms {
            for forbidden in forbiddenFragments {
                XCTAssertFalse(
                    term.localizedCaseInsensitiveContains(forbidden),
                    "Secret or sensitive fragment '\(forbidden)' leaked via extracted term '\(term)'"
                )
            }
        }
    }

    func testDeduplicatesCaseInsensitivelyAgainstSelfAndExistingVocabularyAndCapsAtLimit() {
        let repeated = """
        WhisperEngine whisperEngine WHISPERENGINE AudioRecorder.swift audiorecorder.swift
        LocalFlow Talix ParakeetEngine DictationSessionPipeline TextInjector
        AppDelegate SettingsWindow HotkeyManager WaveformOverlay VoiceFormatter
        TranscriptCleaner OllamaCleaner CommandMode DictationDelivery
        PersonalVoiceStore DiagnosticsArchive AudioDevices CancelKeyMonitor
        EventTapThread NativeAudioRecording StartupModelSequence
        """
        let terms = ScreenContextExtractor.extractTerms(
            windowTitle: "WhisperEngine — LocalFlow",
            fieldText: repeated,
            existingVocabulary: "localflow, Talix\nparakeetengine",
            limit: 16
        )

        XCTAssertEqual(terms.count, 16)
        // Existing vocabulary excluded case-insensitively
        XCTAssertFalse(terms.contains(where: { $0.caseInsensitiveCompare("LocalFlow") == .orderedSame }))
        XCTAssertFalse(terms.contains(where: { $0.caseInsensitiveCompare("Talix") == .orderedSame }))
        XCTAssertFalse(terms.contains(where: { $0.caseInsensitiveCompare("ParakeetEngine") == .orderedSame }))
        // Self-deduplicated keeping first casing
        let whisperMatches = terms.filter { $0.caseInsensitiveCompare("WhisperEngine") == .orderedSame }
        XCTAssertEqual(whisperMatches, ["WhisperEngine"])
        let uniqueLower = Set(terms.map { $0.lowercased() })
        XCTAssertEqual(uniqueLower.count, terms.count)

        // Custom limit respected
        let capped = ScreenContextExtractor.extractTerms(
            windowTitle: "AudioRecorder.swift",
            fieldText: repeated,
            existingVocabulary: "",
            limit: 3
        )
        XCTAssertEqual(capped.count, 3)
        XCTAssertEqual(capped.first, "AudioRecorder.swift")
    }

    // MARK: - Live Accessibility Capture & Safety Guards

    func testCaptureReturnsEmptyWhenSecureInputEnabledWithoutReadingAX() {
        let terms = ScreenContextExtractor.captureTerms(
            existingVocabulary: "",
            isSecureInputEnabled: { true },
            isAwaitingPasteboardRead: { false },
            focusedApplication: {
                XCTFail("Must not query focusedApplication when Secure Input is active")
                return nil
            },
            readAttribute: { _, _ in
                XCTFail("Must not read AX attributes when Secure Input is active")
                return (.failure, nil)
            }
        )
        XCTAssertEqual(terms, [])
    }

    func testCaptureReturnsEmptyWhenAwaitingPasteboardReadWithoutReadingAX() {
        let terms = ScreenContextExtractor.captureTerms(
            existingVocabulary: "",
            isSecureInputEnabled: { false },
            isAwaitingPasteboardRead: { true },
            focusedApplication: {
                XCTFail("Must not query focusedApplication while awaiting pasteboard read")
                return nil
            },
            readAttribute: { _, _ in
                XCTFail("Must not read AX attributes while awaiting pasteboard read")
                return (.failure, nil)
            }
        )
        XCTAssertEqual(terms, [])
    }

    func testCaptureReturnsEmptyForAXSecureTextFieldWithoutReadingValueOrWindowTitle() {
        let app = AXUIElementCreateApplication(200)
        let field = AXUIElementCreateApplication(201)
        let window = AXUIElementCreateApplication(202)
        var readAttributes: [String] = []

        let terms = ScreenContextExtractor.captureTerms(
            existingVocabulary: "",
            isSecureInputEnabled: { false },
            isAwaitingPasteboardRead: { false },
            focusedApplication: { app },
            readAttribute: { element, attribute in
                let name = attribute as String
                readAttributes.append(name)
                if CFEqual(element, app) {
                    if name == kAXFocusedUIElementAttribute { return (.success, field) }
                    if name == kAXFocusedWindowAttribute {
                        XCTFail("Must not read focused window when focused element is AXSecureTextField")
                        return (.success, window)
                    }
                }
                if CFEqual(element, field) {
                    if name == kAXSubroleAttribute { return (.success, kAXSecureTextFieldSubrole as CFString) }
                    XCTFail("Must not read \(name) from AXSecureTextField")
                }
                return (.attributeUnsupported, nil)
            }
        )

        XCTAssertEqual(terms, [])
        XCTAssertEqual(readAttributes, [kAXFocusedUIElementAttribute, kAXSubroleAttribute])
    }

    func testCaptureReadsWindowTitleAndBoundedSliceAroundSelectedRange() {
        let app = AXUIElementCreateApplication(210)
        let field = AXUIElementCreateApplication(211)
        let window = AXUIElementCreateApplication(212)

        let earlyFiller = String(repeating: "earlyword ", count: 80) // 800 chars
        let cursorRegion = " update ScreenContextExtractor and audio_buffer here "
        let lateFiller = String(repeating: "lateword ", count: 80) // 720 chars
        let fullText = "EarlyIgnoredType " + earlyFiller + cursorRegion + lateFiller + " LateIgnoredType"
        let cursorLocation = (fullText as NSString).range(of: "ScreenContextExtractor").location
        var selectedRange = CFRange(location: cursorLocation, length: 0)

        let terms = ScreenContextExtractor.captureTerms(
            existingVocabulary: "",
            isSecureInputEnabled: { false },
            isAwaitingPasteboardRead: { false },
            focusedApplication: { app },
            readAttribute: { element, attribute in
                switch (CFEqual(element, app), CFEqual(element, window), CFEqual(element, field), attribute as String) {
                case (true, _, _, kAXFocusedUIElementAttribute): return (.success, field)
                case (true, _, _, kAXFocusedWindowAttribute): return (.success, window)
                case (_, true, _, kAXTitleAttribute): return (.success, "AudioRecorder.swift — LocalFlow" as CFString)
                case (_, _, true, kAXSubroleAttribute): return (.noValue, nil)
                case (_, _, true, kAXSelectedTextAttribute): return (.success, "WhisperEngine" as CFString)
                case (_, _, true, kAXSelectedTextRangeAttribute): return (.success, AXValueCreate(.cfRange, &selectedRange))
                case (_, _, true, kAXValueAttribute): return (.success, fullText as CFString)
                default: return (.attributeUnsupported, nil)
                }
            }
        )

        XCTAssertTrue(terms.contains("AudioRecorder.swift"))
        XCTAssertTrue(terms.contains("LocalFlow"))
        XCTAssertTrue(terms.contains("WhisperEngine"))
        XCTAssertTrue(terms.contains("ScreenContextExtractor"))
        XCTAssertTrue(terms.contains("audio_buffer"))
        // Far outside the 500-char slice around cursor
        XCTAssertFalse(terms.contains("EarlyIgnoredType"))
        XCTAssertFalse(terms.contains("LateIgnoredType"))
    }

    func testBoundedSliceWithoutRangeUsesPrefixAndSuffixAndDropsCutTokens() {
        let middle = String(repeating: "filler ", count: 120) // 840 chars
        let text = "PrefixIdentifier " + middle + " SuffixIdentifier"
        let slice = ScreenContextExtractor.boundedSlice(of: text, around: nil, maxLength: 500)

        XCTAssertTrue(slice.contains("PrefixIdentifier"))
        XCTAssertTrue(slice.contains("SuffixIdentifier"))
        XCTAssertLessThanOrEqual(slice.count, 502)
    }

    // MARK: - Settings Persistence & Routing

    func testScreenContextBiasingDefaultsOffAndPersistsThroughSettingsApplicationAndModel() {
        let defaults = makeDefaults()
        let application = makeApplication(defaults: defaults)
        let model = SettingsModel(settingsApplication: application)

        XCTAssertFalse(application.values.screenContextBiasing)
        XCTAssertFalse(model.screenContextBiasing)
        XCTAssertEqual(defaults.object(forKey: Settings.Key.screenContextBiasing) as? Bool, false)

        model.screenContextBiasing = true

        XCTAssertTrue(application.values.screenContextBiasing)
        XCTAssertEqual(defaults.object(forKey: Settings.Key.screenContextBiasing) as? Bool, true)

        let restored = makeApplication(defaults: defaults)
        XCTAssertTrue(restored.values.screenContextBiasing)
        XCTAssertTrue(SettingsModel(settingsApplication: restored).screenContextBiasing)

        let fresh = makeApplication(defaults: makeDefaults())
        XCTAssertFalse(fresh.values.screenContextBiasing)

        restored.apply(.screenContextBiasing(false))
        XCTAssertFalse(makeApplication(defaults: defaults).values.screenContextBiasing)
        XCTAssertEqual(defaults.object(forKey: Settings.Key.screenContextBiasing) as? Bool, false)
    }

    // MARK: - Pipeline, Transcriber & WhisperEngine Token Merging

    func testPipelineForwardsContextVocabularyIntoTranscriptionRequestExtraVocabulary() async {
        var receivedRequests: [DictationTranscriptionRequest] = []
        var outcomes: [DictationSessionOutcome] = []

        let pipeline = DictationSessionPipeline(
            transcribe: { request in
                receivedRequests.append(request)
                return "hello"
            },
            cleanup: { TranscriptCleanupResult(text: $0.text, succeeded: true) },
            onOutcome: { outcomes.append($0) }
        )

        let contextWithBias = DictationSessionContext(
            cleanupEnabled: false,
            styleProfile: .general,
            corrections: [],
            snippets: [],
            contextVocabulary: "AudioRecorder.swift, ScreenContextExtractor"
        )
        pipeline.begin(generation: 1, context: contextWithBias)
        pipeline.processIncrementalChunk(generation: 1, samples: speech, pauseSecondsAfterChunk: 0.2)
        await settleAsyncWork()
        pipeline.release(generation: 1, fullSamples: speech + speech, tailSamples: speech)
        await waitForOutcomeCount(1, in: { outcomes.count })

        XCTAssertEqual(receivedRequests.map(\.segment), [.incrementalChunk(index: 0), .releaseTail])
        XCTAssertEqual(receivedRequests.map(\.extraVocabulary), [
            "AudioRecorder.swift, ScreenContextExtractor",
            "AudioRecorder.swift, ScreenContextExtractor"
        ])

        // Empty contextVocabulary leaves extraVocabulary nil.
        let contextWithoutBias = DictationSessionContext(
            cleanupEnabled: false,
            styleProfile: .general,
            corrections: [],
            snippets: []
        )
        pipeline.begin(generation: 2, context: contextWithoutBias)
        pipeline.release(generation: 2, fullSamples: speech)
        await waitForOutcomeCount(2, in: { outcomes.count })

        XCTAssertEqual(receivedRequests.last?.generation, 2)
        XCTAssertNil(receivedRequests.last?.extraVocabulary)
    }

    func testTranscriberForwardsExtraVocabularyToSpeechEngine() async throws {
        let engine = RecordingVocabularyEngine()
        let transcriber = Transcriber(modelLoader: { _, _ in engine })
        try await transcriber.load(model: TranscriptionModel.defaultID)

        let request = DictationTranscriptionRequest(
            generation: 1,
            segment: .fullUtterance,
            samples: speech,
            lowEnergy: false,
            extraVocabulary: "AudioRecorder.swift, WhisperEngine"
        )
        let first = try await transcriber.transcribe(request)
        let second = try await transcriber.transcribe(samples: speech)

        XCTAssertEqual(first, "ok")
        XCTAssertEqual(second, "ok")
        let recorded = await engine.receivedExtraVocabularies
        XCTAssertEqual(recorded, ["AudioRecorder.swift, WhisperEngine", nil])
    }

    func testWhisperMergedPromptTokensCombinesCapsAt96AndDoesNotMutateSavedTokens() {
        let saved = [10, 11, 12]
        var encodedPrompts: [String] = []
        let merged = WhisperEngine.mergedPromptTokens(
            savedTokens: saved,
            extraVocabulary: "AudioRecorder.swift, WhisperEngine",
            encode: { prompt in
                encodedPrompts.append(prompt)
                return [20, 21, 22]
            }
        )
        XCTAssertEqual(merged, [10, 11, 12, 20, 21, 22])
        XCTAssertEqual(saved, [10, 11, 12])
        XCTAssertEqual(encodedPrompts, [" Context: AudioRecorder.swift, WhisperEngine."])

        // No extra vocabulary returns saved tokens without encoding.
        var encodeCalled = false
        let unchanged = WhisperEngine.mergedPromptTokens(
            savedTokens: saved,
            extraVocabulary: "   ",
            encode: { _ in encodeCalled = true; return [99] }
        )
        XCTAssertEqual(unchanged, saved)
        XCTAssertFalse(encodeCalled)

        // No saved vocabulary encodes extra vocabulary as Glossary prompt.
        var soloPrompts: [String] = []
        let solo = WhisperEngine.mergedPromptTokens(
            savedTokens: nil,
            extraVocabulary: "ScreenContextExtractor",
            encode: { prompt in
                soloPrompts.append(prompt)
                return [1, 2, 3]
            }
        )
        XCTAssertEqual(solo, [1, 2, 3])
        XCTAssertEqual(soloPrompts, [" Glossary: ScreenContextExtractor."])

        // Total token budget capped at 96 tokens.
        let ninetySaved = Array(0..<90)
        let capped = WhisperEngine.mergedPromptTokens(
            savedTokens: ninetySaved,
            extraVocabulary: "extra",
            encode: { _ in Array(100..<120) }
        )
        XCTAssertEqual(capped?.count, 96)
        XCTAssertEqual(capped, Array(0..<90) + Array(100..<106))

        // Saved vocabulary already at 96 skips encoding extra vocabulary.
        var overflowEncodeCalled = false
        let fullSaved = Array(0..<96)
        let atCap = WhisperEngine.mergedPromptTokens(
            savedTokens: fullSaved,
            extraVocabulary: "extra",
            encode: { _ in overflowEncodeCalled = true; return [999] }
        )
        XCTAssertEqual(atCap, fullSaved)
        XCTAssertFalse(overflowEncodeCalled)
    }

    // MARK: - Helpers

    private func makeDefaults() -> UserDefaults {
        let name = "LocalFlow.ScreenContextExtractorTests.\(UUID().uuidString)"
        defaultsToRemove.append(name)
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private func makeApplication(defaults: UserDefaults) -> SettingsApplication {
        SettingsApplication(
            defaults: defaults,
            supportedWhisperModels: [Self.turboModel],
            defaultWhisperModel: Self.turboModel,
            effects: .init(
                applyHotkey: { _ in },
                reloadWhisperModel: { _ in },
                selectMicrophone: { _ in },
                applyAutomaticUpdates: { _ in }
            ),
            loginItem: .init(isEnabled: { false }, setEnabled: { _ in })
        )
    }

    private func settleAsyncWork() async {
        for _ in 0..<20 { await Task.yield() }
    }

    private func waitForOutcomeCount(_ expected: Int, in count: () -> Int) async {
        for _ in 0..<200 {
            if count() >= expected { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("Timed out waiting for \(expected) outcomes (got \(count()))")
    }
}

private actor RecordingVocabularyEngine: SpeechEngine {
    private(set) var receivedExtraVocabularies: [String?] = []

    func setVocabulary(_ terms: String) async {}

    func transcribe(samples: [Float], lowEnergy: Bool) async throws -> EngineTranscription {
        try await transcribe(samples: samples, lowEnergy: lowEnergy, purpose: .authoritative, extraVocabulary: nil)
    }

    func transcribe(
        samples: [Float],
        lowEnergy: Bool,
        purpose: TranscriptionPurpose,
        extraVocabulary: String?
    ) async throws -> EngineTranscription {
        receivedExtraVocabularies.append(extraVocabulary)
        return EngineTranscription(
            segments: [.init(text: "ok", start: 0, end: 1)],
            rawText: "ok",
            decodingFallbacks: 0,
            resultCount: 1
        )
    }
}
