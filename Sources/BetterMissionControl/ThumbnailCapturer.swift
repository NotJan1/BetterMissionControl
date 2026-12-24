import CoreGraphics
import CoreImage
import ScreenCaptureKit
import os

enum ThumbnailCapturer {
    /// Absolute ceiling on a capture's longest side, in pixels, so a very
    /// large tile can't turn a once-a-second refresh into a memory problem.
    /// Well above what any realistic tile needs.
    private static let pixelCeiling: CGFloat = 2048

    /// One-shot capture of a single window's contents, sized for the tile it
    /// will be drawn into.
    ///
    /// - Parameters:
    ///   - targetSize: the size in points the thumbnail will be rendered at.
    ///   - backingScale: the display's backing scale factor.
    ///
    /// Capturing to a fixed cap regardless of tile size was what made
    /// thumbnails soft: with only a few windows open, tiles are drawn large
    /// enough that a capped capture had to be upscaled. Sizing from the
    /// rendered size × backing scale keeps a tile sharp at any tile size,
    /// and *reduces* work when tiles are small.
    static func capture(
        _ window: SCWindow,
        targetSize: CGSize,
        backingScale: CGFloat
    ) async -> CGImage? {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let configuration = SCStreamConfiguration()
        let size = pixelSize(for: window.frame.size, targetSize: targetSize, backingScale: backingScale)
        configuration.width = size.width
        configuration.height = size.height
        configuration.showsCursor = false
        configuration.scalesToFit = true
        configuration.ignoreShadowsSingleWindow = true

        return try? await CaptureTimeout.run {
            try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        }
    }

    /// Pixel dimensions to capture a window at so it is pixel-for-pixel sharp
    /// when drawn at `targetSize`, never exceeding the window's own resolution
    /// (capturing past native detail buys nothing).
    static func pixelSize(
        for windowSize: CGSize,
        targetSize: CGSize,
        backingScale: CGFloat
    ) -> (width: Int, height: Int) {
        guard windowSize.width > 0, windowSize.height > 0 else { return (1, 1) }

        // How much the window is scaled down to fit the tile.
        let fit = min(
            targetSize.width / windowSize.width,
            targetSize.height / windowSize.height
        )
        let scale = max(1, backingScale)
        // Capping at 1 keeps us from capturing above the window's own size.
        var pixels = CGSize(
            width: windowSize.width * min(fit, 1) * scale,
            height: windowSize.height * min(fit, 1) * scale
        )

        let longest = max(pixels.width, pixels.height)
        if longest > pixelCeiling {
            let shrink = pixelCeiling / longest
            pixels = CGSize(width: pixels.width * shrink, height: pixels.height * shrink)
        }
        return (max(1, Int(pixels.width.rounded())), max(1, Int(pixels.height.rounded())))
    }

    /// Blurs an image once, up front.
    ///
    /// The backdrop used to carry a SwiftUI `.blur` modifier, which re-runs a
    /// full-screen gaussian every time the view redraws — including on every
    /// frame of a drag. Baking it in makes the blur a one-off cost when the
    /// overlay opens.
    static func blurred(_ image: CGImage, radius: Double) -> CGImage? {
        let source = CIImage(cgImage: image)
        // Clamping first stops the edges fading to transparent as the blur
        // samples beyond the image bounds.
        guard let filter = CIFilter(name: "CIGaussianBlur", parameters: [
            kCIInputImageKey: source.clampedToExtent(),
            kCIInputRadiusKey: radius
        ]), let output = filter.outputImage else { return nil }

        return blurContext.createCGImage(output, from: source.extent)
    }

    /// Kept, because setting one up costs more than the blur itself.
    private static let blurContext = CIContext(options: [.useSoftwareRenderer: false])

    /// Captures the desktop picture alone, by filtering out every window at or
    /// above the normal layer.
    ///
    /// This is what lets the overlay show a dimmed *desktop* the way native
    /// Mission Control does, rather than a blurred smear of the windows that
    /// happen to be underneath it.
    static func captureDesktop(display: SCDisplay, excluding windows: [SCWindow]) async -> CGImage? {
        let filter = SCContentFilter(display: display, excludingWindows: windows)
        let configuration = SCStreamConfiguration()
        configuration.width = display.width
        configuration.height = display.height
        configuration.showsCursor = false

        return try? await CaptureTimeout.run {
            try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        }
    }
}

/// Gives up on a ScreenCaptureKit call that never answers.
///
/// Seen for real: now and then a call simply doesn't return. The refresh loop
/// awaits each one, so a single stall froze the overview for the rest of the
/// session. Cancelling doesn't help, hence walking away from the call instead.
enum CaptureTimeout {
    struct Expired: Error {}

    static func run<T>(
        after limit: Duration = .seconds(2),
        _ work: @escaping () async throws -> T
    ) async throws -> T {
        let pending = OSAllocatedUnfairLock<CheckedContinuation<T, Error>?>(uncheckedState: nil)
        // Whichever finishes first takes the continuation; the other finds nil.
        let finish: (Result<T, Error>) -> Void = { result in
            let waiting = pending.withLockUnchecked { state in
                defer { state = nil }
                return state
            }
            waiting?.resume(with: result)
        }
        return try await withCheckedThrowingContinuation { continuation in
            pending.withLockUnchecked { $0 = continuation }
            let timer = Task.detached {
                try await Task.sleep(for: limit)
                finish(.failure(Expired()))
            }
            Task.detached {
                do { finish(.success(try await work())) } catch { finish(.failure(error)) }
                timer.cancel()
            }
        }
    }
}
