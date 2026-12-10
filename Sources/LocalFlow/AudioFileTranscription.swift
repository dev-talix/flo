import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Pure helpers for audio-file validation, Markdown export, and display metadata.
enum AudioFileTranscriber {
    static let supportedExtensionList: [String] = [
        "wav", "m4a", "mp3", "aiff", "aif", "caf", "flac", "aac", "mp4"
    ]

    static let supportedExtensions: Set<String> = Set(supportedExtensionList)

    /// Content types accepted by `NSOpenPanel` when choosing an audio file.
    static let allowedContentTypes: [UTType] = {
        var types: [UTType] = [.audio]
        for ext in supportedExtensionList {
            if let type = UTType(filenameExtension: ext), !types.contains(type) {
                types.append(type)
            }
        }
        return types
    }()

    /// Accepts local files whose extension is in `supportedExtensions` or
    /// conforms to `UTType.audio`. Rejects directories, packages, and non-file URLs.
    static func isSupportedAudioURL(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        if url.hasDirectoryPath { return false }
        let resolved = url.resolvingSymlinksInPath()
        if resolved.hasDirectoryPath { return false }
        if let values = try? resolved.resourceValues(forKeys: [.isDirectoryKey]),
           values.isDirectory == true {
            return false
        }
        let ext = url.pathExtension.lowercased()
        guard !ext.isEmpty else { return false }
        if supportedExtensions.contains(ext) {
            return true
        }
        if let type = UTType(filenameExtension: ext), type.conforms(to: .audio) {
            return true
        }
        return false
    }

    static func firstSupportedAudioURL(in urls: [URL]) -> URL? {
        urls.first(where: isSupportedAudioURL)
    }

    static func markdownStem(for fileName: String) -> String {
        let lastComponent = (fileName as NSString).lastPathComponent
        let stem = (lastComponent as NSString).deletingPathExtension
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stem.isEmpty ? "Transcript" : stem
    }

    static func markdownDocument(fileName: String, text: String) -> String {
        let stem = markdownStem(for: fileName)
        var body = text
        while body.last?.isNewline == true {
            body.removeLast()
        }
        return "# \(stem)\n\n\(body)\n"
    }

    static func wordCount(in text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
    }

    static func formattedDuration(_ seconds: Double) -> String {
        let clamped = seconds.isFinite ? max(0, seconds) : 0
        if clamped < 60 {
            return String(format: "%.1fs", clamped)
        }
        let totalSeconds = Int(clamped.rounded())
        let minutes = totalSeconds / 60
        let remainingSeconds = totalSeconds % 60
        return "\(minutes)m \(remainingSeconds)s"
    }
}

/// Snapshot of user formatting and cleanup settings for one file transcription run.
struct AudioFileTranscriptionConfiguration {
    var snippets: [(trigger: String, expansion: String)]
    var corrections: [(wrong: String, right: String)]
    var literalFormatting: Bool
    var cleanupEnabled: Bool
    var ollamaModel: String
    var styleProfile: AppStyleProfile

    init(
        snippets: [(trigger: String, expansion: String)] = [],
        corrections: [(wrong: String, right: String)] = [],
        literalFormatting: Bool = false,
        cleanupEnabled: Bool = false,
        ollamaModel: String = "s1-mini",
        styleProfile: AppStyleProfile = .general
    ) {
        self.snippets = snippets
        self.corrections = corrections
        self.literalFormatting = literalFormatting
        self.cleanupEnabled = cleanupEnabled
        self.ollamaModel = ollamaModel
        self.styleProfile = styleProfile
    }

    static func current() -> Self {
        Self(
            snippets: Settings.snippets,
            corrections: Settings.corrections,
            literalFormatting: Settings.literalFormatting,
            cleanupEnabled: Settings.cleanupEnabled,
            ollamaModel: Settings.ollamaModel,
            styleProfile: .general
        )
    }
}

enum AudioFileTranscriptionState: Equatable {
    case idle
    case transcribing(fileName: String)
    case completed(fileName: String, text: String, elapsedSeconds: Double, cleanedUp: Bool)
    case failed(fileName: String, message: String)
}

typealias AudioFileTranscriptionViewModel = AudioFileTranscriptionController

/// Drives local audio-file transcription through Flo's deterministic formatting
/// and optional cleanup pipeline, with generation-guarded cancellation so stale
/// tasks can never overwrite current UI state.
@MainActor
final class AudioFileTranscriptionController: ObservableObject {
    typealias TranscribeFile = (String) async throws -> String
    typealias Cleanup = (String, String, AppStyleProfile) async throws -> TranscriptCleanupResult

    @Published private(set) var state: AudioFileTranscriptionState = .idle

    private let transcribeFile: TranscribeFile
    private let cleanup: Cleanup
    private let configurationProvider: () -> AudioFileTranscriptionConfiguration
    private let now: () -> Date

    private var activeTask: Task<Void, Never>?
    private var activeGeneration = 0

    init(
        transcribeFile: @escaping TranscribeFile,
        cleanup: @escaping Cleanup = { text, model, profile in
            try await LocalTextModelPolicy.shared.cleanup(text, model: model, profile: profile)
        },
        configurationProvider: @escaping () -> AudioFileTranscriptionConfiguration = { .current() },
        now: @escaping () -> Date = { Date() }
    ) {
        self.transcribeFile = transcribeFile
        self.cleanup = cleanup
        self.configurationProvider = configurationProvider
        self.now = now
    }

    convenience init(
        transcriber: Transcriber,
        textModelPolicy: LocalTextModelPolicy? = nil,
        configurationProvider: @escaping () -> AudioFileTranscriptionConfiguration = { .current() },
        now: @escaping () -> Date = { Date() }
    ) {
        let policy = textModelPolicy ?? .shared
        self.init(
            transcribeFile: { path in
                let lifetime = TranscriptionLifetime()
                return try await withTaskCancellationHandler {
                    try await Task {
                        try await transcriber.transcribe(file: path, lifetime: lifetime)
                    }.value
                } onCancel: {
                    lifetime.invalidate()
                }
            },
            cleanup: { text, model, profile in
                try await policy.cleanup(text, model: model, profile: profile)
            },
            configurationProvider: configurationProvider,
            now: now
        )
    }

    @discardableResult
    func transcribe(url: URL) -> Task<Void, Never> {
        activeTask?.cancel()
        activeGeneration += 1
        let generation = activeGeneration
        let fileName = url.lastPathComponent.isEmpty ? "Audio File" : url.lastPathComponent

        guard AudioFileTranscriber.isSupportedAudioURL(url) else {
            activeTask = nil
            state = .failed(
                fileName: fileName,
                message: "Unsupported audio format. Choose a WAV, M4A, MP3, AIFF, CAF, FLAC, AAC, or MP4 file."
            )
            return Task {}
        }

        let config = configurationProvider()
        let startedAt = now()
        state = .transcribing(fileName: fileName)

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runPipeline(
                url: url,
                fileName: fileName,
                config: config,
                startedAt: startedAt,
                generation: generation
            )
        }
        activeTask = task
        return task
    }

    func cancel() {
        activeGeneration += 1
        activeTask?.cancel()
        activeTask = nil
        if case .transcribing = state {
            state = .idle
        }
    }

    static func applyDeterministicFormatting(
        to rawText: String,
        config: AudioFileTranscriptionConfiguration
    ) -> [Snippets.Part] {
        // Match snippet triggers before corrections or formatting can alter them.
        // Only prose enters corrections, voice formatting, or optional cleanup.
        let correctedParts = Snippets.parts(in: rawText, snippets: config.snippets).map { part in
            switch part {
            case .verbatim:
                return part
            case .transcript(let text):
                return .transcript(TranscriptCorrections.apply(text, corrections: config.corrections))
            }
        }
        return config.literalFormatting ? correctedParts : VoiceFormatter.apply(correctedParts)
    }

    private func runPipeline(
        url: URL,
        fileName: String,
        config: AudioFileTranscriptionConfiguration,
        startedAt: Date,
        generation: Int
    ) async {
        defer {
            if generation == activeGeneration {
                activeTask = nil
            }
        }
        do {
            try Task.checkCancellation()
            let rawText = try await transcribeFile(url.path)
            guard generation == activeGeneration, !Task.isCancelled else { return }

            let parts = Self.applyDeterministicFormatting(to: rawText, config: config)
            let deterministicText = parts.map(\.text).joined()
            guard !deterministicText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                state = .failed(
                    fileName: fileName,
                    message: Transcriber.TranscriberError.noSpeech.localizedDescription
                )
                return
            }

            let (finalText, cleanedUp) = try await applyOptionalCleanup(
                to: parts,
                deterministicText: deterministicText,
                config: config,
                generation: generation
            )
            guard generation == activeGeneration, !Task.isCancelled else { return }

            let elapsed = max(0, now().timeIntervalSince(startedAt))
            // Never log transcript content or private file paths to DiagLog.
            DiagLog.log(
                "audio file transcription completed (%.1fs, cleanup=%@, outputBytes=%d)",
                elapsed,
                cleanedUp ? "on" : "off",
                finalText.utf8.count
            )
            state = .completed(
                fileName: fileName,
                text: finalText,
                elapsedSeconds: elapsed,
                cleanedUp: cleanedUp
            )
        } catch is CancellationError {
            return
        } catch let error as URLError where error.code == .cancelled {
            return
        } catch {
            guard generation == activeGeneration, !Task.isCancelled else { return }
            // Log only the error type so file paths embedded in Cocoa/AVFoundation errors never reach DiagLog.
            DiagLog.log("audio file transcription failed (%@)", String(describing: type(of: error)))
            state = .failed(
                fileName: fileName,
                message: Self.userFacingErrorMessage(for: error)
            )
        }
    }

    private func applyOptionalCleanup(
        to parts: [Snippets.Part],
        deterministicText: String,
        config: AudioFileTranscriptionConfiguration,
        generation: Int
    ) async throws -> (text: String, cleanedUp: Bool) {
        guard config.cleanupEnabled else {
            return (deterministicText, false)
        }

        let hasSnippets = parts.contains {
            if case .verbatim = $0 { return true }
            return false
        }
        var output = ""
        var anyCleaned = false

        do {
            for part in parts {
                try Task.checkCancellation()
                guard generation == activeGeneration else { throw CancellationError() }
                switch part {
                case .verbatim:
                    output += part.text
                case .transcript(let text):
                    let body = hasSnippets ? text.trimmingCharacters(in: .whitespacesAndNewlines) : text
                    guard !body.isEmpty else {
                        output += text
                        continue
                    }
                    let result = try await cleanup(body, config.ollamaModel, config.styleProfile)
                    try Task.checkCancellation()
                    guard generation == activeGeneration else { throw CancellationError() }
                    guard result.succeeded,
                          !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        return (deterministicText, false)
                    }
                    anyCleaned = true
                    if hasSnippets {
                        let leading = text.prefix(while: { $0.isWhitespace })
                        let trailing = text.reversed().prefix(while: { $0.isWhitespace }).reversed()
                        output += leading + result.text.trimmingCharacters(in: .whitespacesAndNewlines) + String(trailing)
                    } else {
                        output += result.text
                    }
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            return (deterministicText, false)
        }

        guard anyCleaned else {
            return (deterministicText, false)
        }
        return (output, true)
    }

    private static func userFacingErrorMessage(for error: Error) -> String {
        let message = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        return message.isEmpty ? "Couldn't transcribe this audio file." : message
    }
}

// MARK: - Window controller

/// Routes standard copy/select-all/close shortcuts without an application Edit/File menu.
@MainActor
final class AudioFileTranscriptionWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        guard event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command else {
            return false
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "x":
            return firstResponder?.tryToPerform(#selector(NSText.cut(_:)), with: self) ?? false
        case "c":
            return firstResponder?.tryToPerform(#selector(NSText.copy(_:)), with: self) ?? false
        case "v":
            return firstResponder?.tryToPerform(#selector(NSText.paste(_:)), with: self) ?? false
        case "a":
            return firstResponder?.tryToPerform(#selector(NSText.selectAll(_:)), with: self) ?? false
        case "w":
            performClose(nil)
            return true
        default:
            return false
        }
    }
}

@MainActor
final class AudioFileTranscriptionPanelController {
    private let controller: AudioFileTranscriptionController
    private var window: NSWindow?
    private var closeObserver: NSObjectProtocol?
    private var hasBeenShown = false

    init(controller: AudioFileTranscriptionController) {
        self.controller = controller
    }

    deinit {
        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
        }
    }

    func chooseAndTranscribeFile() {
        guard let url = presentOpenPanel() else { return }
        showAndTranscribe(url: url)
    }

    func showAndTranscribe(url: URL) {
        show()
        controller.transcribe(url: url)
    }

    func show() {
        if window == nil {
            let rootView = AudioFileTranscriptionView(
                controller: controller,
                onChooseFile: { [weak self] in self?.chooseAndTranscribeFile() },
                onDropFile: { [weak self] url in self?.showAndTranscribe(url: url) }
            )
            let hosting = NSHostingController(rootView: rootView)
            let w = AudioFileTranscriptionWindow(contentViewController: hosting)
            w.title = "Transcribe Audio File"
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.setContentSize(NSSize(width: 620, height: 480))
            w.contentMinSize = NSSize(width: 480, height: 340)
            w.isReleasedWhenClosed = false
            window = w
            closeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: w,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.controller.cancel()
                }
            }
        }
        guard let window else { return }
        let isFirstOpen = !hasBeenShown
        hasBeenShown = true
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        if isFirstOpen {
            window.center()
        }
    }

    private func presentOpenPanel() -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Transcribe Audio File"
        panel.message = "Choose an audio file to transcribe locally on this Mac."
        panel.prompt = "Transcribe"
        panel.allowedContentTypes = AudioFileTranscriber.allowedContentTypes
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }
}

// MARK: - SwiftUI View

private struct AudioFileTranscriptionView: View {
    @ObservedObject var controller: AudioFileTranscriptionController
    let onChooseFile: () -> Void
    let onDropFile: (URL) -> Void

    @State private var copied = false
    @State private var copiedResetTask: Task<Void, Never>?
    @State private var saveStatusMessage: String?
    @State private var saveErrorMessage: String?
    @State private var isDropTargeted = false

    var body: some View {
        Group {
            switch controller.state {
            case .idle:
                idleView
            case .transcribing(let fileName):
                transcribingView(fileName: fileName)
            case .completed(let fileName, let text, let elapsedSeconds, let cleanedUp):
                completedView(
                    fileName: fileName,
                    text: text,
                    elapsedSeconds: elapsedSeconds,
                    cleanedUp: cleanedUp
                )
            case .failed(let fileName, let message):
                failedView(fileName: fileName, message: message)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6]))
                    .background(Color.accentColor.opacity(0.06))
                    .padding(8)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted, perform: handleDrop)
        .onChange(of: controller.state) { _, _ in
            resetTransientFeedback()
        }
        .onDisappear {
            copiedResetTask?.cancel()
            copiedResetTask = nil
        }
    }

    private var idleView: some View {
        VStack(spacing: 14) {
            Image(systemName: "waveform")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text("Transcribe an Audio File")
                .font(.title3.weight(.semibold))
            Text("Choose or drop a WAV, M4A, MP3, AIFF, CAF, FLAC, AAC, or MP4 file. Transcription runs locally on this Mac.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            Button("Choose Audio File…", action: onChooseFile)
                .buttonStyle(.borderedProminent)
                .padding(.top, 4)
        }
        .padding(28)
    }

    private func transcribingView(fileName: String) -> some View {
        VStack(spacing: 16) {
            ProgressView()
                .controlSize(.regular)
            VStack(spacing: 6) {
                Text("Transcribing \(fileName)…")
                    .font(.headline)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .multilineTextAlignment(.center)
                Text("Running locally on this Mac. Longer recordings may take a moment.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: 420)
            Button("Cancel", role: .cancel) {
                controller.cancel()
            }
            .keyboardShortcut(.cancelAction)
        }
        .padding(28)
    }

    private func completedView(
        fileName: String,
        text: String,
        elapsedSeconds: Double,
        cleanedUp: Bool
    ) -> some View {
        let words = AudioFileTranscriber.wordCount(in: text)
        let wordLabel = words == 1 ? "1 word" : "\(words) words"
        let durationLabel = AudioFileTranscriber.formattedDuration(elapsedSeconds)
        let metadata = cleanedUp
            ? "\(wordLabel) · \(durationLabel) · Cleaned up"
            : "\(wordLabel) · \(durationLabel)"

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "waveform")
                    .font(.title3)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(fileName)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(metadata)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)

            Divider()

            SelectableTranscriptView(text: text)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay {
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color(nsColor: .separatorColor))
                        .allowsHitTesting(false)
                }
                .padding(16)

            if let saveErrorMessage {
                Text(saveErrorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 8)
            } else if let saveStatusMessage {
                Text(saveStatusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 8)
            }

            Divider()

            HStack(spacing: 10) {
                Button("Choose Another File…", action: onChooseFile)
                Spacer()
                Button("Save Markdown…") {
                    saveMarkdown(fileName: fileName, text: text)
                }
                Button {
                    copyTranscript(text)
                } label: {
                    Label(copied ? "Copied" : "Copy Transcript", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
    }

    private func failedView(fileName: String, message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 32))
                .foregroundStyle(.orange)
            Text("Couldn't transcribe \(fileName)")
                .font(.headline)
                .lineLimit(2)
                .truncationMode(.middle)
                .multilineTextAlignment(.center)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .frame(maxWidth: 420)
            Button("Try Another File…", action: onChooseFile)
                .buttonStyle(.borderedProminent)
                .padding(.top, 4)
        }
        .padding(28)
    }

    private func copyTranscript(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        copiedResetTask?.cancel()
        copied = true
        copiedResetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            copied = false
        }
    }

    private func saveMarkdown(fileName: String, text: String) {
        let panel = NSSavePanel()
        panel.title = "Save Transcript as Markdown"
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = "\(AudioFileTranscriber.markdownStem(for: fileName)).md"
        panel.canCreateDirectories = true
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        let markdown = AudioFileTranscriber.markdownDocument(fileName: fileName, text: text)
        do {
            try Data(markdown.utf8).write(to: destination, options: .atomic)
            saveStatusMessage = "Saved Markdown transcript."
            saveErrorMessage = nil
        } catch {
            saveErrorMessage = "Couldn't save Markdown file. Check the destination folder and try again."
            saveStatusMessage = nil
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }) else {
            return false
        }
        let onDropFile = self.onDropFile
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            let droppedURL: URL?
            if let data = item as? Data {
                droppedURL = URL(dataRepresentation: data, relativeTo: nil)
            } else if let url = item as? URL {
                droppedURL = url
            } else if let nsurl = item as? NSURL {
                droppedURL = nsurl as URL
            } else {
                droppedURL = nil
            }
            guard let droppedURL, AudioFileTranscriber.isSupportedAudioURL(droppedURL) else { return }
            Task { @MainActor in
                onDropFile(droppedURL)
            }
        }
        return true
    }

    private func resetTransientFeedback() {
        copiedResetTask?.cancel()
        copiedResetTask = nil
        copied = false
        saveStatusMessage = nil
        saveErrorMessage = nil
    }
}

/// Read-only scrollable text view with native macOS text selection, Cmd+A, and Cmd+C support.
private struct SelectableTranscriptView: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = false
        textView.drawsBackground = false
        textView.font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        textView.textColor = .labelColor
        textView.textContainerInset = NSSize(width: 12, height: 12)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = .zero
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(
            width: scrollView.contentSize.width,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.string = text

        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        if textView.string != text {
            textView.string = text
            textView.scrollToBeginningOfDocument(nil)
        }
        let width = scrollView.contentSize.width
        if width > 0, textView.frame.width != width {
            textView.frame.size.width = width
            textView.textContainer?.containerSize = NSSize(
                width: width,
                height: CGFloat.greatestFiniteMagnitude
            )
        }
    }
}
