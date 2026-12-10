import AppKit
import XCTest
@testable import LocalFlow

final class HudRenderingTests: XCTestCase {
    private func makeBitmapContext(size: NSSize) throws -> (CGContext, UnsafeMutablePointer<UInt8>, Int) {
        let width = max(1, Int(ceil(size.width)))
        let height = max(1, Int(ceil(size.height)))
        let bytesPerRow = width * 4
        let byteCount = bytesPerRow * height
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: byteCount)
        buffer.initialize(repeating: 0, count: byteCount)
        guard let ctx = CGContext(
            data: buffer,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: hudDeviceRGBColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            buffer.deallocate()
            XCTFail("Failed to create CGContext")
            throw XCTSkip("Unable to create bitmap CGContext")
        }
        // Match flipped NSView y-down coordinate system expected by HudRenderer.
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)
        return (ctx, buffer, byteCount)
    }

    private func hasNonZeroAlpha(_ buffer: UnsafeMutablePointer<UInt8>, byteCount: Int) -> Bool {
        var idx = 3
        while idx < byteCount {
            if buffer[idx] != 0 { return true }
            idx += 4
        }
        return false
    }

    // MARK: - HUD renderers

    func testAllSeventeenHudThemesRenderCleanlyOverMultipleTicks() throws {
        XCTAssertEqual(HudTheme.allCases.count, 17)
        let dt: CGFloat = 1.0 / 30.0

        for theme in HudTheme.allCases {
            let bounds = CGRect(origin: .zero, size: theme.size)
            let (ctx, buffer, byteCount) = try makeBitmapContext(size: theme.size)
            defer { buffer.deallocate() }

            let renderer = theme.makeRenderer()
            // Exercise empty spectrum on the first tick, then active synthetic speech.
            renderer.render(in: ctx, bounds: bounds, t: 0, dt: dt, level: 0, spectrum: [])

            for frame in 1...120 {
                let t = Double(frame) / 30.0
                let level = SyntheticSpeech.level(at: t)
                let spectrum = SyntheticSpeech.spectrum(at: t, level: level).map { CGFloat($0) }
                ctx.clear(bounds)
                renderer.render(in: ctx, bounds: bounds, t: CGFloat(t), dt: dt,
                                level: CGFloat(level), spectrum: spectrum)
            }

            XCTAssertTrue(
                hasNonZeroAlpha(buffer, byteCount: byteCount),
                "Theme \(theme.rawValue) produced empty output after rendering"
            )

            // Verify reset() clears state cleanly and subsequent frames render.
            renderer.reset()
            ctx.clear(bounds)
            for frame in 0..<15 {
                let t = Double(frame) / 30.0
                let level = Float(0.75)
                let spectrum = SyntheticSpeech.spectrum(at: t, level: level).map { CGFloat($0) }
                renderer.render(in: ctx, bounds: bounds, t: CGFloat(t), dt: dt,
                                level: CGFloat(level), spectrum: spectrum)
            }
            XCTAssertTrue(
                hasNonZeroAlpha(buffer, byteCount: byteCount),
                "Theme \(theme.rawValue) produced empty output after reset()"
            )
        }
    }

    func testLongRunningHistoryAndGlowRenderersSurviveCompaction() throws {
        // Exercise tail pruning, history compaction, quantized puff glows, and
        // multi-layer gradients across long speech runs.
        let cases: [(HudTheme, Int)] = [
            (.shorthand, 650),
            (.bloom, 650),
            (.ticker, 650),
            (.aurora, 240),
            (.prism, 240),
            (.loom, 240),
            (.typeset, 240),
            (.vapor, 240),
            (.liquidGlass, 240),
        ]
        let dt: CGFloat = 1.0 / 30.0

        for (theme, frames) in cases {
            let bounds = CGRect(origin: .zero, size: theme.size)
            let (ctx, buffer, byteCount) = try makeBitmapContext(size: theme.size)
            defer { buffer.deallocate() }

            let renderer = theme.makeRenderer()
            for frame in 0..<frames {
                let t = Double(frame) / 30.0
                let level = SyntheticSpeech.level(at: t)
                let spectrum = SyntheticSpeech.spectrum(at: t, level: level).map { CGFloat($0) }
                if frame == frames - 1 { ctx.clear(bounds) }
                renderer.render(in: ctx, bounds: bounds, t: CGFloat(t), dt: dt,
                                level: CGFloat(level), spectrum: spectrum)
            }

            XCTAssertTrue(
                hasNonZeroAlpha(buffer, byteCount: byteCount),
                "Theme \(theme.rawValue) produced empty output after \(frames) ticks"
            )
        }
    }

    func testHudHistoryBufferMatchesFrontInsertedArraySemantics() {
        var buffer = HudHistoryBuffer<Int>()
        var reference: [Int] = []
        let maxCount = 128

        for step in 0..<1000 {
            buffer.updateAll { $0 -= 1 }
            for i in reference.indices { reference[i] -= 1 }

            buffer.push(step, maxCount: maxCount)
            reference.insert(step, at: 0)
            if reference.count > maxCount { reference.removeLast() }

            if step % 7 == 0, !reference.isEmpty {
                buffer.dropOldest()
                reference.removeLast()
            }

            XCTAssertEqual(buffer.count, reference.count)
            XCTAssertEqual(buffer.isEmpty, reference.isEmpty)
            XCTAssertEqual(buffer.newest, reference.first)
            XCTAssertEqual(buffer.oldest, reference.last)
            for age in 0..<reference.count {
                XCTAssertEqual(buffer[age], reference[age])
            }
        }

        buffer.removeAll()
        XCTAssertTrue(buffer.isEmpty)
        XCTAssertEqual(buffer.count, 0)
        XCTAssertNil(buffer.newest)
        XCTAssertNil(buffer.oldest)
    }

    // MARK: - WaveIcon caching

    func testWaveIconCachesTemplateImagesAcrossRepeatedCalls() {
        let idleFirst = WaveIcon.image(.idle)
        let idleSecond = WaveIcon.image(.idle, frame: 7)
        XCTAssertTrue(idleFirst.isTemplate)
        XCTAssertTrue(idleFirst === idleSecond)

        var talkingImages: [ObjectIdentifier] = []
        for frame in 0..<WaveIcon.talkingFrames {
            let first = WaveIcon.image(.talking, frame: frame)
            let second = WaveIcon.image(.talking, frame: frame)
            let wrapped = WaveIcon.image(.talking, frame: frame + WaveIcon.talkingFrames)
            XCTAssertTrue(first.isTemplate)
            XCTAssertTrue(first === second)
            XCTAssertTrue(first === wrapped)
            talkingImages.append(ObjectIdentifier(first))
        }
        XCTAssertEqual(Set(talkingImages).count, WaveIcon.talkingFrames)

        // Negative frames wrap cleanly into the cached cycle.
        XCTAssertTrue(
            WaveIcon.image(.talking, frame: -1) === WaveIcon.image(.talking, frame: WaveIcon.talkingFrames - 1)
        )

        for frame in 0..<WaveIcon.thinkingFrames {
            let first = WaveIcon.image(.thinking, frame: frame)
            let second = WaveIcon.image(.thinking, frame: frame)
            let wrapped = WaveIcon.image(.thinking, frame: frame + WaveIcon.thinkingFrames)
            XCTAssertTrue(first.isTemplate)
            XCTAssertTrue(first === second)
            XCTAssertTrue(first === wrapped)
        }
        // Thinking holds each fill step for two ticks, sharing the cached NSImage.
        XCTAssertTrue(WaveIcon.image(.thinking, frame: 0) === WaveIcon.image(.thinking, frame: 1))
        XCTAssertFalse(WaveIcon.image(.thinking, frame: 0) === WaveIcon.image(.thinking, frame: 2))

        // Accessibility descriptions are cached independently without mutating other callers' images.
        let namedA = WaveIcon.image(.talking, frame: 0, accessibilityDescription: "Flo")
        let namedB = WaveIcon.image(.talking, frame: 0, accessibilityDescription: "Flo")
        let unnamed = WaveIcon.image(.talking, frame: 0, accessibilityDescription: nil)
        XCTAssertTrue(namedA === namedB)
        XCTAssertEqual(namedA.accessibilityDescription, "Flo")
        XCTAssertNil(unnamed.accessibilityDescription)
        XCTAssertFalse(namedA === unnamed)
    }

    // MARK: - ThemeGalleryClock

    @MainActor
    func testThemeGalleryClockStartsAndStopsWithRegistration() {
        let clock = ThemeGalleryClock()
        let first = PreviewHudView(theme: .classic, clock: clock)
        let second = PreviewHudView(theme: .vapor, clock: clock)

        XCTAssertFalse(clock.isRunning)
        XCTAssertEqual(clock.activeViewCount, 0)

        clock.register(first)
        XCTAssertTrue(clock.isRunning)
        XCTAssertEqual(clock.activeViewCount, 1)

        clock.register(second)
        XCTAssertTrue(clock.isRunning)
        XCTAssertEqual(clock.activeViewCount, 2)

        clock.unregister(first)
        XCTAssertTrue(clock.isRunning)
        XCTAssertEqual(clock.activeViewCount, 1)

        clock.unregister(second)
        XCTAssertFalse(clock.isRunning)
        XCTAssertEqual(clock.activeViewCount, 0)
    }

    @MainActor
    func testThemeGalleryClockHoldsViewsWeaklyAndStopsWhenDeallocated() {
        let clock = ThemeGalleryClock()
        weak var weakView: PreviewHudView?

        autoreleasepool {
            let view = PreviewHudView(theme: .shorthand, clock: clock)
            weakView = view
            clock.register(view)
            XCTAssertTrue(clock.isRunning)
            XCTAssertEqual(clock.activeViewCount, 1)
        }

        XCTAssertNil(weakView, "ThemeGalleryClock must not retain PreviewHudView instances")
        clock.tick()
        XCTAssertFalse(clock.isRunning)
        XCTAssertEqual(clock.activeViewCount, 0)
    }

    @MainActor
    func testThemeGalleryClockSkipsOffscreenAndHiddenTiles() {
        let clock = ThemeGalleryClock()
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 220, height: 100))
        let documentView = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 500))

        let visibleTile = PreviewHudView(theme: .classic, clock: clock)
        visibleTile.frame = NSRect(x: 10, y: 10, width: 180, height: 58)

        let offscreenTile = PreviewHudView(theme: .vapor, clock: clock)
        offscreenTile.frame = NSRect(x: 10, y: 320, width: 180, height: 58)

        let hiddenTile = PreviewHudView(theme: .bloom, clock: clock)
        hiddenTile.frame = NSRect(x: 10, y: 10, width: 180, height: 58)
        hiddenTile.isHidden = true

        documentView.addSubview(visibleTile)
        documentView.addSubview(offscreenTile)
        documentView.addSubview(hiddenTile)
        scrollView.documentView = documentView

        XCTAssertFalse(visibleTile.visibleRect.isEmpty)
        XCTAssertTrue(offscreenTile.visibleRect.isEmpty)

        clock.register(visibleTile)
        clock.register(offscreenTile)
        clock.register(hiddenTile)
        XCTAssertTrue(clock.isRunning)

        clock.tick()
        XCTAssertEqual(visibleTile.time, CGFloat(clock.interval), accuracy: 0.0001)
        XCTAssertEqual(offscreenTile.time, 0)
        XCTAssertEqual(hiddenTile.time, 0)

        clock.unregister(visibleTile)
        clock.unregister(offscreenTile)
        clock.unregister(hiddenTile)
        XCTAssertFalse(clock.isRunning)
    }

    @MainActor
    func testThemeGalleryClockStopsWhenWindowBecomesOccluded() {
        var windowVisible = true
        let clock = ThemeGalleryClock(isWindowVisible: { _ in windowVisible })
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 120),
            styleMask: .titled,
            backing: .buffered,
            defer: false
        )
        let view = PreviewHudView(theme: .liquidGlass, clock: clock)
        view.frame = NSRect(x: 10, y: 10, width: 180, height: 58)
        window.contentView?.addSubview(view)

        clock.register(view)
        XCTAssertTrue(clock.isRunning)

        clock.tick()
        let timeWhileVisible = view.time
        XCTAssertGreaterThan(timeWhileVisible, 0)

        windowVisible = false
        clock.tick()
        XCTAssertFalse(clock.isRunning)
        XCTAssertEqual(view.time, timeWhileVisible)

        windowVisible = true
        clock.register(view)
        XCTAssertTrue(clock.isRunning)

        clock.unregister(view)
        XCTAssertFalse(clock.isRunning)
    }
}
