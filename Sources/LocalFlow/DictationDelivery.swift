import Foundation

/// Owns released audio until it is retained for retry or its delivery completes.
/// The session pipeline and mixed-mode injection queue keep their own scheduling rules.
@MainActor
final class DictationDelivery {
    struct Configuration {
        let context: DictationSessionContext
        var target: TextInjector.DictationTarget? = nil
        var trace: DictationTrace? = nil
        var diagnostics: DictationDiagnosticStore.Recording? = nil
        var personalVoice: PersonalVoiceStore.Recording? = nil
    }

    struct Release {
        let releasedAt: Date
        let hudGeneration: Int?
        let duration: Double
        let cleanupEnabled: Bool
        let styleProfile: AppStyleProfile
        let target: TextInjector.DictationTarget?

        var isPrivate: Bool { target?.isPrivate == true }
    }

    private struct Pending {
        let sequence: Int?
        let samples: [Float]
        let release: Release
    }

    typealias Inject = (String, TextInjector.CommandTarget?, TextInjector.DictationTarget?, @escaping () -> Void, @escaping () -> Void) -> Void

    private let transcribe: DictationSessionPipeline.Transcribe
    private let cleanup: DictationSessionPipeline.Cleanup
    private let inject: Inject
    private let recordTranscript: (String, AppStyleProfile) -> Void
    private let onOutcome: (DictationSessionOutcome, Release) -> Void
    private let onCancelled: (Release) -> Void
    private let onCommandCancelled: (Int) -> Void
    private let onProcessingCountChange: (Int) -> Void
    private let onPartialTranscript: (Int, String) -> Void
    private let stallTimeout: TimeInterval

    private var nextGeneration = 0
    private var configurations: [Int: Configuration] = [:]
    private var pending: [Int: Pending] = [:]
    private var generationsBySequence: [Int: Int] = [:]
    private var retrySamples: [[Float]] = []
    private var activeInjections: Set<UUID> = []
    private var pendingCommands: Set<Int> = []

    private lazy var pipeline = DictationSessionPipeline(
        transcribe: transcribe,
        cleanup: cleanup,
        onOutcome: { [weak self] in self?.finish($0) },
        onPartialTranscript: { [weak self] in self?.onPartialTranscript($0, $1) },
        stalledGenerationTimeout: stallTimeout
    )
    private lazy var injections = InjectionCoordinator(
        stallTimeout: stallTimeout,
        onInject: { [weak self] text, target, dictation, ready in
            guard let self else { ready(); return }
            self.deliver(text, target: target, dictation: dictation, ready: ready)
        },
        onCancel: { [weak self] sequence, kind in
            guard let self else { return }
            switch kind {
            case .command:
                self.pendingCommands.remove(sequence)
                self.onCommandCancelled(sequence)
            case .dictation:
                guard let generation = self.generationsBySequence[sequence] else { return }
                self.cancel(generation: generation)
            }
        },
        onProcessingCountChange: { [weak self] in self?.onProcessingCountChange($0) }
    )

    init(
        transcribe: @escaping DictationSessionPipeline.Transcribe,
        cleanup: @escaping DictationSessionPipeline.Cleanup,
        inject: @escaping Inject,
        recordTranscript: @escaping (String) -> Void = { _ in },
        recordStyledTranscript: ((String, AppStyleProfile) -> Void)? = nil,
        onOutcome: @escaping (DictationSessionOutcome, Release) -> Void,
        onPartialTranscript: @escaping (Int, String) -> Void = { _, _ in },
        onCancelled: @escaping (Release) -> Void,
        onCommandCancelled: @escaping (Int) -> Void,
        onProcessingCountChange: @escaping (Int) -> Void,
        stallTimeout: TimeInterval = 90
    ) {
        self.transcribe = transcribe
        self.cleanup = cleanup
        self.inject = inject
        self.recordTranscript = recordStyledTranscript ?? { text, _ in recordTranscript(text) }
        self.onOutcome = onOutcome
        self.onCancelled = onCancelled
        self.onCommandCancelled = onCommandCancelled
        self.onProcessingCountChange = onProcessingCountChange
        self.onPartialTranscript = onPartialTranscript
        self.stallTimeout = stallTimeout
    }

    var retryCount: Int { retrySamples.count }
    var isBusy: Bool { !pending.isEmpty || injections.pendingCount > 0 || !activeInjections.isEmpty }

    func begin(_ configuration: Configuration) -> Int {
        let generation = nextGeneration
        nextGeneration += 1
        configurations[generation] = configuration
        pipeline.begin(generation: generation, context: configuration.context,
                       trace: configuration.trace, diagnostics: configuration.diagnostics,
                       personalVoice: configuration.personalVoice)
        return generation
    }

    func incrementalSnapshotRange(generation: Int) -> ((Int) -> Range<Int>)? {
        pipeline.incrementalSnapshotRange(generation: generation)
    }

    func processIncrementalSnapshot(generation: Int, samples: [Float], sampleOffset: Int = 0) {
        pipeline.processIncrementalSnapshot(generation: generation, samples: samples, sampleOffset: sampleOffset)
    }

    func release(generation: Int, samples: [Float], nativeAudio: NativeAudioRecording? = nil,
                 releasedAt: Date = Date(), hudGeneration: Int? = nil) {
        guard let configuration = configurations[generation], pending[generation] == nil else { return }
        let audio = DictationAudioPreparation(samples: samples)
        let sequence = audio.isAdmitted ? injections.begin(kind: .dictation, trace: configuration.trace) : nil
        pending[generation] = Pending(sequence: sequence, samples: samples, release: Release(
            releasedAt: releasedAt, hudGeneration: hudGeneration, duration: audio.duration,
            cleanupEnabled: configuration.context.cleanupEnabled,
            styleProfile: configuration.context.styleProfile, target: configuration.target
        ))
        if let sequence { generationsBySequence[sequence] = generation }
        pipeline.recordCapturedAudio(generation: generation, samples: samples, nativeAudio: nativeAudio)
        pipeline.release(generation: generation, audio: audio)
    }

    /// See `DictationSessionPipeline.cancel(generation:interruptInference:)`.
    func cancel(generation: Int, interruptInference: Bool = true) {
        configurations.removeValue(forKey: generation)
        let cancelled = pending.removeValue(forKey: generation)
        if let sequence = cancelled?.sequence { generationsBySequence.removeValue(forKey: sequence) }
        pipeline.cancel(generation: generation, interruptInference: interruptInference)
        if let cancelled {
            if let sequence = cancelled.sequence { injections.complete(sequence, with: .skip) }
            onCancelled(cancelled.release)
        }
    }

    func retryFailedDictations(configuration: () -> Configuration) {
        let samplesToRetry = retrySamples
        retrySamples.removeAll()
        for samples in samplesToRetry {
            var retryConfiguration = configuration()
            // A manual retry never creates another personal voice clip.
            retryConfiguration.personalVoice = nil
            let generation = begin(retryConfiguration)
            release(generation: generation, samples: samples)
        }
    }

    func beginCommand() -> Int {
        let sequence = injections.begin(kind: .command)
        pendingCommands.insert(sequence)
        return sequence
    }
    func isCommandPending(_ sequence: Int) -> Bool { pendingCommands.contains(sequence) }

    func completeCommand(_ sequence: Int, with outcome: InjectionCoordinator.Outcome) {
        guard pendingCommands.remove(sequence) != nil else { return }
        if case .inject(let text, _, _) = outcome { recordTranscript(text, .general) }
        injections.complete(sequence, with: outcome)
    }

    private func finish(_ outcome: DictationSessionOutcome) {
        let generation = outcome.generation
        guard let completed = pending.removeValue(forKey: generation) else { return }
        configurations.removeValue(forKey: generation)
        if let sequence = completed.sequence { generationsBySequence.removeValue(forKey: sequence) }
        switch outcome {
        case .finalTranscript(_, let text):
            if !completed.release.isPrivate { recordTranscript(text, completed.release.styleProfile) }
            if let sequence = completed.sequence {
                injections.complete(sequence, with: .inject(text, dictation: completed.release.target))
            }
        case .emptyTranscript, .failed:
            if !completed.release.isPrivate {
                retrySamples.append(completed.samples)
                if retrySamples.count > 3 { retrySamples.removeFirst() }
            }
            if let sequence = completed.sequence { injections.complete(sequence, with: .skip) }
        case .insufficientVoice:
            if let sequence = completed.sequence { injections.complete(sequence, with: .skip) }
        }
        onOutcome(outcome, completed.release)
    }

    private func deliver(_ text: String, target: TextInjector.CommandTarget?,
                         dictation: TextInjector.DictationTarget?, ready: @escaping () -> Void) {
        let id = UUID()
        activeInjections.insert(id)
        inject(text, target, dictation, ready) { [weak self] in self?.activeInjections.remove(id) }
    }
}
