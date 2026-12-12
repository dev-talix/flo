import AppKit
import AVFoundation
import ServiceManagement

struct UserFacingIssue: Equatable {
    static let menuCharacterLimit = 32

    let summary: String
    let details: String
    let at: Date

    init(summary: String, details: String, at: Date = Date()) {
        self.summary = summary
        self.details = details
        self.at = at
    }

    var menuSummary: String {
        let normalized = summary.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let text = normalized.isEmpty ? "Something went wrong" : normalized
        guard text.count > Self.menuCharacterLimit else { return text }
        let prefix = text.prefix(Self.menuCharacterLimit - 1)
        let wordBoundary = prefix.lastIndex(of: " ")
        let truncated = wordBoundary.map { prefix[..<$0] } ?? prefix
        return String(truncated) + "…"
    }
}

struct MenuStatusText: Equatable {
    let title: String
    let details: String?

    static func loadingModel(identifier: String, elapsedSeconds: TimeInterval = 0) -> Self {
        let seconds = elapsedSeconds.isFinite ? Int(max(0, min(elapsedSeconds, 86_400))) : 0
        return Self(
            title: "Preparing speech recognition… \(seconds)s",
            details: "Preparing speech recognition for this Mac. First-time preparation can take a few minutes; later launches usually reuse it.\nModel: \(identifier)"
        )
    }
}

enum StartupModelSequence {
    enum Error: Swift.Error, LocalizedError, Equatable {
        case timedOut

        var errorDescription: String? {
            "Speech model load timed out."
        }
    }

    static func run(
        loadWhisper: @escaping () async throws -> Void,
        onWhisperLoaded: () async -> Void = {},
        prewarmCleanup: () async -> Void,
        waitForDeadline: @escaping () async -> Void = {
            try? await Task.sleep(nanoseconds: 300_000_000_000)
        },
        onTimeout: @escaping () async -> Void = {}
    ) async throws {
        try await withCheckedThrowingContinuation { continuation in
            let race = StartupDeadlineRace()
            let loadTask = Task {
                do {
                    try await loadWhisper()
                    if race.loadFinished() { continuation.resume() }
                } catch {
                    if race.loadFinished() { continuation.resume(throwing: error) }
                }
            }
            race.installLoadTask(loadTask)

            let deadlineTask = Task {
                await waitForDeadline()
                guard race.deadlineReached() else { return }
                await onTimeout()
                continuation.resume(throwing: Error.timedOut)
            }
            race.installDeadlineTask(deadlineTask)
        }
        await onWhisperLoaded()
        await prewarmCleanup()
    }
}

private final class StartupDeadlineRace: @unchecked Sendable {
    private enum Loser {
        case load
        case deadline
    }

    private let lock = NSLock()
    private var resolved = false
    private var loadTask: Task<Void, Never>?
    private var deadlineTask: Task<Void, Never>?

    func installLoadTask(_ task: Task<Void, Never>) {
        lock.lock()
        let shouldCancel = resolved
        if !shouldCancel { loadTask = task }
        lock.unlock()
        if shouldCancel { task.cancel() }
    }

    func installDeadlineTask(_ task: Task<Void, Never>) {
        lock.lock()
        let shouldCancel = resolved
        if !shouldCancel { deadlineTask = task }
        lock.unlock()
        if shouldCancel { task.cancel() }
    }

    func loadFinished() -> Bool {
        resolve(cancel: .deadline)
    }

    func deadlineReached() -> Bool {
        resolve(cancel: .load)
    }

    private func resolve(cancel loser: Loser) -> Bool {
        lock.lock()
        guard !resolved else {
            lock.unlock()
            return false
        }
        resolved = true
        let task: Task<Void, Never>?
        switch loser {
        case .load: task = loadTask
        case .deadline: task = deadlineTask
        }
        loadTask = nil
        deadlineTask = nil
        lock.unlock()
        task?.cancel()
        return true
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private enum State {
        case loadingModel
        case idle
        case recording
        case processing
        case failed(UserFacingIssue)
    }

    private var statusItem: NSStatusItem!
    private var statusIconPose: WaveIcon.Pose?
    private var statusIconFrame = 0
    private var statusIconTimer: Timer?
    private var statusMenuItem: NSMenuItem!
    private var recentMenuItem: NSMenuItem!
    private var retryMenuItem: NSMenuItem!
    private var repolishMenuItem: NSMenuItem!
    // Quick-action submenus — the three most-changed settings, mirrored out
    // of the settings window so they're one click away.
    private var hotkeyMenuItem: NSMenuItem!
    private var modelMenuItem: NSMenuItem!
    private var micMenuItem: NSMenuItem!
    private var transcribeAudioMenuItem: NSMenuItem!
    private var settingsModel: SettingsModel!
    private var settingsController: SettingsPanelController!
    private var onboardingController: OnboardingWindowController?
    private var modelReadiness: ModelReadiness = .loading
    private var audioFileTranscriptionController: AudioFileTranscriptionController!
    private var audioFilePanelController: AudioFileTranscriptionPanelController!

    // Safety nets: a paste can fail (secure input quirks, slow app) and a
    // transcription can error — neither should ever lose the user's words.
    private var recentTranscripts: [RecentDictation] { settingsModel?.recentDictations ?? [] }
    private var recordingCommandTarget: TextInjector.CommandTarget?
    private var commandTasks: [Int: Task<Void, Never>] = [:]
    /// Speech requests still owned by a pending command, including gate waiters.
    private var commandSpeechLifetimes: [Int: TranscriptionLifetime] = [:]
    private var retryingDictations = false
    private var isRepolishing = false
    private var repolishStatusNotice: String?
    private var repolishStatusWorkItem: DispatchWorkItem?
    private var commandHudGenerations: [Int: Int] = [:]

    private let updates = UpdateController()
    private let hotkey = HotkeyManager()
    private let commandHotkey = HotkeyManager()
    private let cancelKey = CancelKeyMonitor()
    /// The released dictation that Escape can still cancel while its HUD
    /// shows the processing dots. Cleared once the HUD goes away.
    private var releasedDictation: (generation: Int, hudGeneration: Int)?
    private var commandHotkeyActive = false
    /// True while the in-flight recording is a command-mode utterance
    /// rather than a dictation. Both share one recorder, so only one can be
    /// held at a time.
    private var recordingIsCommand = false
    private let recorder = AudioRecorder()
    private let transcriber = Transcriber()
    private let overlay = WaveformOverlay()
    private let textModelPolicy = LocalTextModelPolicy.shared

    private var activeDictationGeneration: Int?
    /// The dictation whose raw text the HUD strip shows, tied to the press
    /// that owns the HUD so any newer press (dictation or command) drops it.
    private var hudDictationGeneration: (dictation: Int, hud: Int)?
    private var activeDictationTrace: DictationTrace?
    private var incrementalTimer: DispatchWorkItem?
    private lazy var dictationDelivery = DictationDelivery(
        transcribe: { [weak self] request in
            guard let self else { throw CancellationError() }
            return try await self.transcriber.transcribe(request)
        },
        cleanup: { [weak self] request in
            guard let self else {
                return TranscriptCleanupResult(text: request.text, succeeded: false)
            }
            do {
                return try await self.cleanTranscriptResult(
                    request.text,
                    ollamaModel: request.context.ollamaModel,
                    profile: request.context.styleProfile,
                    customPrompt: request.context.customStylePrompt
                )
            } catch is CancellationError {
                return TranscriptCleanupResult(text: request.text, succeeded: false)
            } catch {
                DiagLog.log("local text cleanup failed (%@); using raw transcript",
                      error.localizedDescription)
                return TranscriptCleanupResult(text: request.text, succeeded: false)
            }
        },
        inject: { [weak self] text, target, dictation, ready, completion in
            guard let self else { completion(); ready(); return }
            self.injectCompletedText(text, target: target, dictation: dictation, ready: ready, completion: completion)
        },
        recordStyledTranscript: { [weak self] text, profile in
            self?.rememberTranscript(text, styleProfile: profile)
        },
        onOutcome: { [weak self] outcome, release in
            self?.handleDictationOutcome(outcome, release: release)
        },
        onPartialTranscript: { [weak self] generation, text in
            guard let self, Settings.liveTranscript,
                  let owner = self.hudDictationGeneration,
                  owner.dictation == generation, owner.hud == self.recordingGeneration else { return }
            self.overlay.showTranscript(text)
        },
        onCancelled: { [weak self] release in self?.dismissHud(release.hudGeneration) },
        onCommandCancelled: { [weak self] sequence in self?.cancelCommand(sequence) },
        onProcessingCountChange: { [weak self] count in self?.processingCountDidChange(count) }
    )

    private var state: State = .loadingModel {
        didSet {
            // Failure banners self-clear after 3s; keep the last one
            // reachable in the menu until a dictation succeeds again.
            if case .failed(let issue) = state { lastError = issue }
            refreshStatusUI()
        }
    }
    private var lastError: UserFacingIssue? {
        didSet { settingsModel?.lastIssue = lastError }
    }
    private var lastErrorMenuItem: NSMenuItem!

    /// What to show when nothing is recording and no failure banner is up.
    /// Never claims "Ready" while a model (re)load is in flight — the hotkey
    /// gates on `modelLoaded` and would just look dead.
    private var restingState: State {
        if !modelLoaded { return .loadingModel }
        return processingCount > 0 ? .processing : .idle
    }
    private var hotkeyActive = false
    private var isHandsFreeLocked = false
    private var recordingIsPrivate = false
    private var modelLoaded = false
    private var lastLatencyMs: Int?

    // Recording and transcription are tracked separately from the UI `state`
    // so a new dictation can start while a previous one is still processing —
    // gating presses on `state == .idle` made the hotkey feel dead.
    private var isRecording = false
    private var processingCount = 0
    private var pendingAudioHandoffs = 0
    // Lets a stale async start-failure from an abandoned recording be
    // distinguished from the one currently in flight.
    private var recordingGeneration = 0
    // Same idea for model loads: switching models twice quickly must not
    // let the slower (older) load win after the newer one finished.
    private var modelLoadGeneration = 0
    private var modelRetryDelay: TimeInterval = 5
    private var modelPreparationStartedAt: UInt64?
    private var modelPreparationTimer: Timer?

    private func beginModelPreparation() {
        modelPreparationTimer?.invalidate()
        modelPreparationStartedAt = DispatchTime.now().uptimeNanoseconds
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, case .loadingModel = self.state else { return }
                self.refreshStatusUI()
            }
        }
        // Keep elapsed time updating while the status menu is open.
        RunLoop.main.add(timer, forMode: .common)
        modelPreparationTimer = timer
    }

    private func endModelPreparation() {
        modelPreparationTimer?.invalidate()
        modelPreparationTimer = nil
        modelPreparationStartedAt = nil
    }

    // MARK: - Lifecycle

    static func terminationReply(
        isRecording: Bool, pendingAudioHandoffs: Int, deliveryIsBusy: Bool
    ) -> NSApplication.TerminateReply {
        isRecording || pendingAudioHandoffs > 0 || deliveryIsBusy
            ? .terminateCancel : .terminateNow
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let reply = Self.terminationReply(
            isRecording: isRecording, pendingAudioHandoffs: pendingAudioHandoffs,
            deliveryIsBusy: dictationDelivery.isBusy
        )
        if reply == .terminateCancel {
            DiagLog.log("quit refused: dictation is still active")
            lastError = UserFacingIssue(
                summary: "Finish dictation before quitting",
                details: "Wait for recording, processing, and clipboard restoration to finish, then quit again."
            )
            refreshStatusUI()
        }
        if reply == .terminateNow {
            audioFileTranscriptionController?.cancel()
            DictationDiagnosticStore.shared.flush()
            PersonalVoiceStore.shared.flush()
        }
        return reply
    }

    func application(_ sender: NSApplication, open urls: [URL]) {
        guard modelLoaded,
              let url = AudioFileTranscriber.firstSupportedAudioURL(in: urls) else {
            return
        }
        audioFilePanelController?.showAndTranscribe(url: url)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Attempt timing recovery first. Retained-audio expiry starts even if recovery fails.
        DiagLog.startSession { DictationDiagnosticStore.shared.startMaintenance() }
        buildSettings()
        settingsModel.pruneHistory()
        buildAudioFileTranscription()
        buildStatusItem()
        if NSClassFromString("XCTestCase") == nil {
            let hasMicrophonePermission = OnboardingModel.currentMicrophoneStatus() == .authorized
            let hasAccessibilityPermission = OnboardingModel.isAccessibilityGranted()
            let loginItemWasSetUp = Settings.loginItemSetupDone
            if OnboardingLaunchPolicy.shouldMarkCompletedSilently(
                onboardingCompleted: Settings.onboardingCompleted,
                loginItemSetupDone: loginItemWasSetUp,
                hasMicrophonePermission: hasMicrophonePermission,
                hasAccessibilityPermission: hasAccessibilityPermission
            ) {
                Settings.onboardingCompleted = true
            }
            if OnboardingLaunchPolicy.shouldPresentOnLaunch(
                onboardingCompleted: Settings.onboardingCompleted,
                loginItemSetupDone: loginItemWasSetUp,
                hasMicrophonePermission: hasMicrophonePermission,
                hasAccessibilityPermission: hasAccessibilityPermission
            ) {
                openOnboarding()
            } else {
                requestPermissions()
            }
        }
        loadModel()
        startHotkey()
        // Command mode's hotkey gate needs Ollama reachability even when
        // cleanup is off, so the probe runs for either feature.
        if anyCleanupEnabled || Settings.commandModeEnabled {
            probeOllama()
        }
        Task {
            await transcriber.setVocabulary(Settings.effectiveVocabulary)
            await transcriber.setLanguage(Settings.speechLanguage)
        }
        // Called on the audio thread; overlay.push hops to main internally.
        let overlay = self.overlay
        recorder.onLevel = { level in overlay.push(level: level) }
        recorder.onSpectrum = { bands in overlay.push(spectrum: bands) }
        recorder.needsSpectrum = { overlay.needsSpectrum() }
        // The capture-live cue is passed to recorder.start per press, so it
        // carries that recording's generation and is installed on the
        // recorder's own queues — recording A's audio can't fire B's cue.
        recorder.deviceUID = Settings.inputDeviceUID
        recorder.keepWarm = Settings.keepMicWarm
        // Hot-plug: when the default input or the device list changes, an
        // idle warm session moves to whatever the next dictation would use,
        // instead of sitting on the stale device until the next press.
        AudioDevices.observeDeviceChanges { [weak self] in
            self?.recorder.reconcileRoute()
        }
        observeSystemTransitions()
        registerLoginItemOnce()
        updates.start()
    }

    /// Compose typed live effects once for both settings-window and menu changes.
    private func buildSettings() {
        let loginAgent = Self.loginAgent
        let application = SettingsApplication(
            defaults: .standard,
            supportedWhisperModels: Settings.whisperModels.map(\.name),
            defaultWhisperModel: Settings.defaultWhisperModel,
            effects: .init(
                applyHotkey: { [weak self] key in
                    self?.hotkey.key = key
                    self?.onboardingController?.updateHotkeyLabel(key.label)
                    self?.refreshStatusUI()
                },
                reloadWhisperModel: { [weak self] model in
                    self?.onboardingController?.syncModelSelection(model)
                    self?.loadModel(model)
                },
                selectMicrophone: { [weak self] uid in self?.recorder.selectDevice(uid) },
                applyAutomaticUpdates: { [weak self] enabled in self?.updates.applyAutomaticPreference(enabled) },
                applyCommandHotkey: { [weak self] key in
                    if Settings.commandModeEnabled { self?.probeOllama() }
                    self?.startCommandHotkey(key)
                },
                applyKeepMicWarm: { [weak self] enabled in
                    self?.recorder.keepWarm = enabled
                    if !enabled { self?.recorder.releaseWarmSession() }
                },
                applyCleanupEnabled: { [weak self] enabled in
                    guard let self, enabled else { return }
                    self.probeOllama()
                    let model = Settings.ollamaModel
                    Task { await self.textModelPolicy.prewarm(model: model) }
                },
                applyCommandModeEnabled: { [weak self] enabled in
                    if enabled { self?.probeOllama() }
                    self?.startCommandHotkey()
                },
                applyTheme: { [weak self] _ in
                    guard let self else { return }
                    if !self.isRecording { self.overlay.preview() }
                },
                applySoundCues: { _ in },
                refreshDecoderVocabulary: { [weak self] terms in
                    guard let transcriber = self?.transcriber else { return }
                    Task { await transcriber.setVocabulary(terms) }
                },
                applyHandsFreeDoubleTap: { [weak self] enabled in
                    self?.hotkey.handsFreeEnabled = enabled
                    self?.refreshStatusUI()
                },
                applySpeechLanguage: { [weak self] language in
                    guard let transcriber = self?.transcriber else { return }
                    Task { await transcriber.setLanguage(language) }
                }
            ),
            loginItem: .init(
                isEnabled: { !AppIdentity.current.isLocal && loginAgent.status == .enabled },
                setEnabled: { enabled in
                    guard !AppIdentity.current.isLocal else { return }
                    if enabled { try loginAgent.register() }
                    else { try loginAgent.unregister() }
                }
            )
        )
        settingsModel = SettingsModel(
            settingsApplication: application,
            onRepolish: { [weak self] dictation in
                guard let self else {
                    return .unavailable(
                        original: dictation.text,
                        issue: UserFacingIssue(
                            summary: RepolishLastDictation.unavailableSummary,
                            details: RepolishLastDictation.unavailableDetails
                        )
                    )
                }
                return await self.repolish(dictation: dictation, presentErrorAlert: false)
            }
        )
        settingsController = SettingsPanelController(model: settingsModel)
    }

    private func buildAudioFileTranscription() {
        let controller = AudioFileTranscriptionController(
            transcribeFile: { [weak self] path in
                guard let self else { throw CancellationError() }
                let lifetime = TranscriptionLifetime()
                return try await withTaskCancellationHandler {
                    try await Task {
                        try await self.transcriber.transcribe(file: path, lifetime: lifetime)
                    }.value
                } onCancel: {
                    lifetime.invalidate()
                }
            },
            cleanup: { [weak self] text, model, profile in
                guard let self else {
                    return TranscriptCleanupResult(text: text, succeeded: false)
                }
                let result = try await self.textModelPolicy.cleanup(
                    text,
                    model: model,
                    profile: profile
                )
                self.mirrorOllamaReachability()
                return result
            }
        )
        audioFileTranscriptionController = controller
        audioFilePanelController = AudioFileTranscriptionPanelController(controller: controller)
    }

    /// Sleep or a fast-user-switch mid-hold means the key release will never
    /// arrive: without this, the mic keeps recording after wake and the next
    /// press is swallowed by stale hold state.
    private func observeSystemTransitions() {
        NotificationCenter.default.addObserver(forName: .NSCalendarDayChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.settingsModel?.pruneHistory() }
        }
        let center = NSWorkspace.shared.notificationCenter
        let events: [(Notification.Name, String)] = [
            (NSWorkspace.willSleepNotification, "sleep"),
            (NSWorkspace.sessionDidResignActiveNotification, "session switch"),
        ]
        for (name, label) in events {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.abortRecording(reason: label) }
            }
        }
    }

    /// Ends an in-flight recording *without* transcribing it — pasting the
    /// result minutes later at wake, into whatever happens to have focus,
    /// would be worse than losing a dictation the user watched get cut off.
    private func abortRecording(reason: String) {
        discardActiveRecording(reason: reason)
        // Sleep must not carry an open mic through the nap. Release any
        // warm session too (queued after stop, so it sees the idle state).
        recorder.releaseWarmSession()
    }

    /// Drops the held recording without transcribing it. Shared by
    /// `abortRecording` (sleep, user switch) and the Escape key. Escape
    /// passes `interruptInference: false` so Transcriber gives running inference
    /// a grace period. A normal completion keeps the model warm.
    private func discardActiveRecording(reason: String, interruptInference: Bool = true) {
        hotkey.cancelHold()
        commandHotkey.cancelHold()
        recordingIsCommand = false
        recordingCommandTarget = nil
        cancelKey.deactivate()
        if isRecording {
            DiagLog.log("%@ while recording — discarding the recording", reason)
            isRecording = false
            recordingGeneration += 1
            cancelActiveDictationSession(interruptInference: interruptInference)
            overlay.hide()
            DictationTrace.$current.withValue(activeDictationTrace) { recorder.stop { _ in } }
            activeDictationTrace = nil
            state = restingState
        }
    }

    /// Login is handled by a LaunchAgent rather than a plain login item so
    /// launchd relaunches the app after a crash (KeepAlive on unsuccessful
    /// exit); a menu-bar Quit exits cleanly and stays quit.
    private static let loginAgent = SMAppService.agent(plistName: "app.talix.localflow.plist")

    /// Registers the app to start at login the first time it runs; the
    /// "Start at Login" menu toggle rules after that. Retries next launch
    /// if registration fails.
    private func registerLoginItemOnce() {
        guard !AppIdentity.current.isLocal else { return }
        // v1 registered as a plain login item, which macOS never relaunches
        // after a crash — migrate to the LaunchAgent once.
        if SMAppService.mainApp.status == .enabled {
            try? SMAppService.mainApp.unregister()
            Settings.loginItemSetupDone = false
        }
        guard !Settings.loginItemSetupDone else { return }
        do {
            try Self.loginAgent.register()
            Settings.loginItemSetupDone = true
            DiagLog.log("registered login agent (relaunches after a crash)")
        } catch {
            DiagLog.log("login agent registration failed: %@", error.localizedDescription)
        }
    }

    // MARK: - Permissions (the #1 friction point — surface issues clearly)

    private func requestPermissions() {
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            if !granted {
                DiagLog.log("microphone access denied — grant it in System Settings → Privacy & Security → Microphone")
            }
        }
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(options) {
            DiagLog.log("Accessibility not yet granted — hotkey and paste need it (System Settings → Privacy & Security → Accessibility)")
        }
    }

    private func startHotkey() {
        hotkey.key = Settings.hotkey
        hotkey.handsFreeEnabled = Settings.handsFreeDoubleTap
        hotkey.onPress = { [weak self] in self?.hotkeyPressed() }
        hotkey.onRelease = { [weak self] in self?.hotkeyReleased() }
        hotkey.onLockChanged = { [weak self] locked in self?.hotkeyLockChanged(locked) }
        hotkey.onTapDied = { [weak self] in self?.hotkeyTapDied() }
        cancelKey.onCancel = { [weak self] in self?.cancelFromKeyboard() }
        attemptHotkeyStart()
        startCommandHotkey()
    }

    /// Command mode runs a second, independent tap so its key is watched
    /// exactly like the dictation key. Silently absent when command mode is
    /// off, the keys collide, or no backend (Apple Intelligence or a
    /// reachable Ollama server) can serve it.
    private func startCommandHotkey(_ key: HotkeyManager.Key = Settings.commandHotkey) {
        guard Settings.commandModeActive else {
            if commandHotkeyActive {
                commandHotkey.stop()
                commandHotkeyActive = false
            }
            return
        }
        commandHotkey.key = key
        commandHotkey.onPress = { [weak self] in self?.commandKeyPressed() }
        commandHotkey.onRelease = { [weak self] in self?.commandKeyReleased() }
        commandHotkey.onTapDied = { [weak self] in
            guard let self else { return }
            if self.recordingIsCommand { self.commandKeyReleased() }
            self.commandHotkeyActive = false
            self.startCommandHotkey()
        }
        commandHotkey.start { [weak self] verified in
            guard let self else { return }
            self.commandHotkeyActive = verified
            DiagLog.log("command-mode tap %@ (%@)",
                  verified ? "active" : "unavailable", self.commandHotkey.key.label)
        }
    }

    /// The watchdog found the tap dead. A release can't arrive through a
    /// dead tap, so end any recording in progress, then rebuild the tap.
    private func hotkeyTapDied() {
        DiagLog.log("hotkey tap stopped delivering events — rebuilding it")
        hotkey.cancelHold()
        if isRecording { hotkeyReleased() }
        hotkeyActive = false
        attemptHotkeyStart()
    }

    /// The tap can't be created — or can be created but receives nothing —
    /// until Accessibility is (re-)granted. Keep retrying so the grant
    /// takes effect without a relaunch.
    private func attemptHotkeyStart() {
        hotkey.start { [weak self] verified in
            guard let self else { return }
            if verified {
                self.hotkeyActive = true
                DiagLog.log("hotkey tap active (%@)", self.hotkey.key.label)
                self.recomputeReadyState()
            } else {
                self.hotkeyActive = false
                self.state = .failed(UserFacingIssue(
                    summary: "Dictation shortcut unavailable",
                    details: "Remove and re-add Flo in Accessibility settings. Flo will keep retrying."
                ))
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    self.attemptHotkeyStart()
                }
            }
        }
    }

    private func loadModel(_ model: String = Settings.whisperModel) {
        modelLoadGeneration += 1
        let generation = modelLoadGeneration
        beginModelPreparation()
        updateModelReadiness(.loading)
        // A model switch mid-recording must not repaint the recording UI.
        if !isRecording { state = .loadingModel }
        let cleanupModel = Settings.ollamaModel
        let shouldPrewarmCleanup = anyCleanupEnabled
        let hadLoadedModel = modelLoaded
        Task {
            do {
                let startedAt = Date()
                DiagLog.log("model %@ load started", model)
                try await StartupModelSequence.run(
                    loadWhisper: {
                        // Only gate the hotkey when nothing can transcribe.
                        // During a switch or retry the previous model serves
                        // while this attempt runs.
                        if !(await self.transcriber.isLoaded) {
                            guard generation == self.modelLoadGeneration else {
                                throw CancellationError()
                            }
                            self.modelLoaded = false
                        }
                        try await self.transcriber.load(model: model)
                    },
                    onWhisperLoaded: {
                        guard generation == self.modelLoadGeneration else { return }
                        DiagLog.log(
                            "model %@ loaded — ready (%.0fms)",
                            model,
                            Date().timeIntervalSince(startedAt) * 1_000
                        )
                        self.modelRetryDelay = 5
                        self.modelLoaded = true
                        self.endModelPreparation()
                        self.updateModelReadiness(.ready)
                        self.recomputeReadyState()
                        self.refreshStatusUI()
                    },
                    prewarmCleanup: {
                        guard shouldPrewarmCleanup else { return }
                        await self.textModelPolicy.prewarm(model: cleanupModel)
                    },
                    onTimeout: {
                        DiagLog.log(
                            "model %@ load stalled for 300s; cancelling attempt and retrying",
                            model
                        )
                    }
                )
                guard generation == modelLoadGeneration else { return } // superseded
            } catch {
                guard generation == modelLoadGeneration else { return }
                endModelPreparation()
                DiagLog.log("model load failed: %@", error.localizedDescription)
                // A failed *switch* leaves the previous model loaded and
                // serving — keep dictation alive on it while retries run.
                if hadLoadedModel {
                    // No recomputeReadyState() here — it would flip straight
                    // back to .idle and the banner would never appear.
                    modelLoaded = true
                    updateModelReadiness(.failed("Couldn't load \(model): \(error.localizedDescription)"))
                    state = .failed(UserFacingIssue(
                        summary: "Couldn't switch speech model",
                        details: "Couldn't load \(model): \(error.localizedDescription) "
                            + "The previous model is still active, and Flo will retry."
                    ))
                } else {
                    updateModelReadiness(.failed(error.localizedDescription))
                    state = .failed(UserFacingIssue(
                        summary: "Couldn't load speech model",
                        details: "\(error.localizedDescription) Flo will retry."
                    ))
                }
                scheduleModelRetry(generation: generation)
            }
        }
    }

    /// A model load failure is usually transient (launch-at-boot racing
    /// Wi-Fi, a Hugging Face hiccup) — retry with backoff instead of leaving
    /// dictation dead until a relaunch.
    private func scheduleModelRetry(generation: Int) {
        let delay = modelRetryDelay
        modelRetryDelay = min(modelRetryDelay * 2, 60)
        DiagLog.log("retrying model load in %.0fs", delay)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, generation == self.modelLoadGeneration else { return }
            self.loadModel()
        }
    }

    /// Moves to .idle once both the hotkey tap and the model are ready.
    /// Only transitions out of startup states — never interrupts an active
    /// recording or processing run.
    private func recomputeReadyState() {
        guard hotkeyActive, modelLoaded else { return }
        switch state {
        case .loadingModel, .failed:
            // restingState, not .idle: transcriptions may still be in
            // flight after a model switch finished loading.
            state = isRecording ? .recording : restingState
        case .idle, .recording, .processing:
            break
        }
    }

    private func probeOllama() {
        Task {
            settingsModel?.ollamaReachable = await textModelPolicy.probeOllama()
            // Reachability feeds Settings.commandModeActive, and the command
            // tap may have been skipped (or left running) on stale state.
            startCommandHotkey()
        }
    }

    private func mirrorOllamaReachability() {
        let reachable: Bool
        switch textModelPolicy.ollamaReachability {
        case .unknown:
            return
        case .reachable:
            reachable = true
        case .unreachable:
            reachable = false
        }

        guard settingsModel?.ollamaReachable != reachable else { return }
        settingsModel?.ollamaReachable = reachable
        if !textModelPolicy.isAppleAvailable {
            startCommandHotkey()
        }
    }

    // MARK: - Push-to-talk pipeline

    private func hotkeyPressed() {
        // Gate only on the model and an active recording — never on the UI
        // state. Pressing while a previous dictation is still transcribing
        // (or after a transient mic error) must start a new recording.
        guard modelLoaded, !isRecording else {
            // The model recompiles for minutes after every binary change —
            // a press during that window must never be silently swallowed.
            if !modelLoaded {
                DiagLog.log("hotkey press refused: model is not loaded")
                playCue("Basso")
            }
            return
        }
        let trace = DictationTrace(start: hotkey.callbackUptimeNs)
        activeDictationTrace = trace
        trace.record(.hotkeyPressed, at: hotkey.callbackUptimeNs, fields: [
            .keepMicWarm: Settings.keepMicWarm ? 1 : 0
        ], model: Settings.whisperModel)
        let app = TextInjector.frontmostDictationApp
        let target = TextInjector.DictationTarget(processID: app?.processIdentifier, isPrivate: hotkey.callbackShiftHeld)
        let resolvedStyle = resolveCurrentAppStyle(bundleID: app?.bundleIdentifier)
        if resolvedStyle.cleanupEnabled {
            let model = Settings.ollamaModel
            let profile = resolvedStyle.styleProfile
            let customPrompt = resolvedStyle.customPrompt
            Task {
                await DictationTrace.$current.withValue(trace) {
                    await textModelPolicy.prewarm(model: model, profile: profile, customPrompt: customPrompt)
                }
            }
        }
        guard checkMicrophoneAuthorization(trace: trace) else { return }
        isRecording = true
        recordingGeneration += 1
        let generation = recordingGeneration
        let recordingID = UUID()
        recordingIsPrivate = target.isPrivate
        beginDictationSession(recordingID: recordingID, resolvedStyle: resolvedStyle, target: target)
        // Enqueue hardware startup before doing menu/HUD work on the main
        // thread. A warm microphone can now begin delivering immediately
        // while the visual state is updated in parallel. The "speak now"
        // cue fires on the first sustained audio, not on engine start, and
        // only for THIS recording's generation.
        enqueueRecorderStart(
            recordingID: recordingID,
            generation: generation,
            dictationGeneration: activeDictationGeneration,
            trace: trace,
            retainNativeAudio: !target.isPrivate && AppIdentity.current.isLocal && Settings.savePersonalVoice
        )
        activateRecordingUI(generation: generation)
    }

    private func checkMicrophoneAuthorization(trace: DictationTrace?) -> Bool {
        // A denied mic yields an engine that happily records silence —
        // every dictation would "succeed" with nothing to show. Fail loudly.
        let micAuth = AVCaptureDevice.authorizationStatus(for: .audio)
        guard micAuth != .denied, micAuth != .restricted else {
            trace?.record(.captureFailed)
            activeDictationTrace = nil
            // This early-out was silent in the logs once — presses that
            // "did nothing" with no trace. Never again.
            DiagLog.log("hotkey press refused: microphone authorization is %d", micAuth.rawValue)
            playCue("Basso")
            state = .failed(UserFacingIssue(
                summary: "Microphone access needed",
                details: "Enable Flo in System Settings > Privacy & Security > Microphone."
            ))
            scheduleFailureRecovery()
            return false
        }
        return true
    }

    private func enqueueRecorderStart(
        recordingID: UUID,
        generation: Int,
        dictationGeneration: Int?,
        trace: DictationTrace?,
        retainNativeAudio: Bool
    ) {
        recorder.start(recordingID: recordingID, trace: trace, retainNativeAudio: retainNativeAudio, onCaptureLive: { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.isRecording, generation == self.recordingGeneration,
                      self.recorder.isCaptureActive(recordingID: recordingID) else { return }
                self.overlay.captureLive()
                self.playCue("Pop")
            }
        }, onRuntimeFailure: { [weak self] failure in
            guard failure.recordingID == recordingID else { return }
            DispatchQueue.main.async {
                self?.failRecordingCapture(failure.error, generation: generation,
                                           dictationGeneration: dictationGeneration,
                                           summary: "Microphone stopped")
            }
        }) { [weak self] error in
            guard let self else { return }
            if let error {
                self.failRecordingCapture(error, generation: generation,
                                          dictationGeneration: dictationGeneration,
                                          summary: "Couldn't start the microphone")
                return
            }
            guard generation == self.recordingGeneration else { return }
            // Success cue is handled by onCaptureLive — the first actual
            // audio buffer — not by engine start, which can precede flowing
            // audio by over a second on Bluetooth mics.
        }
    }

    private func activateRecordingUI(generation: Int) {
        state = .recording
        overlay.show()
        cancelKey.activate()
        // Backstop against a hold that never ends (stuck key, pocket
        // dictation): cap the recording rather than run an open mic.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.maxRecordingSeconds) { [weak self] in
            guard let self, self.isRecording, generation == self.recordingGeneration else { return }
            DiagLog.log("recording reached the %.0fs cap — stopping", Self.maxRecordingSeconds)
            self.hotkey.cancelHold()
            self.commandHotkey.cancelHold()
            self.hotkeyReleased()
        }
    }

    private func hotkeyLockChanged(_ locked: Bool) {
        let effectiveLocked = locked && isRecording && !recordingIsCommand
        if locked && !effectiveLocked {
            hotkey.cancelHold()
        }
        guard isHandsFreeLocked != effectiveLocked else { return }
        isHandsFreeLocked = effectiveLocked
        if effectiveLocked,
           let lastError,
           lastError.summary == "Didn't hear any speech",
           Date().timeIntervalSince(lastError.at) < 1.0 {
            self.lastError = nil
        }
        refreshStatusUI()
    }

    private func failRecordingCapture(
        _ error: Error, generation: Int, dictationGeneration: Int?, summary: String
    ) {
        guard generation == recordingGeneration else { return }
        hotkey.cancelHold()
        commandHotkey.cancelHold()
        handleCaptureFailure(error, generation: generation,
                             dictationGeneration: dictationGeneration, summary: summary)
    }

    /// Both startup and terminal stream failures consume the press's UI
    /// generation once, including failure racing a queued release handoff.
    /// Recorder state is invalidated; hardware teardown may still be pending.
    /// No unscoped stop may reach a newer hold.
    private func handleCaptureFailure(
        _ error: Error, generation: Int, dictationGeneration: Int?, summary: String
    ) {
        guard generation == recordingGeneration else { return }
        recordingGeneration += 1
        isRecording = false
        recordingIsCommand = false
        recordingCommandTarget = nil
        activeDictationTrace = nil
        // Reject the failed hold's results while healthy inference finishes
        // warm. Transcriber owns R1's bounded grace for abandoned requests.
        if activeDictationGeneration == dictationGeneration {
            cancelActiveDictationSession(interruptInference: false)
        } else if let dictationGeneration {
            dictationDelivery.cancel(generation: dictationGeneration, interruptInference: false)
        }
        hudDictationGeneration = nil
        releasedDictation = nil
        overlay.hide()
        cancelKey.deactivate()
        playCue("Basso")
        state = .failed(UserFacingIssue(summary: summary, details: error.localizedDescription))
        scheduleFailureRecovery()
    }

    private static let maxRecordingSeconds: TimeInterval = 300

    private var anyCleanupEnabled: Bool {
        Settings.cleanupEnabled || Settings.appDictationRules.contains { $0.cleanupMode == .polished }
    }

    private func resolveCurrentAppStyle(bundleID: String? = NSWorkspace.shared.frontmostApplication?.bundleIdentifier) -> ResolvedDictationStyle {
        AppDictationRule.resolve(
            forBundleID: bundleID,
            defaultCleanup: Settings.cleanupEnabled,
            defaultLiteralFormatting: Settings.literalFormatting,
            rules: Settings.appDictationRules
        )
    }

    private func captureDictationContext(
        resolvedStyle: ResolvedDictationStyle? = nil
    ) -> DictationSessionContext {
        let style = resolvedStyle ?? resolveCurrentAppStyle()
        return DictationSessionContext(
            cleanupEnabled: style.cleanupEnabled,
            styleProfile: style.styleProfile,
            corrections: Settings.corrections,
            snippets: Settings.snippets,
            literalFormatting: style.literalFormatting,
            ollamaModel: Settings.ollamaModel,
            incrementalCadence: .forModel(Settings.whisperModel, liveTranscript: Settings.liveTranscript),
            customStylePrompt: style.customPrompt
        )
    }

    private func diagnosticRecording(context: DictationSessionContext, trace: DictationTrace?) -> DictationDiagnosticStore.Recording? {
        guard Settings.saveDiagnosticRecordings else { return nil }
        return DictationDiagnosticStore.shared.begin(.init(
            traceID: trace?.id ?? UUID(), context: context,
            whisperModel: Settings.whisperModel,
            microphone: Settings.inputDeviceUID ?? "systemDefault",
            vocabulary: Settings.effectiveVocabulary
        ))
    }

    private func personalVoiceRecording(context: DictationSessionContext, trace: DictationTrace?) -> PersonalVoiceStore.Recording? {
        guard AppIdentity.current.isLocal, Settings.savePersonalVoice else { return nil }
        return PersonalVoiceStore.shared.begin(.init(
            traceID: trace?.id ?? UUID(), context: context,
            whisperModel: Settings.whisperModel,
            microphone: Settings.inputDeviceUID ?? "systemDefault",
            vocabulary: Settings.effectiveVocabulary
        ))
    }

    private func beginDictationSession(recordingID: UUID, resolvedStyle: ResolvedDictationStyle,
                                       target: TextInjector.DictationTarget) {
        cancelActiveDictationSession()
        var context = captureDictationContext(resolvedStyle: resolvedStyle)
        if Settings.screenContextBiasing,
           TranscriptionModel.engine(forID: Settings.whisperModel) == .whisper {
            let terms = ScreenContextExtractor.captureTerms(
                existingVocabulary: Settings.effectiveVocabulary
            )
            context.contextVocabulary = terms.joined(separator: ", ")
        }
        let generation = dictationDelivery.begin(.init(
            context: context,
            target: target,
            trace: activeDictationTrace,
            diagnostics: target.isPrivate ? nil : diagnosticRecording(context: context, trace: activeDictationTrace),
            personalVoice: target.isPrivate ? nil : personalVoiceRecording(context: context, trace: activeDictationTrace)
        ))
        activeDictationGeneration = generation
        hudDictationGeneration = (dictation: generation, hud: recordingGeneration)
        let cadence = context.incrementalCadence
        if cadence.hasRecordingSnapshots {
            scheduleIncrementalTick(generation: generation, recordingID: recordingID, cadence: cadence, after: cadence.firstSnapshotSeconds)
        }
    }

    private func scheduleIncrementalTick(generation: Int, recordingID: UUID, cadence: IncrementalCadence, after delay: TimeInterval) {
        let work = DispatchWorkItem { [weak self] in
            self?.runIncrementalTick(generation: generation, recordingID: recordingID, cadence: cadence)
        }
        incrementalTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func runIncrementalTick(generation: Int, recordingID: UUID, cadence: IncrementalCadence) {
        guard activeDictationGeneration == generation, isRecording else { return }
        scheduleIncrementalTick(generation: generation, recordingID: recordingID, cadence: cadence, after: cadence.snapshotSeconds)
        guard let range = dictationDelivery.incrementalSnapshotRange(generation: generation) else {
            activeDictationTrace?.record(.incrementalSkipped, status: .busy)
            return
        }

        recorder.snapshot(range: range) { [weak self] snapshot in
            guard let self,
                  self.activeDictationGeneration == generation,
                  self.isRecording,
                  self.recorder.isCaptureActive(recordingID: recordingID) else { return }
            self.dictationDelivery.processIncrementalSnapshot(
                generation: generation, samples: snapshot.samples, sampleOffset: snapshot.sampleOffset
            )
        }
    }

    private func cancelActiveDictationSession(interruptInference: Bool = true) {
        incrementalTimer?.cancel()
        incrementalTimer = nil
        guard let generation = activeDictationGeneration else { return }
        activeDictationGeneration = nil
        dictationDelivery.cancel(generation: generation, interruptInference: interruptInference)
    }

    // MARK: - Command mode (hold, speak an instruction, edit in place)

    private func commandKeyPressed() {
        guard modelLoaded, !isRecording else { return }
        // Never make synchronous AX calls while an app awaits our promised paste.
        guard !TextInjector.isAwaitingPasteboardRead else {
            reportCommandTargetFailure()
            return
        }
        guard checkMicrophoneAuthorization(trace: nil) else { return }

        // Enqueue audio capture on controlQueue FIRST so CoreAudio hardware
        // spin-up overlaps with synchronous AX selection/target IPC on MainActor.
        recordingGeneration += 1
        let generation = recordingGeneration
        let recordingID = UUID()
        enqueueRecorderStart(
            recordingID: recordingID,
            generation: generation,
            dictationGeneration: nil,
            trace: nil,
            retainNativeAudio: false
        )

        TextInjector.prepareSelectionAccess()
        guard case .success(let target) = TextInjector.captureCommandTarget() else {
            // Invalidate this generation so any callbacks from the enqueued
            // start become no-ops, then stop capture serially on controlQueue.
            recordingGeneration += 1
            recorder.stop { _ in }
            reportCommandTargetFailure()
            return
        }

        activeDictationTrace = nil
        recordingCommandTarget = target
        recordingIsCommand = true
        isRecording = true
        cancelActiveDictationSession()
        let model = Settings.ollamaCommandModel
        Task { await textModelPolicy.prewarm(model: model) }
        activateRecordingUI(generation: generation)
    }

    private func reportCommandTargetFailure() {
        playCue("Basso")
        state = .failed(UserFacingIssue(
            summary: "Couldn't capture the voice edit target",
            details: "Focus an editable text field with a readable selection and cursor range, wait for any pending paste, then try again."
        ))
        scheduleFailureRecovery()
    }

    private func commandKeyReleased() {
        guard recordingIsCommand else { return }
        hotkeyReleased()
    }

    /// Use the keypress snapshot throughout recognition and rewrite. The queue
    /// carries it to TextInjector, which validates it immediately before dispatch.
    private func runCommand(instruction: String, seq: Int, hudGeneration: Int?, target: TextInjector.CommandTarget) {
        guard dictationDelivery.isCommandPending(seq) else { return }
        let task = Task {
            defer { self.mirrorOllamaReachability() }
            do {
                let result = try await CommandMode.run(instruction: instruction, selection: target.selection)
                guard self.dictationDelivery.isCommandPending(seq) else { return }
                guard !result.isEmpty else {
                    self.completeCommand(seq, with: .skip)
                    self.dismissHud(hudGeneration)
                    return
                }
                self.completeCommand(seq, with: .inject(result, target: target))
                self.dismissHud(hudGeneration)
                DiagLog.log("command result queued (selection=%d chars, result=%d chars)",
                            target.selection?.count ?? 0, result.count)
            } catch {
                guard self.dictationDelivery.isCommandPending(seq) else { return }
                self.completeCommand(seq, with: .skip)
                self.dismissHud(hudGeneration)
                self.playCue("Basso")
                self.state = .failed(UserFacingIssue(
                    summary: "Couldn't apply the voice edit",
                    details: error.localizedDescription
                ))
                self.scheduleFailureRecovery()
            }
        }
        commandTasks[seq] = task
    }

    private func hotkeyReleased() {
        let releasedAt = Date()
        guard isRecording else { return }
        let trace = activeDictationTrace
        activeDictationTrace = nil
        trace?.record(.hotkeyReleased, at: hotkey.callbackUptimeNs,
                      status: hotkey.callbackUptimeNs == nil ? .synthetic : nil)
        isRecording = false
        // The HUD stays up as a loading state until this dictation resolves;
        // the generation ties the eventual dismissHud to this dictation so a
        // newer press's HUD is never torn down by a stale completion.
        let generation = recordingGeneration
        // Queue capture stop before updating the HUD. This timestamp and
        // ordering include all release-side work in the latency metric and
        // let sample handoff start as soon as possible.
        // Whether this hold was a command must be latched here, at release:
        // the next press can flip the flag before the stop completion runs.
        let asCommand = recordingIsCommand
        let commandTarget = recordingCommandTarget
        recordingCommandTarget = nil
        recordingIsCommand = false
        let dictationGeneration = asCommand ? nil : activeDictationGeneration
        activeDictationGeneration = nil
        releasedDictation = dictationGeneration.map { (generation: $0, hudGeneration: generation) }
        incrementalTimer?.cancel()
        incrementalTimer = nil
        pendingAudioHandoffs += 1
        DictationTrace.$current.withValue(trace) {
            recorder.stop { [weak self] recording in
                guard let self else { return }
                defer { self.pendingAudioHandoffs -= 1 }
                if recording.startError != nil {
                    if let dictationGeneration {
                        self.dictationDelivery.cancel(generation: dictationGeneration, interruptInference: false)
                    }
                    self.dismissHud(generation)
                    return
                }
                DictationTrace.$current.withValue(trace) {
                    self.process(samples: recording.samples, releasedAt: releasedAt,
                             hudGeneration: generation, asCommand: asCommand, commandTarget: commandTarget,
                             dictationGeneration: dictationGeneration, nativeAudio: recording.nativeAudio)
                }
            }
        }
        overlay.beginProcessing()
    }

    /// Hides the processing HUD for the dictation identified by `generation`
    /// — unless a newer press has taken the panel over (recording/warming
    /// always wins over processing). `nil` means no HUD was attached (menu
    /// retry).
    private func dismissHud(_ generation: Int?) {
        guard let generation, generation == recordingGeneration else { return }
        hudDictationGeneration = nil
        overlay.hide()
        releasedDictation = nil
        cancelKey.deactivate()
    }

    /// Escape: drop the held recording, or the released one if it hasn't
    /// reached the injector yet. Too late once its text is queued to paste.
    private func cancelFromKeyboard() {
        if isRecording {
            discardActiveRecording(reason: "Escape pressed", interruptInference: false)
        } else if let released = releasedDictation {
            dictationDelivery.cancel(generation: released.generation, interruptInference: false)
            // Before the audio handoff there's no pending release, so
            // cancel(generation:) can't fire onCancelled. Hide it here.
            dismissHud(released.hudGeneration)
        } else if let sequence = commandHudGenerations.first(where: { $0.value == recordingGeneration })?.key {
            // Speech abandonment uses Transcriber's grace so a quick finish
            // keeps the model warm. Text-model work can be cancelled immediately.
            if commandSpeechLifetimes[sequence] == nil { commandTasks[sequence]?.cancel() }
            completeCommand(sequence, with: .skip)
            dismissHud(recordingGeneration)
        } else {
            return
        }
        DiagLog.log("dictation cancelled from keyboard")
    }

    private func process(
        samples rawSamples: [Float],
        releasedAt: Date,
        hudGeneration: Int? = nil,
        asCommand: Bool = false,
        commandTarget: TextInjector.CommandTarget? = nil,
        dictationGeneration: Int? = nil,
        nativeAudio: NativeAudioRecording? = nil
    ) {
        if asCommand {
            guard let commandTarget else {
                reportCommandTargetFailure()
                dismissHud(hudGeneration)
                return
            }
            let audio = DictationAudioPreparation(samples: rawSamples)
            guard audio.isAdmitted else {
                reportHeardNothing()
                dismissHud(hudGeneration)
                return
            }
            let seq = dictationDelivery.beginCommand()
            if let hudGeneration { commandHudGenerations[seq] = hudGeneration }
            let context = captureDictationContext()
            let lifetime = TranscriptionLifetime()
            commandSpeechLifetimes[seq] = lifetime
            let task = Task {
                do {
                    let raw: String
                    do {
                        defer {
                            self.commandSpeechLifetimes.removeValue(forKey: seq)
                            // Transcriber detaches its observer before returning.
                            lifetime.invalidate()
                        }
                        raw = try await transcriber.transcribe(
                            samples: audio.samples,
                            lowEnergy: audio.lowEnergy,
                            lifetime: lifetime
                        )
                    }
                    guard self.dictationDelivery.isCommandPending(seq) else { return }
                    guard !raw.isEmpty else {
                        self.completeCommand(seq, with: .skip)
                        self.reportHeardNothing()
                        self.dismissHud(hudGeneration)
                        return
                    }
                    let instruction = TranscriptCorrections.apply(
                        raw,
                        corrections: context.corrections
                    )
                    self.runCommand(instruction: instruction, seq: seq, hudGeneration: hudGeneration, target: commandTarget)
                } catch Transcriber.TranscriberError.noSpeech {
                    guard self.dictationDelivery.isCommandPending(seq) else { return }
                    self.completeCommand(seq, with: .skip)
                    self.reportHeardNothing()
                    self.dismissHud(hudGeneration)
                } catch {
                    guard self.dictationDelivery.isCommandPending(seq) else { return }
                    self.completeCommand(seq, with: .skip)
                    self.dismissHud(hudGeneration)
                    self.playCue("Basso")
                    self.state = .failed(UserFacingIssue(
                        summary: "Couldn't transcribe the command",
                        details: error.localizedDescription
                    ))
                    self.scheduleFailureRecovery()
                }
            }
            commandTasks[seq] = task
            return
        }

        guard let generation = dictationGeneration else { return }
        dictationDelivery.release(generation: generation, samples: rawSamples,
                                  nativeAudio: nativeAudio, releasedAt: releasedAt,
                                  hudGeneration: hudGeneration)
    }

    private func rememberTranscript(_ text: String, styleProfile: AppStyleProfile = .general) {
        let latest = RecentDictation(text: text, styleProfile: styleProfile)
        // Record to the serial history queue before publishing recentDictations
        // so Settings > History search sees the new entry immediately.
        DictationHistory.record(text)
        settingsModel?.recentDictations = [latest] + recentTranscripts.prefix(4)
    }

    private func handleDictationOutcome(_ outcome: DictationSessionOutcome, release: DictationDelivery.Release) {
        if releasedDictation?.hudGeneration == release.hudGeneration { releasedDictation = nil }
        dismissHud(release.hudGeneration)
        switch outcome {
        case .finalTranscript(_, let text):
            let ms = Int(Date().timeIntervalSince(release.releasedAt) * 1000)
            DiagLog.log(
                "release-to-result-delivery %dms (%.1fs audio, cleanup=%@, outputBytes=%d; paste may still be queued)",
                ms, release.duration, release.cleanupEnabled ? "on" : "off", text.utf8.count
            )
        case .emptyTranscript, .failed:
            let message: String
            if case .failed(_, let failure) = outcome {
                message = failure
            } else {
                DiagLog.log("transcription produced no text (%.1fs of audio)", release.duration)
                message = "Speech recognition returned no text."
            }
            playCue("Basso")
            state = .failed(UserFacingIssue(
                summary: "Couldn't transcribe audio",
                details: release.isPrivate
                    ? "\(message) Flo didn't keep this private recording. Please dictate again."
                    : "\(message) The audio was kept in memory. Use Retry Dictation in the menu before quitting."
            ))
            scheduleFailureRecovery()
        case .insufficientVoice:
            if !isRecording {
                reportHeardNothing()
            }
        }
    }

    /// Cleanup is a soft-failure boundary. Returning the original transcript
    /// keeps a local model or server error from losing the dictation.
    private func cleanTranscriptResult(
        _ text: String,
        ollamaModel: String,
        profile: AppStyleProfile,
        customPrompt: String? = nil
    ) async throws -> TranscriptCleanupResult {
        let result = try await textModelPolicy.cleanup(
            text,
            model: ollamaModel,
            profile: profile,
            customPrompt: customPrompt
        )
        mirrorOllamaReachability()
        if !result.succeeded {
            let reachability: String
            switch textModelPolicy.ollamaReachability {
            case .unknown: reachability = "unknown"
            case .reachable: reachability = "reachable"
            case .unreachable: reachability = "unreachable"
            }
            DiagLog.log(
                "local text cleanup returned no usable edit (ollama=%@); using raw transcript",
                reachability
            )
        }
        return result
    }

    private func completeCommand(_ sequence: Int, with outcome: InjectionCoordinator.Outcome) {
        commandSpeechLifetimes.removeValue(forKey: sequence)?.invalidate()
        commandTasks.removeValue(forKey: sequence)
        commandHudGenerations.removeValue(forKey: sequence)
        dictationDelivery.completeCommand(sequence, with: outcome)
    }

    private func cancelCommand(_ sequence: Int) {
        commandSpeechLifetimes.removeValue(forKey: sequence)?.invalidate()
        commandTasks.removeValue(forKey: sequence)?.cancel()
        let hudGeneration = commandHudGenerations.removeValue(forKey: sequence)
        dismissHud(hudGeneration)
        DiagLog.log("command #%d timed out; cancelled", sequence)
        playCue("Basso")
        state = .failed(UserFacingIssue(
            summary: "Voice command timed out",
            details: "The voice edit was cancelled. Try again. If speech recognition stopped responding, switch speech models or restart Flo."
        ))
        scheduleFailureRecovery()
    }

    private func injectCompletedText(_ text: String, target: TextInjector.CommandTarget?,
                                     dictation: TextInjector.DictationTarget?, ready: @escaping () -> Void, completion: @escaping () -> Void) {
        let trace = DictationTrace.current
        // The cue acknowledges dispatch. Clipboard restoration happens later
        // and cannot establish whether the target app inserted the text.
        TextInjector.inject(text, target: target, dictation: dictation, onReadyForNext: ready, onDispatch: { [weak self] in
            if let ms = trace?.millisecondsSinceRelease {
                self?.lastLatencyMs = Int(ms)
            }
            if dictation?.processID == ProcessInfo.processInfo.processIdentifier {
                self?.onboardingController?.noteDictationDelivered(text)
            }
            self?.playCue("Bottle")
        }) { [weak self] result in
            completion()
            guard let self else { return }
            if let issue = result.userFacingIssue {
                DiagLog.log("text delivery warning: %@", issue.summary)
                self.playCue("Basso")
                let isPrivate = dictation?.isPrivate == true
                if isPrivate || result == .appChanged || result == .clipboardUnavailable {
                    let message = isPrivate
                        ? "Check the destination first. Flo won't keep this private dictation. Copying replaces your clipboard."
                        : "The text is in Recent Dictations. Copying replaces your clipboard."
                    let previousApp = NSWorkspace.shared.frontmostApplication
                    let response = PrivateStorage.presentAlert(
                        title: issue.summary, message: message,
                        buttons: [isPrivate ? "Discard" : "Keep Clipboard", "Copy Dictation"]
                    )
                    if response == .alertSecondButtonReturn { SettingsModel.writeToGeneralPasteboard(text) }
                    if NSApp.isActive, let previousApp, !previousApp.isTerminated,
                       previousApp.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                        previousApp.activate()
                    }
                } else {
                    self.state = .failed(issue)
                    self.scheduleFailureRecovery()
                }
            } else {
                self.lastError = nil
            }
        }
    }

    private func processingCountDidChange(_ count: Int) {
        let increased = count > processingCount
        processingCount = count
        guard !isRecording else { return }
        if increased {
            state = .processing
        } else if count == 0 {
            if case .failed = state { return }
            state = restingState
        }
    }

    /// Nothing worth pasting was captured (too short, silence, or an empty
    /// transcript) — one cue/banner path for all of them.
    private func reportHeardNothing() {
        playCue("Basso")
        state = .failed(UserFacingIssue(
            summary: "Didn't hear any speech",
            details: "Check the selected microphone in Settings > Dictation."
        ))
        scheduleFailureRecovery()
    }

    /// Show a failure message briefly, then return to idle. The hotkey no
    /// longer gates on state, but without this the icon stayed ⚠️ forever.
    private func scheduleFailureRecovery() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, case .failed = self.state else { return }
            self.state = self.isRecording ? .recording : self.restingState
        }
    }

    private func playCue(_ name: String) {
        guard Settings.soundCues else { return }
        NSSound(named: name)?.play()
    }

    // MARK: - Menubar UI

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

        let menu = NSMenu()

        statusMenuItem = addMenuItem(to: menu, title: "Loading model…", action: #selector(openSettings))
        statusMenuItem.isEnabled = false

        lastErrorMenuItem = addMenuItem(to: menu, title: "Last Error…", action: #selector(openSettings))
        lastErrorMenuItem.isHidden = true
        menu.addItem(.separator())

        // Safety nets: re-copy past transcripts, retry a failed one.
        recentMenuItem = addSubmenu(to: menu, title: "Recent Dictations")

        retryMenuItem = addMenuItem(to: menu, title: "Retry Dictation", action: #selector(retryFailedDictation))
        retryMenuItem.isHidden = true

        addMenuItem(
            to: menu,
            title: "Fix Last Dictation…",
            action: #selector(fixLastDictation),
            toolTip: "Copy your corrected text, then pick this to teach Flo the fix"
        )
        repolishMenuItem = addMenuItem(
            to: menu,
            title: "Re-polish Last Dictation",
            action: #selector(repolishLastDictation),
            toolTip: "Clean up the last dictation locally and copy the polished text to the clipboard"
        )
        repolishMenuItem.isEnabled = false
        addMenuItem(
            to: menu,
            title: "Dictation History",
            action: #selector(openDictationHistory),
            toolTip: "Daily Markdown log of every dictation, stored on this Mac"
        )
        transcribeAudioMenuItem = addMenuItem(
            to: menu,
            title: "Transcribe Audio File…",
            action: #selector(transcribeAudioFile),
            toolTip: "Transcribe a local audio file on this Mac"
        )
        transcribeAudioMenuItem.isEnabled = modelLoaded
        menu.addItem(.separator())

        // Quick actions: the settings people flip most often, applied through
        // the same SettingsModel entry point as the settings window. Checkmarks
        // and the mic list are refreshed in menuWillOpen.
        hotkeyMenuItem = addSubmenu(to: menu, title: "Shortcut")
        for key in HotkeyManager.Key.allCases {
            addMenuItem(
                to: hotkeyMenuItem.submenu!,
                title: key.label,
                action: #selector(selectHotkey(_:)),
                representedObject: key
            )
        }

        modelMenuItem = addSubmenu(to: menu, title: "Model")
        var previousGroup: String?
        for entry in TranscriptionModel.all {
            if let previousGroup, previousGroup != entry.group { modelMenuItem.submenu!.addItem(.separator()) }
            previousGroup = entry.group
            addMenuItem(
                to: modelMenuItem.submenu!,
                title: entry.label,
                action: #selector(selectWhisperModel(_:)),
                representedObject: entry.id
            )
        }

        // Rebuilt fresh each open so plugging/unplugging a mic is reflected.
        micMenuItem = addSubmenu(to: menu, title: "Microphone")
        menu.addItem(.separator())

        // Everything configurable lives in the settings window.
        addMenuItem(to: menu, title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        addMenuItem(to: menu, title: "Setup Guide…", action: #selector(openOnboarding))

        // Kept in the menu (not just Settings): it's the recovery path the
        // hotkey-failure banner points at.
        addMenuItem(to: menu, title: "Accessibility…", action: #selector(openAccessibilitySettings))
        addMenuItem(
            to: menu,
            title: "Check for Updates…",
            action: #selector(UpdateController.checkForUpdates(_:)),
            target: updates
        )
        addMenuItem(
            to: menu,
            title: "Quit \(AppIdentity.current.name)",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q",
            target: nil
        )

        menu.delegate = self
        statusItem.menu = menu
        refreshStatusUI()
    }

    /// Shows the dot wave in `pose`, animating the talking and thinking
    /// poses. nil stops the animation so an SF Symbol can take over.
    private func setStatusIcon(_ pose: WaveIcon.Pose?) {
        guard pose != statusIconPose else { return }
        statusIconPose = pose
        statusIconFrame = 0
        statusIconTimer?.invalidate()
        statusIconTimer = nil
        guard let pose else { return }
        drawStatusIcon()
        guard pose != .idle else { return }
        let timer = Timer(timeInterval: WaveIcon.frameInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.statusIconFrame += 1
                self.drawStatusIcon()
            }
        }
        // Common modes keep it animating while the menu is open.
        RunLoop.main.add(timer, forMode: .common)
        statusIconTimer = timer
    }

    private func drawStatusIcon() {
        guard let statusIconPose else { return }
        let image = WaveIcon.image(
            statusIconPose,
            frame: statusIconFrame,
            accessibilityDescription: AppIdentity.current.name
        )
        if statusItem.button?.image !== image {
            statusItem.button?.image = image
        }
    }

    private func refreshStatusUI() {
        // nil symbol means the dot wave icon in `pose`.
        var symbol: String?
        var pose = WaveIcon.Pose.idle
        let statusText: String
        statusMenuItem?.toolTip = nil
        statusMenuItem?.isEnabled = false
        switch state {
        case .loadingModel:
            symbol = "hourglass"
            let elapsed = modelPreparationStartedAt.map {
                Double(DispatchTime.now().uptimeNanoseconds - $0) / 1_000_000_000
            } ?? 0
            let status = modelLoaded && modelPreparationStartedAt == nil
                ? MenuStatusText(title: "Speech recognition ready", details: "Enable Accessibility for the dictation hotkey.")
                : MenuStatusText.loadingModel(identifier: Settings.whisperModel, elapsedSeconds: elapsed)
            statusText = status.title
            statusMenuItem?.toolTip = status.details
        case .idle:
            if isRepolishing {
                pose = .thinking
                statusText = "Polishing last dictation…"
                statusMenuItem?.toolTip = "Cleaning up the dictation locally"
            } else if let repolishStatusNotice {
                symbol = "checkmark.circle"
                statusText = repolishStatusNotice
                statusMenuItem?.toolTip = "Paste with ⌘V to use the polished text"
            } else {
                var text = "Ready"
                if let ms = lastLatencyMs { text += " · \(ms)ms" }
                statusText = text
                statusMenuItem?.toolTip = hotkey.handsFreeEnabled
                    ? "Hold \(hotkey.key.label) to dictate, or double-tap for hands-free"
                    : "Hold \(hotkey.key.label) to dictate"
            }
        case .recording:
            pose = .talking
            if recordingIsPrivate && !recordingIsCommand {
                symbol = "lock.fill"
                statusText = isHandsFreeLocked ? "Private recording (hands-free)…" : "Private recording…"
                statusMenuItem?.toolTip = "This dictation won't appear in History or Recent Dictations."
            } else if isHandsFreeLocked {
                statusText = "Recording (hands-free)…"
                statusMenuItem?.toolTip = "Tap \(hotkey.key.label) to finish, or press Escape to cancel"
            } else {
                statusText = "Recording…"
                statusMenuItem?.toolTip = "Release \(hotkey.key.label) to transcribe"
            }
        case .processing:
            pose = .thinking
            statusText = "Transcribing…"
        case .failed(let issue):
            symbol = "exclamationmark.triangle"
            statusText = issue.menuSummary
            statusMenuItem?.toolTip = issue.details
            statusMenuItem?.isEnabled = true
        }
        if let symbol {
            setStatusIcon(nil)
            statusItem.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: AppIdentity.current.name)
        } else {
            setStatusIcon(pose)
        }
        statusItem.button?.toolTip = AppIdentity.current.name
        statusMenuItem?.title = statusText
        if let lastError {
            lastErrorMenuItem?.title = "Last Error…"
            lastErrorMenuItem?.toolTip = lastError.details
            if case .failed = state {
                lastErrorMenuItem?.isHidden = true
            } else {
                lastErrorMenuItem?.isHidden = false
            }
        } else {
            lastErrorMenuItem?.toolTip = nil
            lastErrorMenuItem?.isHidden = true
        }
        transcribeAudioMenuItem?.isEnabled = modelLoaded
        transcribeAudioMenuItem?.toolTip = modelLoaded
            ? "Transcribe a local audio file on this Mac"
            : "Available once the speech model finishes loading"
    }

    // MARK: - Menu actions

    @objc private func openSettings() {
        settingsController.show()
    }

    @objc private func openOnboarding() {
        makeOnboardingController().show()
    }

    private func makeOnboardingController() -> OnboardingWindowController {
        if let existing = onboardingController {
            existing.syncModelSelection(settingsModel.whisperModel)
            existing.updateModelStatus(modelReadiness)
            existing.updateHotkeyLabel(settingsModel.hotkey.label)
            return existing
        }
        let controller = OnboardingWindowController(
            selectedModelID: settingsModel.whisperModel,
            modelStatus: modelReadiness,
            hotkeyLabel: settingsModel.hotkey.label,
            onSelectModel: { [weak self] modelID in
                guard let self else { return }
                self.settingsModel.apply(.whisperModel(modelID))
                self.onboardingController?.syncModelSelection(self.settingsModel.whisperModel)
            },
            onComplete: {
                Settings.onboardingCompleted = true
            }
        )
        onboardingController = controller
        return controller
    }

    private func updateModelReadiness(_ readiness: ModelReadiness) {
        modelReadiness = readiness
        onboardingController?.updateModelStatus(readiness)
    }

    @objc private func retryFailedDictation() {
        guard !retryingDictations, modelPreparationStartedAt == nil else { return }
        let target = TextInjector.DictationTarget(processID: TextInjector.frontmostDictationApp?.processIdentifier)
        retryingDictations = true
        Task {
            defer { retryingDictations = false }
            if !(await transcriber.isLoaded) {
                modelLoadGeneration += 1
                let generation = modelLoadGeneration
                let model = Settings.whisperModel
                modelLoaded = false
                beginModelPreparation()
                updateModelReadiness(.loading)
                state = .loadingModel
                do {
                    try await StartupModelSequence.run(
                        loadWhisper: { try await self.transcriber.load(model: model) },
                        prewarmCleanup: {}
                    )
                    let loaded = await transcriber.isLoaded
                    guard generation == modelLoadGeneration else { return }
                    guard loaded else { throw Transcriber.TranscriberError.notLoaded }
                    modelLoaded = true
                    endModelPreparation()
                    updateModelReadiness(.ready)
                    recomputeReadyState()
                } catch {
                    guard generation == modelLoadGeneration else { return }
                    endModelPreparation()
                    updateModelReadiness(.failed(error.localizedDescription))
                    state = .failed(UserFacingIssue(
                        summary: "Couldn't retry dictation",
                        details: "\(error.localizedDescription) The audio is still kept in memory. Try Retry Dictation again before quitting."
                    ))
                    return
                }
            }
            dictationDelivery.retryFailedDictations {
                let context = captureDictationContext()
                let trace = Settings.saveDiagnosticRecordings ? DictationTrace() : nil
                return .init(context: context, target: target, trace: trace,
                             diagnostics: diagnosticRecording(context: context, trace: trace))
            }
        }
    }

    @objc private func copyRecentDictation(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// Learns from an edit the user made by hand: they fix the pasted text
    /// in their app, copy it, and pick this. The clipboard is diffed against
    /// what Flo actually pasted and the word-level swaps become
    /// correction rules, so the same mishearing stops recurring.
    @objc private func fixLastDictation() {
        guard let original = recentTranscripts.first?.text else {
            presentFixAlert(title: "Nothing to fix yet",
                            message: "Dictate something first, then correct it and try again.")
            return
        }
        guard let edited = NSPasteboard.general.string(forType: .string),
              !edited.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            presentFixAlert(title: "Copy your corrected text first",
                            message: "Fix the text in your app, select it and press ⌘C, then pick this again.")
            return
        }
        guard edited != original else {
            presentFixAlert(title: "That's the same text",
                            message: "The clipboard matches the last dictation, so there's nothing to learn.")
            return
        }
        let proposals = DictationDiff.proposedCorrections(original: original, edited: edited)
        guard !proposals.isEmpty else {
            presentFixAlert(
                title: "No word fixes found",
                message: "The clipboard differs from the last dictation, but Flo found no clear word or phrase fixes. "
                    + "You can add a correction in Settings > Text."
            )
            return
        }

        let summary = proposals.map { "“\($0.wrong)” → \($0.right)" }.joined(separator: "\n")
        let response = PrivateStorage.presentAlert(
            title: proposals.count == 1 ? "Learn this correction?" : "Learn these \(proposals.count) corrections?",
            message: summary
                + "\n\nThese will be applied to future dictations, and the corrected words "
                + "join the recognition vocabulary.",
            buttons: ["Learn", "Cancel"]
        )
        guard response == .alertFirstButtonReturn else { return }

        settingsModel?.learnCorrections(proposals)
        DiagLog.log("learned %d correction(s) from an edited dictation", proposals.count)
    }

    private func presentFixAlert(title: String, message: String) {
        PrivateStorage.presentAlert(title: title, message: message)
    }

    @objc private func repolishLastDictation() {
        guard !isRepolishing, let last = recentTranscripts.first else { return }
        Task {
            _ = await repolish(dictation: last, presentErrorAlert: true)
        }
    }

    private func repolish(
        dictation: RecentDictation,
        presentErrorAlert: Bool
    ) async -> RepolishLastDictation.Outcome {
        guard !isRepolishing else {
            return .unavailable(
                original: dictation.text,
                issue: UserFacingIssue(
                    summary: "Polish already in progress",
                    details: "Wait for the current polish request to finish."
                )
            )
        }
        isRepolishing = true
        settingsModel?.beginRepolishing(dictation.id)
        repolishStatusWorkItem?.cancel()
        repolishStatusNotice = nil
        refreshStatusUI()

        let outcome = await RepolishLastDictation.polish(
            dictation.text,
            model: Settings.ollamaModel,
            profile: dictation.styleProfile,
            policy: textModelPolicy
        )
        mirrorOllamaReachability()
        isRepolishing = false
        settingsModel?.endRepolishing()

        switch outcome {
        case .polished(let polished):
            SettingsModel.writeToGeneralPasteboard(polished)
            if polished != dictation.text {
                rememberTranscript(polished, styleProfile: dictation.styleProfile)
            }
            lastError = nil
            playCue("Bottle")
            let settingsMessage = polished == dictation.text
                ? "Already clean — copied to clipboard."
                : "Polished text copied to clipboard."
            settingsModel?.setRepolishStatus(settingsMessage)
            showTransientRepolishStatus("Polished — copied to clipboard")
            DiagLog.log("re-polished dictation (%d -> %d chars)", dictation.text.count, polished.count)
        case .unavailable(_, let issue):
            playCue("Basso")
            lastError = issue
            if !isRecording {
                state = .failed(issue)
                scheduleFailureRecovery()
            } else {
                refreshStatusUI()
            }
            if presentErrorAlert {
                presentFixAlert(title: issue.summary, message: issue.details)
            }
            DiagLog.log("re-polish failed: %@", issue.summary)
        }
        return outcome
    }

    private func showTransientRepolishStatus(_ message: String) {
        repolishStatusWorkItem?.cancel()
        repolishStatusNotice = message
        refreshStatusUI()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.repolishStatusNotice == message else { return }
            self.repolishStatusNotice = nil
            self.refreshStatusUI()
        }
        repolishStatusWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    /// Opens today's log when there is one, otherwise the folder (created
    /// on demand so the menu item is never a dead end).
    @objc private func openDictationHistory() {
        let today = DictationHistory.folder
            .appendingPathComponent(DictationHistory.fileName(for: Date()))
        if FileManager.default.fileExists(atPath: today.path) {
            NSWorkspace.shared.activateFileViewerSelecting([today])
            return
        }
        _ = try? PrivateStorage.openPrivateFolder(DictationHistory.folder)
    }

    @objc private func transcribeAudioFile() {
        guard modelLoaded else { return }
        audioFilePanelController.chooseAndTranscribeFile()
    }

    @objc private func openAccessibilitySettings() {
        OnboardingModel.openSystemAccessibilitySettings()
    }

    // Quick-action selections name the menu as their source while sharing
    // persistence and live effects with the settings window.

    @objc private func selectHotkey(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? HotkeyManager.Key else { return }
        settingsModel.apply(.hotkey(key))
    }

    @objc private func selectWhisperModel(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        settingsModel.apply(.whisperModel(name))
    }

    @objc private func selectMicrophone(_ sender: NSMenuItem) {
        // A nil representedObject is the "System Default" row.
        settingsModel.apply(.microphone(sender.representedObject as? String))
    }
}

// MARK: - Menu state (checkmarks reflect current settings when menu opens)

extension AppDelegate: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        if anyCleanupEnabled || Settings.commandModeEnabled { probeOllama() }
        rebuildRecentDictationsMenu()
        rebuildMicrophoneMenu()
        refreshQuickActionChecks()
        retryMenuItem.isHidden = dictationDelivery.retryCount == 0
        retryMenuItem.title = dictationDelivery.retryCount > 1
            ? "Retry \(dictationDelivery.retryCount) Dictations"
            : "Retry Dictation"
        repolishMenuItem.isEnabled = !recentTranscripts.isEmpty && !isRepolishing
        repolishMenuItem.title = isRepolishing ? "Polishing Last Dictation…" : "Re-polish Last Dictation"
        refreshStatusUI()
    }

    @discardableResult
    private func addMenuItem(
        to menu: NSMenu,
        title: String,
        action: Selector,
        keyEquivalent: String = "",
        representedObject: Any? = nil,
        state: NSControl.StateValue = .off,
        toolTip: String? = nil
    ) -> NSMenuItem {
        addMenuItem(
            to: menu,
            title: title,
            action: action,
            keyEquivalent: keyEquivalent,
            target: self,
            representedObject: representedObject,
            state: state,
            toolTip: toolTip
        )
    }

    @discardableResult
    private func addMenuItem(
        to menu: NSMenu,
        title: String,
        action: Selector,
        keyEquivalent: String = "",
        target: AnyObject?,
        representedObject: Any? = nil,
        state: NSControl.StateValue = .off,
        toolTip: String? = nil
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        item.target = target
        item.representedObject = representedObject
        item.state = state
        item.toolTip = toolTip
        menu.addItem(item)
        return item
    }

    private func addSubmenu(to menu: NSMenu, title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = NSMenu()
        menu.addItem(item)
        return item
    }

    private func rebuildRecentDictationsMenu() {
        guard let submenu = recentMenuItem.submenu else { return }
        submenu.removeAllItems()
        recentMenuItem.isEnabled = !recentTranscripts.isEmpty
        for dictation in recentTranscripts {
            let text = dictation.text
            let title = text.count > 45 ? String(text.prefix(45)) + "…" : text
            addMenuItem(
                to: submenu,
                title: title,
                action: #selector(copyRecentDictation(_:)),
                representedObject: text,
                toolTip: "Copy to clipboard"
            )
        }
    }

    /// Checkmark the currently-selected hotkey and model. Both submenus are
    /// static, so only the `state` needs refreshing when the menu opens.
    private func refreshQuickActionChecks() {
        for item in hotkeyMenuItem.submenu?.items ?? [] {
            item.state = (item.representedObject as? HotkeyManager.Key) == settingsModel?.hotkey ? .on : .off
        }
        for item in modelMenuItem.submenu?.items ?? [] {
            item.state = (item.representedObject as? String) == settingsModel?.whisperModel ? .on : .off
        }
    }

    /// Rebuilt each open so device plug/unplug is reflected. Mirrors the
    /// settings picker: "System Default" (named when resolvable) plus every
    /// live input device, and a placeholder row for a saved-but-absent mic so
    /// its checkmark isn't orphaned.
    private func rebuildMicrophoneMenu() {
        guard let submenu = micMenuItem.submenu else { return }
        submenu.removeAllItems()
        let devices = AudioDevices.inputDevices()
        let currentUID = settingsModel?.micUID

        let defaultName = AudioDevices.defaultInputDeviceID().flatMap { id in
            devices.first(where: { $0.id == id })?.name
        }
        addMenuItem(
            to: submenu,
            title: defaultName.map { "System Default (\($0))" } ?? "System Default",
            action: #selector(selectMicrophone(_:)),
            state: currentUID == nil ? .on : .off
        )

        for device in devices {
            addMenuItem(
                to: submenu,
                title: device.name,
                action: #selector(selectMicrophone(_:)),
                representedObject: device.uid,
                state: currentUID == device.uid ? .on : .off
            )
        }

        if let uid = currentUID, !devices.contains(where: { $0.uid == uid }) {
            addMenuItem(
                to: submenu,
                title: AudioDevices.unavailableSavedMicLabel(systemDefaultName: defaultName),
                action: #selector(selectMicrophone(_:)),
                representedObject: uid,
                state: .on
            )
        }
    }

}

extension AppDelegate: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem === transcribeAudioMenuItem {
            return modelLoaded
        }
        if menuItem === statusMenuItem {
            if case .failed = state { return true }
            return false
        }
        return true
    }
}
