import Foundation

struct TextModelGeneration: Equatable {
    enum FinishReason: Equatable {
        case complete
        case length
    }

    let text: String
    let finishReason: FinishReason
}

@MainActor
protocol AppleTextModelBackend: AnyObject {
    var isAvailable: Bool { get }

    func cleanup(_ text: String, profile: AppStyleProfile) async throws -> TextModelGeneration
    func cleanup(
        _ text: String,
        profile: AppStyleProfile,
        customPrompt: String?
    ) async throws -> TextModelGeneration
    func command(system: String, prompt: String) async throws -> TextModelGeneration
    func prewarm()
    func prewarm(profile: AppStyleProfile)
    func prewarm(profile: AppStyleProfile, customPrompt: String?)
}

extension AppleTextModelBackend {
    func prewarm(profile: AppStyleProfile) {
        prewarm()
    }

    func prewarm(profile: AppStyleProfile, customPrompt: String?) {
        prewarm(profile: profile)
    }
}

extension AppleTextModelBackend {
    func cleanup(
        _ text: String,
        profile: AppStyleProfile,
        customPrompt: String?
    ) async throws -> TextModelGeneration {
        try await cleanup(text, profile: profile)
    }
}

@MainActor
protocol OllamaTextModelBackend: AnyObject {
    func cleanup(
        _ text: String,
        model: String,
        profile: AppStyleProfile
    ) async throws -> TextModelGeneration

    func cleanup(
        _ text: String,
        model: String,
        profile: AppStyleProfile,
        customPrompt: String?
    ) async throws -> TextModelGeneration

    func command(
        system: String,
        prompt: String,
        model: String,
        reasoning: ReasoningLevel
    ) async throws -> TextModelGeneration

    func prewarm(model: String) async
    func probe() async throws
    func installedModels() async throws -> [String]
}

extension OllamaTextModelBackend {
    func cleanup(
        _ text: String,
        model: String,
        profile: AppStyleProfile,
        customPrompt: String?
    ) async throws -> TextModelGeneration {
        try await cleanup(text, model: model, profile: profile)
    }

    func probe() async throws { throw URLError(.unsupportedURL) }
    func installedModels() async throws -> [String] { throw URLError(.unsupportedURL) }
}

enum OllamaReachability: Equatable {
    case unknown
    case reachable
    case unreachable
}

/// Chooses the local text backend and applies the same failure rules to
/// dictation cleanup and command mode. All mutable backend state lives on the
/// main actor because menu availability reads it synchronously.
@MainActor
final class LocalTextModelPolicy {
    enum CommandModelError: Error, LocalizedError, Equatable {
        case noUsableModel(configured: String)

        var errorDescription: String? {
            switch self {
            case .noUsableModel(let model):
                return "Command mode needs an installed instruct model. \"\(model)\" cannot be used. Install gemma3:4b with \"ollama pull gemma3:4b\", or select an installed instruct model in Settings > Command mode."
            }
        }
    }

    static let shared = LocalTextModelPolicy(
        apple: AppleIntelligenceTextModelBackend(),
        ollama: OllamaLocalTextModelBackend()
    )

    private struct PrewarmOperation {
        let id: UUID
        let task: Task<Void, Never>
    }

    private enum PrewarmKey: Hashable {
        case apple
        case ollama(String)
    }

    private struct CachedModelList {
        let models: [String]
        let fetchedAt: Date
    }

    private let apple: any AppleTextModelBackend
    private let ollama: any OllamaTextModelBackend
    private let now: @MainActor () -> Date
    private let prewarmCooldown: TimeInterval
    private let modelListCacheTTL: TimeInterval
    private var prewarmOperations: [PrewarmKey: PrewarmOperation] = [:]
    private var lastPrewarmByKey: [PrewarmKey: Date] = [:]
    private var cachedInstalledModels: CachedModelList?
    private var installedModelsCacheGeneration = 0

    private(set) var ollamaReachability = OllamaReachability.unknown

    var isAppleAvailable: Bool {
        apple.isAvailable
    }

    var isCommandAvailable: Bool {
        isAppleAvailable || ollamaReachability == .reachable
    }

    init(
        apple: any AppleTextModelBackend,
        ollama: any OllamaTextModelBackend,
        now: @escaping @MainActor () -> Date = { Date() },
        prewarmCooldown: TimeInterval = 60,
        modelListCacheTTL: TimeInterval = 60
    ) {
        self.apple = apple
        self.ollama = ollama
        self.now = now
        self.prewarmCooldown = prewarmCooldown
        self.modelListCacheTTL = modelListCacheTTL
    }

    func cleanup(
        _ rawText: String,
        model: String,
        profile: AppStyleProfile,
        customPrompt: String? = nil
    ) async throws -> TranscriptCleanupResult {
        let trace = DictationTrace.current
        if apple.isAvailable {
            do {
                trace?.record(.appleStarted)
                let generation = try await apple.cleanup(
                    rawText,
                    profile: profile,
                    customPrompt: customPrompt
                )
                try Task.checkCancellation()
                DictationDiagnosticStore.Recording.current?.record(.init(
                    stage: "cleanupCandidate", text: generation.text,
                    status: String(describing: generation.finishReason), model: "apple"))
                let result = validatedCleanup(generation, raw: rawText)
                trace?.record(.appleFinished, status: result.succeeded ? .success : .fallback)
                if result.succeeded { return result }
            } catch {
                trace?.record(.appleFinished, status: isCancellation(error) || Task.isCancelled ? .cancelled : .failed)
                if isCancellation(error) || Task.isCancelled {
                    throw CancellationError()
                }
                try Task.checkCancellation()
            }
            trace?.record(.cleanupFallback, status: .ollama)
        }

        do {
            return try await ollamaCleanup(
                rawText,
                model: model,
                profile: profile,
                customPrompt: customPrompt
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return TranscriptCleanupResult(text: rawText, succeeded: false)
        }
    }

    func command(
        system: String,
        prompt: String,
        model: String,
        reasoning: ReasoningLevel,
        fallback: String
    ) async throws -> String {
        if apple.isAvailable {
            do {
                let generation = try await apple.command(system: system, prompt: prompt)
                try Task.checkCancellation()
                if let text = validatedCommand(generation) { return text }
            } catch {
                if isCancellation(error) || Task.isCancelled {
                    throw CancellationError()
                }
                try Task.checkCancellation()
            }
        }

        do {
            return try await ollamaCommand(
                system: system,
                prompt: prompt,
                model: model,
                reasoning: reasoning
            ) ?? fallback
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as CommandModelError {
            throw error
        } catch {
            throw CommandMode.CommandError.unavailable
        }
    }

    /// Keeps Ollama generation and reachability transitions together after
    /// the preferred Apple backend is unavailable or rejects a result.
    private func ollamaCleanup(
        _ rawText: String,
        model: String,
        profile: AppStyleProfile,
        customPrompt: String?
    ) async throws -> TranscriptCleanupResult {
        let trace = DictationTrace.current
        let resolvedModel = await resolvedOllamaModel(model)
        let generation: TextModelGeneration
        do {
            trace?.record(.ollamaStarted, fields: DictationTrace.runtimeFields(), model: resolvedModel)
            generation = try await ollama.cleanup(
                rawText,
                model: resolvedModel,
                profile: profile,
                customPrompt: customPrompt
            )
            DictationDiagnosticStore.Recording.current?.record(.init(
                stage: "cleanupCandidate", text: generation.text,
                status: String(describing: generation.finishReason), model: resolvedModel))
            try Task.checkCancellation()
            trace?.record(.ollamaFinished, status: .success, fields: DictationTrace.runtimeFields(), model: resolvedModel)
            ollamaReachability = .reachable
        } catch {
            trace?.record(.ollamaFinished, status: isCancellation(error) || Task.isCancelled ? .cancelled : .failed, fields: DictationTrace.runtimeFields(), model: resolvedModel)
            try handleOllamaFailure(error)
        }
        return validatedCleanup(generation, raw: rawText)
    }

    private func ollamaCommand(
        system: String,
        prompt: String,
        model: String,
        reasoning: ReasoningLevel
    ) async throws -> String? {
        let resolvedModel = try await resolvedOllamaCommandModel(model)
        let generation: TextModelGeneration
        do {
            generation = try await ollama.command(
                system: system,
                prompt: prompt,
                model: resolvedModel,
                reasoning: reasoning
            )
            try Task.checkCancellation()
            ollamaReachability = .reachable
        } catch {
            try handleOllamaFailure(error)
        }
        return validatedCommand(generation)
    }

    private func resolvedOllamaCommandModel(_ configuredModel: String) async throws -> String {
        let trace = DictationTrace.current
        if let cached = validCachedInstalledModels() {
            try Task.checkCancellation()
            if let resolved = selectOllamaCommandModel(configuredModel, from: cached) {
                return resolved
            }
        }
        trace?.record(.ollamaDiscoveryStarted, model: configuredModel)
        let models: [String]
        do {
            models = try await fetchInstalledOllamaModels(forceRefresh: true)
            try Task.checkCancellation()
            trace?.record(.ollamaDiscoveryFinished, status: .success)
        } catch {
            trace?.record(.ollamaDiscoveryFinished, status: isCancellation(error) || Task.isCancelled ? .cancelled : .failed)
            try handleOllamaFailure(error)
        }

        guard let resolved = selectOllamaCommandModel(configuredModel, from: models) else {
            invalidateInstalledModelsCache()
            throw CommandModelError.noUsableModel(configured: configuredModel)
        }
        return resolved
    }

    private func selectOllamaCommandModel(_ configuredModel: String, from models: [String]) -> String? {
        if models.contains(configuredModel), !S1MiniCleanup.matches(model: configuredModel) {
            return configuredModel
        }
        guard models.contains("gemma3:4b") else { return nil }
        DiagLog.log("configured Ollama command model %@ cannot be used; using gemma3:4b", configuredModel)
        return "gemma3:4b"
    }

    private func resolvedOllamaModel(_ configuredModel: String) async -> String {
        let trace = DictationTrace.current
        let models: [String]
        if let cached = validCachedInstalledModels() {
            models = cached
        } else {
            trace?.record(.ollamaDiscoveryStarted, model: configuredModel)
            models = await installedOllamaModels(forceRefresh: true)
            trace?.record(.ollamaDiscoveryFinished, status: Task.isCancelled ? .cancelled : nil)
        }
        guard !models.isEmpty, !models.contains(configuredModel) else {
            return configuredModel
        }

        let resolvedModel = models.contains("gemma3:4b") ? "gemma3:4b" : models[0]
        DiagLog.log(
            "configured Ollama model %@ is not installed; using %@",
            configuredModel,
            resolvedModel
        )
        return resolvedModel
    }

    func prewarm(
        model: String,
        profile: AppStyleProfile = .general,
        customPrompt: String? = nil
    ) async {
        let trace = DictationTrace.current
        trace?.record(.prewarmStarted, model: model)
        var status: DictationTrace.Status?
        defer { trace?.record(.prewarmReturned, status: status, model: model) }
        let key = isAppleAvailable ? PrewarmKey.apple : .ollama(model)

        if let operation = prewarmOperations[key] {
            status = .shared
            await operation.task.value
            return
        }

        let now = now()
        if let lastPrewarm = lastPrewarmByKey[key],
           now.timeIntervalSince(lastPrewarm) < prewarmCooldown {
            status = .cooldown
            return
        }
        lastPrewarmByKey[key] = now

        if key == .apple {
            status = .apple
            apple.prewarm(profile: profile, customPrompt: customPrompt)
            return
        }

        let id = UUID()
        status = .ollama
        let task = Task { [ollama] in
            await ollama.prewarm(model: model)
        }
        prewarmOperations[key] = PrewarmOperation(id: id, task: task)
        await task.value
        if prewarmOperations[key]?.id == id {
            prewarmOperations[key] = nil
        }
    }

    func probeOllama() async -> Bool {
        do {
            try await ollama.probe()
            try Task.checkCancellation()
            ollamaReachability = .reachable
            return true
        } catch {
            if isCancellation(error) || Task.isCancelled {
                return ollamaReachability == .reachable
            }
            updateReachability(after: error)
            return false
        }
    }

    func installedOllamaModels(forceRefresh: Bool = false) async -> [String] {
        do {
            return try await fetchInstalledOllamaModels(forceRefresh: forceRefresh)
        } catch {
            if isCancellation(error) || Task.isCancelled { return [] }
            invalidateInstalledModelsCache()
            updateReachability(after: error)
            return []
        }
    }

    private func validCachedInstalledModels() -> [String]? {
        guard modelListCacheTTL > 0, let cached = cachedInstalledModels else { return nil }
        let age = now().timeIntervalSince(cached.fetchedAt)
        guard age >= 0, age < modelListCacheTTL else {
            cachedInstalledModels = nil
            return nil
        }
        return cached.models
    }

    private func invalidateInstalledModelsCache() {
        cachedInstalledModels = nil
        installedModelsCacheGeneration &+= 1
    }

    private func fetchInstalledOllamaModels(forceRefresh: Bool = false) async throws -> [String] {
        if !forceRefresh, let cached = validCachedInstalledModels() {
            try Task.checkCancellation()
            return cached
        }
        let generation = installedModelsCacheGeneration
        let models = try await ollama.installedModels()
        try Task.checkCancellation()
        ollamaReachability = .reachable
        if modelListCacheTTL > 0, generation == installedModelsCacheGeneration {
            cachedInstalledModels = CachedModelList(models: models, fetchedAt: now())
        }
        return models
    }

    private func validatedCleanup(
        _ generation: TextModelGeneration,
        raw: String
    ) -> TranscriptCleanupResult {
        guard generation.finishReason == .complete else {
            return TranscriptCleanupResult(text: raw, succeeded: false)
        }
        return TranscriptCleanup.validationResult(generation.text, raw: raw)
    }

    private func validatedCommand(_ generation: TextModelGeneration) -> String? {
        guard generation.finishReason == .complete else { return nil }
        let text = generation.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private func handleOllamaFailure(_ error: Error) throws -> Never {
        if isCancellation(error) || Task.isCancelled {
            throw CancellationError()
        }
        invalidateInstalledModelsCache()
        updateReachability(after: error)
        throw error
    }

    private func updateReachability(after error: Error) {
        if isCancellation(error) { return }
        if error is URLError {
            ollamaReachability = .unreachable
            invalidateInstalledModelsCache()
        } else {
            ollamaReachability = .reachable
        }
    }

    private func isCancellation(_ error: Error) -> Bool {
        error is CancellationError
            || (error as? URLError)?.code == .cancelled
    }
}
