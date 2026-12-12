import AppKit
import AVFoundation
import SwiftUI

/// Decides whether the first-run setup checklist should appear on launch.
enum OnboardingLaunchPolicy {
    static func shouldPresentOnLaunch(
        onboardingCompleted: Bool,
        loginItemSetupDone: Bool,
        hasMicrophonePermission: Bool,
        hasAccessibilityPermission: Bool
    ) -> Bool {
        if onboardingCompleted { return false }
        if shouldMarkCompletedSilently(
            onboardingCompleted: onboardingCompleted,
            loginItemSetupDone: loginItemSetupDone,
            hasMicrophonePermission: hasMicrophonePermission,
            hasAccessibilityPermission: hasAccessibilityPermission
        ) {
            return false
        }
        return true
    }

    /// Existing installs upgrading from a release before onboarding already
    /// finished first-run login registration and granted both permissions; mark
    /// onboarding complete without interrupting them.
    static func shouldMarkCompletedSilently(
        onboardingCompleted: Bool,
        loginItemSetupDone: Bool,
        hasMicrophonePermission: Bool,
        hasAccessibilityPermission: Bool
    ) -> Bool {
        !onboardingCompleted
            && loginItemSetupDone
            && hasMicrophonePermission
            && hasAccessibilityPermission
    }
}

enum MicrophonePermissionState: Equatable {
    case notDetermined
    case authorized
    case denied

    init(authorizationStatus: AVAuthorizationStatus) {
        switch authorizationStatus {
        case .authorized:
            self = .authorized
        case .notDetermined:
            self = .notDetermined
        case .denied, .restricted:
            self = .denied
        @unknown default:
            self = .notDetermined
        }
    }

    var isGranted: Bool { self == .authorized }
}

enum ModelReadiness: Equatable {
    case loading
    case ready
    case failed(String)

    var isReady: Bool { self == .ready }
}

enum OnboardingStep: Int, CaseIterable, Equatable, Identifiable {
    case microphone = 1
    case accessibility = 2
    case model = 3

    var id: Self { self }
}

// MARK: - Model

@MainActor
final class OnboardingModel: ObservableObject {
    static let microphoneSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
    )!
    static let accessibilitySettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    )!

    @Published private(set) var microphoneStatus: MicrophonePermissionState
    @Published private(set) var accessibilityGranted: Bool
    @Published var selectedModelID: String
    @Published private(set) var modelStatus: ModelReadiness
    @Published var hotkeyLabel: String
    @Published private(set) var isRequestingMicrophone = false
    @Published var trialText = ""
    @Published private var deliveredTrial: String?

    var trialInsertionConfirmed: Bool {
        guard let deliveredTrial else { return false }
        return trialText.contains(deliveredTrial)
    }

    private let checkMicrophone: @MainActor () -> MicrophonePermissionState
    private let requestMicrophone: @MainActor (@escaping @Sendable (Bool) -> Void) -> Void
    private let checkAccessibility: @MainActor () -> Bool
    private let openMicrophoneSettings: @MainActor () -> Void
    private let openAccessibilitySettings: @MainActor () -> Void
    private let onSelectModel: @MainActor (String) -> Void
    private let onComplete: @MainActor () -> Void
    private let pollInterval: TimeInterval
    private var pollingTimer: Timer?

    /// The next incomplete step in the 3-step checklist.
    var step: OnboardingStep {
        if microphoneStatus != .authorized { return .microphone }
        if !accessibilityGranted { return .accessibility }
        return .model
    }

    var allPermissionsGranted: Bool {
        microphoneStatus == .authorized && accessibilityGranted
    }

    var isAllReady: Bool {
        allPermissionsGranted && modelStatus == .ready
    }

    var isPolling: Bool {
        pollingTimer != nil
    }

    init(
        selectedModelID: String = Settings.defaultWhisperModel,
        modelStatus: ModelReadiness = .loading,
        hotkeyLabel: String = HotkeyManager.Key.rightOption.label,
        pollInterval: TimeInterval = 1.0,
        checkMicrophone: @escaping @MainActor () -> MicrophonePermissionState = OnboardingModel.currentMicrophoneStatus,
        requestMicrophone: @escaping @MainActor (@escaping @Sendable (Bool) -> Void) -> Void = OnboardingModel.requestSystemMicrophoneAccess,
        checkAccessibility: @escaping @MainActor () -> Bool = OnboardingModel.isAccessibilityGranted,
        openMicrophoneSettings: @escaping @MainActor () -> Void = OnboardingModel.openSystemMicrophoneSettings,
        openAccessibilitySettings: @escaping @MainActor () -> Void = OnboardingModel.openSystemAccessibilitySettings,
        onSelectModel: @escaping @MainActor (String) -> Void = { _ in },
        onComplete: @escaping @MainActor () -> Void = {}
    ) {
        self.selectedModelID = selectedModelID
        self.modelStatus = modelStatus
        self.hotkeyLabel = hotkeyLabel
        self.pollInterval = max(0.01, pollInterval)
        self.checkMicrophone = checkMicrophone
        self.requestMicrophone = requestMicrophone
        self.checkAccessibility = checkAccessibility
        self.openMicrophoneSettings = openMicrophoneSettings
        self.openAccessibilitySettings = openAccessibilitySettings
        self.onSelectModel = onSelectModel
        self.onComplete = onComplete
        self.microphoneStatus = checkMicrophone()
        self.accessibilityGranted = checkAccessibility()
    }

    func refreshPermissions() {
        let mic = checkMicrophone()
        if microphoneStatus != mic {
            microphoneStatus = mic
        }
        let ax = checkAccessibility()
        if accessibilityGranted != ax {
            accessibilityGranted = ax
        }
    }

    func requestMicrophoneAccess() {
        switch microphoneStatus {
        case .authorized:
            return
        case .denied:
            openMicrophoneSettings()
        case .notDetermined:
            guard !isRequestingMicrophone else { return }
            isRequestingMicrophone = true
            requestMicrophone { [weak self] granted in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.finishMicrophoneRequest(granted: granted)
                    }
                } else {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self?.finishMicrophoneRequest(granted: granted)
                        }
                    }
                }
            }
        }
    }

    private func finishMicrophoneRequest(granted: Bool) {
        isRequestingMicrophone = false
        microphoneStatus = granted ? .authorized : .denied
    }

    func openAccessibility() {
        openAccessibilitySettings()
    }

    func selectModel(_ modelID: String) {
        guard modelID != selectedModelID else { return }
        selectedModelID = modelID
        modelStatus = .loading
        onSelectModel(modelID)
    }

    /// Mirrors a model change made outside onboarding (menu bar or Settings)
    /// without re-triggering `onSelectModel`.
    func syncModelSelection(_ modelID: String) {
        if selectedModelID != modelID {
            selectedModelID = modelID
        }
    }

    func updateModelStatus(_ status: ModelReadiness) {
        if modelStatus != status {
            modelStatus = status
        }
    }

    func startPolling() {
        refreshPermissions()
        guard pollingTimer == nil else { return }
        let timer = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshPermissions()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollingTimer = timer
    }

    func stopPolling() {
        pollingTimer?.invalidate()
        pollingTimer = nil
    }

    func complete() {
        stopPolling()
        onComplete()
    }

    func noteDictationDelivered(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isAllReady, !trimmed.isEmpty else { return }
        deliveredTrial = trimmed
    }

    func resetTrial() {
        deliveredTrial = nil
        trialText = ""
    }

    // MARK: - System providers

    static func currentMicrophoneStatus() -> MicrophonePermissionState {
        MicrophonePermissionState(authorizationStatus: AVCaptureDevice.authorizationStatus(for: .audio))
    }

    static func requestSystemMicrophoneAccess(_ completion: @escaping @Sendable (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio, completionHandler: completion)
    }

    static func isAccessibilityGranted() -> Bool {
        AXIsProcessTrusted()
    }

    static func openSystemMicrophoneSettings() {
        NSWorkspace.shared.open(microphoneSettingsURL)
    }

    static func openSystemAccessibilitySettings() {
        NSWorkspace.shared.open(accessibilitySettingsURL)
    }
}

// MARK: - Window controller

@MainActor
private final class OnboardingNSWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        guard event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
              event.charactersIgnoringModifiers?.lowercased() == "w" else {
            return false
        }
        performClose(nil)
        return true
    }
}

@MainActor
final class OnboardingWindowController: NSObject, NSWindowDelegate {
    let model: OnboardingModel
    private var window: NSWindow?
    private var hasBeenShown = false

    init(
        selectedModelID: String,
        modelStatus: ModelReadiness = .loading,
        hotkeyLabel: String = HotkeyManager.Key.rightOption.label,
        checkMicrophone: @escaping @MainActor () -> MicrophonePermissionState = OnboardingModel.currentMicrophoneStatus,
        requestMicrophone: @escaping @MainActor (@escaping @Sendable (Bool) -> Void) -> Void = OnboardingModel.requestSystemMicrophoneAccess,
        checkAccessibility: @escaping @MainActor () -> Bool = OnboardingModel.isAccessibilityGranted,
        openMicrophoneSettings: @escaping @MainActor () -> Void = OnboardingModel.openSystemMicrophoneSettings,
        openAccessibilitySettings: @escaping @MainActor () -> Void = OnboardingModel.openSystemAccessibilitySettings,
        onSelectModel: @escaping @MainActor (String) -> Void,
        onComplete: @escaping @MainActor () -> Void
    ) {
        var closeWindow: (@MainActor () -> Void)?
        self.model = OnboardingModel(
            selectedModelID: selectedModelID,
            modelStatus: modelStatus,
            hotkeyLabel: hotkeyLabel,
            checkMicrophone: checkMicrophone,
            requestMicrophone: requestMicrophone,
            checkAccessibility: checkAccessibility,
            openMicrophoneSettings: openMicrophoneSettings,
            openAccessibilitySettings: openAccessibilitySettings,
            onSelectModel: onSelectModel,
            onComplete: {
                onComplete()
                closeWindow?()
            }
        )
        super.init()
        closeWindow = { [weak self] in
            self?.close()
        }
    }

    func show() {
        if window == nil {
            let hosting = NSHostingController(rootView: OnboardingView(model: model))
            hosting.sizingOptions = .preferredContentSize
            let w = OnboardingNSWindow(contentViewController: hosting)
            w.title = "\(AppIdentity.current.name) Setup"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.delegate = self
            window = w
        }
        guard let window else { return }
        model.startPolling()
        let isFirstOpen = !hasBeenShown
        hasBeenShown = true
        if isFirstOpen {
            window.center()
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func close() {
        model.stopPolling()
        model.resetTrial()
        window?.close()
    }

    func updateModelStatus(_ status: ModelReadiness) {
        model.updateModelStatus(status)
    }

    func syncModelSelection(_ modelID: String) {
        model.syncModelSelection(modelID)
    }

    func updateHotkeyLabel(_ label: String) {
        model.hotkeyLabel = label
    }

    func noteDictationDelivered(_ text: String) {
        guard window?.isKeyWindow == true else { return }
        model.noteDictationDelivered(text)
    }

    func windowWillClose(_ notification: Notification) {
        model.stopPolling()
        model.resetTrial()
    }
}

// MARK: - Views

struct OnboardingView: View {
    @ObservedObject var model: OnboardingModel
    @FocusState private var trialFieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                header
                microphoneCard
                accessibilityCard
                speechModelCard
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 14)

            Spacer(minLength: 0)
            Divider()
            footer
        }
        .frame(width: 480)
        .frame(minHeight: 500)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(nsImage: WaveIcon.image(.idle, accessibilityDescription: AppIdentity.current.name))
                .renderingMode(.template)
                .foregroundStyle(Color.accentColor)
                .frame(width: 34, height: 34)
                .background(Color.accentColor.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(AppIdentity.current.name)
                    .font(.title3.weight(.semibold))
                Text("Fully on-device dictation. No audio leaves your Mac.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.bottom, 2)
    }

    private var microphoneCard: some View {
        OnboardingStepCard(
            number: 1,
            title: "Microphone",
            isComplete: model.microphoneStatus.isGranted,
            isActive: model.step == .microphone,
            badge: microphoneBadge
        ) {
            switch model.microphoneStatus {
            case .authorized:
                Text("Microphone access is enabled.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .notDetermined:
                HStack(alignment: .center, spacing: 12) {
                    Text("Allows \(AppIdentity.current.name) to listen while you hold your dictation shortcut.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("Allow Microphone") {
                        model.requestMicrophoneAccess()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(model.isRequestingMicrophone)
                }
            case .denied:
                HStack(alignment: .center, spacing: 12) {
                    Text("Access is turned off. Enable \(AppIdentity.current.name) in Privacy & Security → Microphone.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("Open System Settings") {
                        model.requestMicrophoneAccess()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    private var accessibilityCard: some View {
        OnboardingStepCard(
            number: 2,
            title: "Accessibility",
            isComplete: model.accessibilityGranted,
            isActive: model.step == .accessibility,
            badge: accessibilityBadge
        ) {
            if model.accessibilityGranted {
                Text("Accessibility is enabled for the global shortcut and pasting.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Powers the global hold-to-dictate shortcut and pastes finished text into your active app.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Group {
                            if model.step == .accessibility {
                                Button("Open Accessibility Settings") {
                                    model.openAccessibility()
                                }
                                .buttonStyle(.borderedProminent)
                            } else {
                                Button("Open Accessibility Settings") {
                                    model.openAccessibility()
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                        .controlSize(.small)
                        Spacer()
                        Text("Updates automatically")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
    }

    private var speechModelCard: some View {
        OnboardingStepCard(
            number: 3,
            title: "Speech Model",
            isComplete: model.modelStatus.isReady,
            isActive: model.step == .model,
            badge: modelBadge
        ) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    FeaturedModelButton(
                        title: "Whisper Large v3 Turbo",
                        subtitle: "Default · Highest accuracy, multilingual",
                        isSelected: model.selectedModelID == TranscriptionModel.defaultID
                    ) {
                        model.selectModel(TranscriptionModel.defaultID)
                    }

                    FeaturedModelButton(
                        title: "Parakeet TDT 0.6B v3",
                        subtitle: "Fastest · 25 European languages",
                        isSelected: model.selectedModelID == TranscriptionModel.parakeetV3ID
                    ) {
                        model.selectModel(TranscriptionModel.parakeetV3ID)
                    }
                }

                Picker("All models", selection: Binding(
                    get: { model.selectedModelID },
                    set: { model.selectModel($0) }
                )) {
                    ForEach(TranscriptionModel.groups, id: \.self) { group in
                        Section(group) {
                            ForEach(TranscriptionModel.all.filter { $0.group == group }) { entry in
                                Text(entry.label).tag(entry.id)
                            }
                        }
                    }
                }
                .controlSize(.small)

                modelReadinessRow

                if model.isAllReady {
                    trialSection
                } else {
                    HStack(spacing: 6) {
                        Image(systemName: "keyboard")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("Hold **\(model.hotkeyLabel)**, speak, release")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 2)
                }
            }
        }
    }

    private var trialSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
                .padding(.vertical, 2)
            Text("Try dictation")
                .font(.caption.weight(.semibold))
            Text("Click the field, hold **\(model.hotkeyLabel)**, speak, then release.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Your dictation appears here", text: $model.trialText, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(2...4)
                .focused($trialFieldFocused)
                .accessibilityLabel("Dictation test field")
            trialStatusRow
        }
        .padding(.top, 2)
        .onAppear {
            // Defer so the field exists in the window before taking focus.
            DispatchQueue.main.async { trialFieldFocused = true }
        }
    }

    @ViewBuilder
    private var trialStatusRow: some View {
        if model.trialInsertionConfirmed {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
                Text("Your first dictation worked.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            Text("You can skip this step.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var modelReadinessRow: some View {
        switch model.modelStatus {
        case .loading:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Preparing model… First download and CoreML setup can take a few minutes.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .ready:
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
                Text("Ready for on-device dictation.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .failed(let message):
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(.top, 1)
                Text("\(message) \(AppIdentity.current.name) will retry automatically.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .help(message)
            }
        }
    }

    private var footer: some View {
        HStack {
            Text(footerCaption)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            if model.allPermissionsGranted {
                Button("Done") {
                    model.complete()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            } else {
                Button("Skip for now") {
                    model.complete()
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var footerCaption: String {
        if model.isAllReady {
            return "You're ready to dictate."
        }
        if model.allPermissionsGranted {
            return "The speech model can finish preparing in the background."
        }
        return "Reopen anytime via Setup Guide… in the menu bar."
    }

    private var microphoneBadge: OnboardingStatusBadge {
        switch model.microphoneStatus {
        case .authorized:
            return OnboardingStatusBadge(label: "Granted", tone: .ready)
        case .notDetermined:
            return OnboardingStatusBadge(label: "Required", tone: .neutral)
        case .denied:
            return OnboardingStatusBadge(label: "Denied", tone: .warning)
        }
    }

    private var accessibilityBadge: OnboardingStatusBadge {
        model.accessibilityGranted
            ? OnboardingStatusBadge(label: "Granted", tone: .ready)
            : OnboardingStatusBadge(label: "Required", tone: .neutral)
    }

    private var modelBadge: OnboardingStatusBadge {
        switch model.modelStatus {
        case .ready:
            return OnboardingStatusBadge(label: "Ready", tone: .ready)
        case .loading:
            return OnboardingStatusBadge(label: "Preparing…", tone: .neutral)
        case .failed:
            return OnboardingStatusBadge(label: "Retrying", tone: .warning)
        }
    }
}

private struct OnboardingStatusBadge: View {
    enum Tone {
        case ready
        case neutral
        case warning
    }

    let label: String
    let tone: Tone

    var body: some View {
        Text(label)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .foregroundStyle(foregroundColor)
            .background(backgroundColor)
            .clipShape(Capsule())
    }

    private var foregroundColor: Color {
        switch tone {
        case .ready: return .green
        case .neutral: return .secondary
        case .warning: return .orange
        }
    }

    private var backgroundColor: Color {
        switch tone {
        case .ready: return .green.opacity(0.14)
        case .neutral: return Color(nsColor: .quaternaryLabelColor).opacity(0.35)
        case .warning: return .orange.opacity(0.14)
        }
    }
}

private struct OnboardingStepCard<Content: View>: View {
    let number: Int
    let title: String
    let isComplete: Bool
    let isActive: Bool
    let badge: OnboardingStatusBadge
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                stepIndicator
                Text(title)
                    .font(.callout.weight(.semibold))
                Spacer()
                badge
            }
            content
                .padding(.leading, 28)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(borderColor, lineWidth: isActive && !isComplete ? 1.5 : 1)
        )
    }

    @ViewBuilder
    private var stepIndicator: some View {
        if isComplete {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 18))
                .foregroundStyle(.green)
                .frame(width: 20, height: 20)
        } else {
            Text("\(number)")
                .font(.caption.weight(.semibold))
                .foregroundStyle(isActive ? Color.white : Color.secondary)
                .frame(width: 20, height: 20)
                .background(isActive ? Color.accentColor : Color(nsColor: .quaternaryLabelColor).opacity(0.5))
                .clipShape(Circle())
        }
    }

    private var borderColor: Color {
        if isActive && !isComplete {
            return Color.accentColor.opacity(0.45)
        }
        return Color(nsColor: .separatorColor).opacity(0.55)
    }
}

private struct FeaturedModelButton: View {
    let title: String
    let subtitle: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                    }
                }
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isSelected ? Color.accentColor.opacity(0.08) : Color(nsColor: .textBackgroundColor).opacity(0.55))
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(
                        isSelected ? Color.accentColor.opacity(0.65) : Color(nsColor: .separatorColor).opacity(0.5),
                        lineWidth: isSelected ? 1.5 : 1
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
