import Foundation

/// Effective dictation formatting and cleanup settings for a single recording
/// after combining global defaults with the best matching per-app rule.
struct ResolvedDictationStyle: Equatable, Sendable {
    let cleanupEnabled: Bool
    let literalFormatting: Bool
    let styleProfile: AppStyleProfile
    let customPrompt: String?
}

/// User-configured dictation overrides matched against the frontmost app's
/// bundle identifier (exact match or dot-separated prefix).
struct AppDictationRule: Codable, Identifiable, Equatable, Sendable {
    enum CleanupOverride: String, Codable, CaseIterable, Sendable {
        case inherit
        case fast
        case polished

        var label: String {
            switch self {
            case .inherit: return "Default"
            case .fast: return "Fast"
            case .polished: return "Polished"
            }
        }
    }

    enum ToggleOverride: String, Codable, CaseIterable, Sendable {
        case inherit
        case enabled
        case disabled

        var label: String {
            switch self {
            case .inherit: return "Default"
            case .enabled: return "On"
            case .disabled: return "Off"
            }
        }
    }

    let id: UUID
    var appName: String
    var bundleIDPrefix: String
    var cleanupMode: CleanupOverride
    var literalFormatting: ToggleOverride
    var styleProfile: AppStyleProfile?
    var customPrompt: String

    init(
        id: UUID = UUID(),
        appName: String,
        bundleIDPrefix: String,
        cleanupMode: CleanupOverride = .inherit,
        literalFormatting: ToggleOverride = .inherit,
        styleProfile: AppStyleProfile? = nil,
        customPrompt: String = ""
    ) {
        self.id = id
        self.appName = appName
        self.bundleIDPrefix = bundleIDPrefix
        self.cleanupMode = cleanupMode
        self.literalFormatting = literalFormatting
        self.styleProfile = styleProfile
        self.customPrompt = customPrompt
    }

    /// Concise description of the non-default overrides configured on this rule.
    var overrideSummary: String {
        var parts: [String] = []
        if cleanupMode != .inherit {
            parts.append("Cleanup: \(cleanupMode.label)")
        }
        if literalFormatting != .inherit {
            parts.append("Literal: \(literalFormatting.label)")
        }
        if let styleProfile {
            parts.append("Style: \(styleProfile.label)")
        }
        if !customPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append("Custom prompt")
        }
        return parts.isEmpty ? "Inherits global defaults" : parts.joined(separator: " · ")
    }

    static func normalizedBundleIDPrefix(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while value.hasSuffix(".") {
            value.removeLast()
        }
        return value
    }

    /// Resolves effective cleanup, literal formatting, style profile, and
    /// optional custom cleanup prompt for `bundleID`. Matches exact bundle IDs
    /// or dot-separated prefixes case-insensitively, preferring the longest
    /// matching prefix. Falls back identically to global defaults plus
    /// `AppStyleProfile.forBundleIdentifier(_:)` when no rule matches.
    static func resolve(
        forBundleID bundleID: String?,
        defaultCleanup: Bool,
        defaultLiteralFormatting: Bool,
        rules: [AppDictationRule]
    ) -> ResolvedDictationStyle {
        let fallbackStyle = AppStyleProfile.forBundleIdentifier(bundleID)
        guard let normalizedBundleID = bundleID?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
              !normalizedBundleID.isEmpty else {
            return ResolvedDictationStyle(
                cleanupEnabled: defaultCleanup,
                literalFormatting: defaultLiteralFormatting,
                styleProfile: fallbackStyle,
                customPrompt: nil
            )
        }

        var bestRule: AppDictationRule?
        var bestLength = -1
        for rule in rules {
            let prefix = normalizedBundleIDPrefix(rule.bundleIDPrefix)
            guard !prefix.isEmpty else { continue }
            let matches = normalizedBundleID == prefix || normalizedBundleID.hasPrefix(prefix + ".")
            if matches, prefix.count > bestLength {
                bestRule = rule
                bestLength = prefix.count
            }
        }

        guard let rule = bestRule else {
            return ResolvedDictationStyle(
                cleanupEnabled: defaultCleanup,
                literalFormatting: defaultLiteralFormatting,
                styleProfile: fallbackStyle,
                customPrompt: nil
            )
        }

        let cleanupEnabled: Bool
        switch rule.cleanupMode {
        case .inherit: cleanupEnabled = defaultCleanup
        case .fast: cleanupEnabled = false
        case .polished: cleanupEnabled = true
        }

        let literalFormatting: Bool
        switch rule.literalFormatting {
        case .inherit: literalFormatting = defaultLiteralFormatting
        case .enabled: literalFormatting = true
        case .disabled: literalFormatting = false
        }

        let trimmedPrompt = rule.customPrompt.trimmingCharacters(in: .whitespacesAndNewlines)

        return ResolvedDictationStyle(
            cleanupEnabled: cleanupEnabled,
            literalFormatting: literalFormatting,
            styleProfile: rule.styleProfile ?? fallbackStyle,
            customPrompt: trimmedPrompt.isEmpty ? nil : trimmedPrompt
        )
    }
}
