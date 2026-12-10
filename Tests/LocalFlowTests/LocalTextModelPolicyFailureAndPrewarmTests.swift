import Foundation
import XCTest
@testable import LocalFlow

@MainActor
final class LocalTextModelPolicyFailureAndPrewarmTests: XCTestCase {
    func testCommandThrowsAUserVisibleErrorWhenBothBackendsFail() async {
        let apple = PolicyAppleBackendSpy(isAvailable: true)
        apple.commandResults = [.failure(TestTransportError.appleUnavailable)]
        let ollama = PolicyOllamaBackendSpy()
        ollama.commandResults = [.failure(URLError(.cannotConnectToHost))]
        let policy = LocalTextModelPolicy(apple: apple, ollama: ollama)

        do {
            _ = try await policy.command(
                system: "Shorten the text.",
                prompt: "A long passage",
                model: "gemma3:4b",
                reasoning: .off,
                fallback: "A long passage"
            )
            XCTFail("A transport failure from both command backends must be shown to the user")
        } catch {
            XCTAssertEqual(
                error.localizedDescription,
                "Command mode needs Apple Intelligence or a running Ollama server."
            )
        }

        XCTAssertEqual(apple.commandCallCount, 1)
        XCTAssertEqual(ollama.commandCallCount, 1)
        XCTAssertEqual(policy.ollamaReachability, .unreachable)
    }

    func testCommandKeepsTheFallbackWhenBothBackendsProduceInvalidOutput() async throws {
        let apple = PolicyAppleBackendSpy(isAvailable: true)
        apple.commandResults = [.success(.init(text: "   ", finishReason: .complete))]
        let ollama = PolicyOllamaBackendSpy()
        ollama.commandResults = [.success(.init(text: "Partial rewrite", finishReason: .length))]
        let policy = LocalTextModelPolicy(apple: apple, ollama: ollama)

        let result = try await policy.command(
            system: "Shorten the text.",
            prompt: "A long passage",
            model: "gemma3:4b",
            reasoning: .off,
            fallback: "A long passage"
        )

        XCTAssertEqual(result, "A long passage")
        XCTAssertEqual(apple.commandCallCount, 1)
        XCTAssertEqual(ollama.commandCallCount, 1)
    }

    func testCompletedPrewarmForTheSameModelIsSuppressedDuringTheCooldown() async {
        let clock = PolicyTestClock(now: Date(timeIntervalSinceReferenceDate: 0))
        let apple = PolicyAppleBackendSpy(isAvailable: false)
        let ollama = PolicyOllamaBackendSpy()
        let policy = LocalTextModelPolicy(
            apple: apple,
            ollama: ollama,
            now: { clock.now },
            prewarmCooldown: 60
        )

        await policy.prewarm(model: "s1-mini")
        clock.now = Date(timeIntervalSinceReferenceDate: 59)
        await policy.prewarm(model: "s1-mini")

        XCTAssertEqual(ollama.prewarmModels, ["s1-mini"])
    }

    func testCompletedPrewarmRunsAgainAfterItsCooldownExpires() async {
        let clock = PolicyTestClock(now: Date(timeIntervalSinceReferenceDate: 0))
        let apple = PolicyAppleBackendSpy(isAvailable: false)
        let ollama = PolicyOllamaBackendSpy()
        let policy = LocalTextModelPolicy(
            apple: apple,
            ollama: ollama,
            now: { clock.now },
            prewarmCooldown: 60
        )

        await policy.prewarm(model: "s1-mini")
        clock.now = Date(timeIntervalSinceReferenceDate: 60)
        await policy.prewarm(model: "s1-mini")

        XCTAssertEqual(ollama.prewarmModels, ["s1-mini", "s1-mini"])
    }

    func testApplePrewarmForTheSameModelIsSuppressedDuringTheCooldown() async {
        let clock = PolicyTestClock(now: Date(timeIntervalSinceReferenceDate: 0))
        let apple = PolicyAppleBackendSpy(isAvailable: true)
        let ollama = PolicyOllamaBackendSpy()
        let policy = LocalTextModelPolicy(
            apple: apple,
            ollama: ollama,
            now: { clock.now },
            prewarmCooldown: 60
        )

        await policy.prewarm(model: "s1-mini")
        clock.now = Date(timeIntervalSinceReferenceDate: 59)
        await policy.prewarm(model: "s1-mini")

        XCTAssertEqual(apple.prewarmCallCount, 1)
        XCTAssertTrue(ollama.prewarmModels.isEmpty)
    }

    func testApplePrewarmForTheSameModelRunsAgainAfterTheCooldownExpires() async {
        let clock = PolicyTestClock(now: Date(timeIntervalSinceReferenceDate: 0))
        let apple = PolicyAppleBackendSpy(isAvailable: true)
        let ollama = PolicyOllamaBackendSpy()
        let policy = LocalTextModelPolicy(
            apple: apple,
            ollama: ollama,
            now: { clock.now },
            prewarmCooldown: 60
        )

        await policy.prewarm(model: "s1-mini")
        clock.now = Date(timeIntervalSinceReferenceDate: 60)
        await policy.prewarm(model: "s1-mini")

        XCTAssertEqual(apple.prewarmCallCount, 2)
        XCTAssertTrue(ollama.prewarmModels.isEmpty)
    }

    func testApplePrewarmUsesOneCooldownForDictationAndCommandModels() async {
        let clock = PolicyTestClock(now: Date(timeIntervalSinceReferenceDate: 0))
        let apple = PolicyAppleBackendSpy(isAvailable: true)
        let ollama = PolicyOllamaBackendSpy()
        let policy = LocalTextModelPolicy(
            apple: apple,
            ollama: ollama,
            now: { clock.now },
            prewarmCooldown: 60
        )

        await policy.prewarm(model: "s1-mini")
        clock.now = Date(timeIntervalSinceReferenceDate: 1)
        await policy.prewarm(model: "gemma3:4b")

        XCTAssertEqual(apple.prewarmCallCount, 1)
        XCTAssertTrue(ollama.prewarmModels.isEmpty)
    }

    func testOllamaPrewarmIsNotSuppressedByAnEarlierApplePrewarmForTheSameModel() async {
        let clock = PolicyTestClock(now: Date(timeIntervalSinceReferenceDate: 0))
        let apple = PolicyAppleBackendSpy(isAvailable: true)
        let ollama = PolicyOllamaBackendSpy()
        let policy = LocalTextModelPolicy(
            apple: apple,
            ollama: ollama,
            now: { clock.now },
            prewarmCooldown: 60
        )

        await policy.prewarm(model: "s1-mini")
        apple.isAvailable = false
        clock.now = Date(timeIntervalSinceReferenceDate: 1)
        await policy.prewarm(model: "s1-mini")

        XCTAssertEqual(apple.prewarmCallCount, 1)
        XCTAssertEqual(ollama.prewarmModels, ["s1-mini"])
    }

    func testApplePrewarmIsNotSuppressedByAnEarlierOllamaPrewarmForTheSameModel() async {
        let clock = PolicyTestClock(now: Date(timeIntervalSinceReferenceDate: 0))
        let apple = PolicyAppleBackendSpy(isAvailable: false)
        let ollama = PolicyOllamaBackendSpy()
        let policy = LocalTextModelPolicy(
            apple: apple,
            ollama: ollama,
            now: { clock.now },
            prewarmCooldown: 60
        )

        await policy.prewarm(model: "s1-mini")
        apple.isAvailable = true
        clock.now = Date(timeIntervalSinceReferenceDate: 1)
        await policy.prewarm(model: "s1-mini")

        XCTAssertEqual(ollama.prewarmModels, ["s1-mini"])
        XCTAssertEqual(apple.prewarmCallCount, 1)
    }

    func testInstalledModelsAreCachedWithinTTLAcrossCleanupAndCommand() async throws {
        let clock = PolicyTestClock(now: Date(timeIntervalSinceReferenceDate: 0))
        let apple = PolicyAppleBackendSpy(isAvailable: false)
        let ollama = PolicyOllamaBackendSpy()
        ollama.installedModelsResults = [
            .success(["s1-mini", "gemma3:4b"]),
            .success(["qwen3:4b"]),
        ]
        ollama.cleanupResults = [
            .success(.init(text: "First cleaned.", finishReason: .complete)),
            .success(.init(text: "Second cleaned.", finishReason: .complete)),
        ]
        ollama.commandResults = [
            .success(.init(text: "Edited.", finishReason: .complete)),
        ]
        let policy = LocalTextModelPolicy(
            apple: apple,
            ollama: ollama,
            now: { clock.now },
            modelListCacheTTL: 60
        )

        _ = try await policy.cleanup("first", model: "s1-mini", profile: .general)
        clock.now = Date(timeIntervalSinceReferenceDate: 30)
        _ = try await policy.cleanup("second", model: "s1-mini", profile: .general)
        clock.now = Date(timeIntervalSinceReferenceDate: 59)
        let commandOutput = try await policy.command(
            system: "Edit", prompt: "Text", model: "gemma3:4b", reasoning: .off, fallback: "Text"
        )
        let models = await policy.installedOllamaModels()

        XCTAssertEqual(commandOutput, "Edited.")
        XCTAssertEqual(models, ["s1-mini", "gemma3:4b"])
        XCTAssertEqual(ollama.installedModelsCallCount, 1)
    }

    func testInstalledModelsCacheExpiresAfterTTL() async throws {
        let clock = PolicyTestClock(now: Date(timeIntervalSinceReferenceDate: 0))
        let apple = PolicyAppleBackendSpy(isAvailable: false)
        let ollama = PolicyOllamaBackendSpy()
        ollama.installedModelsResults = [
            .success(["gemma3:4b"]),
            .success(["s1-mini", "gemma3:4b"]),
        ]
        ollama.cleanupResults = [
            .success(.init(text: "First.", finishReason: .complete)),
            .success(.init(text: "Second.", finishReason: .complete)),
        ]
        let policy = LocalTextModelPolicy(
            apple: apple,
            ollama: ollama,
            now: { clock.now },
            modelListCacheTTL: 60
        )

        _ = try await policy.cleanup("first", model: "s1-mini", profile: .general)
        XCTAssertEqual(ollama.cleanupModels, ["gemma3:4b"])
        XCTAssertEqual(ollama.installedModelsCallCount, 1)

        clock.now = Date(timeIntervalSinceReferenceDate: 60)
        _ = try await policy.cleanup("second", model: "s1-mini", profile: .general)
        XCTAssertEqual(ollama.cleanupModels, ["gemma3:4b", "s1-mini"])
        XCTAssertEqual(ollama.installedModelsCallCount, 2)
    }

    func testInstalledModelsCacheInvalidatesOnHTTPErrorWithinTTL() async throws {
        let clock = PolicyTestClock(now: Date(timeIntervalSinceReferenceDate: 0))
        let apple = PolicyAppleBackendSpy(isAvailable: false)
        let ollama = PolicyOllamaBackendSpy()
        ollama.installedModelsResults = [
            .success(["s1-mini", "gemma3:4b"]),
            .success(["gemma3:4b"]),
        ]
        ollama.cleanupResults = [
            .failure(OllamaClientError.httpStatus(404)),
            .success(.init(text: "Recovered.", finishReason: .complete)),
        ]
        let policy = LocalTextModelPolicy(
            apple: apple,
            ollama: ollama,
            now: { clock.now },
            modelListCacheTTL: 60
        )

        let failed = try await policy.cleanup("first", model: "s1-mini", profile: .general)
        XCTAssertFalse(failed.succeeded)
        XCTAssertEqual(ollama.cleanupModels, ["s1-mini"])
        XCTAssertEqual(ollama.installedModelsCallCount, 1)

        clock.now = Date(timeIntervalSinceReferenceDate: 5)
        let recovered = try await policy.cleanup("second", model: "s1-mini", profile: .general)
        XCTAssertTrue(recovered.succeeded)
        XCTAssertEqual(ollama.cleanupModels, ["s1-mini", "gemma3:4b"])
        XCTAssertEqual(ollama.installedModelsCallCount, 2)
    }

    func testInstalledModelsCacheInvalidatesWhenReachabilityDropsToUnreachable() async {
        let clock = PolicyTestClock(now: Date(timeIntervalSinceReferenceDate: 0))
        let apple = PolicyAppleBackendSpy(isAvailable: false)
        let ollama = PolicyOllamaBackendSpy()
        ollama.installedModelsResults = [
            .success(["s1-mini"]),
            .success(["s1-mini", "gemma3:4b"]),
        ]
        ollama.probeResults = [.failure(URLError(.cannotConnectToHost))]
        let policy = LocalTextModelPolicy(
            apple: apple,
            ollama: ollama,
            now: { clock.now },
            modelListCacheTTL: 60
        )

        let initial = await policy.installedOllamaModels()
        XCTAssertEqual(initial, ["s1-mini"])
        XCTAssertEqual(ollama.installedModelsCallCount, 1)

        let reachable = await policy.probeOllama()
        XCTAssertFalse(reachable)
        XCTAssertEqual(policy.ollamaReachability, .unreachable)

        clock.now = Date(timeIntervalSinceReferenceDate: 5)
        let refreshed = await policy.installedOllamaModels()
        XCTAssertEqual(refreshed, ["s1-mini", "gemma3:4b"])
        XCTAssertEqual(ollama.installedModelsCallCount, 2)
    }

    func testInstalledModelsForceRefreshBypassesAndUpdatesCache() async {
        let clock = PolicyTestClock(now: Date(timeIntervalSinceReferenceDate: 0))
        let apple = PolicyAppleBackendSpy(isAvailable: false)
        let ollama = PolicyOllamaBackendSpy()
        ollama.installedModelsResults = [
            .success(["s1-mini"]),
            .success(["s1-mini", "gemma3:4b"]),
        ]
        let policy = LocalTextModelPolicy(
            apple: apple,
            ollama: ollama,
            now: { clock.now },
            modelListCacheTTL: 60
        )

        let first = await policy.installedOllamaModels()
        XCTAssertEqual(first, ["s1-mini"])

        clock.now = Date(timeIntervalSinceReferenceDate: 10)
        let forced = await policy.installedOllamaModels(forceRefresh: true)
        XCTAssertEqual(forced, ["s1-mini", "gemma3:4b"])
        XCTAssertEqual(ollama.installedModelsCallCount, 2)

        clock.now = Date(timeIntervalSinceReferenceDate: 65)
        let cachedAfterRefresh = await policy.installedOllamaModels()
        XCTAssertEqual(cachedAfterRefresh, ["s1-mini", "gemma3:4b"])
        XCTAssertEqual(ollama.installedModelsCallCount, 2)
    }

    func testCommandRefreshesWhenCachedModelListHasNoUsableCommandModel() async throws {
        let clock = PolicyTestClock(now: Date(timeIntervalSinceReferenceDate: 0))
        let apple = PolicyAppleBackendSpy(isAvailable: false)
        let ollama = PolicyOllamaBackendSpy()
        ollama.installedModelsResults = [
            .success(["s1-mini"]),
            .success(["s1-mini", "gemma3:4b"]),
        ]
        ollama.cleanupResults = [.success(.init(text: "Cleaned.", finishReason: .complete))]
        ollama.commandResults = [.success(.init(text: "Edited.", finishReason: .complete))]
        let policy = LocalTextModelPolicy(
            apple: apple,
            ollama: ollama,
            now: { clock.now },
            modelListCacheTTL: 60
        )

        _ = try await policy.cleanup("raw", model: "s1-mini", profile: .general)
        clock.now = Date(timeIntervalSinceReferenceDate: 10)
        let output = try await policy.command(
            system: "Edit", prompt: "Text", model: "gemma3:4b", reasoning: .off, fallback: "Text"
        )

        XCTAssertEqual(output, "Edited.")
        XCTAssertEqual(ollama.installedModelsCallCount, 2)
    }

    func testSingleUseSessionCacheConsumesMatchingSessionOnceAndNeverReusesIt() {
        final class FakeSession {}

        var cache = SingleUseSessionCache<FakeSession>()
        let prewarmed = FakeSession()
        cache.store(instructions: "general", session: prewarmed)
        XCTAssertTrue(cache.hasMatch(for: "general"))
        XCTAssertFalse(cache.hasMatch(for: "email"))

        // Mismatched instructions create a fresh session without discarding the cached one.
        let emailSession = cache.take(instructions: "email", make: { FakeSession() })
        XCTAssertFalse(emailSession === prewarmed)
        XCTAssertTrue(cache.hasMatch(for: "general"))

        // Matching instructions consume and clear the cached session.
        let taken = cache.take(instructions: "general", make: { FakeSession() })
        XCTAssertTrue(taken === prewarmed)
        XCTAssertFalse(cache.hasMatch(for: "general"))

        // A second matching call never reuses the consumed session.
        let next = cache.take(instructions: "general", make: { FakeSession() })
        XCTAssertFalse(next === prewarmed)
    }
}

@MainActor
private final class PolicyAppleBackendSpy: AppleTextModelBackend {
    var isAvailable: Bool
    var commandResults: [Result<TextModelGeneration, Error>] = []
    private(set) var commandCallCount = 0
    private(set) var prewarmCallCount = 0

    init(isAvailable: Bool) {
        self.isAvailable = isAvailable
    }

    func cleanup(_ text: String, profile: AppStyleProfile) async throws -> TextModelGeneration {
        throw TestTransportError.unused
    }

    func command(system: String, prompt: String) async throws -> TextModelGeneration {
        commandCallCount += 1
        return try commandResults.removeFirst().get()
    }

    func prewarm() {
        prewarmCallCount += 1
    }
}

@MainActor
private final class PolicyOllamaBackendSpy: OllamaTextModelBackend {
    var cleanupResults: [Result<TextModelGeneration, Error>] = []
    var commandResults: [Result<TextModelGeneration, Error>] = []
    var installedModelsResults: [Result<[String], Error>] = []
    var probeResults: [Result<Void, Error>] = []
    private(set) var cleanupModels: [String] = []
    private(set) var commandCallCount = 0
    private(set) var prewarmModels: [String] = []
    private(set) var installedModelsCallCount = 0

    func cleanup(
        _ text: String,
        model: String,
        profile: AppStyleProfile
    ) async throws -> TextModelGeneration {
        cleanupModels.append(model)
        guard !cleanupResults.isEmpty else { throw TestTransportError.unused }
        return try cleanupResults.removeFirst().get()
    }

    func command(
        system: String,
        prompt: String,
        model: String,
        reasoning: ReasoningLevel
    ) async throws -> TextModelGeneration {
        commandCallCount += 1
        return try commandResults.removeFirst().get()
    }

    func prewarm(model: String) async {
        prewarmModels.append(model)
    }

    func probe() async throws {
        guard !probeResults.isEmpty else { return }
        try probeResults.removeFirst().get()
    }

    func installedModels() async throws -> [String] {
        installedModelsCallCount += 1
        guard !installedModelsResults.isEmpty else { return ["gemma3:4b"] }
        return try installedModelsResults.removeFirst().get()
    }
}

@MainActor
private final class PolicyTestClock {
    var now: Date

    init(now: Date) {
        self.now = now
    }
}

private enum TestTransportError: Error {
    case appleUnavailable
    case unused
}
