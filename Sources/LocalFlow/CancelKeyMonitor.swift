import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Watches for Escape while a dictation is recording or processing, so the
/// user can throw away an accidental press. One keyDown tap, created on
/// first use and kept disabled outside a dictation: a disabled tap gets no
/// events, so ordinary typing never reaches LocalFlow. Escape doesn't work
/// inside Secure Input (password fields); keystroke taps see nothing there.
final class CancelKeyMonitor {
    /// Called on the main queue when Escape is pressed while active.
    var onCancel: (() -> Void)?

    // Main-thread only.
    private var tapHost: EventTapThread?
    private var isActive = false
    private var lastCreateFailureLog: Date?
    // Touched only on the tap run loop. A system re-enable after
    // tapDisabledByTimeout must not wake a tap we turned off on purpose.
    private var wantsEnabled = false

    /// Escape with no Control, Shift or left Command. Option, Fn and Right
    /// Command are allowed because the user may still be holding the
    /// push-to-talk key. Command without a device bit counts as left.
    static func shouldCancel(keyCode: Int64, flags: CGEventFlags) -> Bool {
        guard keyCode == Int64(kVK_Escape) else { return false }
        guard flags.intersection([.maskControl, .maskShift]).isEmpty else { return false }
        if flags.contains(.maskCommand) {
            let leftCommand = CGEventFlags(rawValue: 0x08) // NX_DEVICELCMDKEYMASK
            let rightCommand = CGEventFlags(rawValue: 0x10) // NX_DEVICERCMDKEYMASK
            return flags.contains(rightCommand) && !flags.contains(leftCommand)
        }
        return true
    }

    func activate() {
        guard !isActive else { return }
        // macOS invalidates the tap when Accessibility is revoked. Rebuild it
        // so Escape works again after a re-grant without a relaunch.
        if let host = tapHost, !CFMachPortIsValid(host.tap) {
            DiagLog.log("cancel key tap was invalidated; recreating it")
            host.stopAsync()
            tapHost = nil
        }
        if tapHost == nil, !createTap() { return }
        isActive = true
        setTapEnabled(true)
    }

    func deactivate() {
        guard isActive else { return }
        isActive = false
        setTapEnabled(false)
    }

    private func setTapEnabled(_ enabled: Bool) {
        guard let tapHost else { return }
        let tap = tapHost.tap
        tapHost.perform { [weak self] in
            guard let self else { return }
            self.wantsEnabled = enabled
            CGEvent.tapEnable(tap: tap, enable: enabled)
        }
    }

    /// Tries an active tap first so Escape is swallowed. A listen-only tap
    /// still cancels, but the frontmost app sees the Escape too.
    private func createTap() -> Bool {
        for option in [CGEventTapOptions.defaultTap, .listenOnly] {
            if let host = EventTapThread(
                name: "LocalFlow.CancelKeyTap",
                option: option,
                eventsOfInterest: CGEventMask(1 << CGEventType.keyDown.rawValue),
                initiallyEnabled: false,
                handler: { [weak self] type, event, tap in
                    self?.handle(type: type, event: event, tap: tap) ?? false
                }
            ) {
                tapHost = host
                DiagLog.log("cancel key tap created (%@)",
                      option == .listenOnly ? "listen-only" : "active")
                return true
            }
        }
        // activate() retries on every dictation; log at most once a minute.
        if lastCreateFailureLog.map({ Date().timeIntervalSince($0) >= 60 }) ?? true {
            lastCreateFailureLog = Date()
            DiagLog.log("cancel key tap could not be created; Escape won't cancel dictations")
        }
        return false
    }

    /// Returns true when the event should be swallowed.
    private func handle(type: CGEventType, event: CGEvent, tap: CFMachPort) -> Bool {
        // macOS disables taps that stall; re-enable if we still want it on.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // The paste's synthesized Cmd+V disables the just-deactivated
            // tap every time, so only a disable that matters is logged.
            guard wantsEnabled else { return false }
            CGEvent.tapEnable(tap: tap, enable: true)
            DispatchQueue.main.async {
                DiagLog.log("cancel key tap disabled by system (%d)", type.rawValue)
            }
            return false
        }
        guard type == .keyDown, wantsEnabled,
              Self.shouldCancel(keyCode: event.getIntegerValueField(.keyboardEventKeycode),
                                flags: event.flags) else { return false }
        DispatchQueue.main.async {
            // Dropped if the dictation ended while this hop was queued.
            guard self.isActive else { return }
            self.onCancel?()
        }
        return true
    }
}
