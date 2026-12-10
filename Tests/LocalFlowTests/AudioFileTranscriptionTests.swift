import AppKit
import UniformTypeIdentifiers
import XCTest
@testable import LocalFlow

@MainActor
final class AudioFileTranscriptionTests: XCTestCase {
    private enum TestError: Error, LocalizedError {
        case decodeFailed
        case cleanupUnavailable

        var errorDescription: String? {
            switch self {
            case .decodeFailed: return "Could not decode audio file."
            case .cleanupUnavailable: return "Cleanup backend unavailable."
            }
        }
    }

    // MARK: - Supported audio URL validation

    func testIsSupportedAudioURLAcceptsKnownAudioExtensionsCaseInsensitively() {
        let accepted = [
            "/tmp/meeting.wav",
            "/tmp/memo.m4a",
            "/tmp/podcast.mp3",
            "/tmp/studio.aiff",
            "/tmp/sample.aif",
            "/tmp/voice.caf",
            "/tmp/archive.flac",
            "/tmp/clip.aac",
            "/tmp/talk.mp4",
            "/tmp/UPPER.WAV",
            "/tmp/Mixed.M4a",
            "/tmp/TRACK.MP3",
            "/tmp/STUDIO.AIFF",
            "/tmp/VOICE.CAF",
            "/tmp/LOSSLESS.FLAC",
        ]
        for path in accepted {
            let url = URL(fileURLWithPath: path)
            XCTAssertTrue(AudioFileTranscriber.isSupportedAudioURL(url), "Expected \(path) to be supported")
        }
    }

    func testIsSupportedAudioURLRejectsNonAudioFilesDirectoriesAndRemoteURLs() throws {
        let rejected = [
            URL(fileURLWithPath: "/tmp/notes.txt"),
            URL(fileURLWithPath: "/tmp/report.pdf"),
            URL(fileURLWithPath: "/tmp/transcript.md"),
            URL(fileURLWithPath: "/tmp/no-extension"),
            URL(fileURLWithPath: "/tmp/folder/", isDirectory: true),
            URL(fileURLWithPath: "/tmp/fake-dir.wav", isDirectory: true),
            URL(string: "https://example.com/audio.wav")!,
        ]
        for url in rejected {
            XCTAssertFalse(AudioFileTranscriber.isSupportedAudioURL(url), "Expected \(url) to be rejected")
        }

        // Even an existing directory whose name ends in .wav must be rejected.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("flo-audio-dir-\(UUID().uuidString).wav", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let urlWithoutTrailingSlash = URL(fileURLWithPath: tempDir.path)
        XCTAssertFalse(AudioFileTranscriber.isSupportedAudioURL(urlWithoutTrailingSlash))
        XCTAssertFalse(AudioFileTranscriber.isSupportedAudioURL(FileManager.default.temporaryDirectory))
    }

    func testFirstSupportedAudioURLSelectsFirstValidAudioFile() {
        let urls = [
            URL(fileURLWithPath: "/tmp/readme.txt"),
            URL(fileURLWithPath: "/tmp/folder", isDirectory: true),
            URL(fileURLWithPath: "/tmp/first.m4a"),
            URL(fileURLWithPath: "/tmp/second.wav"),
        ]
        XCTAssertEqual(AudioFileTranscriber.firstSupportedAudioURL(in: urls), urls[2])
        XCTAssertNil(AudioFileTranscriber.firstSupportedAudioURL(in: [
            URL(fileURLWithPath: "/tmp/readme.txt"),
            URL(fileURLWithPath: "/tmp/slides.pdf"),
        ]))
    }

    func testAllowedContentTypesIncludesAudioAndExplicitExtensions() {
        XCTAssertTrue(AudioFileTranscriber.allowedContentTypes.contains(.audio))
        for ext in AudioFileTranscriber.supportedExtensionList {
            if let utType = UTType(filenameExtension: ext) {
                let matched = AudioFileTranscriber.allowedContentTypes.contains { allowed in
                    utType.conforms(to: allowed)
                }
                XCTAssertTrue(matched, "Expected allowedContentTypes to cover .\(ext)")
            }
        }
    }

    // MARK: - Pipeline happy paths

    func testPipelineAppliesSnippetsCorrectionsAndVoiceFormattingWithoutCleanup() async {
        var receivedPath: String?
        var cleanupCalls = 0
        let clock = StepClock(times: [Date(timeIntervalSince1970: 100), Date(timeIntervalSince1970: 102.5)])
        let controller = AudioFileTranscriptionController(
            transcribeFile: { path in
                receivedPath = path
                return "hello talex bullet point insert sig next item thumbs up emoji"
            },
            cleanup: { text, _, _ in
                cleanupCalls += 1
                return TranscriptCleanupResult(text: text, succeeded: true)
            },
            configurationProvider: {
                AudioFileTranscriptionConfiguration(
                    snippets: [("insert sig", "Best,\nAlice")],
                    corrections: [("talex", "Talix"), ("Alice", "Wrong")],
                    literalFormatting: false,
                    cleanupEnabled: false,
                    ollamaModel: "s1-mini",
                    styleProfile: .general
                )
            },
            now: { clock.next() }
        )

        let url = URL(fileURLWithPath: "/tmp/standup.m4a")
        await controller.transcribe(url: url).value

        XCTAssertEqual(receivedPath, url.path)
        XCTAssertEqual(cleanupCalls, 0)
        XCTAssertEqual(
            controller.state,
            .completed(
                fileName: "standup.m4a",
                text: "hello Talix\n- Best,\nAlice\n- 👍",
                elapsedSeconds: 2.5,
                cleanedUp: false
            )
        )
    }

    func testPipelineRespectsLiteralFormatting() async {
        let clock = StepClock(times: [Date(timeIntervalSince1970: 10), Date(timeIntervalSince1970: 11)])
        let controller = AudioFileTranscriptionController(
            transcribeFile: { _ in "talex says bullet point new line insert code thumbs up emoji" },
            cleanup: { text, _, _ in
                XCTFail("Cleanup should not run when disabled")
                return TranscriptCleanupResult(text: text, succeeded: false)
            },
            configurationProvider: {
                AudioFileTranscriptionConfiguration(
                    snippets: [("insert code", "`let x = 1`")],
                    corrections: [("talex", "Talix")],
                    literalFormatting: true,
                    cleanupEnabled: false
                )
            },
            now: { clock.next() }
        )

        await controller.transcribe(url: URL(fileURLWithPath: "/tmp/literal.wav")).value

        XCTAssertEqual(
            controller.state,
            .completed(
                fileName: "literal.wav",
                text: "Talix says bullet point new line `let x = 1` thumbs up emoji",
                elapsedSeconds: 1.0,
                cleanedUp: false
            )
        )
    }

    func testPipelineRunsCleanupOnProseOnlyAndProtectsVerbatimSnippets() async {
        var cleanupInputs: [(text: String, model: String, profile: AppStyleProfile)] = []
        let clock = StepClock(times: [Date(timeIntervalSinceReferenceDate: 50), Date(timeIntervalSinceReferenceDate: 53.25)])
        let controller = AudioFileTranscriptionController(
            transcribeFile: { _ in "um hello talex insert link thanks" },
            cleanup: { text, model, profile in
                cleanupInputs.append((text, model, profile))
                let cleaned = text.replacingOccurrences(of: "um ", with: "")
                return TranscriptCleanupResult(text: cleaned.capitalized, succeeded: true)
            },
            configurationProvider: {
                AudioFileTranscriptionConfiguration(
                    snippets: [("insert link", "https://example.com/a?b=1")],
                    corrections: [("talex", "Talix")],
                    literalFormatting: false,
                    cleanupEnabled: true,
                    ollamaModel: "gemma3:4b",
                    styleProfile: .general
                )
            },
            now: { clock.next() }
        )

        await controller.transcribe(url: URL(fileURLWithPath: "/tmp/interview.mp3")).value

        XCTAssertEqual(cleanupInputs.map(\.text), ["um hello Talix", "thanks"])
        XCTAssertTrue(cleanupInputs.allSatisfy { $0.model == "gemma3:4b" && $0.profile == .general })
        XCTAssertEqual(
            controller.state,
            .completed(
                fileName: "interview.mp3",
                text: "Hello Talix https://example.com/a?b=1 Thanks",
                elapsedSeconds: 3.25,
                cleanedUp: true
            )
        )
    }

    func testPipelineFallsBackToDeterministicTextWhenCleanupReportsFailure() async {
        let clock = StepClock(times: [Date(timeIntervalSince1970: 20), Date(timeIntervalSince1970: 21.5)])
        let controller = AudioFileTranscriptionController(
            transcribeFile: { _ in "hello talex new line world" },
            cleanup: { _, _, _ in
                TranscriptCleanupResult(text: "unusable output", succeeded: false)
            },
            configurationProvider: {
                AudioFileTranscriptionConfiguration(
                    corrections: [("talex", "Talix")],
                    cleanupEnabled: true
                )
            },
            now: { clock.next() }
        )

        await controller.transcribe(url: URL(fileURLWithPath: "/tmp/fallback.aiff")).value

        XCTAssertEqual(
            controller.state,
            .completed(
                fileName: "fallback.aiff",
                text: "hello Talix\nWorld",
                elapsedSeconds: 1.5,
                cleanedUp: false
            )
        )
    }

    func testPipelineFallsBackToDeterministicTextWhenCleanupThrows() async {
        let clock = StepClock(times: [Date(timeIntervalSince1970: 20), Date(timeIntervalSince1970: 22.0)])
        let controller = AudioFileTranscriptionController(
            transcribeFile: { _ in "hello talex" },
            cleanup: { _, _, _ in
                throw TestError.cleanupUnavailable
            },
            configurationProvider: {
                AudioFileTranscriptionConfiguration(
                    corrections: [("talex", "Talix")],
                    cleanupEnabled: true
                )
            },
            now: { clock.next() }
        )

        await controller.transcribe(url: URL(fileURLWithPath: "/tmp/throw-fallback.caf")).value

        XCTAssertEqual(
            controller.state,
            .completed(
                fileName: "throw-fallback.caf",
                text: "hello Talix",
                elapsedSeconds: 2.0,
                cleanedUp: false
            )
        )
    }

    func testSnippetOnlyTranscriptSkipsCleanup() async {
        var cleanupCalls = 0
        let clock = StepClock(times: [Date(timeIntervalSinceReferenceDate: 0), Date(timeIntervalSinceReferenceDate: 0.5)])
        let controller = AudioFileTranscriptionController(
            transcribeFile: { _ in "insert sig" },
            cleanup: { text, _, _ in
                cleanupCalls += 1
                return TranscriptCleanupResult(text: text, succeeded: true)
            },
            configurationProvider: {
                AudioFileTranscriptionConfiguration(
                    snippets: [("insert sig", "Regards, Flo")],
                    cleanupEnabled: true
                )
            },
            now: { clock.next() }
        )

        await controller.transcribe(url: URL(fileURLWithPath: "/tmp/snippet.flac")).value

        XCTAssertEqual(cleanupCalls, 0)
        XCTAssertEqual(
            controller.state,
            .completed(
                fileName: "snippet.flac",
                text: "Regards, Flo",
                elapsedSeconds: 0.5,
                cleanedUp: false
            )
        )
    }

    func testTranscriberConvenienceInitReportsNotLoadedWhenNoModelIsLoaded() async {
        let controller = AudioFileTranscriptionController(
            transcriber: Transcriber(),
            configurationProvider: { AudioFileTranscriptionConfiguration() }
        )

        await controller.transcribe(url: URL(fileURLWithPath: "/tmp/unloaded.wav")).value

        XCTAssertEqual(
            controller.state,
            .failed(
                fileName: "unloaded.wav",
                message: Transcriber.TranscriberError.notLoaded.localizedDescription
            )
        )
    }

    // MARK: - Error handling

    func testTranscriptionFailureTransitionsCleanlyToFailedState() async {
        let controller = AudioFileTranscriptionController(
            transcribeFile: { _ in throw TestError.decodeFailed },
            cleanup: { text, _, _ in TranscriptCleanupResult(text: text, succeeded: true) },
            configurationProvider: { AudioFileTranscriptionConfiguration() }
        )

        await controller.transcribe(url: URL(fileURLWithPath: "/tmp/broken.mp3")).value

        XCTAssertEqual(
            controller.state,
            .failed(fileName: "broken.mp3", message: "Could not decode audio file.")
        )
    }

    func testEmptyTranscriptTransitionsToFailedWithNoSpeechMessage() async {
        let controller = AudioFileTranscriptionController(
            transcribeFile: { _ in "   \n  " },
            cleanup: { text, _, _ in TranscriptCleanupResult(text: text, succeeded: true) },
            configurationProvider: { AudioFileTranscriptionConfiguration() }
        )

        await controller.transcribe(url: URL(fileURLWithPath: "/tmp/silence.wav")).value

        XCTAssertEqual(
            controller.state,
            .failed(fileName: "silence.wav", message: Transcriber.TranscriberError.noSpeech.localizedDescription)
        )
    }

    func testUnsupportedURLFailsWithoutInvokingTranscriber() async {
        var called = false
        let controller = AudioFileTranscriptionController(
            transcribeFile: { _ in
                called = true
                return "should not run"
            },
            cleanup: { text, _, _ in TranscriptCleanupResult(text: text, succeeded: true) },
            configurationProvider: { AudioFileTranscriptionConfiguration() }
        )

        await controller.transcribe(url: URL(fileURLWithPath: "/tmp/readme.txt")).value

        XCTAssertFalse(called)
        if case .failed(let fileName, let message) = controller.state {
            XCTAssertEqual(fileName, "readme.txt")
            XCTAssertTrue(message.contains("Unsupported audio format"))
        } else {
            XCTFail("Expected .failed state, got \(controller.state)")
        }
    }

    // MARK: - Cancellation & stale completions

    func testCancelDuringTranscriptionPreventsStaleCompletionFromOverwritingState() async {
        let started = expectation(description: "transcribe started")
        var continuation: CheckedContinuation<String, Error>?

        let controller = AudioFileTranscriptionController(
            transcribeFile: { _ in
                // Deliberately ignore Task cancellation to simulate a non-cooperative decoder.
                try await withCheckedThrowingContinuation {
                    continuation = $0
                    started.fulfill()
                }
            },
            cleanup: { text, _, _ in TranscriptCleanupResult(text: text, succeeded: true) },
            configurationProvider: { AudioFileTranscriptionConfiguration() }
        )

        let task = controller.transcribe(url: URL(fileURLWithPath: "/tmp/long-call.m4a"))
        XCTAssertEqual(controller.state, .transcribing(fileName: "long-call.m4a"))
        await fulfillment(of: [started], timeout: 1)

        controller.cancel()
        XCTAssertEqual(controller.state, .idle)

        continuation?.resume(returning: "stale transcript after cancel")
        await task.value

        XCTAssertEqual(controller.state, .idle)
    }

    func testCancelDuringCleanupPreventsStaleCleanupFromOverwritingState() async {
        let cleanupStarted = expectation(description: "cleanup started")
        var continuation: CheckedContinuation<TranscriptCleanupResult, Error>?

        let controller = AudioFileTranscriptionController(
            transcribeFile: { _ in "raw speech" },
            cleanup: { _, _, _ in
                try await withCheckedThrowingContinuation {
                    continuation = $0
                    cleanupStarted.fulfill()
                }
            },
            configurationProvider: { AudioFileTranscriptionConfiguration(cleanupEnabled: true) }
        )

        let task = controller.transcribe(url: URL(fileURLWithPath: "/tmp/cleanup-cancel.wav"))
        await fulfillment(of: [cleanupStarted], timeout: 1)

        controller.cancel()
        XCTAssertEqual(controller.state, .idle)

        continuation?.resume(returning: TranscriptCleanupResult(text: "stale cleaned text", succeeded: true))
        await task.value

        XCTAssertEqual(controller.state, .idle)
    }

    func testStartingNewTranscriptionIgnoresStaleCompletionFromPreviousFile() async {
        let firstStarted = expectation(description: "first transcription started")
        var firstContinuation: CheckedContinuation<String, Error>?
        let clock = StepClock(times: [
            Date(timeIntervalSince1970: 1),
            Date(timeIntervalSince1970: 2),
            Date(timeIntervalSince1970: 3.5),
        ])

        let controller = AudioFileTranscriptionController(
            transcribeFile: { path in
                if path.hasSuffix("first.wav") {
                    return try await withCheckedThrowingContinuation {
                        firstContinuation = $0
                        firstStarted.fulfill()
                    }
                }
                return "second result"
            },
            cleanup: { text, _, _ in TranscriptCleanupResult(text: text, succeeded: true) },
            configurationProvider: { AudioFileTranscriptionConfiguration() },
            now: { clock.next() }
        )

        let firstTask = controller.transcribe(url: URL(fileURLWithPath: "/tmp/first.wav"))
        await fulfillment(of: [firstStarted], timeout: 1)

        let secondTask = controller.transcribe(url: URL(fileURLWithPath: "/tmp/second.wav"))
        await secondTask.value

        firstContinuation?.resume(returning: "stale first result")
        await firstTask.value

        XCTAssertEqual(
            controller.state,
            .completed(
                fileName: "second.wav",
                text: "second result",
                elapsedSeconds: 1.5,
                cleanedUp: false
            )
        )
    }

    // MARK: - Markdown export & metadata helpers

    func testMarkdownDocumentUsesStemHeadingAndTrailingNewline() {
        XCTAssertEqual(
            AudioFileTranscriber.markdownDocument(fileName: "weekly-sync.m4a", text: "Hello team."),
            "# weekly-sync\n\nHello team.\n"
        )
        XCTAssertEqual(
            AudioFileTranscriber.markdownDocument(fileName: "2026.12.09.notes.wav", text: "Line 1\nLine 2\n\n"),
            "# 2026.12.09.notes\n\nLine 1\nLine 2\n"
        )
        XCTAssertEqual(
            AudioFileTranscriber.markdownDocument(fileName: "", text: "Fallback heading."),
            "# Transcript\n\nFallback heading.\n"
        )
    }

    func testWordCountAndDurationFormatting() {
        XCTAssertEqual(AudioFileTranscriber.wordCount(in: ""), 0)
        XCTAssertEqual(AudioFileTranscriber.wordCount(in: "one"), 1)
        XCTAssertEqual(AudioFileTranscriber.wordCount(in: "one two\nthree\tfour"), 4)
        XCTAssertEqual(AudioFileTranscriber.formattedDuration(0.0), "0.0s")
        XCTAssertEqual(AudioFileTranscriber.formattedDuration(12.34), "12.3s")
        XCTAssertEqual(AudioFileTranscriber.formattedDuration(75), "1m 15s")
    }

    // MARK: - Window shortcut routing & privacy

    func testAudioFileTranscriptionWindowRoutesCopyAndSelectAllShortcuts() throws {
        _ = NSApplication.shared
        let window = AudioFileTranscriptionWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let spy = CopySelectSpyTextView(frame: window.contentView!.bounds)
        spy.string = "Selectable transcript text"
        window.contentView = spy
        XCTAssertTrue(window.makeFirstResponder(spy))

        let cmdA = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: 0, context: nil,
            characters: "a", charactersIgnoringModifiers: "a",
            isARepeat: false, keyCode: 0
        ))
        let cmdC = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: 0, context: nil,
            characters: "c", charactersIgnoringModifiers: "c",
            isARepeat: false, keyCode: 8
        ))

        XCTAssertTrue(window.performKeyEquivalent(with: cmdA))
        XCTAssertEqual(spy.selectedRange(), NSRange(location: 0, length: spy.string.utf16.count))
        XCTAssertTrue(window.performKeyEquivalent(with: cmdC))
        XCTAssertEqual(spy.copyCount, 1)
    }

    func testDiagLogNeverRecordsTranscriptTextOrPrivateFilePaths() async throws {
        let secretPath = "/Users/private-user/SecretProject/confidential-recording-\(UUID().uuidString).m4a"
        let secretTranscript = "CONFIDENTIAL_TRANSCRIPT_TOKEN_\(UUID().uuidString)"
        let logURL = DiagLog.fileURL
        let initialLength = (try? Data(contentsOf: logURL).count) ?? 0

        let controller = AudioFileTranscriptionController(
            transcribeFile: { _ in secretTranscript },
            cleanup: { text, _, _ in TranscriptCleanupResult(text: text, succeeded: true) },
            configurationProvider: { AudioFileTranscriptionConfiguration(cleanupEnabled: false) }
        )
        await controller.transcribe(url: URL(fileURLWithPath: secretPath)).value

        let failingController = AudioFileTranscriptionController(
            transcribeFile: { path in
                throw NSError(
                    domain: NSCocoaErrorDomain,
                    code: NSFileReadNoSuchFileError,
                    userInfo: [NSLocalizedDescriptionKey: "The file at \(path) could not be opened."]
                )
            },
            cleanup: { text, _, _ in TranscriptCleanupResult(text: text, succeeded: true) },
            configurationProvider: { AudioFileTranscriptionConfiguration() }
        )
        await failingController.transcribe(url: URL(fileURLWithPath: secretPath)).value

        // Flush DiagLog's async serial queue before reading.
        _ = try? DiagLog.readHistory(maximumTraces: 1)

        if let data = try? Data(contentsOf: logURL), data.count > initialLength {
            let appended = String(decoding: data.suffix(from: initialLength), as: UTF8.self)
            XCTAssertFalse(appended.contains(secretTranscript), "Transcript text must never appear in DiagLog")
            XCTAssertFalse(appended.contains(secretPath), "Private file path must never appear in DiagLog")
            XCTAssertFalse(appended.contains("confidential-recording"), "Private file name must never appear in DiagLog")
        }
    }
}

private final class StepClock {
    private var times: [Date]
    private var index = 0

    init(times: [Date]) {
        self.times = times
    }

    func next() -> Date {
        guard !times.isEmpty else { return Date() }
        let value = times[min(index, times.count - 1)]
        index += 1
        return value
    }
}

private final class CopySelectSpyTextView: NSTextView {
    var copyCount = 0

    override func copy(_ sender: Any?) {
        copyCount += 1
    }
}
