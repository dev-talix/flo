import Foundation

/// Runs on-demand local text cleanup against an already-delivered dictation
/// without overwriting the original transcript or clipboard on failure.
enum RepolishLastDictation {
    enum Outcome: Equatable {
        case polished(String)
        case unavailable(original: String, issue: UserFacingIssue)
    }

    static let unavailableSummary = "Couldn't polish dictation"
    static let unavailableDetails =
        "Re-polishing requires Apple Intelligence (macOS 26+) or a running Ollama server with a cleanup model installed. Check Settings > Cleanup."

    @MainActor
    static func polish(
        _ text: String,
        model: String,
        profile: AppStyleProfile = .general,
        policy: LocalTextModelPolicy? = nil
    ) async -> Outcome {
        let resolvedPolicy = policy ?? .shared
        return await polish(text, model: model, profile: profile) { raw, model, profile in
            try await resolvedPolicy.cleanup(raw, model: model, profile: profile)
        }
    }

    @MainActor
    static func polish(
        _ text: String,
        model: String,
        profile: AppStyleProfile = .general,
        cleanup: @MainActor (String, String, AppStyleProfile) async throws -> TranscriptCleanupResult
    ) async -> Outcome {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .unavailable(
                original: text,
                issue: UserFacingIssue(
                    summary: "Nothing to polish",
                    details: "Dictate something first, then try again."
                )
            )
        }
        do {
            let result = try await cleanup(trimmed, model, profile)
            let polished = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard result.succeeded, !polished.isEmpty else {
                return .unavailable(
                    original: text,
                    issue: UserFacingIssue(
                        summary: unavailableSummary,
                        details: unavailableDetails
                    )
                )
            }
            return .polished(polished)
        } catch {
            return .unavailable(
                original: text,
                issue: UserFacingIssue(
                    summary: unavailableSummary,
                    details: "\(unavailableDetails) (\(error.localizedDescription))"
                )
            )
        }
    }
}
