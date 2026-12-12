import Foundation

/// Validates, persists, and applies settings that change live app objects.
/// Both the settings window and menu actions use this path.
@MainActor
final class SettingsApplication {
    struct Correction: Equatable {
        let wrong: String
        let right: String
    }

    struct Values: Equatable {
        var hotkey: HotkeyManager.Key
        var handsFreeDoubleTap: Bool
        var whisperModel: String
        var speechLanguage: TranscriptionLanguage
        var microphoneUID: String?
        var automaticUpdates: Bool
        var startAtLogin: Bool
        var commandHotkey: HotkeyManager.Key
        var keepMicWarm: Bool
        var liveTranscript: Bool
        var cleanupEnabled: Bool
        var literalFormatting: Bool
        var commandModeEnabled: Bool
        var theme: HudTheme
        var soundCues: Bool
        var customVocabulary: String
        var screenContextBiasing: Bool
        var corrections: [Correction]
        var ollamaModel: String
        var ollamaCommandModel: String
        var commandReasoning: ReasoningLevel
        var saveHistory: Bool
        var historyRetentionDays: Int
        var saveDiagnosticRecordings: Bool
        var savePersonalVoice: Bool
    }

    enum Change: Equatable {
        case hotkey(HotkeyManager.Key)
        case handsFreeDoubleTap(Bool)
        case whisperModel(String)
        case speechLanguage(TranscriptionLanguage)
        case microphone(String?)
        case automaticUpdates(Bool)
        case startAtLogin(Bool)
        case commandHotkey(HotkeyManager.Key)
        case keepMicWarm(Bool)
        case liveTranscript(Bool)
        case cleanupEnabled(Bool)
        case literalFormatting(Bool)
        case commandModeEnabled(Bool)
        case theme(HudTheme)
        case soundCues(Bool)
        case customVocabulary(String)
        case screenContextBiasing(Bool)
        case corrections([Correction])
        case ollamaModel(String)
        case ollamaCommandModel(String)
        case commandReasoning(ReasoningLevel)
        case saveHistory(Bool)
        case historyRetentionDays(Int)
        case saveDiagnosticRecordings(Bool)
        case savePersonalVoice(Bool)
    }

    enum Failure: Error, Equatable {
        case unsupportedWhisperModel
        case loginItemChangeFailed
    }

    struct Effects {
        let applyHotkey: (HotkeyManager.Key) -> Void
        let reloadWhisperModel: (String) -> Void
        let selectMicrophone: (String?) -> Void
        let applyAutomaticUpdates: (Bool) -> Void
        let applyCommandHotkey: (HotkeyManager.Key) -> Void
        let applyKeepMicWarm: (Bool) -> Void
        let applyCleanupEnabled: (Bool) -> Void
        let applyCommandModeEnabled: (Bool) -> Void
        let applyTheme: (HudTheme) -> Void
        let applySoundCues: (Bool) -> Void
        let refreshDecoderVocabulary: (String) -> Void
        let applyHandsFreeDoubleTap: (Bool) -> Void
        let applySpeechLanguage: (TranscriptionLanguage) -> Void

        init(
            applyHotkey: @escaping (HotkeyManager.Key) -> Void,
            reloadWhisperModel: @escaping (String) -> Void,
            selectMicrophone: @escaping (String?) -> Void,
            applyAutomaticUpdates: @escaping (Bool) -> Void,
            applyCommandHotkey: @escaping (HotkeyManager.Key) -> Void = { _ in },
            applyKeepMicWarm: @escaping (Bool) -> Void = { _ in },
            applyCleanupEnabled: @escaping (Bool) -> Void = { _ in },
            applyCommandModeEnabled: @escaping (Bool) -> Void = { _ in },
            applyTheme: @escaping (HudTheme) -> Void = { _ in },
            applySoundCues: @escaping (Bool) -> Void = { _ in },
            refreshDecoderVocabulary: @escaping (String) -> Void = { _ in },
            applyHandsFreeDoubleTap: @escaping (Bool) -> Void = { _ in },
            applySpeechLanguage: @escaping (TranscriptionLanguage) -> Void = { _ in }
        ) {
            self.applyHotkey = applyHotkey
            self.reloadWhisperModel = reloadWhisperModel
            self.selectMicrophone = selectMicrophone
            self.applyAutomaticUpdates = applyAutomaticUpdates
            self.applyCommandHotkey = applyCommandHotkey
            self.applyKeepMicWarm = applyKeepMicWarm
            self.applyCleanupEnabled = applyCleanupEnabled
            self.applyCommandModeEnabled = applyCommandModeEnabled
            self.applyTheme = applyTheme
            self.applySoundCues = applySoundCues
            self.refreshDecoderVocabulary = refreshDecoderVocabulary
            self.applyHandsFreeDoubleTap = applyHandsFreeDoubleTap
            self.applySpeechLanguage = applySpeechLanguage
        }
    }

    struct LoginItem {
        let isEnabled: () -> Bool
        let setEnabled: (Bool) throws -> Void
    }

    private let defaults: UserDefaults
    private let supportedWhisperModels: Set<String>
    private let effects: Effects
    private let loginItem: LoginItem

    private(set) var values: Values

    init(
        defaults: UserDefaults,
        supportedWhisperModels: [String],
        defaultWhisperModel: String,
        effects: Effects,
        loginItem: LoginItem
    ) {
        precondition(supportedWhisperModels.contains(defaultWhisperModel))

        let supported = Set(supportedWhisperModels)
        self.defaults = defaults
        self.supportedWhisperModels = supported
        self.effects = effects
        self.loginItem = loginItem

        let days = defaults.integer(forKey: Settings.Key.historyRetentionDays)
        let loaded = Values(
            hotkey: Settings.loadRawValue(from: defaults, key: Settings.Key.hotkey, default: .rightOption),
            handsFreeDoubleTap: Settings.loadBool(from: defaults, key: Settings.Key.handsFreeDoubleTap, default: true),
            whisperModel: defaults.string(forKey: Settings.Key.whisperModel)
                .flatMap { supported.contains($0) ? $0 : nil } ?? defaultWhisperModel,
            speechLanguage: Settings.loadRawValue(from: defaults, key: Settings.Key.speechLanguage, default: .english),
            microphoneUID: Self.normalizedMicrophone(defaults.string(forKey: Settings.Key.inputDeviceUID)),
            automaticUpdates: Settings.loadBool(from: defaults, key: Settings.Key.automaticUpdates, default: true),
            startAtLogin: loginItem.isEnabled(),
            commandHotkey: Settings.loadRawValue(from: defaults, key: Settings.Key.commandHotkey, default: .rightOption),
            keepMicWarm: Settings.loadBool(from: defaults, key: Settings.Key.keepMicWarm, default: true),
            liveTranscript: Settings.loadBool(from: defaults, key: Settings.Key.liveTranscript, default: true),
            cleanupEnabled: Settings.loadBool(from: defaults, key: Settings.Key.cleanupEnabled, default: false),
            literalFormatting: Settings.loadBool(from: defaults, key: Settings.Key.literalFormatting, default: false),
            commandModeEnabled: Settings.loadBool(from: defaults, key: Settings.Key.commandModeEnabled, default: true),
            theme: Settings.loadRawValue(from: defaults, key: Settings.Key.hudTheme, default: .classic),
            soundCues: Settings.loadBool(from: defaults, key: Settings.Key.soundCues, default: true),
            customVocabulary: defaults.string(forKey: Settings.Key.customVocabulary) ?? "",
            screenContextBiasing: Settings.loadBool(from: defaults, key: Settings.Key.screenContextBiasing, default: false),
            corrections: Settings.loadCorrections(from: defaults).map { Correction(wrong: $0.wrong, right: $0.right) },
            ollamaModel: defaults.string(forKey: Settings.Key.ollamaModel) ?? "s1-mini",
            ollamaCommandModel: defaults.string(forKey: Settings.Key.ollamaCommandModel) ?? "gemma3:4b",
            commandReasoning: Settings.loadRawValue(from: defaults, key: Settings.Key.commandReasoning, default: .off),
            saveHistory: Settings.loadBool(from: defaults, key: Settings.Key.saveHistory, default: true),
            historyRetentionDays: DictationHistory.expiryDayOptions.contains(days) ? days : 0,
            saveDiagnosticRecordings: Settings.loadBool(from: defaults, key: Settings.Key.saveDiagnosticRecordings, default: false),
            savePersonalVoice: Settings.loadBool(from: defaults, key: Settings.Key.savePersonalVoice, default: false)
        )
        values = loaded

        // Repair missing or malformed values without treating startup as a
        // user change. Live effects run only through apply(_:).
        defaults.set(loaded.hotkey.rawValue, forKey: Settings.Key.hotkey)
        defaults.set(loaded.handsFreeDoubleTap, forKey: Settings.Key.handsFreeDoubleTap)
        defaults.set(loaded.whisperModel, forKey: Settings.Key.whisperModel)
        defaults.set(loaded.speechLanguage.rawValue, forKey: Settings.Key.speechLanguage)
        persistOptionalString(loaded.microphoneUID, forKey: Settings.Key.inputDeviceUID)
        defaults.set(loaded.automaticUpdates, forKey: Settings.Key.automaticUpdates)
        defaults.set(loaded.commandHotkey.rawValue, forKey: Settings.Key.commandHotkey)
        defaults.set(loaded.keepMicWarm, forKey: Settings.Key.keepMicWarm)
        defaults.set(loaded.liveTranscript, forKey: Settings.Key.liveTranscript)
        defaults.set(loaded.cleanupEnabled, forKey: Settings.Key.cleanupEnabled)
        defaults.set(loaded.literalFormatting, forKey: Settings.Key.literalFormatting)
        defaults.set(loaded.commandModeEnabled, forKey: Settings.Key.commandModeEnabled)
        defaults.set(loaded.theme.rawValue, forKey: Settings.Key.hudTheme)
        defaults.set(loaded.soundCues, forKey: Settings.Key.soundCues)
        defaults.set(loaded.customVocabulary, forKey: Settings.Key.customVocabulary)
        defaults.set(loaded.screenContextBiasing, forKey: Settings.Key.screenContextBiasing)
        defaults.set(Self.encodedCorrections(loaded.corrections), forKey: Settings.Key.corrections)
        defaults.set(loaded.ollamaModel, forKey: Settings.Key.ollamaModel)
        defaults.set(loaded.ollamaCommandModel, forKey: Settings.Key.ollamaCommandModel)
        defaults.set(loaded.commandReasoning.rawValue, forKey: Settings.Key.commandReasoning)
        defaults.set(loaded.saveHistory, forKey: Settings.Key.saveHistory)
        defaults.set(loaded.saveDiagnosticRecordings, forKey: Settings.Key.saveDiagnosticRecordings)
        defaults.set(loaded.savePersonalVoice, forKey: Settings.Key.savePersonalVoice)
    }

    @discardableResult
    func apply(_ change: Change) -> Result<Void, Failure> {
        switch change {
        case .hotkey(let hotkey):
            update(\.hotkey, to: hotkey, key: Settings.Key.hotkey, encode: \.rawValue) {
                effects.applyHotkey($0)
                effects.applyCommandHotkey(values.commandHotkey)
            }

        case .handsFreeDoubleTap(let enabled):
            update(\.handsFreeDoubleTap, to: enabled, key: Settings.Key.handsFreeDoubleTap, effect: effects.applyHandsFreeDoubleTap)

        case .whisperModel(let model):
            guard supportedWhisperModels.contains(model) else {
                return .failure(.unsupportedWhisperModel)
            }
            update(\.whisperModel, to: model, key: Settings.Key.whisperModel, effect: effects.reloadWhisperModel)

        case .speechLanguage(let language):
            update(\.speechLanguage, to: language, key: Settings.Key.speechLanguage, encode: \.rawValue, effect: effects.applySpeechLanguage)

        case .microphone(let uid):
            let normalized = Self.normalizedMicrophone(uid)
            guard normalized != values.microphoneUID else { return .success(()) }
            persistOptionalString(normalized, forKey: Settings.Key.inputDeviceUID)
            values.microphoneUID = normalized
            effects.selectMicrophone(normalized)

        case .automaticUpdates(let enabled):
            update(\.automaticUpdates, to: enabled, key: Settings.Key.automaticUpdates, effect: effects.applyAutomaticUpdates)

        case .startAtLogin(let enabled):
            values.startAtLogin = loginItem.isEnabled()
            guard enabled != values.startAtLogin else { return .success(()) }
            do {
                try loginItem.setEnabled(enabled)
                values.startAtLogin = loginItem.isEnabled()
                defaults.set(true, forKey: Settings.Key.loginItemSetupDone)
            } catch {
                values.startAtLogin = loginItem.isEnabled()
                return .failure(.loginItemChangeFailed)
            }

        case .commandHotkey(let hotkey):
            update(\.commandHotkey, to: hotkey, key: Settings.Key.commandHotkey, encode: \.rawValue, effect: effects.applyCommandHotkey)

        case .keepMicWarm(let enabled):
            update(\.keepMicWarm, to: enabled, key: Settings.Key.keepMicWarm, effect: effects.applyKeepMicWarm)

        case .liveTranscript(let enabled):
            // The overlay reads the setting each time it presents.
            update(\.liveTranscript, to: enabled, key: Settings.Key.liveTranscript)

        case .cleanupEnabled(let enabled):
            update(\.cleanupEnabled, to: enabled, key: Settings.Key.cleanupEnabled, effect: effects.applyCleanupEnabled)

        case .literalFormatting(let enabled):
            update(\.literalFormatting, to: enabled, key: Settings.Key.literalFormatting)

        case .commandModeEnabled(let enabled):
            update(\.commandModeEnabled, to: enabled, key: Settings.Key.commandModeEnabled, effect: effects.applyCommandModeEnabled)

        case .theme(let theme):
            update(\.theme, to: theme, key: Settings.Key.hudTheme, encode: \.rawValue, effect: effects.applyTheme)

        case .soundCues(let enabled):
            update(\.soundCues, to: enabled, key: Settings.Key.soundCues, effect: effects.applySoundCues)

        case .customVocabulary(let vocabulary):
            update(\.customVocabulary, to: vocabulary, key: Settings.Key.customVocabulary, effect: { _ in
                effects.refreshDecoderVocabulary(Self.effectiveVocabulary(from: values))
            })

        case .screenContextBiasing(let enabled):
            update(\.screenContextBiasing, to: enabled, key: Settings.Key.screenContextBiasing)

        case .corrections(let corrections):
            update(\.corrections, to: corrections, key: Settings.Key.corrections, encode: Self.encodedCorrections, effect: { _ in
                effects.refreshDecoderVocabulary(Self.effectiveVocabulary(from: values))
            })

        case .ollamaModel(let model):
            update(\.ollamaModel, to: model, key: Settings.Key.ollamaModel)

        case .ollamaCommandModel(let model):
            update(\.ollamaCommandModel, to: model, key: Settings.Key.ollamaCommandModel)

        case .commandReasoning(let reasoning):
            update(\.commandReasoning, to: reasoning, key: Settings.Key.commandReasoning, encode: \.rawValue)

        case .saveHistory(let saveHistory):
            update(\.saveHistory, to: saveHistory, key: Settings.Key.saveHistory)

        case .historyRetentionDays(let days):
            let allowed = DictationHistory.expiryDayOptions.contains(days) ? days : 0
            update(\.historyRetentionDays, to: allowed, key: Settings.Key.historyRetentionDays)

        case .saveDiagnosticRecordings(let enabled):
            update(\.saveDiagnosticRecordings, to: enabled, key: Settings.Key.saveDiagnosticRecordings)

        case .savePersonalVoice(let enabled):
            update(\.savePersonalVoice, to: enabled, key: Settings.Key.savePersonalVoice)
        }

        return .success(())
    }

    /// Pulls in login-item changes made outside the settings window, such as
    /// first-run registration. This does not persist or fire a live effect.
    func refreshLoginItemState() {
        values.startAtLogin = loginItem.isEnabled()
    }

    private func update<T: Equatable>(
        _ path: WritableKeyPath<Values, T>,
        to newValue: T,
        key: String,
        encode: (T) -> Any = { $0 },
        effect: (T) -> Void = { _ in }
    ) {
        guard newValue != values[keyPath: path] else { return }
        defaults.set(encode(newValue), forKey: key)
        values[keyPath: path] = newValue
        effect(newValue)
    }

    private func persistOptionalString(_ value: String?, forKey key: String) {
        if let value {
            defaults.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    private static func normalizedMicrophone(_ uid: String?) -> String? {
        guard let uid else { return nil }
        let trimmed = uid.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func encodedCorrections(_ corrections: [Correction]) -> [String] {
        Settings.encodeCorrections(corrections.map { ($0.wrong, $0.right) })
    }

    private static func effectiveVocabulary(from values: Values) -> String {
        Settings.effectiveVocabulary(
            customVocabulary: values.customVocabulary,
            correctedTerms: values.corrections.map(\.right)
        )
    }
}
