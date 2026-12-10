import AVFoundation
import CoreMedia
import XCTest
@testable import LocalFlow

final class SampleForwarderTests: XCTestCase {
    private static let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: AudioRecorder.sampleRate,
        channels: 1,
        interleaved: false
    )!

    func testSkipsPCMCopyAndConversionWhileIdleAndResumesImmediatelyWhenActive() throws {
        let gate = AtomicFlag(false)
        var rawBuffers: [AVAudioPCMBuffer?] = []
        var pcmBuffers: [AVAudioPCMBuffer?] = []
        let forwarder = SampleForwarder(
            targetFormat: Self.targetFormat,
            shouldForward: { gate.value },
            onRaw: { rawBuffers.append($0) },
            onPCM: { pcmBuffers.append($0) }
        )

        let validBuffer = try makeSampleBuffer(samples: [Float](repeating: 0.25, count: 960), sampleRate: 48_000)
        let dataLessBuffer = try makeSampleBufferWithoutData(frameCount: 480, sampleRate: 48_000)

        for _ in 0..<50 {
            forwarder.process(validBuffer)
        }
        forwarder.process(dataLessBuffer)

        XCTAssertEqual(forwarder.pcmCopyCount, 0)
        XCTAssertEqual(forwarder.convertCallCount, 0)
        XCTAssertTrue(rawBuffers.isEmpty)
        XCTAssertTrue(pcmBuffers.isEmpty)

        gate.value = true
        forwarder.process(validBuffer)

        XCTAssertEqual(forwarder.pcmCopyCount, 1)
        XCTAssertEqual(forwarder.convertCallCount, 1)
        XCTAssertEqual(rawBuffers.count, 1)
        XCTAssertEqual(pcmBuffers.count, 1)
        let firstConverted = try XCTUnwrap(pcmBuffers.last ?? nil)
        XCTAssertEqual(firstConverted.format.sampleRate, AudioRecorder.sampleRate)
        XCTAssertGreaterThan(firstConverted.frameLength, 0)
        XCTAssertGreaterThan(AudioRecorder.rmsDBFS(of: samples(from: firstConverted)), -20)

        // Returning to idle must skip PCM copy and conversion again immediately.
        gate.value = false
        for _ in 0..<50 {
            forwarder.process(validBuffer)
        }
        forwarder.process(dataLessBuffer)

        XCTAssertEqual(forwarder.pcmCopyCount, 1)
        XCTAssertEqual(forwarder.convertCallCount, 1)
        XCTAssertEqual(rawBuffers.count, 1)
        XCTAssertEqual(pcmBuffers.count, 1)

        // Activating again resumes conversion on the very next buffer.
        gate.value = true
        forwarder.process(validBuffer)

        XCTAssertEqual(forwarder.pcmCopyCount, 2)
        XCTAssertEqual(forwarder.convertCallCount, 2)
        XCTAssertEqual(rawBuffers.count, 2)
        XCTAssertEqual(pcmBuffers.count, 2)
        let resumedConverted = try XCTUnwrap(pcmBuffers.last ?? nil)
        XCTAssertGreaterThan(resumedConverted.frameLength, 0)
        XCTAssertGreaterThan(AudioRecorder.rmsDBFS(of: samples(from: resumedConverted)), -20)
    }

    func testWarmResumeResetsConverterStateWithoutLeakingPreIdleAudio() throws {
        let gate = AtomicFlag(true)
        var lastConverted: [Float] = []
        let forwarder = SampleForwarder(
            targetFormat: Self.targetFormat,
            shouldForward: { gate.value },
            onRaw: { _ in },
            onPCM: { buffer in
                guard let buffer else { return }
                lastConverted = self.samples(from: buffer)
            }
        )

        let loud = try makeSampleBuffer(samples: [Float](repeating: 0.8, count: 960), sampleRate: 48_000)
        let silent = try makeSampleBuffer(samples: [Float](repeating: 0, count: 960), sampleRate: 48_000)

        forwarder.process(loud)
        XCTAssertGreaterThan(AudioRecorder.rmsDBFS(of: lastConverted), -10)

        gate.value = false
        for _ in 0..<10 {
            forwarder.process(loud)
        }
        XCTAssertEqual(forwarder.pcmCopyCount, 1)
        XCTAssertEqual(forwarder.convertCallCount, 1)

        // A freshly resumed converter must not carry pre-idle filter tail into a new recording.
        gate.value = true
        lastConverted = []
        forwarder.process(silent)

        XCTAssertEqual(forwarder.pcmCopyCount, 2)
        XCTAssertEqual(forwarder.convertCallCount, 2)
        XCTAssertFalse(lastConverted.isEmpty)
        XCTAssertEqual(AudioRecorder.rmsDBFS(of: lastConverted), -.infinity)
    }

    func testFormatChangeAcrossIdleWindowRebuildsConverterAndResumesCleanly() throws {
        let gate = AtomicFlag(true)
        var rawRates: [Double] = []
        var pcmOutputs: [[Float]] = []
        let forwarder = SampleForwarder(
            targetFormat: Self.targetFormat,
            shouldForward: { gate.value },
            onRaw: { if let buffer = $0 { rawRates.append(buffer.format.sampleRate) } },
            onPCM: { if let buffer = $0 { pcmOutputs.append(self.samples(from: buffer)) } }
        )

        let buffer48k = try makeSampleBuffer(samples: [Float](repeating: 0.25, count: 960), sampleRate: 48_000)
        let buffer24k = try makeSampleBuffer(samples: [Float](repeating: 0.25, count: 480), sampleRate: 24_000)

        forwarder.process(buffer48k)
        XCTAssertEqual(rawRates, [48_000])
        XCTAssertEqual(pcmOutputs.count, 1)

        gate.value = false
        for _ in 0..<15 {
            forwarder.process(buffer24k)
        }
        XCTAssertEqual(forwarder.pcmCopyCount, 1)
        XCTAssertEqual(forwarder.convertCallCount, 1)

        gate.value = true
        forwarder.process(buffer24k)

        XCTAssertEqual(forwarder.pcmCopyCount, 2)
        XCTAssertEqual(forwarder.convertCallCount, 2)
        XCTAssertEqual(rawRates, [48_000, 24_000])
        XCTAssertEqual(pcmOutputs.count, 2)
        XCTAssertGreaterThan(pcmOutputs[1].count, 0)
        XCTAssertGreaterThan(AudioRecorder.rmsDBFS(of: pcmOutputs[1]), -20)
    }

    func testAudioRecorderWarmIdleSkipsForwarderResamplingAndPreservesLifecycle() throws {
        let input = ForwarderCaptureInput()
        let recorder = AudioRecorder(makeCaptureSession: input.open, now: { 100 })
        recorder.keepWarm = true

        var liveCount = 0
        let coldStarted = expectation(description: "cold start")
        recorder.start(retainNativeAudio: true, onCaptureLive: { liveCount += 1 }) { error in
            XCTAssertNil(error)
            coldStarted.fulfill()
        }
        wait(for: [coldStarted], timeout: 2)

        let source = try XCTUnwrap(input.latestSource)
        let silent48k = try makeSampleBuffer(samples: [Float](repeating: 0, count: 960), sampleRate: 48_000)
        let speech48k = try makeSampleBuffer(samples: [Float](repeating: 0.2, count: 960), sampleRate: 48_000)
        let quietSpeech48k = try makeSampleBuffer(samples: [Float](repeating: 0.002, count: 960), sampleRate: 48_000)

        // One digital-zero warmup buffer followed by two audible buffers satisfies HFP streak gating.
        source.send(silent48k)
        source.send(speech48k)
        source.send(speech48k)

        let firstStopped = expectation(description: "first stop")
        recorder.stop { recording in
            XCTAssertNil(recording.startError)
            XCTAssertFalse(recording.samples.isEmpty)
            XCTAssertEqual(recording.nativeAudio?.sampleRate, 48_000)
            XCTAssertEqual(recording.nativeAudio?.samples.count, 960 * 3)
            XCTAssertEqual(recording.nativeAudio?.isComplete, true)
            firstStopped.fulfill()
        }
        wait(for: [firstStopped], timeout: 2)

        XCTAssertEqual(liveCount, 1)
        XCTAssertEqual(input.openCount, 1)
        XCTAssertEqual(input.stopCount, 0)
        XCTAssertEqual(source.forwarder.pcmCopyCount, 3)
        XCTAssertEqual(source.forwarder.convertCallCount, 3)

        // Deliver buffers across the warm idle window — none should copy or resample.
        for _ in 0..<60 {
            source.send(speech48k)
        }
        let idleDrained = expectation(description: "idle drained")
        recorder.snapshot { snapshot in
            XCTAssertTrue(snapshot.samples.isEmpty)
            idleDrained.fulfill()
        }
        wait(for: [idleDrained], timeout: 2)

        XCTAssertEqual(source.forwarder.pcmCopyCount, 3)
        XCTAssertEqual(source.forwarder.convertCallCount, 3)

        // Warm restart reuses the same session and immediately resumes conversion.
        let warmStarted = expectation(description: "warm start")
        recorder.start(retainNativeAudio: true, onCaptureLive: { liveCount += 1 }) { error in
            XCTAssertNil(error)
            warmStarted.fulfill()
        }
        wait(for: [warmStarted], timeout: 2)
        XCTAssertEqual(input.openCount, 1)
        XCTAssertTrue(input.latestSource === source)

        source.send(quietSpeech48k)
        source.send(quietSpeech48k)

        let warmStopped = expectation(description: "warm stop")
        recorder.stop { recording in
            XCTAssertNil(recording.startError)
            XCTAssertFalse(recording.samples.isEmpty)
            XCTAssertEqual(recording.nativeAudio?.sampleRate, 48_000)
            XCTAssertEqual(recording.nativeAudio?.samples.count, 960 * 2)
            XCTAssertEqual(recording.nativeAudio?.isComplete, true)
            warmStopped.fulfill()
        }
        wait(for: [warmStopped], timeout: 2)

        XCTAssertEqual(liveCount, 2)
        XCTAssertEqual(source.forwarder.pcmCopyCount, 5)
        XCTAssertEqual(source.forwarder.convertCallCount, 5)

        recorder.releaseWarmSession()
        let released = expectation(description: "released")
        recorder.snapshot { _ in released.fulfill() }
        wait(for: [released], timeout: 2)
        XCTAssertEqual(input.stopCount, 1)
    }

    func testPrewarmAndRuntimeFailureKeepSampleForwarderIdle() throws {
        let input = ForwarderCaptureInput()
        let recorder = AudioRecorder(makeCaptureSession: input.open, now: { 100 })
        recorder.keepWarm = true

        recorder.selectDevice(nil)
        let prewarmed = expectation(description: "prewarmed")
        recorder.snapshot { _ in prewarmed.fulfill() }
        wait(for: [prewarmed], timeout: 2)

        let source = try XCTUnwrap(input.latestSource)
        let speech48k = try makeSampleBuffer(samples: [Float](repeating: 0.2, count: 960), sampleRate: 48_000)
        for _ in 0..<25 {
            source.send(speech48k)
        }
        source.queue.sync {}

        XCTAssertEqual(source.forwarder.pcmCopyCount, 0)
        XCTAssertEqual(source.forwarder.convertCallCount, 0)

        var failures = 0
        let failureNotified = expectation(description: "runtime failure notified")
        let started = expectation(description: "started from prewarm")
        recorder.start(onRuntimeFailure: { _ in
            failures += 1
            failureNotified.fulfill()
        }) { error in
            XCTAssertNil(error)
            started.fulfill()
        }
        wait(for: [started], timeout: 2)
        XCTAssertEqual(input.openCount, 1)

        source.send(speech48k)
        source.send(speech48k)
        source.queue.sync {}
        XCTAssertEqual(source.forwarder.pcmCopyCount, 2)
        XCTAssertEqual(source.forwarder.convertCallCount, 2)

        // Runtime failure immediately closes the forwarding gate.
        source.fail()
        wait(for: [failureNotified], timeout: 2)
        for _ in 0..<20 {
            source.send(speech48k)
        }
        source.queue.sync {}

        XCTAssertEqual(failures, 1)
        XCTAssertEqual(source.forwarder.pcmCopyCount, 2)
        XCTAssertEqual(source.forwarder.convertCallCount, 2)

        let stopped = expectation(description: "stopped after failure")
        recorder.stop { recording in
            XCTAssertNotNil(recording.startError)
            XCTAssertTrue(recording.samples.isEmpty)
            stopped.fulfill()
        }
        wait(for: [stopped], timeout: 2)
    }

    func testWatchdogRebuildGatesOutReplacedForwarderAndForwardsReplacement() throws {
        let input = ForwarderCaptureInput()
        let lock = NSLock()
        var checks: [() -> Void] = []
        var policy = AudioRecorder.HealthPolicy()
        policy.progressTimeout = 3
        policy.startupRebuilds = 1
        let recorder = AudioRecorder(
            makeCaptureSession: input.open,
            healthPolicy: policy,
            now: { 100 },
            scheduleHealthCheck: { _, check in
                lock.lock()
                checks.append(check)
                lock.unlock()
            }
        )

        let started = expectation(description: "started")
        recorder.start(retainNativeAudio: true) { error in
            XCTAssertNil(error)
            started.fulfill()
        }
        wait(for: [started], timeout: 2)
        let original = try XCTUnwrap(input.latestSource)

        // No buffers delivered during startup: watchdog rebuilds the capture session.
        lock.lock()
        let check = checks.removeFirst()
        lock.unlock()
        check()
        let rebuilt = expectation(description: "rebuilt")
        recorder.snapshot { _ in rebuilt.fulfill() }
        wait(for: [rebuilt], timeout: 2)

        XCTAssertEqual(input.openCount, 2)
        XCTAssertEqual(input.stopCount, 1)
        let replacement = try XCTUnwrap(input.latestSource)
        XCTAssertFalse(original === replacement)

        let speech48k = try makeSampleBuffer(samples: [Float](repeating: 0.25, count: 960), sampleRate: 48_000)
        for _ in 0..<10 {
            original.send(speech48k)
        }
        replacement.send(speech48k)
        replacement.send(speech48k)

        let stopped = expectation(description: "stopped with replacement audio")
        recorder.stop { recording in
            XCTAssertNil(recording.startError)
            XCTAssertFalse(recording.samples.isEmpty)
            XCTAssertEqual(recording.nativeAudio?.samples.count, 960 * 2)
            stopped.fulfill()
        }
        wait(for: [stopped], timeout: 2)

        XCTAssertEqual(original.forwarder.pcmCopyCount, 0)
        XCTAssertEqual(original.forwarder.convertCallCount, 0)
        XCTAssertEqual(replacement.forwarder.pcmCopyCount, 2)
        XCTAssertEqual(replacement.forwarder.convertCallCount, 2)
    }

    // MARK: - Helpers

    private func samples(from buffer: AVAudioPCMBuffer) -> [Float] {
        guard let channel = buffer.floatChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: channel[0], count: Int(buffer.frameLength)))
    }

    private func makeSampleBuffer(
        samples: [Float],
        sampleRate: Double,
        channels: UInt32 = 1
    ) throws -> CMSampleBuffer {
        let frameCount = samples.count / Int(channels)
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4 * channels,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4 * channels,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var formatDescription: CMAudioFormatDescription?
        XCTAssertEqual(
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbd,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &formatDescription
            ),
            noErr
        )
        let desc = try XCTUnwrap(formatDescription)

        let byteCount = samples.count * MemoryLayout<Float>.size
        var blockBuffer: CMBlockBuffer?
        XCTAssertEqual(
            CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: byteCount,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: byteCount,
                flags: 0,
                blockBufferOut: &blockBuffer
            ),
            kCMBlockBufferNoErr
        )
        let block = try XCTUnwrap(blockBuffer)

        let replaceStatus = samples.withUnsafeBytes { bytes in
            CMBlockBufferReplaceDataBytes(
                with: bytes.baseAddress!,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: byteCount
            )
        }
        XCTAssertEqual(replaceStatus, kCMBlockBufferNoErr)

        var sampleBuffer: CMSampleBuffer?
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
            presentationTimeStamp: .zero,
            decodeTimeStamp: .invalid
        )
        var sampleSize = Int(asbd.mBytesPerFrame)
        XCTAssertEqual(
            CMSampleBufferCreate(
                allocator: kCFAllocatorDefault,
                dataBuffer: block,
                dataReady: true,
                makeDataReadyCallback: nil,
                refcon: nil,
                formatDescription: desc,
                sampleCount: frameCount,
                sampleTimingEntryCount: 1,
                sampleTimingArray: &timing,
                sampleSizeEntryCount: 1,
                sampleSizeArray: &sampleSize,
                sampleBufferOut: &sampleBuffer
            ),
            noErr
        )
        return try XCTUnwrap(sampleBuffer)
    }

    private func makeSampleBufferWithoutData(
        frameCount: Int,
        sampleRate: Double
    ) throws -> CMSampleBuffer {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var formatDescription: CMAudioFormatDescription?
        XCTAssertEqual(
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbd,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &formatDescription
            ),
            noErr
        )
        let desc = try XCTUnwrap(formatDescription)
        var sampleBuffer: CMSampleBuffer?
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
            presentationTimeStamp: .zero,
            decodeTimeStamp: .invalid
        )
        XCTAssertEqual(
            CMSampleBufferCreate(
                allocator: kCFAllocatorDefault,
                dataBuffer: nil,
                dataReady: true,
                makeDataReadyCallback: nil,
                refcon: nil,
                formatDescription: desc,
                sampleCount: frameCount,
                sampleTimingEntryCount: 1,
                sampleTimingArray: &timing,
                sampleSizeEntryCount: 0,
                sampleSizeArray: nil,
                sampleBufferOut: &sampleBuffer
            ),
            noErr
        )
        return try XCTUnwrap(sampleBuffer)
    }
}

private final class AtomicFlag {
    private let lock = NSLock()
    private var storage: Bool

    init(_ initial: Bool) { storage = initial }

    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return storage }
        set { lock.lock(); defer { lock.unlock() }; storage = newValue }
    }
}

/// Feeds real CMSampleBuffers through a real SampleForwarder on AudioRecorder's
/// sampleQueue using the exact same GatedFactory seam as AudioCaptureSession.microphone.
private final class ForwarderCaptureInput {
    final class Source {
        let queue: DispatchQueue
        let forwarder: SampleForwarder
        private let onFailure: () -> Void

        init(queue: DispatchQueue, forwarder: SampleForwarder, onFailure: @escaping () -> Void) {
            self.queue = queue
            self.forwarder = forwarder
            self.onFailure = onFailure
        }

        func send(_ sampleBuffer: CMSampleBuffer) {
            queue.async {
                self.forwarder.process(sampleBuffer)
            }
        }

        func fail() { onFailure() }
    }

    private let lock = NSLock()
    private var source: Source?
    private var opens = 0
    private var stops = 0

    var latestSource: Source? {
        lock.lock(); defer { lock.unlock() }
        return source
    }
    var openCount: Int {
        lock.lock(); defer { lock.unlock() }
        return opens
    }
    var stopCount: Int {
        lock.lock(); defer { lock.unlock() }
        return stops
    }

    func open(
        deviceUID: String?, fallbackToDefaultIfUnavailable: Bool,
        targetFormat: AVAudioFormat, sampleQueue: DispatchQueue,
        shouldForward: @escaping () -> Bool,
        onRaw: @escaping (AVAudioPCMBuffer?) -> Void,
        onPCM: @escaping (AVAudioPCMBuffer?) -> Void,
        onFailure: @escaping () -> Void
    ) throws -> AudioCaptureSession {
        let forwarder = SampleForwarder(
            targetFormat: targetFormat,
            shouldForward: shouldForward,
            onRaw: onRaw,
            onPCM: onPCM
        )
        let source = Source(queue: sampleQueue, forwarder: forwarder, onFailure: onFailure)
        lock.lock()
        opens += 1
        self.source = source
        lock.unlock()
        return AudioCaptureSession(
            deviceUID: deviceUID ?? AudioDevices.defaultInputDeviceUID() ?? AVCaptureDevice.default(for: .audio)?.uniqueID,
            microphoneName: "Synthetic Forwarder Input",
            isRunning: { true },
            stop: {
                self.lock.lock()
                self.stops += 1
                self.lock.unlock()
            }
        )
    }
}
