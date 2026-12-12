import AppKit
import Carbon.HIToolbox
import CoreGraphics

/// Instances are created on the main thread at launch; the counter only
/// needs to hand out distinct values, not thread safety.
nonisolated(unsafe) private var probeMagicCounter = 0

/// Pure gesture state machine for push-to-talk with optional double-tap
/// hands-free lock. Driven only by physical key transitions and monotonic
/// timestamps so every timing boundary is deterministically unit-testable.
struct HandsFreeGesture: Equatable {
    static let defaultTapMaxDuration: TimeInterval = 0.25
    static let defaultDoubleTapWindow: TimeInterval = 0.35

    struct Output: Equatable {
        var press = false
        var release = false
        var lockChanged: Bool? = nil

        static let none = Output()
    }

    enum Phase: Equatable {
        case idle
        /// Physical key is currently held for a normal push-to-talk press.
        case holding(pressedAt: TimeInterval)
        /// Quick Tap 1 just released; a second press within `doubleTapWindow` locks.
        case awaitingSecondTap(releasedAt: TimeInterval)
        /// Hands-free lock is active. `ignoringTapRelease` stays true until Tap 2 releases.
        case locked(ignoringTapRelease: Bool)
        /// Stop tap (Tap 3) ended a locked recording; ignore its upcoming release
        /// so it cannot fire a duplicate release or start a new tap sequence.
        case ignoringStopRelease
    }

    let tapMaxDuration: TimeInterval
    let doubleTapWindow: TimeInterval
    private(set) var phase: Phase = .idle

    init(
        tapMaxDuration: TimeInterval = defaultTapMaxDuration,
        doubleTapWindow: TimeInterval = defaultDoubleTapWindow
    ) {
        self.tapMaxDuration = tapMaxDuration
        self.doubleTapWindow = doubleTapWindow
    }

    var isLocked: Bool {
        if case .locked = phase { return true }
        return false
    }

    /// Processes a physical key press or release at monotonic `timestamp`.
    mutating func transition(pressed: Bool, at timestamp: TimeInterval, enabled: Bool) -> Output {
        if pressed {
            switch phase {
            case .idle, .ignoringStopRelease:
                phase = .holding(pressedAt: timestamp)
                return Output(press: true)
            case .holding:
                return .none
            case .awaitingSecondTap(let releasedAt):
                let gap = timestamp - releasedAt
                if enabled && gap >= 0 && gap <= doubleTapWindow {
                    phase = .locked(ignoringTapRelease: true)
                    return Output(press: true, lockChanged: true)
                }
                phase = .holding(pressedAt: timestamp)
                return Output(press: true)
            case .locked:
                phase = .ignoringStopRelease
                return Output(release: true, lockChanged: false)
            }
        } else {
            switch phase {
            case .idle, .awaitingSecondTap:
                return .none
            case .holding(let pressedAt):
                let duration = timestamp - pressedAt
                if enabled && duration >= 0 && duration <= tapMaxDuration {
                    phase = .awaitingSecondTap(releasedAt: timestamp)
                } else {
                    phase = .idle
                }
                return Output(release: true)
            case .locked(let ignoringTapRelease):
                if ignoringTapRelease {
                    phase = .locked(ignoringTapRelease: false)
                }
                return .none
            case .ignoringStopRelease:
                phase = .idle
                return .none
            }
        }
    }

    /// Clears any active hold, lock, or pending double-tap without firing `release`.
    /// Notifies `lockChanged = false` if a hands-free lock was active.
    mutating func cancel() -> Output {
        let wasLocked = isLocked
        phase = .idle
        return wasLocked ? Output(lockChanged: false) : .none
    }

    /// Ends any active push-to-talk hold or hands-free lock and resets to `.idle`
    /// (used when the monitored key changes mid-session).
    mutating func endActiveHold() -> Output {
        switch phase {
        case .holding:
            phase = .idle
            return Output(release: true)
        case .locked:
            phase = .idle
            return Output(release: true, lockChanged: false)
        case .idle, .awaitingSecondTap, .ignoringStopRelease:
            phase = .idle
            return .none
        }
    }

    /// Updates hands-free availability mid-session. Disabling while locked ends
    /// the locked recording and clears lock state cleanly.
    mutating func setEnabled(_ enabled: Bool) -> Output {
        guard !enabled else { return .none }
        switch phase {
        case .locked(let ignoringTapRelease):
            phase = ignoringTapRelease ? .ignoringStopRelease : .idle
            return Output(release: true, lockChanged: false)
        case .awaitingSecondTap:
            phase = .idle
            return .none
        case .idle, .holding, .ignoringStopRelease:
            return .none
        }
    }
}

/// Global push-to-talk via a CGEventTap on flagsChanged events.
/// Hold-to-talk on a bare modifier (Right Option by default) works in any app.
/// Requires the Accessibility permission.
final class HotkeyManager {
    enum Key: String, CaseIterable {
        case rightOption
        case rightCommand
        case fn

        var keyCode: Int64 {
            switch self {
            case .rightOption: return 61
            case .rightCommand: return 54
            case .fn: return 63
            }
        }

        /// The flag bit for this exact physical key. The generic ⌥/⌘ masks
        /// stay set while the *other* side's twin is held — releasing Right
        /// Option during a Left-Option drag looked like "still pressed" and
        /// left the mic recording. The NX_DEVICE* bits are per-key. fn has
        /// no twin, so the generic mask is exact for it.
        var deviceMask: CGEventFlags {
            switch self {
            case .rightOption: return CGEventFlags(rawValue: 0x40) // NX_DEVICERALTKEYMASK
            case .rightCommand: return CGEventFlags(rawValue: 0x10) // NX_DEVICERCMDKEYMASK
            case .fn: return .maskSecondaryFn
            }
        }

        /// The coarse modifier mask (set for either twin) — the fallback
        /// signal for input paths that don't report device-specific bits.
        var genericMask: CGEventFlags {
            switch self {
            case .rightOption: return .maskAlternate
            case .rightCommand: return .maskCommand
            case .fn: return .maskSecondaryFn
            }
        }

        var label: String {
            switch self {
            case .rightOption: return "Right Option (⌥)"
            case .rightCommand: return "Right Command (⌘)"
            case .fn: return "Fn / Globe"
            }
        }
    }

    /// Read from the main thread; the setter forwards the change to the tap
    /// run loop, where the copy the callback actually matches against lives.
    /// A change mid-hold or mid-lock ends the session (via `onRelease`) —
    /// otherwise the release of the old key never matches and the mic stays open.
    var key: Key {
        get { _key }
        set {
            _key = newValue
            performOnTapRunLoop { [weak self] in
                guard let self, self.tapKey != newValue else { return }
                self.isDown = false
                let output = self.gesture.endActiveHold()
                self.tapKey = newValue
                self.dispatchOutput(output, receivedAt: nil)
            }
        }
    }
    private var _key: Key = .rightOption // main-thread copy for UI reads

    /// Whether double-tapping the hotkey locks recording hands-free.
    /// Defaults to `false` so independent managers (like Command Mode) stay
    /// strictly push-to-talk. Disabling mid-lock ends the recording cleanly.
    var handsFreeEnabled: Bool {
        get { _handsFreeEnabled }
        set {
            _handsFreeEnabled = newValue
            performOnTapRunLoop { [weak self] in
                guard let self, self.tapHandsFreeEnabled != newValue else { return }
                self.tapHandsFreeEnabled = newValue
                let output = self.gesture.setEnabled(newValue)
                self.dispatchOutput(output, receivedAt: nil)
            }
        }
    }
    private var _handsFreeEnabled = false // main-thread copy for UI reads

    var onPress: (() -> Void)?
    var onRelease: (() -> Void)?
    /// Called on the main queue when hands-free lock engages (`true`) or clears (`false`).
    var onLockChanged: ((Bool) -> Void)?
    /// Set only while a real event's main-queue handler runs. Synthetic
    /// releases have no hardware timestamp and must not reuse an old one.
    private(set) var callbackUptimeNs: UInt64?
    private(set) var callbackShiftHeld = false
    /// Called on the main queue when the verified tap later stops delivering
    /// events entirely (sleep/wake, TCC churn) — the owner should restart it.
    var onTapDied: (() -> Void)?

    /// Test hook that replaces system event-tap creation, probe posting, and
    /// health-check preconditions so probe verification, timeout fallback, and
    /// generation cancellation can be exercised without Accessibility grants.
    struct ProbeDriver {
        var createTap: (CGEventTapOptions, _ deliverProbe: @escaping () -> Void) -> Bool
        var tearDownTap: () -> Void = {}
        var postProbe: () -> Void
        var prepareHealthCheck: () -> Bool = { true }
        var probeTimeout: TimeInterval = 0.8
        var scheduleTimeout: (TimeInterval, DispatchWorkItem) -> Void = { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private struct PendingProbe {
        let generation: Int
        let tapToken: Int
        let sequence: Int
        let timeout: DispatchWorkItem
        let onObserved: () -> Void
        let onTimeout: () -> Void
    }

    private let driver: ProbeDriver?
    private var tapHost: EventTapThread?
    // Touched only on the tap run loop (see performOnTapRunLoop).
    private var isDown = false
    private var tapKey: Key = .rightOption
    private var tapHandsFreeEnabled = false
    private var gesture = HandsFreeGesture()
    private var threadTap: CFMachPort?
    // Main-thread only.
    private var watchdog: Timer?
    private var missedProbes = 0
    // Ties verification and health-check probes to their own start attempt,
    // so a later start() or stop() can't be disturbed by a stale probe or timer.
    private var startGeneration = 0
    private var tapToken = 0
    private var activeTapToken: Int?
    private var tapVerified = false
    private var probeSequence = 0
    private var pendingProbe: PendingProbe?

    init(driver: ProbeDriver? = nil) {
        self.driver = driver
    }

    deinit {
        pendingProbe?.timeout.cancel()
    }

    /// Runs `block` on the tap thread's run loop — the only place the
    /// tap-side state above may be touched once the tap is up. Runs inline
    /// when no tap thread exists yet.
    private func performOnTapRunLoop(_ block: @escaping () -> Void) {
        guard let tapHost else {
            block()
            return
        }
        tapHost.perform(block)
    }

    /// Marks our self-test event so the callback can recognize it. Unique
    /// per manager: with two managers (dictation + command mode) running
    /// two taps, a shared value would let one consume the other's probe and
    /// each would declare its own healthy tap dead.
    private let probeMagic: Int64 = {
        probeMagicCounter += 1
        return 0x10CA1F10 &+ Int64(probeMagicCounter)
    }()

    /// Creates the tap and then VERIFIES events actually flow by posting a
    /// probe event through the system. Verification matters because a tap
    /// can be created successfully against a stale TCC grant (the app's
    /// code signature changes on every rebuild) and then silently receive
    /// nothing — which previously looked like "ready" with a dead hotkey.
    ///
    /// `completion(true/false)` runs on the main queue.
    func start(completion: @escaping (Bool) -> Void) {
        stop()
        // .defaultTap (gated on Accessibility — which the app needs for
        // pasting anyway, so it's the grant users actually maintain) is
        // safe here despite being an active tap: the callback runs on a
        // dedicated thread and returns in microseconds, so it can never
        // stall system input. .listenOnly (Input Monitoring) is the backup.
        tryStart(options: [.defaultTap, .listenOnly], completion: completion)
    }

    private func tryStart(options: [CGEventTapOptions], completion: @escaping (Bool) -> Void) {
        guard let option = options.first else {
            let generation = startGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, generation == self.startGeneration else { return }
                completion(false)
            }
            return
        }
        let remaining = Array(options.dropFirst())

        tapToken += 1
        let token = tapToken
        guard installTap(option, token: token) else {
            tryStart(options: remaining, completion: completion)
            return
        }
        activeTapToken = token

        let generation = startGeneration
        beginProbe(
            generation: generation,
            tapToken: token,
            onObserved: { [weak self] in
                guard let self, generation == self.startGeneration else { return }
                self.tapVerified = true
                DiagLog.log("event tap verified (%@)",
                      option == .listenOnly ? "listen-only" : "active")
                self.startWatchdog()
                completion(true)
            },
            onTimeout: { [weak self] in
                guard let self, generation == self.startGeneration else { return }
                DiagLog.log("event tap created (%@) but probe not delivered — stale permission? Trying next option",
                      option == .listenOnly ? "listen-only" : "active")
                self.tearDownTap()
                self.tryStart(options: remaining, completion: completion)
            }
        )
    }

    private var probeTimeout: TimeInterval { driver?.probeTimeout ?? 0.8 }

    private func scheduleProbeTimeout(_ delay: TimeInterval, work: DispatchWorkItem) {
        if let driver {
            driver.scheduleTimeout(delay, work)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func beginProbe(
        generation: Int,
        tapToken: Int,
        onObserved: @escaping () -> Void,
        onTimeout: @escaping () -> Void
    ) {
        cancelPendingProbe()
        probeSequence += 1
        let sequence = probeSequence
        let timeout = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard let pending = self.pendingProbe,
                  pending.sequence == sequence,
                  pending.generation == generation,
                  generation == self.startGeneration,
                  pending.tapToken == tapToken else { return }
            self.pendingProbe = nil
            pending.onTimeout()
        }
        pendingProbe = PendingProbe(
            generation: generation,
            tapToken: tapToken,
            sequence: sequence,
            timeout: timeout,
            onObserved: onObserved,
            onTimeout: onTimeout
        )
        if let driver {
            driver.postProbe()
        } else {
            postProbe()
        }
        if pendingProbe?.sequence == sequence {
            scheduleProbeTimeout(probeTimeout, work: timeout)
        }
    }

    private func observeProbe(tapToken: Int) {
        guard let pending = pendingProbe,
              pending.generation == startGeneration,
              pending.tapToken == tapToken else { return }
        pending.timeout.cancel()
        pendingProbe = nil
        pending.onObserved()
    }

    private func cancelPendingProbe() {
        pendingProbe?.timeout.cancel()
        pendingProbe = nil
    }

    private func installTap(_ option: CGEventTapOptions, token: Int) -> Bool {
        if let driver {
            return driver.createTap(option) { [weak self] in
                DispatchQueue.main.async { [weak self] in
                    self?.observeProbe(tapToken: token)
                }
            }
        }
        return createTap(option, token: token)
    }

    private func createTap(_ option: CGEventTapOptions, token: Int) -> Bool {
        let initialKey = _key // _key can't change until start() returns
        let initialHandsFree = _handsFreeEnabled
        guard let host = EventTapThread(
            name: "LocalFlow.HotkeyTap",
            option: option,
            eventsOfInterest: CGEventMask(1 << CGEventType.flagsChanged.rawValue),
            initiallyEnabled: true,
            onRunLoopStart: { [weak self] in
                guard let self else { return }
                // Own the initial hold state instead of relying on a previous
                // tap's teardown having completed within its bounded wait.
                self.tapKey = initialKey
                self.tapHandsFreeEnabled = initialHandsFree
                self.isDown = false
                self.gesture = HandsFreeGesture()
            },
            handler: { [weak self] type, event, tap in
                guard let self else { return false }
                self.threadTap = tap
                return self.handle(type: type, event: event, tapToken: token)
            }
        ) else { return false }
        host.perform { [weak self] in self?.threadTap = host.tap }
        tapHost = host
        return true
    }

    /// Posts a no-op flagsChanged event (unused keycode, tagged with a magic
    /// user-data value) that only our own tap cares about. If it never
    /// arrives, the tap is dead regardless of what tapCreate claimed.
    /// Posting needs Accessibility — which the app requires for ⌘V anyway.
    private func postProbe() {
        guard let probe = CGEvent(source: nil) else { return }
        probe.type = .flagsChanged
        probe.setIntegerValueField(.keyboardEventKeycode, value: 0x7F)
        // Carry the true current modifier state: when the tap is listen-only
        // the probe can't be consumed in the callback, and an empty-flags
        // event would tell the frontmost app "all modifiers released"
        // mid-⇧/⌘-drag.
        probe.flags = CGEventSource.flagsState(.combinedSessionState)
        probe.setIntegerValueField(.eventSourceUserData, value: probeMagic)
        probe.post(tap: .cgSessionEventTap)
    }

    /// The startup probe only proves the tap worked once — taps can die
    /// later without any callback (sleep/wake, a TCC grant going stale).
    /// Re-run the probe periodically; if it stops arriving, report the tap
    /// dead so the owner can rebuild it.
    private func startWatchdog() {
        watchdog?.invalidate()
        missedProbes = 0
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            self?.checkHealth()
        }
        watchdog = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func checkHealth() {
        guard tapVerified, let token = activeTapToken, prepareHealthCheck() else { return }

        let generation = startGeneration
        beginProbe(
            generation: generation,
            tapToken: token,
            onObserved: { [weak self] in
                guard let self, self.activeTapToken == token, generation == self.startGeneration else { return }
                self.missedProbes = 0
            },
            onTimeout: { [weak self] in
                guard let self, self.activeTapToken == token, generation == self.startGeneration else { return }
                self.missedProbes += 1
                DiagLog.log("hotkey health probe missed (%d/2)", self.missedProbes)
                guard self.missedProbes >= 2 else { return }
                self.missedProbes = 0
                self.onTapDied?()
            }
        )
    }

    private func prepareHealthCheck() -> Bool {
        if let driver {
            return driver.prepareHealthCheck()
        }
        guard let tap = tapHost?.tap else { return false }
        // Catches a disable where the disable event itself never reached the
        // callback (the in-callback re-enable can't run if nothing arrives).
        if !CGEvent.tapIsEnabled(tap: tap) {
            DiagLog.log("event tap found disabled — re-enabling")
            CGEvent.tapEnable(tap: tap, enable: true)
        }
        // Secure input (a focused password field) legitimately suppresses
        // event delivery — don't declare the tap dead over it.
        return !IsSecureEventInputEnabled()
    }

    /// Forgets an in-progress hold or hands-free lock without firing `onRelease`.
    /// For Escape, capture failure, sleep, or session-switch: clears locked and
    /// pending double-tap state and notifies `onLockChanged?(false)` if locked.
    func cancelHold() {
        performOnTapRunLoop { [weak self] in
            guard let self else { return }
            self.isDown = false
            let output = self.gesture.cancel()
            self.dispatchOutput(output, receivedAt: nil)
        }
    }

    func stop() {
        startGeneration += 1
        cancelPendingProbe()
        watchdog?.invalidate()
        watchdog = nil
        missedProbes = 0
        tearDownTap()
    }

    private func tearDownTap() {
        let hadTap = activeTapToken != nil
        tapVerified = false
        activeTapToken = nil
        if let driver {
            if hadTap { driver.tearDownTap() }
            isDown = false
            return
        }
        guard let host = tapHost else {
            isDown = false
            let output = gesture.cancel()
            dispatchOutput(output, receivedAt: nil)
            return
        }
        tapHost = nil
        // Tear down on the tap run loop so the callback never races the
        // resets. The identity guard also makes a late teardown safe if
        // the old run loop is wedged long enough for the bounded wait to end.
        let tap = host.tap
        if !host.stop(timeout: 1, beforeInvalidate: { [weak self] in
            if let self, self.threadTap === tap {
                self.isDown = false
                let output = self.gesture.cancel()
                self.dispatchOutput(output, receivedAt: nil)
                self.threadTap = nil
            }
        }) {
            DiagLog.log("timed out waiting for old event tap teardown")
        }
    }

    /// Resolves the physical-key flags into a hold state. Device-specific
    /// bits win when available; the alternating fallback supports external
    /// keyboards and remappers that only report the generic modifier bit.
    static func pressedState(flags: CGEventFlags, key: Key, wasDown: Bool) -> Bool {
        if flags.contains(key.deviceMask) { return true }
        if !flags.contains(key.genericMask) { return false }
        return !wasDown
    }

    /// Processes one physical key transition on the tap run loop (or inline
    /// when no tap thread is running, such as in unit tests).
    @discardableResult
    func processTransition(
        pressed: Bool,
        at timestamp: TimeInterval,
        receivedAt: UInt64? = nil,
        shiftHeld: Bool = false,
        afterDispatch: (() -> Void)? = nil
    ) -> HandsFreeGesture.Output {
        guard pressed != isDown else { return .none }
        isDown = pressed
        let output = gesture.transition(pressed: pressed, at: timestamp, enabled: tapHandsFreeEnabled)
        dispatchOutput(output, receivedAt: receivedAt, shiftHeld: shiftHeld, afterDispatch: afterDispatch)
        return output
    }

    private func dispatchOutput(
        _ output: HandsFreeGesture.Output,
        receivedAt: UInt64?,
        shiftHeld: Bool = false,
        afterDispatch: (() -> Void)? = nil
    ) {
        guard output != .none || afterDispatch != nil else { return }
        let onPress = self.onPress
        let onRelease = self.onRelease
        let onLockChanged = self.onLockChanged
        DispatchQueue.main.async {
            self.callbackUptimeNs = receivedAt
            self.callbackShiftHeld = shiftHeld
            defer {
                self.callbackUptimeNs = nil
                self.callbackShiftHeld = false
            }
            Self.deliver(output, onPress: onPress, onRelease: onRelease, onLockChanged: onLockChanged)
            afterDispatch?()
        }
    }

    private static func deliver(
        _ output: HandsFreeGesture.Output,
        onPress: (() -> Void)?,
        onRelease: (() -> Void)?,
        onLockChanged: ((Bool) -> Void)?
    ) {
        if output.press {
            onPress?()
        }
        if let locked = output.lockChanged {
            onLockChanged?(locked)
        }
        if output.release {
            onRelease?()
        }
    }

    /// Returns true when the event was LocalFlow's own health probe, so the
    /// tap callback can consume it instead of passing it on.
    private func handle(type: CGEventType, event: CGEvent, tapToken: Int) -> Bool {
        // macOS disables taps that stall; re-enable and carry on.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let threadTap { CGEvent.tapEnable(tap: threadTap, enable: true) }
            DispatchQueue.main.async {
                DiagLog.log("event tap disabled by system (%d) — re-enabling", type.rawValue)
            }
            return false
        }
        if event.getIntegerValueField(.eventSourceUserData) == probeMagic {
            DispatchQueue.main.async { [weak self] in
                self?.observeProbe(tapToken: tapToken)
            }
            return true
        }
        guard type == .flagsChanged else { return false }

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        guard keyCode == tapKey.keyCode else { return false }

        let wasDown = isDown
        let pressed = Self.pressedState(flags: event.flags, key: tapKey, wasDown: wasDown)
        guard pressed != wasDown else { return false }

        let flags = event.flags.rawValue
        let receivedAt = DispatchTime.now().uptimeNanoseconds
        let timestamp = Double(receivedAt) / 1_000_000_000
        // NSLog can block. Keep all diagnostics out of the event-tap
        // callback, and run the latency-sensitive owner action first.
        _ = processTransition(pressed: pressed, at: timestamp, receivedAt: receivedAt,
                              shiftHeld: event.flags.contains(.maskShift)) {
            DiagLog.log("hotkey flagsChanged keycode=%d flags=0x%llx isDown=%d",
                  keyCode, flags, wasDown ? 1 : 0)
        }
        return false
    }
}
