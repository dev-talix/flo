import Foundation

/// Reasoning effort for command mode's Ollama fallback. Encoded onto the
/// request's `think` field by OllamaCleaner.
enum ReasoningLevel: String, CaseIterable {
    case off, low, medium, high

    var label: String {
        switch self {
        case .off: return "Off (fastest)"
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High (slowest)"
        }
    }
}

/// UserDefaults-backed app settings.
enum Settings {
    // A computed accessor avoids storing Foundation's non-Sendable singleton
    // as global state; UserDefaults itself provides synchronized access.
    private static var defaults: UserDefaults { .standard }

    enum Key {
        static let hotkey = "hotkey"
        static let handsFreeDoubleTap = "handsFreeDoubleTap"
        static let whisperModel = "whisperModel"
        static let speechLanguage = "speechLanguage"
        static let cleanupEnabled = "cleanupEnabled"
        static let literalFormatting = "literalFormatting"
        static let ollamaModel = "ollamaModel"
        static let ollamaCommandModel = "ollamaCommandModel"
        static let commandReasoning = "commandReasoning"
        static let soundCues = "soundCues"
        static let keepMicWarm = "keepMicWarm"
        static let liveTranscript = "liveTranscript"
        static let inputDeviceUID = "inputDeviceUID"
        static let customVocabulary = "customVocabulary"
        static let screenContextBiasing = "screenContextBiasing"
        static let corrections = "corrections"
        static let saveHistory = "saveHistory"
        static let historyRetentionDays = "historyRetentionDays"
        static let saveDiagnosticRecordings = "saveDiagnosticRecordings"
        static let savePersonalVoice = "savePersonalVoice"
        static let commandHotkey = "commandHotkey"
        static let commandModeEnabled = "commandModeEnabled"
        static let snippets = "snippets"
        static let verbatimSnippets = "verbatimSnippets"
        static let appDictationRules = "appDictationRules"
        static let automaticUpdates = "automaticUpdates"
        static let loginItemSetupDone = "loginItemSetupDone"
        static let onboardingCompleted = "onboardingCompleted"
        static let hudTheme = "hudTheme"
        static let hudOrigin = "hudOrigin"
        static let settingsWindowOrigin = "settingsWindowOrigin"
    }

    /// Every selectable speech model, Whisper or not. The name is historical.
    static var whisperModels: [(name: String, label: String)] {
        TranscriptionModel.all.map { (name: $0.id, label: $0.label) }
    }

    static let defaultWhisperModel = TranscriptionModel.defaultID

    static var hotkey: HotkeyManager.Key {
        get { loadKey(forKey: Key.hotkey, default: .rightOption) }
        set { defaults.set(newValue.rawValue, forKey: Key.hotkey) }
    }

    /// Double-tap the dictation shortcut to keep recording hands-free until
    /// tapped again (or cancelled with Escape).
    static var handsFreeDoubleTap: Bool {
        get { loadBool(from: defaults, key: Key.handsFreeDoubleTap, default: true) }
        set { defaults.set(newValue, forKey: Key.handsFreeDoubleTap) }
    }

    static var whisperModel: String {
        get { defaults.string(forKey: Key.whisperModel) ?? defaultWhisperModel }
        set { defaults.set(newValue, forKey: Key.whisperModel) }
    }

    /// Language preference for Whisper decoding (`.english` by default, or
    /// `.auto` for per-utterance detection on multilingual models).
    static var speechLanguage: TranscriptionLanguage {
        get { loadRawValue(from: defaults, key: Key.speechLanguage, default: .english) }
        set { defaults.set(newValue.rawValue, forKey: Key.speechLanguage) }
    }

    /// Comma-separated names and jargon (people, products, acronyms) to
    /// bias Whisper's decoder toward. Empty = no biasing.
    static var customVocabulary: String {
        get { defaults.string(forKey: Key.customVocabulary) ?? "" }
        set { defaults.set(newValue, forKey: Key.customVocabulary) }
    }

    /// Opt-in, local-only vocabulary biasing from the active window title and
    /// focused text field via Accessibility. Off by default.
    static var screenContextBiasing: Bool {
        get { defaults.bool(forKey: Key.screenContextBiasing) }
        set { defaults.set(newValue, forKey: Key.screenContextBiasing) }
    }

    /// User-taught fixes for words Whisper keeps getting wrong: what it
    /// heard paired with what it should have written. Stored as
    /// tab-separated "wrong\tright" strings.
    static var corrections: [(wrong: String, right: String)] {
        get { loadCorrections(from: defaults) }
        set { defaults.set(encodeCorrections(newValue), forKey: Key.corrections) }
    }

    static func loadCorrections(from defaults: UserDefaults) -> [(wrong: String, right: String)] {
        (defaults.stringArray(forKey: Key.corrections) ?? []).compactMap { entry in
            let parts = entry.components(separatedBy: "\t")
            guard parts.count == 2 else { return nil }
            return (parts[0], parts[1])
        }
    }

    static func encodeCorrections(_ corrections: [(wrong: String, right: String)]) -> [String] {
        corrections.map { "\($0.wrong)\t\($0.right)" }
    }

    /// The recognition-bias vocabulary the speech engine receives: the
    /// free-form custom terms plus every correction's right-hand side. A
    /// word the user had to fix is by definition a word worth biasing toward.
    static var effectiveVocabulary: String {
        effectiveVocabulary(
            customVocabulary: customVocabulary,
            correctedTerms: corrections.map(\.right)
        )
    }

    static func effectiveVocabulary(customVocabulary: String, correctedTerms: [String]) -> String {
        let base = customVocabulary.trimmingCharacters(in: .whitespacesAndNewlines)
        return ((base.isEmpty ? [] : [base]) + correctedTerms).joined(separator: ", ")
    }

    static var cleanupEnabled: Bool {
        get { defaults.bool(forKey: Key.cleanupEnabled) }
        set { defaults.set(newValue, forKey: Key.cleanupEnabled) }
    }

    /// Keep spoken formatting phrases as ordinary words. Missing means the
    /// existing command formatting remains enabled.
    static var literalFormatting: Bool {
        get { defaults.bool(forKey: Key.literalFormatting) }
        set { defaults.set(newValue, forKey: Key.literalFormatting) }
    }

    /// Superwhisper's transcript normalizer, registered by
    /// scripts/setup-s1-mini.sh. Any other name is treated as a general
    /// instruct model (e.g. "gemma3:4b").
    static var ollamaModel: String {
        get { defaults.string(forKey: Key.ollamaModel) ?? "s1-mini" }
        set { defaults.set(newValue, forKey: Key.ollamaModel) }
    }

    /// Command mode needs instruction following, which s1-mini can't do, so
    /// it has its own model when it falls back to Ollama.
    static var ollamaCommandModel: String {
        get { defaults.string(forKey: Key.ollamaCommandModel) ?? "gemma3:4b" }
        set { defaults.set(newValue, forKey: Key.ollamaCommandModel) }
    }

    /// How hard the command-mode model thinks before answering. Only
    /// meaningful for models with a thinking mode (qwen3 toggles it, gpt-oss
    /// takes a level); models without one (gemma3) ignore it. Cleanup is
    /// unaffected either way: s1-mini requires thinking off.
    static var commandReasoning: ReasoningLevel {
        get {
            ReasoningLevel(rawValue: defaults.string(forKey: Key.commandReasoning) ?? "") ?? .off
        }
        set { defaults.set(newValue.rawValue, forKey: Key.commandReasoning) }
    }

    /// Hold-to-edit key for command mode. Must differ from `hotkey`;
    /// `commandModeActive` enforces that.
    static var commandHotkey: HotkeyManager.Key {
        get { loadKey(forKey: Key.commandHotkey, default: .rightOption) }
        set { defaults.set(newValue.rawValue, forKey: Key.commandHotkey) }
    }

    static var commandModeEnabled: Bool {
        get { loadBool(from: defaults, key: Key.commandModeEnabled, default: true) }
        set { defaults.set(newValue, forKey: Key.commandModeEnabled) }
    }

    /// Command mode only runs when it's enabled, its key doesn't collide
    /// with the dictation key, and a backend (Apple Intelligence or a
    /// reachable Ollama server) can actually serve it.
    @MainActor
    static var commandModeActive: Bool {
        commandModeEnabled && commandHotkey != hotkey && CommandMode.isAvailable
    }

    /// Keep the public legacy array unchanged. A companion value preserves
    /// tabs and literal backslashes that the old newline encoding cannot hold.
    static var snippets: [(trigger: String, expansion: String)] {
        get { loadSnippets(from: defaults) }
        set { storeSnippets(newValue, in: defaults) }
    }

    static func loadSnippets(from defaults: UserDefaults) -> [(trigger: String, expansion: String)] {
        let legacy = defaults.stringArray(forKey: Key.snippets) ?? []
        if let saved = defaults.dictionary(forKey: Key.verbatimSnippets),
           let source = saved["legacy"] as? [String], source == legacy,
           let pairs = saved["pairs"] as? [[String]], pairs.allSatisfy({ $0.count == 2 }) {
            return pairs.map { ($0[0], $0[1]) }
        }
        return legacy.compactMap { entry in
            let parts = entry.components(separatedBy: "\t")
            guard parts.count == 2 else { return nil }
            return (parts[0], parts[1].replacingOccurrences(of: "\\n", with: "\n"))
        }
    }

    static func storeSnippets(_ snippets: [(trigger: String, expansion: String)], in defaults: UserDefaults) {
        let legacy = snippets.map { "\($0.trigger)\t\($0.expansion.replacingOccurrences(of: "\n", with: "\\n"))" }
        defaults.set(legacy, forKey: Key.snippets)
        if snippets.contains(where: { $0.trigger.contains("\t") || $0.expansion.contains("\t") || $0.expansion.contains("\\") }) {
            // Bind the exact content to its legacy representation. An older
            // app or external edit must not resurrect stale companion data.
            defaults.set(["legacy": legacy, "pairs": snippets.map { [$0.trigger, $0.expansion] }],
                         forKey: Key.verbatimSnippets)
        } else {
            defaults.removeObject(forKey: Key.verbatimSnippets)
        }
    }

    /// Per-app overrides for cleanup mode, literal formatting, writing style,
    /// and optional extra cleanup instructions. Stored as JSON in UserDefaults.
    static var appDictationRules: [AppDictationRule] {
        get { loadAppDictationRules(from: defaults) }
        set { storeAppDictationRules(newValue, in: defaults) }
    }

    static func loadAppDictationRules(from defaults: UserDefaults) -> [AppDictationRule] {
        guard let data = defaults.data(forKey: Key.appDictationRules) else { return [] }
        return (try? JSONDecoder().decode([AppDictationRule].self, from: data)) ?? []
    }

    static func storeAppDictationRules(_ rules: [AppDictationRule], in defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(rules) else { return }
        defaults.set(data, forKey: Key.appDictationRules)
    }

    /// Check for and install new versions in the background. Sparkle keeps
    /// its own copy of this in SUEnableAutomaticChecks; this is the value
    /// the Settings toggle reads and writes.
    static var automaticUpdates: Bool {
        get { loadBool(from: defaults, key: Key.automaticUpdates, default: true) }
        set { defaults.set(newValue, forKey: Key.automaticUpdates) }
    }

    /// Append every dictation to the daily Markdown log (see
    /// DictationHistory). On by default: it stays on this Mac.
    static var saveHistory: Bool {
        get { loadBool(from: defaults, key: Key.saveHistory, default: true) }
        set { defaults.set(newValue, forKey: Key.saveHistory) }
    }

    /// Retain audio and transcript stages locally for troubleshooting when enabled.
    static var saveDiagnosticRecordings: Bool {
        get { defaults.bool(forKey: Key.saveDiagnosticRecordings) }
        set { defaults.set(newValue, forKey: Key.saveDiagnosticRecordings) }
    }

    /// Separate, opt-in collection for the local app's personal voice dataset.
    static var savePersonalVoice: Bool {
        get { defaults.bool(forKey: Key.savePersonalVoice) }
        set { defaults.set(newValue, forKey: Key.savePersonalVoice) }
    }

    static var soundCues: Bool {
        get { loadBool(from: defaults, key: Key.soundCues, default: true) }
        set { defaults.set(newValue, forKey: Key.soundCues) }
    }

    /// Keep the capture session open for a while after each dictation so the
    /// next press is live immediately (a cold Bluetooth mic takes ~2s to
    /// wake). Costs: the mic-in-use indicator stays on through the window,
    /// and Bluetooth headphones stay in call-quality audio until it expires.
    static var keepMicWarm: Bool {
        get { loadBool(from: defaults, key: Key.keepMicWarm, default: true) }
        set { defaults.set(newValue, forKey: Key.keepMicWarm) }
    }

    /// Show the raw text of finished chunks under the HUD while dictating.
    static var liveTranscript: Bool {
        get { loadBool(from: defaults, key: Key.liveTranscript, default: true) }
        set { defaults.set(newValue, forKey: Key.liveTranscript) }
    }

    /// CoreAudio device UID of the microphone to record from; nil = system default.
    static var inputDeviceUID: String? {
        get { defaults.string(forKey: Key.inputDeviceUID) }
        set { defaults.set(newValue, forKey: Key.inputDeviceUID) }
    }

    /// Screen origin (global bottom-left coordinates) the user dragged the
    /// recording HUD to; nil = default bottom-center placement.
    static var hudOrigin: CGPoint? {
        get { loadPoint(forKey: Key.hudOrigin) }
        set { savePoint(newValue, forKey: Key.hudOrigin) }
    }

    /// Where the settings window was last dragged to, so reopening it puts
    /// it back. Same encoding as `hudOrigin`.
    static var settingsWindowOrigin: CGPoint? {
        get { loadPoint(forKey: Key.settingsWindowOrigin) }
        set { savePoint(newValue, forKey: Key.settingsWindowOrigin) }
    }

    /// Raw value of the HudTheme drawn while dictating; see HudThemes.swift.
    static var hudTheme: String {
        get { defaults.string(forKey: Key.hudTheme) ?? "classic" }
        set { defaults.set(newValue, forKey: Key.hudTheme) }
    }

    /// True once start-at-login has been auto-registered (or the user has
    /// toggled it themselves) — first-run registration must happen only once.
    static var loginItemSetupDone: Bool {
        get { defaults.bool(forKey: Key.loginItemSetupDone) }
        set { defaults.set(newValue, forKey: Key.loginItemSetupDone) }
    }

    /// True once the user has completed or skipped first-run onboarding, or
    /// an already-configured install upgraded from a release before onboarding.
    static var onboardingCompleted: Bool {
        get { loadOnboardingCompleted(from: defaults) }
        set { storeOnboardingCompleted(newValue, in: defaults) }
    }

    static func loadOnboardingCompleted(from defaults: UserDefaults) -> Bool {
        loadBool(from: defaults, key: Key.onboardingCompleted, default: false)
    }

    static func storeOnboardingCompleted(_ completed: Bool, in defaults: UserDefaults) {
        defaults.set(completed, forKey: Key.onboardingCompleted)
    }

    static func loadBool(from defaults: UserDefaults, key: String, default defaultValue: Bool) -> Bool {
        defaults.object(forKey: key) as? Bool ?? defaultValue
    }

    static func loadRawValue<T: RawRepresentable>(
        from defaults: UserDefaults,
        key: String,
        default defaultValue: T
    ) -> T where T.RawValue == String {
        defaults.string(forKey: key).flatMap(T.init(rawValue:)) ?? defaultValue
    }

    private static func loadKey(forKey key: String, default defaultValue: HotkeyManager.Key) -> HotkeyManager.Key {
        loadRawValue(from: defaults, key: key, default: defaultValue)
    }

    private static func loadPoint(forKey key: String) -> CGPoint? {
        let parts = (defaults.string(forKey: key) ?? "")
            .split(separator: ",")
            .compactMap { Double($0) }
        guard parts.count == 2 else { return nil }
        return CGPoint(x: parts[0], y: parts[1])
    }

    private static func savePoint(_ point: CGPoint?, forKey key: String) {
        if let point {
            defaults.set("\(point.x),\(point.y)", forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }
}
