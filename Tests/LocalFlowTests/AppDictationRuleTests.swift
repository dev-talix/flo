import Foundation
import XCTest
@testable import LocalFlow

final class AppDictationRuleTests: XCTestCase {
    private var defaultsSuitesToRemove: [String] = []

    override func tearDown() {
        for name in defaultsSuitesToRemove {
            UserDefaults.standard.removePersistentDomain(forName: name)
        }
        defaultsSuitesToRemove.removeAll()
        super.tearDown()
    }

    // MARK: - Resolution

    func testResolveWithNoRulesMatchesGlobalDefaultsAndAutomaticProfile() {
        let mail = AppDictationRule.resolve(
            forBundleID: "com.apple.mail",
            defaultCleanup: true,
            defaultLiteralFormatting: false,
            rules: []
        )
        XCTAssertEqual(mail, ResolvedDictationStyle(
            cleanupEnabled: true,
            literalFormatting: false,
            styleProfile: .email,
            customPrompt: nil
        ))

        let unknown = AppDictationRule.resolve(
            forBundleID: "com.example.unknown",
            defaultCleanup: false,
            defaultLiteralFormatting: true,
            rules: []
        )
        XCTAssertEqual(unknown, ResolvedDictationStyle(
            cleanupEnabled: false,
            literalFormatting: true,
            styleProfile: .general,
            customPrompt: nil
        ))

        let missingBundle = AppDictationRule.resolve(
            forBundleID: nil,
            defaultCleanup: true,
            defaultLiteralFormatting: true,
            rules: [
                AppDictationRule(
                    appName: "Terminal",
                    bundleIDPrefix: "com.apple.Terminal",
                    cleanupMode: .fast,
                    literalFormatting: .disabled
                )
            ]
        )
        XCTAssertEqual(missingBundle, ResolvedDictationStyle(
            cleanupEnabled: true,
            literalFormatting: true,
            styleProfile: .general,
            customPrompt: nil
        ))
    }

    func testResolveMatchesExactBundleIDCaseInsensitively() {
        let rule = AppDictationRule(
            appName: "Terminal",
            bundleIDPrefix: "  COM.APPLE.TERMINAL  ",
            cleanupMode: .fast,
            literalFormatting: .enabled,
            styleProfile: .code,
            customPrompt: "  Keep shell flags verbatim.  "
        )

        let resolved = AppDictationRule.resolve(
            forBundleID: "com.apple.Terminal",
            defaultCleanup: true,
            defaultLiteralFormatting: false,
            rules: [rule]
        )

        XCTAssertEqual(resolved, ResolvedDictationStyle(
            cleanupEnabled: false,
            literalFormatting: true,
            styleProfile: .code,
            customPrompt: "Keep shell flags verbatim."
        ))
    }

    func testResolveMatchesDotSeparatedPrefixWithoutMatchingSiblingPrefixes() {
        let rule = AppDictationRule(
            appName: "JetBrains",
            bundleIDPrefix: "com.jetbrains",
            cleanupMode: .fast,
            literalFormatting: .enabled
        )

        let matched = AppDictationRule.resolve(
            forBundleID: "com.jetbrains.intellij",
            defaultCleanup: true,
            defaultLiteralFormatting: false,
            rules: [rule]
        )
        XCTAssertFalse(matched.cleanupEnabled)
        XCTAssertTrue(matched.literalFormatting)
        XCTAssertEqual(matched.styleProfile, .code)

        // Trailing dots on the saved prefix normalize cleanly.
        let trailingDotRule = AppDictationRule(
            appName: "JetBrains",
            bundleIDPrefix: "com.jetbrains.",
            cleanupMode: .fast
        )
        let trailingDotMatched = AppDictationRule.resolve(
            forBundleID: "com.jetbrains.pycharm",
            defaultCleanup: true,
            defaultLiteralFormatting: false,
            rules: [trailingDotRule]
        )
        XCTAssertFalse(trailingDotMatched.cleanupEnabled)

        // A sibling bundle ID sharing characters without a dot boundary must not match.
        let sibling = AppDictationRule.resolve(
            forBundleID: "com.jetbrainsclone.app",
            defaultCleanup: true,
            defaultLiteralFormatting: false,
            rules: [rule]
        )
        XCTAssertTrue(sibling.cleanupEnabled)
        XCTAssertFalse(sibling.literalFormatting)
    }

    func testResolvePrefersLongestMatchingPrefixOverBroaderRule() {
        let broad = AppDictationRule(
            appName: "Apple",
            bundleIDPrefix: "com.apple",
            cleanupMode: .polished,
            literalFormatting: .disabled,
            styleProfile: .email,
            customPrompt: "Broad Apple note."
        )
        let exact = AppDictationRule(
            appName: "Terminal",
            bundleIDPrefix: "com.apple.Terminal",
            cleanupMode: .fast,
            literalFormatting: .enabled,
            styleProfile: .code,
            customPrompt: "Terminal note."
        )

        // Order of rules must not matter: exact/longer prefix always wins.
        for ordering in [[broad, exact], [exact, broad]] {
            let terminal = AppDictationRule.resolve(
                forBundleID: "com.apple.Terminal",
                defaultCleanup: true,
                defaultLiteralFormatting: false,
                rules: ordering
            )
            XCTAssertEqual(terminal, ResolvedDictationStyle(
                cleanupEnabled: false,
                literalFormatting: true,
                styleProfile: .code,
                customPrompt: "Terminal note."
            ))

            let mail = AppDictationRule.resolve(
                forBundleID: "com.apple.mail",
                defaultCleanup: false,
                defaultLiteralFormatting: true,
                rules: ordering
            )
            XCTAssertEqual(mail, ResolvedDictationStyle(
                cleanupEnabled: true,
                literalFormatting: false,
                styleProfile: .email,
                customPrompt: "Broad Apple note."
            ))
        }
    }

    func testResolveIgnoresBlankOrPunctuationOnlyPrefixes() {
        let invalid = [
            AppDictationRule(appName: "Blank", bundleIDPrefix: "   ", cleanupMode: .fast),
            AppDictationRule(appName: "Dots", bundleIDPrefix: "...", cleanupMode: .fast),
        ]

        let resolved = AppDictationRule.resolve(
            forBundleID: "com.apple.mail",
            defaultCleanup: true,
            defaultLiteralFormatting: false,
            rules: invalid
        )

        XCTAssertEqual(resolved, ResolvedDictationStyle(
            cleanupEnabled: true,
            literalFormatting: false,
            styleProfile: .email,
            customPrompt: nil
        ))
    }

    func testResolveHandlesEveryOverrideAxisIndependently() {
        // Cleanup: .inherit, .fast, .polished
        let inheritRule = AppDictationRule(
            appName: "Notes",
            bundleIDPrefix: "com.apple.Notes",
            cleanupMode: .inherit,
            literalFormatting: .inherit,
            styleProfile: nil,
            customPrompt: "   \n  "
        )
        let inherited = AppDictationRule.resolve(
            forBundleID: "com.apple.Notes",
            defaultCleanup: false,
            defaultLiteralFormatting: true,
            rules: [inheritRule]
        )
        XCTAssertFalse(inherited.cleanupEnabled)
        XCTAssertTrue(inherited.literalFormatting)
        XCTAssertEqual(inherited.styleProfile, .general)
        XCTAssertNil(inherited.customPrompt)

        let polishedSlack = AppDictationRule(
            appName: "Slack",
            bundleIDPrefix: "com.tinyspeck.slackmacgap",
            cleanupMode: .polished,
            literalFormatting: .disabled,
            styleProfile: .email,
            customPrompt: "Use concise bullet points."
        )
        let slack = AppDictationRule.resolve(
            forBundleID: "com.tinyspeck.slackmacgap",
            defaultCleanup: false,
            defaultLiteralFormatting: true,
            rules: [polishedSlack]
        )
        XCTAssertTrue(slack.cleanupEnabled)
        XCTAssertFalse(slack.literalFormatting)
        XCTAssertEqual(slack.styleProfile, .email)
        XCTAssertEqual(slack.customPrompt, "Use concise bullet points.")

        // Nil styleProfile still uses automatic detection for known apps.
        let autoStyleTerminal = AppDictationRule(
            appName: "VS Code",
            bundleIDPrefix: "com.microsoft.VSCode",
            cleanupMode: .fast,
            literalFormatting: .enabled,
            styleProfile: nil,
            customPrompt: ""
        )
        let vscode = AppDictationRule.resolve(
            forBundleID: "com.microsoft.VSCode",
            defaultCleanup: true,
            defaultLiteralFormatting: false,
            rules: [autoStyleTerminal]
        )
        XCTAssertFalse(vscode.cleanupEnabled)
        XCTAssertTrue(vscode.literalFormatting)
        XCTAssertEqual(vscode.styleProfile, .code)
        XCTAssertNil(vscode.customPrompt)
    }

    func testOverrideSummaryDescribesActiveOverrides() {
        let defaultsOnly = AppDictationRule(appName: "Notes", bundleIDPrefix: "com.apple.Notes")
        XCTAssertEqual(defaultsOnly.overrideSummary, "Inherits global defaults")

        let full = AppDictationRule(
            appName: "Slack",
            bundleIDPrefix: "com.tinyspeck.slackmacgap",
            cleanupMode: .polished,
            literalFormatting: .disabled,
            styleProfile: .workChat,
            customPrompt: "Keep it brief."
        )
        XCTAssertEqual(
            full.overrideSummary,
            "Cleanup: Polished · Literal: Off · Style: Work chat · Custom prompt"
        )
    }

    // MARK: - Settings Persistence

    func testSettingsAppDictationRulesRoundTripAndMalformedFallback() {
        let defaults = makeDefaults()

        // Default is empty when unset.
        XCTAssertEqual(Settings.loadAppDictationRules(from: defaults), [])

        let rules = [
            AppDictationRule(
                appName: "Terminal",
                bundleIDPrefix: "com.apple.Terminal",
                cleanupMode: .fast,
                literalFormatting: .enabled,
                styleProfile: .code,
                customPrompt: ""
            ),
            AppDictationRule(
                appName: "Mail",
                bundleIDPrefix: "com.apple.mail",
                cleanupMode: .polished,
                literalFormatting: .disabled,
                styleProfile: nil,
                customPrompt: "Keep tone warm and concise."
            ),
        ]

        Settings.storeAppDictationRules(rules, in: defaults)
        let restored = Settings.loadAppDictationRules(from: defaults)
        XCTAssertEqual(restored, rules)

        // Malformed Data falls back safely to [].
        defaults.set(Data("{not valid json".utf8), forKey: Settings.Key.appDictationRules)
        XCTAssertEqual(Settings.loadAppDictationRules(from: defaults), [])

        // Wrong UserDefaults value type falls back safely to [].
        defaults.set("not-data", forKey: Settings.Key.appDictationRules)
        XCTAssertEqual(Settings.loadAppDictationRules(from: defaults), [])

        // Storing empty clears previously stored rules cleanly.
        Settings.storeAppDictationRules(rules, in: defaults)
        Settings.storeAppDictationRules([], in: defaults)
        XCTAssertEqual(Settings.loadAppDictationRules(from: defaults), [])
    }

    // MARK: - Cleanup Prompts & Ollama Request Shaping

    func testTranscriptCleanupInstructionsAppendsCustomPromptOnlyWhenNonEmpty() {
        let base = TranscriptCleanup.instructions(for: .email)
        XCTAssertEqual(TranscriptCleanup.instructions(for: .email, customPrompt: nil), base)
        XCTAssertEqual(TranscriptCleanup.instructions(for: .email, customPrompt: ""), base)
        XCTAssertEqual(TranscriptCleanup.instructions(for: .email, customPrompt: "   \n\t  "), base)

        let customized = TranscriptCleanup.instructions(
            for: .workChat,
            customPrompt: "  Keep messages under two sentences.  "
        )
        let workChatBase = TranscriptCleanup.instructions(for: .workChat)
        XCTAssertTrue(customized.hasPrefix(workChatBase))
        XCTAssertTrue(customized.hasSuffix("App-specific guidance: Keep messages under two sentences."))
    }

    @MainActor
    func testOllamaCleanerKeepsS1MiniUntouchedAndAppendsCustomPromptForInstructModels() {
        let s1Default = OllamaCleaner.generateRequest("hello", model: "s1-mini", profile: .email)
        let s1WithCustom = OllamaCleaner.generateRequest(
            "hello",
            model: "s1-mini",
            profile: .email,
            customPrompt: "Use bullet points only."
        )
        XCTAssertEqual(s1WithCustom.system, S1MiniCleanup.systemPrompt)
        XCTAssertEqual(s1WithCustom.system, s1Default.system)
        XCTAssertEqual(s1WithCustom.prompt, s1Default.prompt)
        XCTAssertFalse(s1WithCustom.system.contains("Use bullet points only."))
        XCTAssertFalse(s1WithCustom.prompt.contains("Use bullet points only."))

        let instructDefault = OllamaCleaner.generateRequest("hello", model: "gemma3:4b", profile: .workChat)
        let instructBlank = OllamaCleaner.generateRequest(
            "hello",
            model: "gemma3:4b",
            profile: .workChat,
            customPrompt: "   "
        )
        XCTAssertEqual(instructBlank.system, instructDefault.system)

        let instructCustom = OllamaCleaner.generateRequest(
            "hello",
            model: "gemma3:4b",
            profile: .workChat,
            customPrompt: "Prefer active voice."
        )
        XCTAssertTrue(instructCustom.system.hasPrefix(instructDefault.system))
        XCTAssertTrue(instructCustom.system.contains("Prefer active voice."))
        XCTAssertEqual(instructCustom.prompt, "hello")
    }

    // MARK: - Policy & SettingsModel Integration

    @MainActor
    func testLocalTextModelPolicyForwardsCustomPromptToAppleAndOllamaFallback() async throws {
        let apple = CustomPromptAppleSpy(isAvailable: true)
        apple.results = [.success(.init(text: "Apple cleaned.", finishReason: .complete))]
        let ollama = CustomPromptOllamaSpy()
        let policy = LocalTextModelPolicy(apple: apple, ollama: ollama)

        let appleResult = try await policy.cleanup(
            "raw",
            model: "gemma3:4b",
            profile: .email,
            customPrompt: "Formal tone."
        )
        XCTAssertEqual(appleResult.text, "Apple cleaned.")
        XCTAssertEqual(apple.receivedPrompts, ["Formal tone."])
        XCTAssertTrue(ollama.receivedPrompts.isEmpty)

        // When Apple fails, fallback to Ollama keeps the exact same customPrompt.
        apple.results = [.failure(URLError(.cannotDecodeContentData))]
        ollama.results = [.success(.init(text: "Ollama cleaned.", finishReason: .complete))]

        let fallbackResult = try await policy.cleanup(
            "raw",
            model: "gemma3:4b",
            profile: .workChat,
            customPrompt: "Keep it brief."
        )
        XCTAssertEqual(fallbackResult.text, "Ollama cleaned.")
        XCTAssertEqual(apple.receivedPrompts, ["Formal tone.", "Keep it brief."])
        XCTAssertEqual(ollama.receivedPrompts, ["Keep it brief."])
    }

    @MainActor
    func testSettingsModelAddsUpdatesRemovesAndPersistsAppRules() {
        let defaults = makeDefaults()
        let turboModel = "openai_whisper-large-v3-v20240930_turbo"
        let app = SettingsApplication(
            defaults: defaults,
            supportedWhisperModels: [turboModel],
            defaultWhisperModel: turboModel,
            effects: .init(
                applyHotkey: { _ in },
                reloadWhisperModel: { _ in },
                selectMicrophone: { _ in },
                applyAutomaticUpdates: { _ in }
            ),
            loginItem: .init(isEnabled: { false }, setEnabled: { _ in })
        )
        let model = SettingsModel(settingsApplication: app, appRulesDefaults: defaults)
        XCTAssertTrue(model.appRules.isEmpty)

        // Blank prefix is ignored.
        model.addAppRule(AppDictationRule(appName: "Empty", bundleIDPrefix: "   "))
        XCTAssertTrue(model.appRules.isEmpty)

        // Adding a rule trims fields and persists to defaults.
        let rule = AppDictationRule(
            appName: "  Terminal  ",
            bundleIDPrefix: " com.apple.Terminal ",
            cleanupMode: .fast,
            literalFormatting: .enabled,
            styleProfile: .code,
            customPrompt: "  No punctuation  "
        )
        model.addAppRule(rule)
        XCTAssertEqual(model.appRules.count, 1)
        XCTAssertEqual(model.appRules[0].appName, "Terminal")
        XCTAssertEqual(model.appRules[0].bundleIDPrefix, "com.apple.Terminal")
        XCTAssertEqual(model.appRules[0].customPrompt, "No punctuation")
        XCTAssertEqual(Settings.loadAppDictationRules(from: defaults), model.appRules)

        // Adding a rule with the same prefix (case-insensitive) replaces instead of duplicating.
        model.addAppRule(AppDictationRule(
            appName: "Apple Terminal",
            bundleIDPrefix: "COM.APPLE.TERMINAL",
            cleanupMode: .polished,
            literalFormatting: .disabled
        ))
        XCTAssertEqual(model.appRules.count, 1)
        XCTAssertEqual(model.appRules[0].appName, "Apple Terminal")
        XCTAssertEqual(model.appRules[0].cleanupMode, .polished)

        // Updating preserves ID and persists.
        var edited = model.appRules[0]
        edited.literalFormatting = .enabled
        edited.customPrompt = "Use snake_case."
        model.updateAppRule(edited)
        XCTAssertEqual(model.appRules.count, 1)
        XCTAssertEqual(model.appRules[0].id, edited.id)
        XCTAssertEqual(model.appRules[0].literalFormatting, .enabled)
        XCTAssertEqual(model.appRules[0].customPrompt, "Use snake_case.")

        // Fresh SettingsModel restores persisted rules.
        let restoredModel = SettingsModel(settingsApplication: app, appRulesDefaults: defaults)
        XCTAssertEqual(restoredModel.appRules, model.appRules)

        // Removing deletes and persists empty list.
        model.removeAppRule(edited.id)
        XCTAssertTrue(model.appRules.isEmpty)
        XCTAssertEqual(Settings.loadAppDictationRules(from: defaults), [])
    }

    @MainActor
    func testPipelinePropagatesCustomStylePromptAndPerAppFormattingOverrides() async {
        let speech = [Float](repeating: 0.2, count: Int(AudioRecorder.sampleRate))
        var capturedRequests: [DictationCleanupRequest] = []
        var outcomes: [DictationSessionOutcome] = []
        let expectation = expectation(description: "Pipeline emits final transcript")

        let pipeline = DictationSessionPipeline(
            transcribe: { _ in "bullet point deploy now" },
            cleanup: { request in
                capturedRequests.append(request)
                return TranscriptCleanupResult(text: "Cleaned: \(request.text)", succeeded: true)
            },
            onOutcome: { outcome in
                outcomes.append(outcome)
                expectation.fulfill()
            }
        )

        let rule = AppDictationRule(
            appName: "Terminal",
            bundleIDPrefix: "com.apple.Terminal",
            cleanupMode: .polished,
            literalFormatting: .enabled,
            styleProfile: .code,
            customPrompt: "Keep command syntax intact."
        )
        let style = AppDictationRule.resolve(
            forBundleID: "com.apple.Terminal",
            defaultCleanup: false,
            defaultLiteralFormatting: false,
            rules: [rule]
        )
        let context = DictationSessionContext(
            cleanupEnabled: style.cleanupEnabled,
            styleProfile: style.styleProfile,
            corrections: [],
            snippets: [],
            literalFormatting: style.literalFormatting,
            ollamaModel: "gemma3:4b",
            customStylePrompt: style.customPrompt
        )

        pipeline.begin(generation: 1, context: context)
        pipeline.release(generation: 1, fullSamples: speech)
        await fulfillment(of: [expectation], timeout: 5)

        XCTAssertEqual(capturedRequests.count, 1)
        XCTAssertEqual(capturedRequests.first?.text, "bullet point deploy now")
        XCTAssertEqual(capturedRequests.first?.context.styleProfile, .code)
        XCTAssertEqual(capturedRequests.first?.context.customStylePrompt, "Keep command syntax intact.")
        XCTAssertEqual(outcomes, [.finalTranscript(generation: 1, text: "Cleaned: bullet point deploy now")])
    }

    private func makeDefaults() -> UserDefaults {
        let name = "LocalFlow.AppDictationRuleTests.\(UUID().uuidString)"
        defaultsSuitesToRemove.append(name)
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }
}

@MainActor
private final class CustomPromptAppleSpy: AppleTextModelBackend {
    var isAvailable: Bool
    var results: [Result<TextModelGeneration, Error>] = []
    private(set) var receivedPrompts: [String?] = []

    init(isAvailable: Bool) {
        self.isAvailable = isAvailable
    }

    func cleanup(_ text: String, profile: AppStyleProfile) async throws -> TextModelGeneration {
        try await cleanup(text, profile: profile, customPrompt: nil)
    }

    func cleanup(
        _ text: String,
        profile: AppStyleProfile,
        customPrompt: String?
    ) async throws -> TextModelGeneration {
        receivedPrompts.append(customPrompt)
        return try results.removeFirst().get()
    }

    func command(system: String, prompt: String) async throws -> TextModelGeneration {
        .init(text: prompt, finishReason: .complete)
    }

    func prewarm() {}
}

@MainActor
private final class CustomPromptOllamaSpy: OllamaTextModelBackend {
    var results: [Result<TextModelGeneration, Error>] = []
    private(set) var receivedPrompts: [String?] = []

    func cleanup(
        _ text: String,
        model: String,
        profile: AppStyleProfile
    ) async throws -> TextModelGeneration {
        try await cleanup(text, model: model, profile: profile, customPrompt: nil)
    }

    func cleanup(
        _ text: String,
        model: String,
        profile: AppStyleProfile,
        customPrompt: String?
    ) async throws -> TextModelGeneration {
        receivedPrompts.append(customPrompt)
        return try results.removeFirst().get()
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
        ["gemma3:4b"]
    }
}
