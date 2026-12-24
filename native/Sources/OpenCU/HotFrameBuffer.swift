import CoreGraphics
import Foundation

/// One crisp 1x virtual-display frame captured from the owned ScreenCaptureKit stream.
/// Stored in `HotFrameRingBuffer` with monotonic sequence, uptime timestamp and display geometry
/// so FrameGate, Vision OCR and 1x screenshots can sample unoccluded windows without per-poll
/// `SCShareableContent` / `SCScreenshotManager` round-trips.
struct HotFrame: @unchecked Sendable {
    let sequence: UInt64
    let displayID: CGDirectDisplayID
    let displayBounds: CGRect
    let image: CGImage
    let capturedAt: TimeInterval

    var pixelWidth: Int { image.width }
    var pixelHeight: Int { image.height }
    var scaleX: CGFloat { displayBounds.width > 0 ? CGFloat(pixelWidth) / displayBounds.width : 1 }
    var scaleY: CGFloat { displayBounds.height > 0 ? CGFloat(pixelHeight) / displayBounds.height : 1 }
}

/// Bounded thread-safe ring buffer of recent virtual-display frames.
/// Dropping oldest frames keeps memory strictly bounded (default 3 frames), and `clear()`
/// immediately releases all backing `CGImage` allocations when the virtual display stops.
final class HotFrameRingBuffer: @unchecked Sendable {
    struct Stats: Equatable {
        let count: Int
        let capacity: Int
        let latestSequence: UInt64
        let totalFramesReceived: UInt64
        let latestWidth: Int?
        let latestHeight: Int?
        let latestCapturedAt: TimeInterval?
        let lastIdleConfirmedAt: TimeInterval?
    }

    let capacity: Int
    private let lock = NSLock()
    private var frames: [HotFrame] = []
    private var nextSequence: UInt64 = 1
    private var totalFrames: UInt64 = 0
    private var lastIdleAt: TimeInterval?

    init(capacity: Int = 3) {
        self.capacity = max(1, capacity)
        self.frames.reserveCapacity(self.capacity)
    }

    @discardableResult
    func push(
        displayID: CGDirectDisplayID,
        displayBounds: CGRect,
        image: CGImage,
        capturedAt: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> HotFrame {
        lock.lock()
        let frame = HotFrame(
            sequence: nextSequence,
            displayID: displayID,
            displayBounds: displayBounds,
            image: image,
            capturedAt: capturedAt
        )
        nextSequence &+= 1
        totalFrames &+= 1
        lastIdleAt = capturedAt
        if frames.count >= capacity {
            frames.removeFirst(frames.count - capacity + 1)
        }
        frames.append(frame)
        lock.unlock()
        return frame
    }

    func noteIdleConfirmed(at timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.lock()
        lastIdleAt = timestamp
        lock.unlock()
    }

    func latest(for displayID: CGDirectDisplayID? = nil) -> HotFrame? {
        lock.lock()
        defer { lock.unlock() }
        guard let displayID else { return frames.last }
        return frames.last(where: { $0.displayID == displayID })
    }

    func recent(limit: Int = 3) -> [HotFrame] {
        lock.lock()
        defer { lock.unlock() }
        guard limit > 0 else { return [] }
        return Array(frames.suffix(limit))
    }

    func clear() {
        lock.lock()
        frames.removeAll(keepingCapacity: false)
        lastIdleAt = nil
        lock.unlock()
    }

    var stats: Stats {
        lock.lock()
        defer { lock.unlock() }
        let last = frames.last
        return Stats(
            count: frames.count,
            capacity: capacity,
            latestSequence: last?.sequence ?? 0,
            totalFramesReceived: totalFrames,
            latestWidth: last?.pixelWidth,
            latestHeight: last?.pixelHeight,
            latestCapturedAt: last?.capturedAt,
            lastIdleConfirmedAt: lastIdleAt
        )
    }
}

/// Pure geometry and occlusion checks for safely cropping an exact window from a display hot frame.
enum HotFrameGeometry {
    struct AboveWindowRecord: Equatable {
        let id: CGWindowID
        let layer: Int
        let alpha: Double
        let frame: CGRect
    }

    /// Computes the integer pixel crop rectangle (top-left origin, matching `CGImage.cropping(to:)`)
    /// for a window contained within the virtual display. Returns `nil` if the window extends
    /// outside the display by more than 1 pt or geometry is invalid.
    static func windowCropRect(
        windowBounds: CGRect,
        displayBounds: CGRect,
        pixelWidth: Int,
        pixelHeight: Int
    ) -> CGRect? {
        guard pixelWidth > 0, pixelHeight > 0,
              displayBounds.width > 0, displayBounds.height > 0,
              windowBounds.width > 0, windowBounds.height > 0,
              displayBounds.origin.x.isFinite, displayBounds.origin.y.isFinite,
              displayBounds.width.isFinite, displayBounds.height.isFinite,
              windowBounds.origin.x.isFinite, windowBounds.origin.y.isFinite,
              windowBounds.width.isFinite, windowBounds.height.isFinite else {
            return nil
        }
        let tolerance: CGFloat = 1.0
        guard windowBounds.minX >= displayBounds.minX - tolerance,
              windowBounds.minY >= displayBounds.minY - tolerance,
              windowBounds.maxX <= displayBounds.maxX + tolerance,
              windowBounds.maxY <= displayBounds.maxY + tolerance else {
            return nil
        }
        let scaleX = CGFloat(pixelWidth) / displayBounds.width
        let scaleY = CGFloat(pixelHeight) / displayBounds.height
        let x0 = max(0, min(pixelWidth - 1, Int(((windowBounds.minX - displayBounds.minX) * scaleX).rounded())))
        let y0 = max(0, min(pixelHeight - 1, Int(((windowBounds.minY - displayBounds.minY) * scaleY).rounded())))
        let x1 = max(x0 + 1, min(pixelWidth, Int(((windowBounds.maxX - displayBounds.minX) * scaleX).rounded())))
        let y1 = max(y0 + 1, min(pixelHeight, Int(((windowBounds.maxY - displayBounds.minY) * scaleY).rounded())))
        guard x1 > x0, y1 > y0 else { return nil }
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    /// Crops a window image from a display hot frame and returns its exact mapped screen bounds
    /// so downstream coordinate conversions remain within 1 pt (0 pt at 1x).
    static func cropWindow(
        from frame: HotFrame,
        windowBounds: CGRect
    ) -> (image: CGImage, cropRect: CGRect, mappedBounds: CGRect)? {
        guard let cropRect = windowCropRect(
            windowBounds: windowBounds,
            displayBounds: frame.displayBounds,
            pixelWidth: frame.pixelWidth,
            pixelHeight: frame.pixelHeight
        ),
              let cropped = frame.image.cropping(to: cropRect) else {
            return nil
        }
        let invScaleX = frame.displayBounds.width / CGFloat(frame.pixelWidth)
        let invScaleY = frame.displayBounds.height / CGFloat(frame.pixelHeight)
        let mappedBounds = CGRect(
            x: frame.displayBounds.minX + cropRect.minX * invScaleX,
            y: frame.displayBounds.minY + cropRect.minY * invScaleY,
            width: cropRect.width * invScaleX,
            height: cropRect.height * invScaleY
        )
        return (cropped, cropRect, mappedBounds)
    }

    /// Returns true if any visible window stacked above `windowID` overlaps `windowBounds`.
    /// When occluded, callers must fall back to per-window single-frame capture.
    static func isWindowOccluded(
        windowID: CGWindowID,
        windowBounds: CGRect,
        aboveWindows: [AboveWindowRecord]
    ) -> Bool {
        guard windowBounds.width > 0, windowBounds.height > 0 else { return true }
        for candidate in aboveWindows {
            if candidate.id == windowID { continue }
            if candidate.layer < 0 || candidate.alpha <= 0.01 { continue }
            let overlap = candidate.frame.intersection(windowBounds)
            if !overlap.isNull && overlap.width > 1 && overlap.height > 1 {
                return true
            }
        }
        return false
    }

    /// Scales a `CGImage` cleanly into a new BGRA `CGImage` of the requested pixel dimensions.
    static func resize(_ image: CGImage, width: Int, height: Int, quality: CGInterpolationQuality = .medium) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        if image.width == width && image.height == height { return image }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue).union(.byteOrder32Little)
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else { return nil }
        context.interpolationQuality = quality
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}
