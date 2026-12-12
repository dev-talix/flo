import Foundation
import XCTest
@testable import LocalFlow

@MainActor
final class RepolishLastDictationTests: XCTestCase {
    private var defaultsToRemove: [String] = []

    override func tearDown() {
        for name in defaultsToRemove {
            UserDefaults.standard.removePersistentDomain(forName: name)
        }
        defaultsToRemove.removeAll()
        super.tearDown()
    }

    func testSuccessfulPolishReturnsPolishedTextWithModelAndStyleProfile() async {
        let apple = StubAppleBackend(isAvailable: false)
        let ollama = StubOllamaBackend()
        ollama.cleanupResult = .success(.init(text: "Ship the release tomorrow.", finishReason: .complete))
        let policy = LocalTextModelPolicy(apple: apple, ollama: ollama)

        let outcome = await RepolishLastDictation.polish(
            "um ship the release tomorrow",
            model: "s1-mini",
            profile: .email,
            policy: policy
        )

        XCTAssertEqual(outcome, .polished("Ship the release tomorrow."))
        XCTAssertEqual(ollama.requests.count, 1)
        XCTAssertEqual(ollama.requests.first?.text, "um ship the release tomorrow")
        XCTAssertEqual(ollama.requests.first?.model, "s1-mini")
        XCTAssertEqual(ollama.requests.first?.profile, .email)
    }

    func testFailedOrFallbackCleanupPreservesOriginalAndReportsUnavailability() async {
        let apple = StubAppleBackend(isAvailable: false)
        let ollama = StubOllamaBackend()
        ollama.cleanupResult = .failure(URLError(.cannotConnectToHost))
        let policy = LocalTextModelPolicy(apple: apple, ollama: ollama)

        let original = "uh let us meet tuesday"
        let outcome = await RepolishLastDictation.polish(
            original,
            model: "s1-mini",
            profile: .workChat,
            policy: policy
        )

        guard case .unavailable(let preserved, let issue) = outcome else {
            return XCTFail("Expected unavailable outcome, got \(outcome)")
        }
        XCTAssertEqual(preserved, original)
        XCTAssertEqual(issue.summary, RepolishLastDictation.unavailableSummary)
        XCTAssertTrue(issue.details.contains("Apple Intelligence"))
        XCTAssertTrue(issue.details.contains("Ollama"))
    }

    func testThrownErrorAndEmptyOutputPreserveOriginalWithoutCrashing() async {
        enum SampleError: Error, LocalizedError {
            case failed
            var errorDescription: String? { "connection reset" }
        }

        let original = "raw dictation text"
        let thrownOutcome = await RepolishLastDictation.polish(original, model: "s1-mini") { _, _, _ in
            throw SampleError.failed
        }
        guard case .unavailable(let preservedFromError, let errorIssue) = thrownOutcome else {
            return XCTFail("Expected unavailable outcome on error")
        }
        XCTAssertEqual(preservedFromError, original)
        XCTAssertTrue(errorIssue.details.contains("connection reset"))

        let blankOutcome = await RepolishLastDictation.polish(original, model: "s1-mini") { _, _, _ in
            TranscriptCleanupResult(text: "   \n ", succeeded: true)
        }
        guard case .unavailable(let preservedFromBlank, _) = blankOutcome else {
            return XCTFail("Expected unavailable outcome on empty polished output")
        }
        XCTAssertEqual(preservedFromBlank, original)

        let emptyInputOutcome = await RepolishLastDictation.polish("   ", model: "s1-mini") { _, _, _ in
            XCTFail("Backend must not be called for empty input")
            return TranscriptCleanupResult(text: "", succeeded: false)
        }
        guard case .unavailable(let preservedEmpty, let emptyIssue) = emptyInputOutcome else {
            return XCTFail("Expected unavailable outcome on empty input")
        }
        XCTAssertEqual(preservedEmpty, "   ")
        XCTAssertEqual(emptyIssue.summary, "Nothing to polish")
    }

    func testSettingsModelRepolishCopiesPolishedTextUpdatesRecentAndRecordsHistory() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = DictationHistoryWriter(
            folder: root.appendingPathComponent("History"),
            queue: DispatchQueue(label: "RepolishLastDictationTests.success")
        )
        let apple = StubAppleBackend(isAvailable: true)
        apple.cleanupResult = .success(.init(text: "Please review the PR.", finishReason: .complete))
        let policy = LocalTextModelPolicy(apple: apple, ollama: StubOllamaBackend())
        var copied: [String] = []
        let model = makeSettingsModel(
            historyWriter: writer,
            textModelPolicy: policy,
            copyToPasteboard: { copied.append($0) }
        )
        let dictation = RecentDictation(text: "um please review the pr", styleProfile: .email)
        model.recentDictations = [dictation]

        let outcome = await model.repolish(dictation)

        XCTAssertEqual(outcome, .polished("Please review the PR."))
        XCTAssertEqual(copied, ["Please review the PR."])
        XCTAssertNil(model.lastIssue)
        XCTAssertFalse(model.isRepolishing)
        XCTAssertEqual(model.repolishStatusMessage, "Polished text copied to clipboard.")
        XCTAssertEqual(model.recentDictations.map(\.text), [
            "Please review the PR.",
            "um please review the pr",
        ])
        XCTAssertEqual(model.recentDictations.first?.styleProfile, .email)
        XCTAssertEqual(apple.profiles, [.email])

        let saved = await writer.search(query: "review")
        XCTAssertEqual(saved.map(\.text), ["Please review the PR."])
    }

    func testSettingsModelRepolishUnchangedTextCopiesWithoutDuplicatingRecent() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = DictationHistoryWriter(
            folder: root.appendingPathComponent("History"),
            queue: DispatchQueue(label: "RepolishLastDictationTests.unchanged")
        )
        let apple = StubAppleBackend(isAvailable: true)
        apple.cleanupResult = .success(.init(text: "Already clean.", finishReason: .complete))
        let policy = LocalTextModelPolicy(apple: apple, ollama: StubOllamaBackend())
        var copied: [String] = []
        let model = makeSettingsModel(
            historyWriter: writer,
            textModelPolicy: policy,
            copyToPasteboard: { copied.append($0) }
        )
        let dictation = RecentDictation(text: "Already clean.", styleProfile: .general)
        model.recentDictations = [dictation]

        let outcome = await model.repolish(dictation)

        XCTAssertEqual(outcome, .polished("Already clean."))
        XCTAssertEqual(copied, ["Already clean."])
        XCTAssertEqual(model.recentDictations.map(\.text), ["Already clean."])
        XCTAssertEqual(model.repolishStatusMessage, "Already clean — copied to clipboard.")
    }

    func testSettingsModelRepolishFailureDoesNotOverwriteClipboardAndReportsIssue() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = DictationHistoryWriter(
            folder: root.appendingPathComponent("History"),
            queue: DispatchQueue(label: "RepolishLastDictationTests.failure")
        )
        let apple = StubAppleBackend(isAvailable: false)
        let ollama = StubOllamaBackend()
        ollama.cleanupResult = .failure(URLError(.cannotConnectToHost))
        let policy = LocalTextModelPolicy(apple: apple, ollama: ollama)
        var copied: [String] = []
        let model = makeSettingsModel(
            historyWriter: writer,
            textModelPolicy: policy,
            copyToPasteboard: { copied.append($0) }
        )
        let dictation = RecentDictation(text: "raw dictation", styleProfile: .code)
        model.recentDictations = [dictation]

        let outcome = await model.repolish(dictation)

        guard case .unavailable(let original, let issue) = outcome else {
            return XCTFail("Expected unavailable outcome")
        }
        XCTAssertEqual(original, "raw dictation")
        XCTAssertTrue(copied.isEmpty, "Failed re-polish must never overwrite the clipboard")
        XCTAssertEqual(model.recentDictations.map(\.text), ["raw dictation"])
        XCTAssertEqual(model.lastIssue?.summary, issue.summary)
        XCTAssertNil(model.repolishStatusMessage)
        XCTAssertFalse(model.isRepolishing)
    }

    func testDictationDeliveryForwardsCapturedStyleProfileToRecordStyledTranscript() async {
        var recorded: [(text: String, profile: AppStyleProfile)] = []
        let delivery = DictationDelivery(
            transcribe: { _ in "check the logs" },
            cleanup: { .init(text: $0.text, succeeded: true) },
            inject: { _, _, _, ready, completion in ready(); completion() },
            recordStyledTranscript: { text, profile in recorded.append((text, profile)) },
            onOutcome: { _, _ in },
            onCancelled: { _ in },
            onCommandCancelled: { _ in },
            onProcessingCountChange: { _ in }
        )
        let generation = delivery.begin(.init(
            context: .init(cleanupEnabled: false, styleProfile: .code, corrections: [], snippets: [])
        ))
        delivery.release(generation: generation, samples: Array(repeating: 0.2, count: 16_000))
        for _ in 0..<200 where recorded.isEmpty {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(recorded.count, 1)
        XCTAssertEqual(recorded.first?.text, "check the logs")
        XCTAssertEqual(recorded.first?.profile, .code)

        let command = delivery.beginCommand()
        delivery.completeCommand(command, with: .inject("edited result"))
        XCTAssertEqual(recorded.count, 2)
        XCTAssertEqual(recorded.last?.text, "edited result")
        XCTAssertEqual(recorded.last?.profile, .general)
    }

    private func makeSettingsModel(
        historyWriter: DictationHistoryWriter,
        textModelPolicy: LocalTextModelPolicy,
        copyToPasteboard: @escaping @MainActor (String) -> Void
    ) -> SettingsModel {
        let name = "LocalFlow.RepolishLastDictationTests.\(UUID().uuidString)"
        defaultsToRemove.append(name)
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        let application = SettingsApplication(
            defaults: defaults,
            supportedWhisperModels: ["test-model"],
            defaultWhisperModel: "test-model",
            effects: .init(
                applyHotkey: { _ in },
                reloadWhisperModel: { _ in },
                selectMicrophone: { _ in },
                applyAutomaticUpdates: { _ in }
            ),
            loginItem: .init(isEnabled: { false }, setEnabled: { _ in })
        )
        return SettingsModel(
            settingsApplication: application,
            historyWriter: historyWriter,
            textModelPolicy: textModelPolicy,
            copyToPasteboard: copyToPasteboard
        )
    }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RepolishLastDictationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }
}

@MainActor
private final class StubAppleBackend: AppleTextModelBackend {
    var isAvailable: Bool
    var cleanupResult: Result<TextModelGeneration, Error> = .success(.init(text: "", finishReason: .complete))
    private(set) var profiles: [AppStyleProfile] = []

    init(isAvailable: Bool) {
        self.isAvailable = isAvailable
    }

    func cleanup(_ text: String, profile: AppStyleProfile) async throws -> TextModelGeneration {
        profiles.append(profile)
        return try cleanupResult.get()
    }

    func command(system: String, prompt: String) async throws -> TextModelGeneration {
        .init(text: prompt, finishReason: .complete)
    }

    func prewarm() {}
}

@MainActor
private final class StubOllamaBackend: OllamaTextModelBackend {
    struct Request {
        let text: String
        let model: String
        let profile: AppStyleProfile
    }

    var cleanupResult: Result<TextModelGeneration, Error> = .failure(URLError(.cannotConnectToHost))
    var installedModelsList: [String] = ["s1-mini"]
    private(set) var requests: [Request] = []

    func cleanup(
        _ text: String,
        model: String,
        profile: AppStyleProfile
    ) async throws -> TextModelGeneration {
        requests.append(.init(text: text, model: model, profile: profile))
        return try cleanupResult.get()
    }

    func command(
        system: String,
        prompt: String,
        model: String,
        reasoning: ReasoningLevel
    ) async throws -> TextModelGeneration {
        .init(text: prompt, finishReason: .complete)
    }

    func prewarm(model: String) async {}

    func installedModels() async throws -> [String] {
        installedModelsList
    }
}
