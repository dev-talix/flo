import Foundation
import WhisperKit

/// A one-permit gate, FIFO within each purpose, with authoritative work first.
/// WhisperKit's inference entry point is async but
/// mutates shared decoder/progress state, so actor reentrancy alone is not a
/// sufficient serialization boundary.
actor TranscriptionGate {
    enum GateError: Error { case replaced }
    private struct Waiter {
        let id: UUID
        let isPreview: Bool
        let continuation: CheckedContinuation<Void, Error>
    }
    private var occupied = false
    private var retired = false
    private var waiters: [Waiter] = []

    func acquire(purpose: TranscriptionPurpose = .authoritative, lifetime: TranscriptionLifetime? = nil) async throws {
        try Task.checkCancellation()
        try lifetime?.checkCurrent()
        guard !retired else { throw GateError.replaced }
        let preview = purpose.preview
        try preview?.checkCurrent()
        if !occupied {
            occupied = true
            return
        }
        let id = UUID()
        defer {
            preview?.stopObserving()
            lifetime?.stopObserving()
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiters.append(Waiter(id: id, isPreview: preview != nil, continuation: continuation))
                let cancel: @Sendable () -> Void = { Task { await self.cancelWaiter(id) } }
                preview?.observeInvalidation(cancel)
                lifetime?.observeInvalidation(cancel)
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
        // Cancellation can race the handoff. Return the permit if this
        // cancelled request acquired it before cancelWaiter ran.
        do {
            try Task.checkCancellation()
            try preview?.checkCurrent()
            try lifetime?.checkCurrent()
        } catch {
            release()
            throw error
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    func release() {
        guard !waiters.isEmpty else {
            occupied = false
            return
        }
        let index = waiters.firstIndex { !$0.isPreview } ?? 0
        waiters.remove(at: index).continuation.resume()
    }

    /// Wake queued requests to re-evaluate the current engine. The active
    /// holder keeps its permit until it returns, even if it never cooperates.
    func retire() {
        retired = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.continuation.resume(throwing: GateError.replaced) }
    }

    var waitingCount: Int { waiters.count }
}

/// Owns the loaded speech engine: serializes inference, swaps models without
/// a gap, quarantines engines whose inference was abandoned, and turns engine
/// segments into the final transcript.
actor Transcriber {
    enum TranscriberError: Error, LocalizedError {
        case notLoaded
        case noSpeech
        case recoveryBusy

        var errorDescription: String? {
            switch self {
            case .notLoaded: return "Speech model is not loaded yet."
            case .noSpeech: return "No speech was recognized in this recording."
            case .recoveryBusy: return "Speech recognition is still stopping earlier attempts. Try reloading the model again later."
            }
        }
    }

    typealias ModelLoader = (String, DictationTrace) async throws -> any SpeechEngine
    private let modelLoader: ModelLoader
    private let abandonedInferenceGrace: TimeInterval
    private let now: @Sendable () -> TimeInterval
    private var previewReadyAt: [String: TimeInterval] = [:]

    init(
        modelLoader: @escaping ModelLoader = Transcriber.loadEngine,
        abandonedInferenceGrace: TimeInterval = 90,
        now: @escaping @Sendable () -> TimeInterval = { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 }
    ) {
        self.modelLoader = modelLoader
        self.abandonedInferenceGrace = abandonedInferenceGrace
        self.now = now
    }

    private var engine: (any SpeechEngine)?
    private(set) var loadedModel: String?
    private var loadGeneration = 0
    private var transcriptionGate = TranscriptionGate()
    private var engineGeneration = 0
    private var activeEngineGenerations: [Int: UUID] = [:]
    private var abandonmentDeadlines: [Int: Task<Void, Never>] = [:]
    private var quarantinedEngineGenerations: Set<Int> = []
    // One CoreML pipeline construction at a time: rapid model switches could
    // otherwise build several multi-hundred-MB pipelines concurrently.
    private let loadGate = TranscriptionGate()
    private var vocabularyText = ""
    private var language: TranscriptionLanguage = .english

    var isLoaded: Bool { engine != nil }

    /// Loads (and if needed downloads) the given model. Safe to call again
    /// with a different model name to switch models: the previous pipeline
    /// keeps serving transcriptions until the replacement is actually ready,
    /// so a failed download never strands the app with no model.
    func load(model: String) async throws {
        let trace = DictationTrace(source: .modelLoad)
        trace.record(.modelLoadRequested, model: model)
        // Even a warm shortcut is the newest request and invalidates older loads.
        loadGeneration += 1
        let generation = loadGeneration
        if loadedModel == model, engine != nil {
            trace.record(.modelLoadFinished, status: .warm, model: model)
            return
        }
        // Every unresolved holder retains its engine, including abandoned work
        // still inside grace. Count it before replacement so model switches
        // cannot bypass the two-quarantined-engine limit.
        guard activeEngineGenerations.count < 2 else { throw TranscriberError.recoveryBusy }
        trace.record(.modelLoadWaitStarted)
        try await loadGate.acquire()
        trace.record(.modelLoadAcquired)
        // A newer load was requested while this one queued; let it win
        // without building (and briefly double-retaining) a stale pipeline.
        guard generation == loadGeneration else {
            await loadGate.release()
            trace.record(.modelLoadFinished, status: .stale)
            return
        }

        let pipe: any SpeechEngine
        do {
            guard activeEngineGenerations.count < 2 else { throw TranscriberError.recoveryBusy }
            pipe = try await modelLoader(model, trace)
        } catch {
            await loadGate.release()
            trace.record(.modelLoadFinished, status: error is CancellationError ? .cancelled : .failed)
            throw error
        }
        await loadGate.release()
        // Apply vocabulary and language before publishing the engine so no
        // request runs without them. Repeat if either changed during an await.
        var appliedVocabulary: String?
        var appliedLanguage: TranscriptionLanguage?
        while appliedVocabulary != vocabularyText || appliedLanguage != language {
            if appliedVocabulary != vocabularyText {
                let target = vocabularyText
                await pipe.setVocabulary(target)
                appliedVocabulary = target
            }
            if appliedLanguage != language {
                let target = language
                await pipe.setLanguage(target)
                appliedLanguage = target
            }
        }

        // The actor is reentrant across those awaits: a later load may have
        // started (and even finished) meanwhile. Last requested wins.
        guard generation == loadGeneration else {
            trace.record(.modelLoadFinished, status: .stale)
            return
        }
        try Task.checkCancellation()
        guard activeEngineGenerations.count < 2 else { throw TranscriberError.recoveryBusy }
        engineGeneration += 1
        let previousGate = transcriptionGate
        transcriptionGate = TranscriptionGate()
        engine = pipe
        loadedModel = model
        await previousGate.retire()
        trace.record(.modelLoadFinished, status: .success)
    }

    private static func loadEngine(model: String, trace: DictationTrace) async throws -> any SpeechEngine {
        switch TranscriptionModel.engine(forID: model) {
        case .whisper: return try await WhisperEngine.load(model: model, trace: trace)
        case .parakeet: return try await ParakeetEngine.load(trace: trace)
        }
    }

    /// Names and jargon to bias decoding toward (people, products,
    /// acronyms). Re-applied to every engine this actor loads.
    func setVocabulary(_ terms: String) async {
        vocabularyText = terms
        await engine?.setVocabulary(terms)
    }

    /// Language preference for speech decoding. Re-applied to every engine
    /// this actor loads.
    func setLanguage(_ language: TranscriptionLanguage) async {
        self.language = language
        await engine?.setLanguage(language)
    }

    /// `lowEnergy` marks audio whose RMS was near silence: Whisper reliably
    /// invents filler for such clips, so canonical hallucination phrases are
    /// reported as no speech. Never applied to normal-energy audio or to
    /// other engines: people legitimately dictate "thank you".
    func transcribe(
        samples: [Float],
        lowEnergy: Bool = false,
        purpose: TranscriptionPurpose = .authoritative,
        lifetime: TranscriptionLifetime? = nil,
        extraVocabulary: String? = nil
    ) async throws -> String {
        guard engine != nil else { throw TranscriberError.notLoaded }
        try checkPreviewBudget(purpose, model: loadedModel)
        let trace = DictationTrace.current
        trace?.record(.engineWaitStarted)
        let lease = try await acquireEngine(purpose: purpose, lifetime: lifetime)
        let gate = lease.gate
        let engine = lease.engine
        trace?.record(.engineAcquired, model: lease.model)
        let diagnostic = DictationDiagnosticStore.Recording.current
        let audioFile = "inference-\(UUID().uuidString).wav"
        diagnostic?.saveAudio(samples, named: audioFile)
        diagnostic?.record(.init(stage: "inferenceInput", model: lease.model, audioFile: audioFile, sampleCount: samples.count))
        let result: EngineTranscription
        let text: String
        let isHallucination: Bool
        let raw: String
        do {
            try checkPreviewBudget(purpose, model: lease.model)
            if let trace {
                let voice = AudioRecorder.voicedMetrics(of: samples)
                var inputFields = DictationTrace.runtimeFields()
                inputFields[.samples] = Double(samples.count)
                inputFields[.voicedSeconds] = voice.voicedSeconds
                if voice.voicedDBFS.isFinite {
                    inputFields[.voicedDBFS] = Double(voice.voicedDBFS)
                }
                inputFields[.lowEnergy] = lowEnergy ? 1 : 0
                inputFields.merge(await engine.inferenceStartFields(lowEnergy: lowEnergy, purpose: purpose)) { _, engineValue in engineValue }
                trace.record(.inferenceStarted, fields: inputFields)
            }
            result = try await runInference(generation: lease.generation, purpose: purpose, model: lease.model, lifetime: lifetime) {
                try await engine.transcribe(
                    samples: samples,
                    lowEnergy: lowEnergy,
                    purpose: purpose,
                    extraVocabulary: extraVocabulary
                )
            }
            try Task.checkCancellation()
            let inferenceFinishedAt = DispatchTime.now().uptimeNanoseconds
            text = Self.joinSegments(result.segments.map { (text: $0.text, start: $0.start, end: $0.end) })
            // Parakeet returns nothing for silence, so on it a quiet
            // "thank you" is a real dictation.
            isHallucination = lowEnergy && lease.model.map(TranscriptionModel.engine(forID:)) != .parakeet
                && Self.isCanonicalHallucination(text)
            raw = result.rawText
            // "whisperRaw" and "whisperPostprocessed" are historical stage
            // names kept for archived recordings; they cover every engine.
            diagnostic?.record(.init(
                stage: "whisperRaw", text: raw,
                status: Task.isCancelled ? "cancelled" : "success", model: lease.model, audioFile: audioFile,
                segments: result.segments.map { .init(text: $0.text, start: $0.start, end: $0.end) }
            ))
            diagnostic?.record(.init(stage: "whisperPostprocessed", text: isHallucination ? "" : text,
                                      status: isHallucination ? "hallucinationFiltered" : "success", audioFile: audioFile))
            if let trace {
                var outputFields = DictationTrace.runtimeFields()
                outputFields[.rawCharacters] = Double(raw.count)
                outputFields[.resultCount] = Double(result.resultCount)
                outputFields[.segmentCount] = Double(result.segments.count)
                outputFields[.hallucinationFiltered] = isHallucination ? 1 : 0
                outputFields[.decodingFallbacks] = Double(result.decodingFallbacks)
                trace.record(.inferenceFinished, at: inferenceFinishedAt,
                             status: Task.isCancelled ? .cancelled : .success, fields: outputFields)
            }
            await gate.release()
        } catch {
            trace?.record(.inferenceFinished, status: Task.isCancelled || error is CancellationError ? .cancelled : .failed,
                          fields: DictationTrace.runtimeFields())
            await gate.release()
            throw error
        }
        if text.isEmpty || isHallucination {
            // A healthy-audio dictation has produced an empty transcript in
            // the field; the raw hypothesis SIZE tells whether Whisper
            // returned nothing or post-processing ate a real result. Never
            // log the content itself — the diag file must stay free of
            // dictated text.
            DiagLog.log("[diag] empty transcript: rawChars=%d results=%d lowEnergy=%d",
                  raw.count, result.resultCount, lowEnergy ? 1 : 0)
        }
        // Preserve the distinction from an unexplained empty recognition result.
        // Retrying a result we already filtered as non-speech repeats the delay.
        if isHallucination { throw TranscriberError.noSpeech }
        try Task.checkCancellation()
        try lifetime?.checkCurrent()
        return text
    }

    /// Transcribes an audio file (any AVFoundation-readable format).
    /// Used by the `--transcribe` CLI mode and the menu bar file transcriber.
    func transcribe(file path: String, lifetime: TranscriptionLifetime? = nil) async throws -> String {
        guard engine != nil else { throw TranscriberError.notLoaded }
        try Task.checkCancellation()
        try lifetime?.checkCurrent()
        let samples = try await Task.detached(priority: .userInitiated) {
            try WhisperEngine.loadSamples(path: path)
        }.value
        try Task.checkCancellation()
        try lifetime?.checkCurrent()
        return try await transcribe(samples: samples, lifetime: lifetime)
    }

    func transcribe(_ request: DictationTranscriptionRequest) async throws -> String {
        try await transcribe(
            samples: request.samples,
            lowEnergy: request.lowEnergy,
            purpose: request.purpose,
            lifetime: request.lifetime,
            extraVocabulary: request.extraVocabulary
        )
    }

    private func checkPreviewBudget(_ purpose: TranscriptionPurpose, model: String?) throws {
        guard let preview = purpose.preview else { return }
        try preview.checkCurrent()
        if let model, let readyAt = previewReadyAt[model], now() < readyAt {
            // A skipped preview has no effect on recovery or engine health.
            throw CancellationError()
        }
    }

    var waitingInferenceCount: Int { get async { await transcriptionGate.waitingCount } }

    private func acquireEngine(purpose: TranscriptionPurpose, lifetime: TranscriptionLifetime?) async throws -> (
        gate: TranscriptionGate, engine: any SpeechEngine, generation: Int, model: String?
    ) {
        while true {
            let gate = transcriptionGate
            do {
                try await gate.acquire(purpose: purpose, lifetime: lifetime)
            } catch TranscriptionGate.GateError.replaced {
                guard engine != nil else { throw TranscriberError.notLoaded }
                continue
            }
            if Task.isCancelled {
                await gate.release()
                throw CancellationError()
            }
            if gate === transcriptionGate, let engine {
                // Snapshot everything before returning across another await.
                return (gate, engine, engineGeneration, loadedModel)
            }
            await gate.release()
            guard engine != nil else { throw TranscriberError.notLoaded }
            // A normal model switch leaves queued requests eligible to use
            // the replacement engine with its own gate and vocabulary.
        }
    }

    private func runInference(
        generation: Int,
        purpose: TranscriptionPurpose,
        model: String?,
        lifetime: TranscriptionLifetime?,
        _ infer: () async throws -> EngineTranscription
    ) async throws -> EngineTranscription {
        try Task.checkCancellation()
        try purpose.preview?.checkCurrent()
        try lifetime?.checkCurrent()
        let started = now()
        let inferenceID = UUID()
        activeEngineGenerations[generation] = inferenceID
        lifetime?.observeInvalidation {
            Task { await self.abandonInference(generation: generation, inferenceID: inferenceID) }
        }
        defer {
            lifetime?.stopObserving()
            abandonmentDeadlines.removeValue(forKey: generation)?.cancel()
            if purpose.preview != nil, let model, generation == engineGeneration,
               !Task.isCancelled, lifetime?.isInvalidated != true {
                // Rest for the observed inference duration. Slow models get
                // fewer disposable calls; final requests never use this budget.
                let finished = now()
                previewReadyAt[model] = finished + max(0, finished - started)
            }
            activeEngineGenerations.removeValue(forKey: generation)
            quarantinedEngineGenerations.remove(generation)
        }
        return try await withTaskCancellationHandler {
            let result = try await infer()
            try Task.checkCancellation()
            try lifetime?.checkCurrent()
            guard !quarantinedEngineGenerations.contains(generation) else { throw CancellationError() }
            return result
        } onCancel: {
            Task { await self.quarantineEngine(generation: generation, inferenceID: inferenceID) }
        }
    }

    private func abandonInference(generation: Int, inferenceID: UUID) {
        guard activeEngineGenerations[generation] == inferenceID,
              abandonmentDeadlines[generation] == nil else { return }
        let grace = abandonedInferenceGrace
        abandonmentDeadlines[generation] = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(grace)) } catch { return }
            await self?.quarantineEngine(generation: generation, inferenceID: inferenceID)
        }
    }

    private func quarantineEngine(generation: Int, inferenceID: UUID) async {
        guard activeEngineGenerations[generation] == inferenceID else { return }
        quarantinedEngineGenerations.insert(generation)
        guard generation == engineGeneration else { return }
        engine = nil
        loadedModel = nil
        // The old call owns its old gate until inference actually returns.
        // Only a new model instance may use this replacement gate.
        let previousGate = transcriptionGate
        transcriptionGate = TranscriptionGate()
        engineGeneration += 1
        await previousGate.retire()
    }

    /// The transcripts Whisper canonically hallucinates for (near-)silent
    /// audio — trained-in YouTube outro artifacts. Whole-transcript match,
    /// case- and punctuation-insensitive.
    private static let hallucinationPhrases: Set<String> = [
        "thank you", "thanks for watching", "thank you for watching",
        "you", "bye", "thanks",
    ]

    static func isCanonicalHallucination(_ text: String) -> Bool {
        let normalized = text
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return hallucinationPhrases.contains(normalized)
    }

    /// A long silence between segments is the speaker moving to a new
    /// thought, so insert a paragraph break there so dictated text doesn't
    /// come out as one wall of prose. Conservative on purpose: the previous
    /// segment must end a sentence (a thinking pause mid-sentence is not a
    /// paragraph), and the gap must be well beyond a breath.
    static let paragraphPauseSeconds: Float = 1.75

    static func joinSegments(_ segments: [(text: String, start: Float, end: Float)]) -> String {
        var output = ""
        var previousEnd: Float?
        for segment in segments {
            let text = stripSpecialTokens(from: segment.text)
            // Empty segments (markers, silence) don't move `previousEnd`:
            // the silence they span still counts toward the pause.
            guard !text.isEmpty else { continue }
            if !output.isEmpty {
                if let previousEnd,
                   segment.start - previousEnd >= paragraphPauseSeconds,
                   endsSentence(output) {
                    output += "\n\n"
                } else {
                    output += " "
                }
            }
            output += text
            previousEnd = segment.end
        }
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func joinTranscriptParts(
        _ first: String,
        _ second: String,
        pauseSeconds: Double = 0
    ) -> String {
        if first.isEmpty { return second }
        if second.isEmpty { return first }
        let separator = pauseSeconds >= Double(paragraphPauseSeconds) && endsSentence(first)
            ? "\n\n"
            : " "
        return first + separator + second
    }

    static func endsSentence(_ text: String) -> Bool {
        guard let last = text.last else { return false }
        return last == "." || last == "!" || last == "?" || last == "…"
    }

    /// Whisper sometimes emits bracketed markers like [BLANK_AUDIO] or (music).
    /// Only strip what looks like a marker — dictated text legitimately
    /// contains brackets and parentheses (e.g. "f(x)").
    static func stripSpecialTokens(from text: String) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let withoutMarkers = specialTokenRegex.stringByReplacingMatches(
            in: text,
            range: range,
            withTemplate: ""
        )
        let cleanedRange = NSRange(withoutMarkers.startIndex..<withoutMarkers.endIndex, in: withoutMarkers)
        return repeatedSpacesRegex.stringByReplacingMatches(
            in: withoutMarkers,
            range: cleanedRange,
            withTemplate: " "
        )
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let specialTokenRegex: NSRegularExpression = {
        let languages = Constants.languages.values
            .map(NSRegularExpression.escapedPattern(for:)).sorted().joined(separator: "|")
        return try! NSRegularExpression(
            pattern: #"(?i:\[(?:blank_audio|music|laughs|laughter|applause|noise|silence|inaudible|coughs)\]|\((?:music|laughs|laughter|applause|noise|silence|inaudible|coughs)\))|<\|(?:endoftext|startoftranscript|startofprev|startoflm|transcribe|translate|notimestamps|nospeech|nocaptions|\#(languages)|[0-9]+\.[0-9]{2})\|>"#
        )
    }()
    private static let repeatedSpacesRegex = try! NSRegularExpression(pattern: " {2,}")
}
