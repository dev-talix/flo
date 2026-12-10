import CoreGraphics
import Foundation

/// Hosts one CGEventTap on a dedicated `.userInteractive` thread so main-thread
/// work never stalls system input delivery or triggers macOS tap timeouts.
final class EventTapThread {
    let tap: CFMachPort
    let runLoop: CFRunLoop
    private let thread: Thread
    private let callbackBox: CallbackBox

    private final class CallbackBox {
        let handler: (CGEventType, CGEvent, CFMachPort) -> Bool
        var tap: CFMachPort?

        init(_ handler: @escaping (CGEventType, CGEvent, CFMachPort) -> Bool) {
            self.handler = handler
        }
    }

    /// Creates a session head-insert tap and starts its dedicated run loop.
    /// Return `true` from `handler` to consume/swallow the event (active taps only).
    init?(
        name: String,
        option: CGEventTapOptions,
        eventsOfInterest: CGEventMask,
        initiallyEnabled: Bool,
        onRunLoopStart: (() -> Void)? = nil,
        handler: @escaping (CGEventType, CGEvent, CFMachPort) -> Bool
    ) {
        let box = CallbackBox(handler)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let box = Unmanaged<CallbackBox>.fromOpaque(refcon).takeUnretainedValue()
            guard let tap = box.tap else { return Unmanaged.passUnretained(event) }
            return box.handler(type, event, tap) ? nil : Unmanaged.passUnretained(event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: option,
            eventsOfInterest: eventsOfInterest,
            callback: callback,
            userInfo: Unmanaged.passUnretained(box).toOpaque()
        ) else { return nil }

        box.tap = tap
        self.tap = tap
        self.callbackBox = box

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        var capturedRunLoop: CFRunLoop?
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread {
            let current = CFRunLoopGetCurrent()!
            capturedRunLoop = current
            onRunLoopStart?()
            CFRunLoopAddSource(current, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: initiallyEnabled)
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = name
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()

        self.runLoop = capturedRunLoop!
        self.thread = thread
    }

    func perform(_ block: @escaping () -> Void) {
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue, block)
        CFRunLoopWakeUp(runLoop)
    }

    /// Stops the run loop without waiting (used after macOS already invalidated the tap).
    func stopAsync() {
        CFRunLoopStop(runLoop)
    }

    /// Disables and invalidates the tap on its own run loop before stopping it,
    /// waiting up to `timeout` seconds so teardown never races the callback.
    @discardableResult
    func stop(timeout: TimeInterval = 1, beforeInvalidate: (() -> Void)? = nil) -> Bool {
        let tap = self.tap
        let stopped = DispatchSemaphore(value: 0)
        perform {
            beforeInvalidate?()
            CGEvent.tapEnable(tap: tap, enable: false)
            // Invalidating the port also invalidates its run loop source.
            CFMachPortInvalidate(tap)
            CFRunLoopStop(CFRunLoopGetCurrent())
            stopped.signal()
        }
        return stopped.wait(timeout: .now() + timeout) == .success
    }
}
