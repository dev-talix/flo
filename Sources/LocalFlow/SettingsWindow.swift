import AppKit
import SwiftUI

/// One finished dictation, kept in memory for this session only.
struct RecentDictation: Identifiable {
    let id = UUID()
    var text: String
    let styleProfile: AppStyleProfile
    let at: Date

    init(text: String, styleProfile: AppStyleProfile = .general, at: Date = Date()) {
        self.text = text
        self.styleProfile = styleProfile
        self.at = at
    }
}

/// One learned fix: what Whisper heard vs. what it should have written.
struct CorrectionPair: Identifiable, Equatable {
    let id = UUID()
    var wrong: String
    var right: String
}

/// One voice-triggered expansion: say the trigger, get the text.
struct SnippetPair: Identifiable, Equatable {
    let id = UUID()
    var trigger: String
    var expansion: String
}

/// One currently running GUI application offered in the per-app rules picker.
struct RunningAppOption: Identifiable, Hashable {
    let bundleID: String
    let name: String
    var id: String { bundleID }

    @MainActor
    static func current() -> [RunningAppOption] {
        var seen: Set<String> = []
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { app -> RunningAppOption? in
                guard let bundleID = app.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !bundleID.isEmpty else { return nil }
                let key = bundleID.lowercased()
                guard seen.insert(key).inserted else { return nil }
                let name = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines)
                return RunningAppOption(
                    bundleID: bundleID,
                    name: (name?.isEmpty == false ? name! : bundleID)
                )
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

// MARK: - Model

/// Observable settings-window state. SettingsApplication validates and
/// persists changes and updates running objects through its injected effects.
@MainActor
final class SettingsModel: ObservableObject {
    typealias RepolishHandler = @MainActor (RecentDictation) async -> RepolishLastDictation.Outcome

    private let settingsApplication: SettingsApplication
    private let historyWriter: DictationHistoryWriter
    private let appRulesDefaults: UserDefaults
    private let textModelPolicy: LocalTextModelPolicy
    private let onRepolish: RepolishHandler?
    private let copyToPasteboard: @MainActor (String) -> Void
    private var isSynchronizingApplicationValues = false
    private var isLoadingAppRules = false
    private var historyPaneVisible = false
    private var lastHistorySearchQuery = ""
    private var historySearchGeneration = 0
    private var repolishStatusWorkItem: DispatchWorkItem?

    @Published var theme: HudTheme = .classic { didSet { forward(oldValue != theme, .theme(theme)) } }
    @Published var hotkey: HotkeyManager.Key = .rightOption { didSet { forward(oldValue != hotkey, .hotkey(hotkey)) } }
    @Published var handsFreeDoubleTap = true { didSet { forward(oldValue != handsFreeDoubleTap, .handsFreeDoubleTap(handsFreeDoubleTap)) } }
    @Published var whisperModel: String = Settings.defaultWhisperModel { didSet { forward(oldValue != whisperModel, .whisperModel(whisperModel)) } }
    @Published var speechLanguage: TranscriptionLanguage = .english { didSet { forward(oldValue != speechLanguage, .speechLanguage(speechLanguage)) } }
    @Published var micUID: String? = nil { didSet { forward(oldValue != micUID, .microphone(micUID)) } }
    @Published var cleanupEnabled = false { didSet { forward(oldValue != cleanupEnabled, .cleanupEnabled(cleanupEnabled)) } }
    @Published var literalFormatting = false { didSet { forward(oldValue != literalFormatting, .literalFormatting(literalFormatting)) } }
    @Published var ollamaModel = "s1-mini" { didSet { forward(oldValue != ollamaModel, .ollamaModel(ollamaModel)) } }
    @Published var soundCues = true { didSet { forward(oldValue != soundCues, .soundCues(soundCues)) } }
    @Published private(set) var historyRetentionDays = 0
    @Published var saveHistory = true { didSet { forward(oldValue != saveHistory, .saveHistory(saveHistory)) } }
    @Published var saveDiagnosticRecordings = false { didSet { forward(oldValue != saveDiagnosticRecordings, .saveDiagnosticRecordings(saveDiagnosticRecordings)) } }
    @Published var savePersonalVoice = false { didSet { forward(oldValue != savePersonalVoice, .savePersonalVoice(savePersonalVoice)) } }
    @Published var automaticUpdates = true { didSet { forward(oldValue != automaticUpdates, .automaticUpdates(automaticUpdates)) } }
    @Published var commandModeEnabled = true { didSet { forward(oldValue != commandModeEnabled, .commandModeEnabled(commandModeEnabled)) } }
    @Published var commandHotkey: HotkeyManager.Key = .rightOption { didSet { forward(oldValue != commandHotkey, .commandHotkey(commandHotkey)) } }
    @Published var ollamaCommandModel = "gemma3:4b" { didSet { forward(oldValue != ollamaCommandModel, .ollamaCommandModel(ollamaCommandModel)) } }
    @Published var commandReasoning: ReasoningLevel = .off { didSet { forward(oldValue != commandReasoning, .commandReasoning(commandReasoning)) } }
    @Published var customVocabulary = "" { didSet { forward(oldValue != customVocabulary, .customVocabulary(customVocabulary)) } }
    @Published var screenContextBiasing = false { didSet { forward(oldValue != screenContextBiasing, .screenContextBiasing(screenContextBiasing)) } }
    @Published var keepMicWarm = true { didSet { forward(oldValue != keepMicWarm, .keepMicWarm(keepMicWarm)) } }
    @Published var liveTranscript = true { didSet { forward(oldValue != liveTranscript, .liveTranscript(liveTranscript)) } }
    @Published var startAtLogin = false { didSet { forward(oldValue != startAtLogin, .startAtLogin(startAtLogin)) } }

    @Published var snippets: [SnippetPair] = Settings.snippets.map {
        SnippetPair(trigger: $0.trigger, expansion: $0.expansion)
    } {
        didSet {
            guard oldValue != snippets else { return }
            Settings.snippets = snippets.map { ($0.trigger, $0.expansion) }
        }
    }

    func addSnippet(trigger: String, expansion: String) {
        let trigger = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trigger.isEmpty, !expansion.isEmpty else { return }
        snippets.removeAll { $0.trigger.caseInsensitiveCompare(trigger) == .orderedSame }
        snippets.append(SnippetPair(trigger: trigger, expansion: expansion))
    }

    func removeSnippet(_ id: UUID) {
        snippets.removeAll { $0.id == id }
    }

    @Published var appRules: [AppDictationRule] = [] {
        didSet {
            guard oldValue != appRules, !isLoadingAppRules else { return }
            Settings.storeAppDictationRules(appRules, in: appRulesDefaults)
        }
    }

    func addAppRule(_ rule: AppDictationRule) {
        let trimmedPrefix = rule.bundleIDPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetKey = AppDictationRule.normalizedBundleIDPrefix(trimmedPrefix)
        guard !targetKey.isEmpty else { return }
        let trimmedName = rule.appName.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedRule = AppDictationRule(
            id: rule.id,
            appName: trimmedName.isEmpty ? trimmedPrefix : trimmedName,
            bundleIDPrefix: trimmedPrefix,
            cleanupMode: rule.cleanupMode,
            literalFormatting: rule.literalFormatting,
            styleProfile: rule.styleProfile,
            customPrompt: rule.customPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        var updated = appRules
        if let existingIndex = updated.firstIndex(where: {
            AppDictationRule.normalizedBundleIDPrefix($0.bundleIDPrefix) == targetKey
        }) {
            updated[existingIndex] = normalizedRule
        } else {
            updated.append(normalizedRule)
        }
        appRules = updated
    }

    func updateAppRule(_ rule: AppDictationRule) {
        let trimmedPrefix = rule.bundleIDPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetKey = AppDictationRule.normalizedBundleIDPrefix(trimmedPrefix)
        guard !targetKey.isEmpty else { return }
        guard let index = appRules.firstIndex(where: { $0.id == rule.id }) else { return }
        let trimmedName = rule.appName.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedRule = AppDictationRule(
            id: rule.id,
            appName: trimmedName.isEmpty ? trimmedPrefix : trimmedName,
            bundleIDPrefix: trimmedPrefix,
            cleanupMode: rule.cleanupMode,
            literalFormatting: rule.literalFormatting,
            styleProfile: rule.styleProfile,
            customPrompt: rule.customPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        var updated = appRules
        updated[index] = normalizedRule
        updated.removeAll {
            $0.id != rule.id && AppDictationRule.normalizedBundleIDPrefix($0.bundleIDPrefix) == targetKey
        }
        appRules = updated
    }

    func removeAppRule(_ id: UUID) {
        appRules.removeAll { $0.id == id }
    }

    @Published var corrections: [CorrectionPair] = [] {
        didSet {
            forward(
                oldValue != corrections,
                .corrections(corrections.map { SettingsApplication.Correction(wrong: $0.wrong, right: $0.right) })
            )
        }
    }

    func addCorrection(wrong: String, right: String) {
        let wrong = wrong.trimmingCharacters(in: .whitespacesAndNewlines)
        let right = right.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wrong.isEmpty, !right.isEmpty else { return }
        learnCorrections([(wrong, right)])
    }

    func learnCorrections(_ pairs: [(wrong: String, right: String)]) {
        guard !pairs.isEmpty else { return }
        var updated = corrections
        for pair in pairs {
            updated.removeAll { $0.wrong.caseInsensitiveCompare(pair.wrong) == .orderedSame }
            updated.append(CorrectionPair(wrong: pair.wrong, right: pair.right))
        }
        corrections = updated
    }

    func editRecent(_ original: RecentDictation, text: String, learn: Bool) {
        guard let index = recentDictations.firstIndex(where: { $0.id == original.id }),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        recentDictations[index].text = text
        if learn {
            learnCorrections(DictationDiff.proposedCorrections(original: original.text, edited: text))
        }
    }

    func removeCorrection(_ id: UUID) {
        corrections.removeAll { $0.id == id }
    }

    private func forward(_ changed: Bool, _ change: @autoclosure () -> SettingsApplication.Change) {
        guard changed, !isSynchronizingApplicationValues else { return }
        apply(change())
    }

    @Published var ollamaReachable = true
    @Published var availableOllamaModels: [String] = []
    @Published var runningApps: [RunningAppOption] = []
    @Published var devices: [AudioInputDevice] = []
    @Published var systemDefaultName: String?
    @Published var recentDictations: [RecentDictation] = []
    @Published var lastIssue: UserFacingIssue?

    @Published private(set) var deletingHistory = false
    @Published private(set) var historySearchResults: [DictationHistoryEntry] = []
    @Published private(set) var searchingHistory = false
    @Published private(set) var repolishingDictationID: UUID?
    @Published private(set) var repolishStatusMessage: String?

    var isRepolishing: Bool { repolishingDictationID != nil }

    init(
        settingsApplication: SettingsApplication,
        historyWriter: DictationHistoryWriter = DictationHistory.writer,
        appRulesDefaults: UserDefaults = .standard,
        textModelPolicy: LocalTextModelPolicy? = nil,
        onRepolish: RepolishHandler? = nil,
        copyToPasteboard: @escaping @MainActor (String) -> Void = SettingsModel.writeToGeneralPasteboard
    ) {
        self.settingsApplication = settingsApplication
        self.historyWriter = historyWriter
        self.appRulesDefaults = appRulesDefaults
        self.textModelPolicy = textModelPolicy ?? .shared
        self.onRepolish = onRepolish
        self.copyToPasteboard = copyToPasteboard
        isLoadingAppRules = true
        self.appRules = Settings.loadAppDictationRules(from: appRulesDefaults)
        isLoadingAppRules = false
        synchronizeApplicationValues()
    }

    func refreshRunningApps() {
        runningApps = RunningAppOption.current()
    }

    static func writeToGeneralPasteboard(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    func copyText(_ text: String) {
        copyToPasteboard(text)
    }

    func setHistoryPaneVisible(_ visible: Bool, query: String) {
        historyPaneVisible = visible
        lastHistorySearchQuery = query
        if visible {
            searchHistory(query: query)
        }
    }

    func searchHistory(query: String, limit: Int = 200) {
        lastHistorySearchQuery = query
        historySearchGeneration += 1
        let generation = historySearchGeneration
        searchingHistory = true
        historyWriter.search(query: query, limit: limit) { [weak self] entries in
            guard let self, self.historySearchGeneration == generation else { return }
            self.searchingHistory = false
            self.historySearchResults = entries
        }
    }

    func beginRepolishing(_ dictationID: UUID) {
        repolishingDictationID = dictationID
        repolishStatusWorkItem?.cancel()
        repolishStatusMessage = nil
    }

    func endRepolishing() {
        repolishingDictationID = nil
    }

    func setRepolishStatus(_ message: String?) {
        repolishStatusWorkItem?.cancel()
        repolishStatusMessage = message
        guard let message else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.repolishStatusMessage == message else { return }
            self.repolishStatusMessage = nil
        }
        repolishStatusWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: work)
    }

    @discardableResult
    func repolish(_ dictation: RecentDictation) async -> RepolishLastDictation.Outcome {
        guard !isRepolishing else {
            return .unavailable(
                original: dictation.text,
                issue: UserFacingIssue(
                    summary: "Polish already in progress",
                    details: "Wait for the current polish request to finish."
                )
            )
        }
        beginRepolishing(dictation.id)
        defer { endRepolishing() }

        if let onRepolish {
            return await onRepolish(dictation)
        }

        let outcome = await RepolishLastDictation.polish(
            dictation.text,
            model: ollamaModel,
            profile: dictation.styleProfile,
            policy: textModelPolicy
        )
        switch outcome {
        case .polished(let polished):
            copyToPasteboard(polished)
            if polished != dictation.text {
                if saveHistory {
                    historyWriter.record(polished)
                }
                recentDictations.insert(
                    RecentDictation(text: polished, styleProfile: dictation.styleProfile),
                    at: 0
                )
                if recentDictations.count > 5 { recentDictations.removeLast() }
                if historyPaneVisible {
                    searchHistory(query: lastHistorySearchQuery)
                }
            }
            lastIssue = nil
            setRepolishStatus(
                polished == dictation.text
                    ? "Already clean — copied to clipboard."
                    : "Polished text copied to clipboard."
            )
        case .unavailable(_, let issue):
            lastIssue = issue
        }
        return outcome
    }

    func setHistoryRetention(_ days: Int) {
        apply(.historyRetentionDays(days))
        pruneHistory()
    }

    func pruneHistory() {
        guard historyRetentionDays > 0 else { return }
        historyWriter.prune(keepingDays: historyRetentionDays) { [weak self] result in
            guard let self else { return }
            if case .failure(let error) = result {
                self.lastIssue = UserFacingIssue(summary: "Couldn't expire history", details: error.localizedDescription)
            }
            if self.historyPaneVisible { self.searchHistory(query: self.lastHistorySearchQuery) }
        }
    }

    func deleteHistory() {
        guard !deletingHistory else { return }
        deletingHistory = true
        historyWriter.deleteAll { [weak self] result in
            guard let self else { return }
            self.deletingHistory = false
            if case .failure(let error) = result {
                self.lastIssue = UserFacingIssue(
                    summary: "Couldn't delete dictation history",
                    details: "Some saved dictations may remain. Try again. \(error.localizedDescription)"
                )
            }
            self.searchHistory(query: self.lastHistorySearchQuery)
        }
    }

    /// Menu actions can use this entry point to share validation, persistence,
    /// and live effects with the settings window.
    @discardableResult
    func apply(
        _ change: SettingsApplication.Change
    ) -> Result<Void, SettingsApplication.Failure> {
        let result = settingsApplication.apply(change)
        if case .failure(.loginItemChangeFailed) = result {
            DiagLog.log("login item toggle failed")
        }
        synchronizeApplicationValues()
        return result
    }

    private func synchronizeApplicationValues() {
        isSynchronizingApplicationValues = true
        let v = settingsApplication.values
        hotkey = v.hotkey
        handsFreeDoubleTap = v.handsFreeDoubleTap
        whisperModel = v.whisperModel
        speechLanguage = v.speechLanguage
        micUID = v.microphoneUID
        automaticUpdates = v.automaticUpdates
        startAtLogin = v.startAtLogin
        commandHotkey = v.commandHotkey
        keepMicWarm = v.keepMicWarm
        liveTranscript = v.liveTranscript
        cleanupEnabled = v.cleanupEnabled
        literalFormatting = v.literalFormatting
        commandModeEnabled = v.commandModeEnabled
        theme = v.theme
        soundCues = v.soundCues
        customVocabulary = v.customVocabulary
        screenContextBiasing = v.screenContextBiasing
        ollamaModel = v.ollamaModel
        ollamaCommandModel = v.ollamaCommandModel
        commandReasoning = v.commandReasoning
        saveHistory = v.saveHistory
        historyRetentionDays = v.historyRetentionDays
        saveDiagnosticRecordings = v.saveDiagnosticRecordings
        savePersonalVoice = v.savePersonalVoice
        if corrections.map({ SettingsApplication.Correction(wrong: $0.wrong, right: $0.right) }) != v.corrections {
            corrections = v.corrections.map { CorrectionPair(wrong: $0.wrong, right: $0.right) }
        }
        isSynchronizingApplicationValues = false
    }

    func refresh() {
        devices = AudioDevices.inputDevices()
        if let defaultID = AudioDevices.defaultInputDeviceID() {
            systemDefaultName = devices.first(where: { $0.id == defaultID })?.name
        } else {
            systemDefaultName = nil
        }
        refreshRunningApps()
        // Reflect changes made elsewhere, including first-run registration.
        settingsApplication.refreshLoginItemState()
        synchronizeApplicationValues()
        // Feed the model pickers whatever is installed right now; models
        // pulled while the window was closed appear on the next open.
        Task { [weak self] in
            let models = await LocalTextModelPolicy.shared.installedOllamaModels(forceRefresh: true)
            self?.availableOllamaModels = models
        }
        if historyPaneVisible {
            searchHistory(query: lastHistorySearchQuery)
        }
    }
}

// MARK: - Window controller

@MainActor
final class SettingsWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        // This accessory app has no application Edit menu to route shortcuts.
        guard event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command else {
            return false
        }
        let action: Selector
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "x": action = #selector(NSText.cut(_:))
        case "c": action = #selector(NSText.copy(_:))
        case "v": action = #selector(NSText.paste(_:))
        case "a": action = #selector(NSText.selectAll(_:))
        default: return false
        }
        return firstResponder?.tryToPerform(action, with: self) ?? false
    }
}

@MainActor
final class SettingsPanelController {
    private let model: SettingsModel
    private var window: NSWindow?
    private var moveObserver: NSObjectProtocol?
    private var hasBeenShown = false

    init(model: SettingsModel) {
        self.model = model
    }

    /// The window is built once and reused. It used to be destroyed on
    /// close (to stop the theme previews animating) and rebuilt on the next
    /// open, which is why it never came back where you left it: the
    /// restored frame was overwritten by SwiftUI's own sizing pass on the
    /// fresh window. The previews now stop on their own when the window
    /// isn't visible (see PreviewHudView), so the window can simply live on.
    func show() {
        model.refresh()
        if window == nil {
            let hosting = NSHostingController(rootView: SettingsView(model: model))
            let w = SettingsWindow(contentViewController: hosting)
            w.title = "\(AppIdentity.current.name) Settings"
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            // A native toolbar gives the window controls their standard vertical inset.
            w.toolbar = NSToolbar(identifier: "LocalFlowSettingsToolbar")
            w.toolbarStyle = .unifiedCompact
            w.setContentSize(NSSize(width: 820, height: 650))
            w.contentMinSize = NSSize(width: 740, height: 520)
            w.isReleasedWhenClosed = false
            window = w
            // Position is persisted explicitly rather than through
            // setFrameAutosaveName: the SwiftUI content resizes the window
            // after the frame is restored, and the autosave machinery hands
            // back a frame whose height no longer matches, moving it.
            moveObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didMoveNotification, object: w, queue: .main
            ) { _ in
                MainActor.assumeIsolated {
                    guard w.isVisible else { return }
                    Settings.settingsWindowOrigin = w.frame.origin
                }
            }
        }
        guard let window else { return }
        let isFirstOpen = !hasBeenShown
        hasBeenShown = true
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        restorePosition(of: window, centeringIfUnplaced: isFirstOpen)
    }

    /// Applies the saved origin after AppKit has finished sizing the window
    /// to its SwiftUI content; doing it earlier lets that layout pass move
    /// the window again. Off-screen origins (a display that is no longer
    /// attached) fall back to centering.
    private func restorePosition(of window: NSWindow, centeringIfUnplaced: Bool) {
        guard let origin = Settings.settingsWindowOrigin else {
            if centeringIfUnplaced { window.center() }
            return
        }
        DispatchQueue.main.async {
            let candidate = NSRect(origin: origin, size: window.frame.size)
            if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(candidate) }) {
                window.setFrameOrigin(origin)
            } else {
                window.center()
            }
        }
    }
}

// MARK: - Views

struct RecentDictationEditor: View {
    @ObservedObject var model: SettingsModel
    let original: RecentDictation
    @State private var text: String
    @State private var proposals: [CorrectionPair] = []
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    init(model: SettingsModel, original: RecentDictation) {
        self.model = model
        self.original = original
        _text = State(initialValue: original.text)
    }

    var body: some View {
        let available = model.recentDictations.contains { $0.id == original.id }
        VStack(alignment: .leading, spacing: 12) {
            Text(proposals.isEmpty ? "Edit recent dictation" : "Teach Flo these corrections?")
                .font(.headline)
            if proposals.isEmpty {
                TextEditor(text: $text)
                    .font(.body)
                    .frame(height: 116)
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .background(.background, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(focused ? Color.accentColor : Color.secondary))
                    .accessibilityLabel("Corrected dictation")
                    .focused($focused)
                    .onAppear { focused = true }
                Text("Edits update Recent Dictations only. You can review word fixes before Flo learns them.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(proposals) { pair in
                            Text("“\(pair.wrong)” → “\(pair.right)”")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: min(CGFloat(proposals.count) * 30 + 16, 160))
                Text("Learned corrections apply to future dictations and add the new terms to your vocabulary.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if !available {
                Text("This item left Recent Dictations. You can still select and copy your edit.")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                if proposals.isEmpty {
                    Button("Save") {
                        proposals = DictationDiff.proposedCorrections(original: original.text, edited: text)
                            .map { CorrectionPair(wrong: $0.wrong, right: $0.right) }
                        if proposals.isEmpty { save(learn: false) }
                    }
                    .disabled(!available || text == original.text || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button("Back") { proposals = [] }
                    Button("Save Only") { save(learn: false) }.disabled(!available)
                    Button("Save and Learn") { save(learn: true) }.disabled(!available)
                }
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func save(learn: Bool) {
        model.editRecent(original, text: text, learn: learn)
        dismiss()
    }
}

struct NewSnippetForm: View {
    @Binding var trigger: String
    @Binding var expansion: String
    let add: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Spoken phrase")
                    .font(.subheadline.weight(.medium))
                TextField("Spoken phrase", text: $trigger, prompt: Text("e.g. insert practice code"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .accessibilityLabel("Spoken phrase")
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Text to insert")
                    .font(.subheadline.weight(.medium))
                TextEditor(text: $expansion)
                    .font(.body)
                    .frame(height: 100)
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .background(Color(nsColor: .textBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                    .overlay {
                        RoundedRectangle(cornerRadius: 5)
                            .stroke(Color(nsColor: .separatorColor))
                            .allowsHitTesting(false)
                    }
                    .accessibilityLabel("Text to insert")
                Text("Type or paste the full text here. Line breaks are preserved.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Add snippet", action: add)
                    .disabled(trigger.trimmingCharacters(in: .whitespaces).isEmpty
                        || expansion.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }
}

struct AppRuleForm: View {
    @Binding var appName: String
    @Binding var bundleIDPrefix: String
    @Binding var cleanupMode: AppDictationRule.CleanupOverride
    @Binding var literalFormatting: AppDictationRule.ToggleOverride
    @Binding var styleProfile: AppStyleProfile?
    @Binding var customPrompt: String
    let runningApps: [RunningAppOption]
    let isEditing: Bool
    let onRefreshRunningApps: () -> Void
    let onCancelEdit: () -> Void
    let onSave: () -> Void

    private var canSave: Bool {
        !AppDictationRule.normalizedBundleIDPrefix(bundleIDPrefix).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Menu("Choose running app…") {
                    if runningApps.isEmpty {
                        Text("No running apps found")
                    } else {
                        ForEach(runningApps) { app in
                            Button("\(app.name) (\(app.bundleID))") {
                                appName = app.name
                                bundleIDPrefix = app.bundleID
                            }
                        }
                    }
                }
                .fixedSize()
                Button(action: onRefreshRunningApps) {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("Refresh running apps")
                .accessibilityLabel("Refresh running apps")
                Spacer()
            }

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("App name")
                        .font(.subheadline.weight(.medium))
                    TextField("App name", text: $appName, prompt: Text("e.g. Terminal"))
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                        .accessibilityLabel("App name")
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Bundle ID or prefix")
                        .font(.subheadline.weight(.medium))
                    TextField("Bundle ID or prefix", text: $bundleIDPrefix, prompt: Text("e.g. com.apple.Terminal"))
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                        .accessibilityLabel("Bundle ID or prefix")
                }
            }

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow {
                    Text("Cleanup")
                        .font(.subheadline.weight(.medium))
                        .gridColumnAlignment(.leading)
                    Picker("Cleanup", selection: $cleanupMode) {
                        ForEach(AppDictationRule.CleanupOverride.allCases, id: \.self) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                GridRow {
                    Text("Literal formatting")
                        .font(.subheadline.weight(.medium))
                    Picker("Literal formatting", selection: $literalFormatting) {
                        ForEach(AppDictationRule.ToggleOverride.allCases, id: \.self) { toggle in
                            Text(toggle.label).tag(toggle)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                GridRow {
                    Text("Style")
                        .font(.subheadline.weight(.medium))
                    Picker("Style", selection: $styleProfile) {
                        Text("Automatic").tag(nil as AppStyleProfile?)
                        Divider()
                        ForEach(AppStyleProfile.allCases, id: \.self) { profile in
                            Text(profile.label).tag(Optional(profile))
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Custom cleanup instruction")
                    .font(.subheadline.weight(.medium))
                TextField(
                    "Custom cleanup instruction",
                    text: $customPrompt,
                    prompt: Text("Optional, e.g. Keep responses terse with no greeting"),
                    axis: .vertical
                )
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .lineLimit(2...4)
                .accessibilityLabel("Custom cleanup instruction")
            }

            HStack {
                Spacer()
                if isEditing {
                    Button("Cancel", action: onCancelEdit)
                }
                Button(isEditing ? "Save rule" : "Add rule", action: onSave)
                    .disabled(!canSave)
            }
        }
    }
}

enum SettingsPane: String, CaseIterable, Identifiable {
    case general = "General"
    case dictation = "Dictation"
    case cleanup = "Cleanup"
    case commandMode = "Command mode"
    case text = "Text"
    case history = "History"
    case diagnostics = "Diagnostics"
    case personalVoice = "Personal voice"

    static func available(for identity: AppIdentity) -> [Self] {
        allCases.filter { identity.isLocal || $0 != .personalVoice }
    }

    var id: Self { self }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .dictation: return "mic"
        case .cleanup: return "sparkles"
        case .commandMode: return "wand.and.stars"
        case .text: return "keyboard"
        case .history: return "clock"
        case .diagnostics: return "waveform.path.ecg"
        case .personalVoice: return "person.wave.2"
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    @State private var selectedPane: SettingsPane? = .general
    @State private var newCorrectionWrong = ""
    @State private var newCorrectionRight = ""
    @State private var confirmingHistoryDeletion = false
    @State private var pendingRetentionDays: Int?
    @State private var editingDictation: RecentDictation?
    @State private var confirmingDiagnosticDeletion = false
    @State private var deletingDiagnostics = false
    @State private var diagnosticFileError: String?
    @State private var newSnippetTrigger = ""
    @State private var newSnippetExpansion = ""
    @State private var editingAppRuleID: UUID?
    @State private var ruleAppName = ""
    @State private var ruleBundleIDPrefix = ""
    @State private var ruleCleanupMode: AppDictationRule.CleanupOverride = .inherit
    @State private var ruleLiteralFormatting: AppDictationRule.ToggleOverride = .inherit
    @State private var ruleStyleProfile: AppStyleProfile? = nil
    @State private var ruleCustomPrompt = ""
    @State private var historySearchQuery = ""

    private var cleanupLabel: String {
        AppleIntelligenceCleaner.isAvailable
            ? "Clean up with Apple Intelligence (on-device)"
            : "Clean up with Ollama (\(model.ollamaModel))"
    }

    var body: some View {
        NavigationSplitView {
            List(SettingsPane.available(for: .current), selection: $selectedPane) { pane in
                Label(pane.rawValue, systemImage: pane.symbol)
                    .tag(pane)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 180, ideal: 190, max: 230)
            .safeAreaInset(edge: .bottom) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(AppIdentity.current.name)
                        .font(.headline)
                    Text(AppBuildInfo.current.versionLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if AppIdentity.current.isLocal {
                        Text("Local · \(AppBuildInfo.current.revisionLabel)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
        } detail: {
            VStack(spacing: 0) {
                if let issue = model.lastIssue {
                    lastIssueBanner(issue)
                    Divider()
                }
                selectedPaneView
            }
            .navigationTitle((selectedPane ?? .general).rawValue)
        }
        .frame(minWidth: 740, idealWidth: 820, minHeight: 520, idealHeight: 650)
    }

    private func lastIssueBanner(_ issue: UserFacingIssue) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(issue.summary)
                        .font(.callout.weight(.semibold))
                    Text(issue.at, style: .relative)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                Text(issue.details)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .truncationMode(.tail)
                    .textSelection(.enabled)
                    .help(issue.details)
            }

            Spacer(minLength: 8)

            Button {
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.setString("\(issue.summary)\n\(issue.details)", forType: .string)
            } label: {
                Image(systemName: "doc.on.doc")
            }
            .buttonStyle(.borderless)
            .help("Copy error details")
            .accessibilityLabel("Copy error details")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.07))
    }

    @ViewBuilder
    private var selectedPaneView: some View {
        switch selectedPane ?? .general {
        case .general: generalPane
        case .dictation: dictationPane
        case .cleanup: cleanupPane
        case .commandMode: commandModePane
        case .text: textPane
        case .history: historyPane
        case .diagnostics:
            DiagnosticsPane()
        case .personalVoice:
            if AppIdentity.current.isLocal { PersonalVoicePane(model: model) }
        }
    }

    private var generalPane: some View {
        Form {
            Section {
                Picker("Hold to dictate", selection: $model.hotkey) {
                    ForEach(HotkeyManager.Key.allCases, id: \.self) { key in
                        Text(key.label).tag(key)
                    }
                }
                Toggle("Double-tap shortcut for hands-free dictation", isOn: $model.handsFreeDoubleTap)
            } header: {
                Text("Keyboard shortcut")
            } footer: {
                captionFooter("Hold Shift before pressing \(model.hotkey.label) for a private dictation. Flo skips history, recent items, saved recordings and retries.")
                captionFooter("Double-tap the shortcut to keep recording hands-free. Tap again to finish, or press Escape to cancel.")
            }

            Section {
                Toggle("Start at login", isOn: $model.startAtLogin)
                    .disabled(AppIdentity.current.isLocal)
            } header: {
                Text("Startup")
            } footer: {
                if AppIdentity.current.isLocal {
                    Text("Unavailable in Flo Local. The production app keeps its login setting so both copies don't start together.")
                }
            }

            Section {
                Toggle("Install updates automatically", isOn: $model.automaticUpdates)
                    .disabled(!UpdateController.isSupported)
            } header: {
                Text("Updates")
            } footer: {
                if !UpdateController.isSupported {
                    Text("Unavailable in this local build. Rebuild Flo Local to test changes; the production app receives published updates.")
                } else {
                    captionFooter("Checks once a day and installs the next time you quit. Updates are signed, and one that fails verification is discarded rather than installed. \u{201C}Check for Updates\u{2026}\u{201D} in the menubar looks right now.")
                }
            }
            Section {
                DisclosureGroup("Using Flo") {
                    HelpRow(symbol: "mic.fill", title: "Dictate anywhere") {
                        if model.handsFreeDoubleTap {
                            Text("Hold **\(model.hotkey.label)**, speak, let go — or double-tap it to dictate hands-free and tap again to finish. The text is pasted where your cursor is. You can start the next dictation while the last one is still working.")
                        } else {
                            Text("Hold **\(model.hotkey.label)**, speak, let go. The text is pasted where your cursor is. You can start the next dictation while the last one is still working.")
                        }
                    }
                    HelpRow(symbol: "escape", title: "Changed your mind") {
                        Text("Press **Escape** while recording, or while the dots show, and nothing gets pasted. It doesn't work in password fields.")
                    }
                    HelpRow(symbol: "text.badge.plus", title: "Say the formatting") {
                        Text("\u{201C}new line\u{201D}, \u{201C}new paragraph\u{201D}, \u{201C}bullet point\u{201D}, \u{201C}numbered list\u{201D}, \u{201C}next item\u{201D}, and \u{201C}thumbs up emoji\u{201D} (and ~45 other emoji names) become real formatting.")
                    }
                    HelpRow(symbol: "wand.and.stars", title: "Or don't") {
                        Text("Pause a beat after a finished sentence and you get a new paragraph. Counting off items (\u{201C}First\u{2026} Second\u{2026} Finally\u{2026}\u{201D}) becomes a numbered list on its own.")
                    }
                    if Settings.commandModeActive {
                        HelpRow(symbol: "pencil.and.outline", title: "Edit with your voice") {
                            Text("Select text, hold **\(model.commandHotkey.label)** and say what to change (\u{201C}make this shorter\u{201D}). With nothing selected, what you ask for is written at the cursor.")
                        }
                    }
                    HelpRow(symbol: "arrow.uturn.backward", title: "When it gets a word wrong") {
                        Text("Fix it in your app, copy it, then pick **Fix Last Dictation\u{2026}** in the menubar. Flo learns the word and starts hearing it correctly.")
                    }
                    HelpRow(symbol: "lock.fill", title: "Everything stays here") {
                        Text("Speech never leaves this Mac. Transcription and cleanup both run locally, and the history is a plain folder you own.")
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var dictationPane: some View {
        Form {
            Section {
                Picker("Speech model", selection: $model.whisperModel) {
                    ForEach(TranscriptionModel.groups, id: \.self) { group in
                        Section(group) {
                            ForEach(TranscriptionModel.all.filter { $0.group == group }) { entry in
                                Text(entry.label).tag(entry.id)
                            }
                        }
                    }
                }

                Picker("Language", selection: $model.speechLanguage) {
                    Text(TranscriptionLanguage.english.label).tag(TranscriptionLanguage.english)
                    Text(TranscriptionLanguage.auto.label).tag(TranscriptionLanguage.auto)
                    Divider()
                    ForEach(TranscriptionLanguage.allCases.filter { $0 != .english && $0 != .auto }) { language in
                        Text(language.label).tag(language)
                    }
                }

                Picker("Microphone", selection: $model.micUID) {
                    Text(systemDefaultMicrophoneLabel).tag(nil as String?)
                    ForEach(model.devices, id: \.uid) { device in
                        Text(device.name).tag(Optional(device.uid))
                    }
                    if let uid = model.micUID, !model.devices.contains(where: { $0.uid == uid }) {
                        Text(AudioDevices.unavailableSavedMicLabel(systemDefaultName: model.systemDefaultName))
                            .tag(Optional(uid))
                    }
                }
            } header: {
                Text("Transcription")
            } footer: {
                captionFooter("Defaults to English for Whisper models. Choose Auto-detect or a specific language when using multilingual Whisper models (Large v3 or Large v3 Turbo); English-only models always transcribe English. Parakeet TDT 0.6B v3 auto-detects across 25 European languages automatically.")
            }

            Section {
                Toggle("Keep microphone warm between dictations", isOn: $model.keepMicWarm)
                Toggle("Sound cues", isOn: $model.soundCues)
                Toggle("Show live transcript in the HUD", isOn: $model.liveTranscript)
            } footer: {
                captionFooter("Holds the mic open for 2 minutes after each dictation so the next press is live instantly. While warm, the mic-in-use indicator stays on and Bluetooth headphones stay in call-quality audio.")
            }

            Section {
                Toggle("Literal formatting", isOn: $model.literalFormatting)
            } footer: {
                captionFooter("Keep phrases like 'bullet point', 'new line', and 'thumbs up emoji' as words. Also disables automatic numbered lists. Corrections and optional model cleanup still apply to prose. Snippets always insert verbatim.")
            }

            Section {
                ThemeGallery(selection: $model.theme)
            } header: {
                Text("Listening theme")
            } footer: {
                captionFooter("Shown while you hold the dictation key. Picking one plays a short preview on screen.")
            }
        }
        .formStyle(.grouped)
    }

    private var cleanupPane: some View {
        let usesCleanup = model.cleanupEnabled || model.appRules.contains { $0.cleanupMode == .polished }
        return Form {
            Section {
                Picker("Dictation finish", selection: $model.cleanupEnabled) {
                    Text("Fast").tag(false)
                    Text("Polished").tag(true)
                }
                captionFooter(cleanupLabel)
                if usesCleanup && !AppleIntelligenceCleaner.isAvailable && !model.ollamaReachable {
                    warningBanner("Ollama isn't running — raw transcripts will be pasted until it's back.")
                }
            } header: {
                Text("Transcript cleanup")
            } footer: {
                captionFooter("Fast skips model cleanup. Polished cleans up the recognized text. Both apply corrections and snippets. Voice formatting follows the Literal formatting setting. Slow cleanup falls back to the recognized text.")
            }

            Section {
                ollamaModelPicker("Cleanup model", selection: $model.ollamaModel)
            } header: {
                Text("Ollama")
            } footer: {
                captionFooter("s1-mini is a small model built specifically for cleaning up dictation. Any other model works as a general cleaner.")
            }

            Section {
                ForEach(model.appRules) { rule in
                    appRuleRow(rule)
                }
                AppRuleForm(
                    appName: $ruleAppName,
                    bundleIDPrefix: $ruleBundleIDPrefix,
                    cleanupMode: $ruleCleanupMode,
                    literalFormatting: $ruleLiteralFormatting,
                    styleProfile: $ruleStyleProfile,
                    customPrompt: $ruleCustomPrompt,
                    runningApps: model.runningApps,
                    isEditing: editingAppRuleID != nil,
                    onRefreshRunningApps: { model.refreshRunningApps() },
                    onCancelEdit: { resetAppRuleForm() },
                    onSave: { saveAppRule() }
                )
            } header: {
                Text("App-specific rules")
            } footer: {
                captionFooter("Override cleanup mode, literal formatting, writing style, or cleanup guidance for specific apps. Matches an exact bundle ID or a dot-separated prefix (such as com.jetbrains); the longest match wins. Custom cleanup instructions apply to Apple Intelligence and instruct Ollama models.")
            }
        }
        .formStyle(.grouped)
        .onAppear { model.refreshRunningApps() }
    }

    private func appRuleRow(_ rule: AppDictationRule) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(rule.appName)
                        .font(.body.weight(.medium))
                    Text(rule.bundleIDPrefix)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Text(rule.overrideSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                let prompt = rule.customPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
                if !prompt.isEmpty {
                    Text("“\(prompt)”")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            Button {
                beginEditingAppRule(rule)
            } label: {
                Image(systemName: "pencil")
            }
            .buttonStyle(.borderless)
            .help("Edit this rule")
            .accessibilityLabel("Edit rule for \(rule.appName)")
            Button {
                if editingAppRuleID == rule.id {
                    resetAppRuleForm()
                }
                model.removeAppRule(rule.id)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Remove this rule")
            .accessibilityLabel("Remove rule for \(rule.appName)")
        }
        .padding(.vertical, 2)
    }

    private func beginEditingAppRule(_ rule: AppDictationRule) {
        editingAppRuleID = rule.id
        ruleAppName = rule.appName
        ruleBundleIDPrefix = rule.bundleIDPrefix
        ruleCleanupMode = rule.cleanupMode
        ruleLiteralFormatting = rule.literalFormatting
        ruleStyleProfile = rule.styleProfile
        ruleCustomPrompt = rule.customPrompt
    }

    private func resetAppRuleForm() {
        editingAppRuleID = nil
        ruleAppName = ""
        ruleBundleIDPrefix = ""
        ruleCleanupMode = .inherit
        ruleLiteralFormatting = .inherit
        ruleStyleProfile = nil
        ruleCustomPrompt = ""
    }

    private func saveAppRule() {
        let rule = AppDictationRule(
            id: editingAppRuleID ?? UUID(),
            appName: ruleAppName,
            bundleIDPrefix: ruleBundleIDPrefix,
            cleanupMode: ruleCleanupMode,
            literalFormatting: ruleLiteralFormatting,
            styleProfile: ruleStyleProfile,
            customPrompt: ruleCustomPrompt
        )
        if editingAppRuleID != nil {
            model.updateAppRule(rule)
        } else {
            model.addAppRule(rule)
        }
        resetAppRuleForm()
    }

    /// Installed Ollama models as a menu; falls back to a free text field
    /// when the server is unreachable so a model can still be named before
    /// Ollama is set up. A saved name that's no longer installed stays
    /// selectable rather than being silently swapped.
    @ViewBuilder
    private func ollamaModelPicker(_ title: String, selection: Binding<String>) -> some View {
        if model.availableOllamaModels.isEmpty {
            TextField(title, text: selection)
        } else {
            let names = model.availableOllamaModels.contains(selection.wrappedValue)
                ? model.availableOllamaModels
                : model.availableOllamaModels + [selection.wrappedValue]
            Picker(title, selection: selection) {
                ForEach(names, id: \.self) { name in
                    Text(name).tag(name)
                }
            }
        }
    }

    private var commandModePane: some View {
        Form {
            Section {
                Toggle("Enable command mode", isOn: $model.commandModeEnabled)
                Picker("Hold to edit", selection: $model.commandHotkey) {
                    ForEach(HotkeyManager.Key.allCases, id: \.self) { key in
                        Text(key.label).tag(key)
                    }
                }
                .disabled(!model.commandModeEnabled)

                if model.commandModeEnabled, model.commandHotkey == model.hotkey {
                    warningBanner("This is the same key as dictation. Pick a different one for command mode.")
                } else if model.commandModeEnabled, !CommandMode.isAvailable {
                    warningBanner("Command mode needs Apple Intelligence (System Settings) or a running Ollama server.")
                }
            } header: {
                Text("Command mode")
            } footer: {
                captionFooter("Select text, hold the key and say what to do with it (\u{201C}make this shorter\u{201D}, \u{201C}turn this into bullets\u{201D}) and it's rewritten in place. With nothing selected, what you ask for is written at the cursor. Runs on-device.")
            }

            Section {
                ollamaModelPicker("Command model", selection: $model.ollamaCommandModel)
                Picker("Reasoning effort", selection: $model.commandReasoning) {
                    ForEach(ReasoningLevel.allCases, id: \.self) { level in
                        Text(level.label).tag(level)
                    }
                }
            } header: {
                Text("Ollama")
            } footer: {
                captionFooter("Reasoning effort only affects models with a thinking mode. qwen3 toggles it, gpt-oss takes a level, and the default gemma3:4b ignores it.")
            }
        }
        .formStyle(.grouped)
    }

    private var textPane: some View {
        Form {
            Section {
                ForEach(model.snippets) { snippet in
                    ruleRow(
                        left: snippet.trigger,
                        right: snippet.expansion,
                        rightLineLimit: 3,
                        alignment: .firstTextBaseline,
                        removeHelp: "Remove this snippet"
                    ) { model.removeSnippet(snippet.id) }
                }
                NewSnippetForm(trigger: $newSnippetTrigger, expansion: $newSnippetExpansion) {
                    model.addSnippet(trigger: newSnippetTrigger, expansion: newSnippetExpansion)
                    newSnippetTrigger = ""
                    newSnippetExpansion = ""
                }
            } header: {
                Text("Snippets")
            } footer: {
                captionFooter("The spoken phrase must match your words; capitalization is ignored. Its saved text is inserted exactly, even with Literal formatting on.")
            }

            Section {
                TextField("Names, products, acronyms…", text: $model.customVocabulary, axis: .vertical)
                    .lineLimit(2...4)
            } header: {
                Text("Custom vocabulary")
            } footer: {
                captionFooter("Comma-separated terms that keep getting misheard (people, projects, jargon). Whisper is biased toward them on every dictation. Parakeet fixes near misses such as \"Terrion\" for \"Tarion\" and downloads a 98 MB helper model the first time. Keep it short, a couple dozen terms at most; heavy bias can backfire.")
            }

            Section {
                Toggle("Use active window context for vocabulary", isOn: $model.screenContextBiasing)
            } header: {
                Text("Screen context")
            } footer: {
                captionFooter("Off by default. Temporarily biases Whisper toward names and code identifiers visible in the active window or text field. Stays on this Mac, skips password fields, and is never logged.")
            }

            Section {
                ForEach(model.corrections) { pair in
                    ruleRow(
                        left: pair.wrong,
                        right: pair.right,
                        rightLineLimit: nil,
                        alignment: .center,
                        removeHelp: "Remove this correction"
                    ) { model.removeCorrection(pair.id) }
                }
                HStack(spacing: 8) {
                    TextField("Whisper wrote…", text: $newCorrectionWrong)
                    Image(systemName: "arrow.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Should be…", text: $newCorrectionRight)
                    Button("Add") {
                        model.addCorrection(wrong: newCorrectionWrong, right: newCorrectionRight)
                        newCorrectionWrong = ""
                        newCorrectionRight = ""
                    }
                    .disabled(
                        newCorrectionWrong.trimmingCharacters(in: .whitespaces).isEmpty
                            || newCorrectionRight.trimmingCharacters(in: .whitespaces).isEmpty
                    )
                }
            } header: {
                Text("Corrections")
            } footer: {
                captionFooter("When a dictation comes out wrong, teach the fix here. It's applied to every future transcript, and the corrected word also joins the recognition vocabulary so Whisper starts hearing it right.")
            }
        }
        .formStyle(.grouped)
    }

    private var historyPane: some View {
        Form {
            Section {
                if let status = model.repolishStatusMessage {
                    Label(status, systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if model.recentDictations.isEmpty {
                    Text("Nothing dictated yet this session.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.recentDictations) { dictation in
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(dictation.text)
                                    .lineLimit(4)
                                    .textSelection(.enabled)
                                Text(dictation.at, style: .relative)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                + Text(" ago")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            HStack(spacing: 6) {
                                Button("Edit…") { editingDictation = dictation }
                                Button {
                                    Task { await model.repolish(dictation) }
                                } label: {
                                    if model.repolishingDictationID == dictation.id {
                                        ProgressView()
                                            .controlSize(.small)
                                    } else {
                                        Text("Polish")
                                    }
                                }
                                .disabled(model.isRepolishing)
                                .help("Clean up this dictation locally and copy the result to the clipboard")

                                Button("Copy") {
                                    model.copyText(dictation.text)
                                }
                            }
                        }
                    }
                }
            } header: {
                Text("Recent dictations")
            } footer: {
                captionFooter("Edit any of the last five dictations to teach Flo a correction. Polish cleans up the text and copies it.")
            }

            Section {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Search saved dictations…", text: $historySearchQuery)
                        .labelsHidden()
                        .textFieldStyle(.plain)
                    if !historySearchQuery.isEmpty {
                        Button {
                            historySearchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Clear search")
                        .accessibilityLabel("Clear search")
                    }
                    if model.searchingHistory {
                        ProgressView()
                            .controlSize(.small)
                    }
                }

                if model.historySearchResults.isEmpty {
                    if !model.searchingHistory {
                        let trimmed = historySearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                        Text(trimmed.isEmpty
                            ? "No saved dictations yet."
                            : "No saved dictations match “\(trimmed)”.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(model.historySearchResults.enumerated()), id: \.element.id) { index, entry in
                                if index > 0 {
                                    Divider()
                                }
                                HStack(alignment: .firstTextBaseline, spacing: 12) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(entry.text)
                                            .lineLimit(4)
                                            .textSelection(.enabled)
                                        Text("\(entry.day) · \(entry.time)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 0)
                                    Button("Copy") {
                                        model.copyText(entry.text)
                                    }
                                }
                                .padding(.vertical, 6)
                            }
                        }
                    }
                    .frame(height: min(max(CGFloat(model.historySearchResults.count) * 64, 76), 240))
                }
            } header: {
                Text("Search history")
            } footer: {
                let count = model.historySearchResults.count
                let trimmed = historySearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                if count > 0 {
                    captionFooter(
                        trimmed.isEmpty
                            ? "Showing \(count == 1 ? "1 recent saved dictation" : "\(count) recent saved dictations") from your daily logs."
                            : "\(count == 1 ? "1 matching dictation" : "\(count) matching dictations") in your daily logs."
                    )
                } else {
                    captionFooter("Searches daily Markdown history logs stored on this Mac.")
                }
            }

            Section {
                Toggle("Save dictations to a daily log", isOn: $model.saveHistory)
                Picker("Keep daily logs", selection: Binding(
                    get: { model.historyRetentionDays },
                    set: { days in
                        if days == 0 { model.setHistoryRetention(0) }
                        else if days != model.historyRetentionDays { pendingRetentionDays = days }
                    }
                )) {
                    Text("Forever").tag(0)
                    ForEach(DictationHistory.expiryDayOptions, id: \.self) { days in
                        Text("\(days) days").tag(days)
                    }
                }
                .pickerStyle(.segmented)
                .confirmationDialog(
                    "Delete older daily logs?",
                    isPresented: Binding(get: { pendingRetentionDays != nil }, set: { if !$0 { pendingRetentionDays = nil } }),
                    titleVisibility: .visible,
                    presenting: pendingRetentionDays
                ) { days in
                    Button("Keep \(days) days", role: .destructive) { model.setHistoryRetention(days) }
                    Button("Cancel", role: .cancel) {}
                } message: { days in
                    Text("Flo will keep the last \(days) days, including today, and permanently delete older daily logs now and each day. This can't be undone.")
                }
                HStack {
                    Button("Open history folder") {
                        _ = try? PrivateStorage.openPrivateFolder(DictationHistory.folder)
                    }
                    Spacer()
                    Button("Delete all history…", role: .destructive) {
                        confirmingHistoryDeletion = true
                    }
                    .disabled(model.deletingHistory)
                }
            } header: {
                Text("History")
            } footer: {
                captionFooter("Flo keeps daily Markdown files on this Mac. Private dictations never appear here. Expiry applies only to daily logs.")
            }
            .confirmationDialog(
                "Delete all saved dictations?",
                isPresented: $confirmingHistoryDeletion,
                titleVisibility: .visible
            ) {
                Button("Delete all history", role: .destructive) {
                    model.deleteHistory()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Every daily log file is removed. This can't be undone.")
            }

            Section {
                Toggle(
                    "Save audio and transcript stages for diagnostics",
                    isOn: $model.saveDiagnosticRecordings
                )
                HStack {
                    Button("Open diagnostic folder") {
                        do {
                            diagnosticFileError = try PrivateStorage.openPrivateFolder(DictationDiagnosticStore.folder)
                                ? nil : "Couldn't open the diagnostic folder."
                        } catch {
                            diagnosticFileError = "Couldn't open the diagnostic folder: \(error.localizedDescription)"
                        }
                    }
                    Spacer()
                    Button("Delete all diagnostics…", role: .destructive) {
                        confirmingDiagnosticDeletion = true
                    }
                    .disabled(deletingDiagnostics)
                }
                if let diagnosticFileError {
                    Text(diagnosticFileError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            } header: {
                Text("Diagnostic recordings")
            } footer: {
                captionFooter("Saves recordings and transcript stages on this Mac, keeping 7 days within a 1 GB limit. Cleanup runs at launch, on saves, and hourly while Flo is open. Files may contain sensitive speech. Turning this off stops saving new recordings; Delete all diagnostics removes saved files now.")
            }
            .confirmationDialog(
                "Delete all diagnostic recordings and transcripts?",
                isPresented: $confirmingDiagnosticDeletion,
                titleVisibility: .visible
            ) {
                Button("Delete all diagnostics", role: .destructive) {
                    deletingDiagnostics = true
                    diagnosticFileError = nil
                    DictationDiagnosticStore.shared.deleteAll { succeeded in
                        deletingDiagnostics = false
                        if !succeeded {
                            diagnosticFileError = "Couldn't delete all diagnostic files. Try again."
                        }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Saved audio and transcript stages are removed. Daily history logs are kept. This can't be undone.")
            }
        }
        .formStyle(.grouped)
        .sheet(item: $editingDictation) { dictation in
            RecentDictationEditor(model: model, original: dictation)
        }
        .onAppear {
            model.setHistoryPaneVisible(true, query: historySearchQuery)
            if DictationDiagnosticStore.shared.hasWriteFailure {
                diagnosticFileError = Self.diagnosticSaveFailedMessage
            }
        }
        .onDisappear {
            model.setHistoryPaneVisible(false, query: historySearchQuery)
        }
        .onChange(of: historySearchQuery) { _, newValue in
            model.searchHistory(query: newValue)
        }
        .onChange(of: model.recentDictations.first?.id) { _, _ in
            model.searchHistory(query: historySearchQuery)
        }
        .onReceive(NotificationCenter.default.publisher(for: DictationDiagnosticStore.writeFailedNotification)) { _ in
            diagnosticFileError = Self.diagnosticSaveFailedMessage
        }
    }

    private static let diagnosticSaveFailedMessage =
        "Could not save diagnostics. The archive may be incomplete. Check available disk space."

    private func captionFooter(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private func warningBanner(_ text: String) -> some View {
        Label { Text(text) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
            .font(.caption)
            .foregroundStyle(.orange)
    }

    private func ruleRow(
        left: String,
        right: String,
        rightLineLimit: Int?,
        alignment: VerticalAlignment,
        removeHelp: String,
        onRemove: @escaping () -> Void
    ) -> some View {
        HStack(alignment: alignment, spacing: 8) {
            Text("“\(left)”")
                .foregroundStyle(.secondary)
            Image(systemName: "arrow.right")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(right)
                .lineLimit(rightLineLimit)
            Spacer()
            Button(action: onRemove) { Image(systemName: "trash") }
                .buttonStyle(.borderless)
                .help(removeHelp)
        }
    }

    private var systemDefaultMicrophoneLabel: String {
        guard let systemDefaultName = model.systemDefaultName else { return "System default" }
        return "System default (\(systemDefaultName))"
    }
}

/// One line of the "How it works" section: an icon, a short title, and a
/// sentence of explanation.
struct HelpRow<Detail: View>: View {
    let symbol: String
    let title: String
    @ViewBuilder let detail: Detail

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(.tint)
                .frame(width: 18)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                detail
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 1)
    }
}

struct ThemeGallery: View {
    @Binding var selection: HudTheme
    private let columns = [GridItem(.adaptive(minimum: 186), spacing: 10)]

    var body: some View {
        LazyVGrid(columns: columns, spacing: 12) {
            ForEach(HudTheme.allCases, id: \.self) { theme in
                ThemeTile(theme: theme, selected: theme == selection) {
                    selection = theme
                }
            }
        }
        .padding(.vertical, 4)
    }
}

struct ThemeTile: View {
    let theme: HudTheme
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                ThemePreview(theme: theme)
                    .frame(height: 58)
                    .frame(maxWidth: .infinity)
                    .background(
                        LinearGradient(
                            colors: [Color(red: 0.09, green: 0.10, blue: 0.14),
                                     Color(red: 0.05, green: 0.06, blue: 0.09)],
                            startPoint: .top, endPoint: .bottom
                        )
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .stroke(selected ? Color.accentColor : Color.primary.opacity(0.12),
                                    lineWidth: selected ? 2 : 1)
                    )
                Text(theme.label)
                    .font(.caption)
                    .lineLimit(1)
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(theme.label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Shared 30 Hz display clock for all Settings theme gallery tiles. Runs one
/// timer whenever at least one registered preview is in a visible window,
/// invalidates it when empty or occluded, and skips scrolled-offscreen tiles.
@MainActor
final class ThemeGalleryClock {
    private struct WeakView {
        weak var view: PreviewHudView?
    }

    static let shared = ThemeGalleryClock()
    nonisolated static let frameInterval: TimeInterval = 1.0 / 30.0

    let interval: TimeInterval
    private let isWindowVisible: @MainActor (NSWindow) -> Bool
    private var views: [ObjectIdentifier: WeakView] = [:]
    private var timer: Timer?

    init(
        interval: TimeInterval = ThemeGalleryClock.frameInterval,
        isWindowVisible: @escaping @MainActor (NSWindow) -> Bool = {
            $0.isVisible && $0.occlusionState.contains(.visible)
        }
    ) {
        self.interval = interval
        self.isWindowVisible = isWindowVisible
    }

    var isRunning: Bool { timer != nil }
    var activeViewCount: Int {
        views.values.reduce(0) { $0 + ($1.view != nil ? 1 : 0) }
    }

    func register(_ view: PreviewHudView) {
        views[ObjectIdentifier(view)] = WeakView(view: view)
        updateTimerState()
    }

    func unregister(_ view: PreviewHudView) {
        views.removeValue(forKey: ObjectIdentifier(view))
        updateTimerState()
    }

    func tick() {
        var anyLive = false
        var anyEligible = false
        var staleKeys: [ObjectIdentifier] = []
        for (id, box) in views {
            guard let view = box.view else {
                staleKeys.append(id)
                continue
            }
            anyLive = true
            if let window = view.window {
                guard isWindowVisible(window) else { continue }
            }
            anyEligible = true
            guard !view.isHiddenOrHasHiddenAncestor,
                  !view.visibleRect.isEmpty,
                  !view.visibleRect.intersection(view.bounds).isEmpty else {
                continue
            }
            view.advanceFrame(dt: interval)
        }
        for id in staleKeys {
            views.removeValue(forKey: id)
        }
        if !anyLive || !anyEligible {
            stopTimer()
        }
    }

    private func hasEligibleViews() -> Bool {
        var staleKeys: [ObjectIdentifier] = []
        var eligible = false
        for (id, box) in views {
            guard let view = box.view else {
                staleKeys.append(id)
                continue
            }
            if let window = view.window {
                if isWindowVisible(window) { eligible = true }
            } else {
                eligible = true
            }
        }
        for id in staleKeys {
            views.removeValue(forKey: id)
        }
        return eligible
    }

    private func updateTimerState() {
        if hasEligibleViews() {
            startTimerIfNeeded()
        } else {
            stopTimer()
        }
    }

    private func startTimerIfNeeded() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else {
                    timer.invalidate()
                    return
                }
                self.tick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
}

/// Hosts one theme renderer, self-driven by synthesized speech.
struct ThemePreview: NSViewRepresentable {
    let theme: HudTheme

    func makeNSView(context: Context) -> PreviewHudView {
        PreviewHudView(theme: theme)
    }

    func updateNSView(_ nsView: PreviewHudView, context: Context) {}

    static func dismantleNSView(_ nsView: PreviewHudView, coordinator: ()) {
        nsView.stopAnimating()
    }
}

final class PreviewHudView: NSView {
    override var isFlipped: Bool { true }

    private let renderer: HudRenderer
    private let clock: ThemeGalleryClock
    private(set) var time: CGFloat = 0
    private var spectrumBuffer = [CGFloat](repeating: 0, count: 12)
    private var visibilityObservers: [NSObjectProtocol] = []

    init(theme: HudTheme, clock: ThemeGalleryClock? = nil) {
        renderer = theme.makeRenderer()
        self.clock = clock ?? .shared
        super.init(frame: .zero)
        // Clip to own bounds so visibleRect becomes empty when scrolled
        // outside the Settings scroll view on macOS 14+.
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit {
        visibilityObservers.forEach(NotificationCenter.default.removeObserver)
    }

    /// The settings window outlives a close now, so "am I in a window" is no
    /// longer the right animation trigger: 17 renderers must not keep
    /// running at 30fps behind a closed window. Follow actual visibility.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        visibilityObservers.forEach(NotificationCenter.default.removeObserver)
        visibilityObservers = []
        guard let window else {
            stopAnimating()
            return
        }
        let center = NotificationCenter.default
        for name: NSNotification.Name in [
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.willCloseNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
        ] {
            let closing = name == NSWindow.willCloseNotification
            visibilityObservers.append(
                center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        // willClose fires while the window still reports
                        // itself visible, so treat it as "gone" outright.
                        self?.syncAnimation(forcedOff: closing)
                    }
                }
            )
        }
        syncAnimation(forcedOff: false)
    }

    private func syncAnimation(forcedOff: Bool) {
        let visible = !forcedOff
            && (window?.isVisible ?? false)
            && (window?.occlusionState.contains(.visible) ?? false)
        if visible { startAnimating() } else { stopAnimating() }
    }

    private func startAnimating() {
        clock.register(self)
    }

    func stopAnimating() {
        clock.unregister(self)
    }

    func advanceFrame(dt: TimeInterval) {
        time += CGFloat(dt)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard bounds.width > 20, bounds.height > 10,
              let ctx = NSGraphicsContext.current?.cgContext else { return }
        let t = Double(time)
        let level = SyntheticSpeech.level(at: t)
        let spectrum = SyntheticSpeech.spectrum(at: t, level: level)
        if spectrumBuffer.count != spectrum.count {
            spectrumBuffer = spectrum.map { CGFloat($0) }
        } else {
            for i in spectrum.indices {
                spectrumBuffer[i] = CGFloat(spectrum[i])
            }
        }
        renderer.render(in: ctx, bounds: bounds, t: time, dt: CGFloat(clock.interval),
                        level: CGFloat(level), spectrum: spectrumBuffer)
    }
}
