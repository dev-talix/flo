import Foundation

/// Selectable dictation language. Persisted by raw value in `Settings.Key.speechLanguage`.
/// Defaults to `.english` to preserve existing English-first Whisper decoding behavior.
enum TranscriptionLanguage: String, CaseIterable, Equatable, Hashable, Identifiable, Sendable {
    case english = "en"
    case auto = "auto"

    case arabic = "ar"
    case chinese = "zh"
    case czech = "cs"
    case danish = "da"
    case dutch = "nl"
    case finnish = "fi"
    case french = "fr"
    case german = "de"
    case greek = "el"
    case hebrew = "he"
    case hindi = "hi"
    case hungarian = "hu"
    case indonesian = "id"
    case italian = "it"
    case japanese = "ja"
    case korean = "ko"
    case norwegian = "no"
    case polish = "pl"
    case portuguese = "pt"
    case romanian = "ro"
    case russian = "ru"
    case spanish = "es"
    case swedish = "sv"
    case turkish = "tr"
    case ukrainian = "uk"
    case vietnamese = "vi"

    static let defaultLanguage: TranscriptionLanguage = .english

    var id: Self { self }

    var label: String {
        switch self {
        case .english: return "English"
        case .auto: return "Auto-detect"
        case .arabic: return "Arabic"
        case .chinese: return "Chinese"
        case .czech: return "Czech"
        case .danish: return "Danish"
        case .dutch: return "Dutch"
        case .finnish: return "Finnish"
        case .french: return "French"
        case .german: return "German"
        case .greek: return "Greek"
        case .hebrew: return "Hebrew"
        case .hindi: return "Hindi"
        case .hungarian: return "Hungarian"
        case .indonesian: return "Indonesian"
        case .italian: return "Italian"
        case .japanese: return "Japanese"
        case .korean: return "Korean"
        case .norwegian: return "Norwegian"
        case .polish: return "Polish"
        case .portuguese: return "Portuguese"
        case .romanian: return "Romanian"
        case .russian: return "Russian"
        case .spanish: return "Spanish"
        case .swedish: return "Swedish"
        case .turkish: return "Turkish"
        case .ukrainian: return "Ukrainian"
        case .vietnamese: return "Vietnamese"
        }
    }

    /// ISO 639-1 language code for WhisperKit's `DecodingOptions.language`,
    /// or `nil` when using automatic language detection.
    var whisperLanguageCode: String? {
        self == .auto ? nil : rawValue
    }

    /// Whether WhisperKit should run language detection before decoding.
    var usesLanguageDetection: Bool {
        self == .auto
    }
}
