import Foundation
import ScreenCaptureKit

@main
struct CapturePolicyChecks {
    static func main() {
        var checks = 0
        func expect(_ condition: Bool, _ message: String) {
            precondition(condition, message)
            checks += 1
        }
        var preview = AgentDesktopCapturePolicy()
        expect(!preview.requestStop(), "Never-started preview needs no stopCapture")
        preview.begin(); preview.stopped()
        expect(!preview.requestStop(), "Terminal stream loss cleans up without stopping again")
        preview.begin(); expect(preview.started(), "Start admits one stream")
        expect(preview.requestStop() && !preview.requestStop(), "Repeated stop never repeats completed capture teardown")
        preview.begin(); _ = preview.requestStop()
        expect(!preview.started(), "Late start after cancellation must be torn down")
        let alreadyStopped = NSError(domain: SCStreamErrorDomain, code: SCStreamError.attemptToStopStreamState.rawValue)
        expect(AgentDesktopCapturePolicy.alreadyStopped(alreadyStopped), "Already-stopped SCK error is terminal success")
        expect(AgentDesktopCapturePolicy.personStopped(NSError(domain: SCStreamErrorDomain, code: SCStreamError.userStopped.rawValue)), "System stop sharing is a person stop")
        expect(!AgentDesktopCapturePolicy.personStopped(NSError(domain: SCStreamErrorDomain, code: SCStreamError.internalError.rawValue)), "Other capture failures remain desktop loss")
        // Use the SDK's actual domain rather than assuming its spelling.
        expect(!AgentDesktopCapturePolicy.personStopped(NSError(domain: "unrelated", code: -3817)), "Other domains cannot forge a person-stop classification")
        let previewSize = AgentDesktopCapturePolicy.previewSize(width: 3456, height: 2234)
        expect(previewSize.width == 960 && previewSize.height == 620, "Preview capture is bounded before delivery, preserving aspect ratio")
        expect(AgentDesktopCapturePolicy.previewSize(width: 640, height: 480).width == 640, "Small previews are not upscaled")
        let full = AgentDesktopCapturePolicy.previewSize(width: 3456, height: 2234, fit: CGSize(width: 3456, height: 2160))
        expect(full.height == 2160 && full.width == 3341, "A full-screen preview follows the visible pixels, preserving aspect ratio")
        expect(AgentDesktopCapturePolicy.previewSize(width: 3456, height: 2234, fit: CGSize(width: 7000, height: 5000)).width == 3456, "The preview never exceeds the display's own pixels")

        // Hot frame 1x buffer sizing, ring buffer lifecycle, 0pt window crop, and occlusion detection.
        let hot1x = AgentDesktopCapturePolicy.hotBufferSize(logicalWidth: 1728, logicalHeight: 1085, nativeWidth: 3456, nativeHeight: 2170)
        expect(hot1x.width == 1728 && hot1x.height == 1085, "Hot buffer captures crisp 1x logical pixels on Retina virtual displays")
        let hotSmall = AgentDesktopCapturePolicy.hotBufferSize(logicalWidth: 1200, logicalHeight: 800, nativeWidth: 1200, nativeHeight: 800)
        expect(hotSmall.width == 1200 && hotSmall.height == 800, "Hot buffer preserves 1x display dimensions")
        let hotCapped = AgentDesktopCapturePolicy.hotBufferSize(logicalWidth: 2000, logicalHeight: 1000, nativeWidth: 1000, nativeHeight: 500)
        expect(hotCapped.width == 1000 && hotCapped.height == 500, "Hot buffer never upscales beyond native backing pixels")

        func makeColorImage(width: Int, height: Int, r: CGFloat, g: CGFloat, b: CGFloat) -> CGImage {
            let cs = CGColorSpaceCreateDeviceRGB()
            let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: info)!
            ctx.setFillColor(red: r, green: g, blue: b, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            return ctx.makeImage()!
        }

        let ring = HotFrameRingBuffer(capacity: 3)
        expect(ring.latest() == nil && ring.stats.count == 0, "Empty ring buffer reports zero buffered frames")
        let displayBounds = CGRect(x: 1728, y: 1117, width: 1000, height: 800)
        for i in 1...5 {
            let img = makeColorImage(width: 1000, height: 800, r: CGFloat(i) * 0.1, g: 0.2, b: 0.3)
            let frame = ring.push(displayID: 77, displayBounds: displayBounds, image: img, capturedAt: Double(i))
            expect(frame.sequence == UInt64(i), "Ring buffer sequence increments monotonically")
        }
        expect(ring.stats.count == 3 && ring.stats.totalFramesReceived == 5 && ring.stats.latestSequence == 5,
               "Ring buffer bounds frame count to capacity 3 while tracking total frames")
        expect(ring.recent(limit: 3).map(\.sequence) == [3, 4, 5], "Oldest frames are evicted first")
        ring.noteIdleConfirmed(at: 99.5)
        expect(ring.stats.latestSequence == 5 && ring.stats.lastIdleConfirmedAt == 99.5,
               "Idle confirmation records timestamp without allocating or bumping sequence")

        // Exact 1x crop geometry (top-left display coordinates -> CGImage top-left pixel coordinates)
        let cs = CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let canvas = CGContext(data: nil, width: 1000, height: 800, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: info)!
        canvas.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 1000, height: 800))
        // Paint green at top-left window rect (local x=100, y=50, w=200, h=150) => Quartz bottom-left y = 800 - 50 - 150 = 600
        canvas.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
        canvas.fill(CGRect(x: 100, y: 600, width: 200, height: 150))
        let pushedCanvas = ring.push(displayID: 77, displayBounds: displayBounds, image: canvas.makeImage()!, capturedAt: 10.0)
        let winBounds = CGRect(x: 1728 + 100, y: 1117 + 50, width: 200, height: 150)
        let cropped = HotFrameGeometry.cropWindow(from: pushedCanvas, windowBounds: winBounds)
        expect(cropped != nil && cropped!.image.width == 200 && cropped!.image.height == 150,
               "HotFrameGeometry crops exact 1x window dimensions")
        expect(abs(cropped!.mappedBounds.minX - winBounds.minX) < 0.01 && abs(cropped!.mappedBounds.minY - winBounds.minY) < 0.01,
               "HotFrameGeometry mapped bounds preserve 0pt coordinate precision")
        var rgba = [UInt8](repeating: 0, count: 4)
        let probe = CGContext(data: &rgba, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        probe.draw(cropped!.image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        expect(rgba[1] > 240 && rgba[0] < 15 && rgba[2] < 15, "Cropped hot frame samples exact top-left window content")
        // Out-of-display and partially off-display windows fail closed to nil (triggering single-window fallback)
        expect(HotFrameGeometry.windowCropRect(windowBounds: CGRect(x: 100, y: 100, width: 200, height: 150),
                                               displayBounds: displayBounds, pixelWidth: 1000, pixelHeight: 800) == nil,
               "Window on another display returns nil for hot-frame crop")
        expect(HotFrameGeometry.windowCropRect(windowBounds: CGRect(x: 1728 + 900, y: 1117 + 50, width: 200, height: 150),
                                               displayBounds: displayBounds, pixelWidth: 1000, pixelHeight: 800) == nil,
               "Partially off-display window returns nil for hot-frame crop")

        // Occlusion checks: self, transparent, background-layer and non-overlapping ignored; visible overlap detected
        let aboveIgnored = [
            HotFrameGeometry.AboveWindowRecord(id: 10, layer: 0, alpha: 1.0, frame: winBounds),
            HotFrameGeometry.AboveWindowRecord(id: 11, layer: -1, alpha: 1.0, frame: winBounds),
            HotFrameGeometry.AboveWindowRecord(id: 12, layer: 0, alpha: 0.0, frame: winBounds),
            HotFrameGeometry.AboveWindowRecord(id: 13, layer: 0, alpha: 1.0, frame: CGRect(x: 1728 + 400, y: 1117 + 400, width: 100, height: 100)),
        ]
        expect(!HotFrameGeometry.isWindowOccluded(windowID: 10, windowBounds: winBounds, aboveWindows: aboveIgnored),
               "Unoccluded window is eligible for hot-frame reuse")
        let occluder = HotFrameGeometry.AboveWindowRecord(id: 14, layer: 0, alpha: 0.9, frame: CGRect(x: 1728 + 150, y: 1117 + 80, width: 100, height: 100))
        expect(HotFrameGeometry.isWindowOccluded(windowID: 10, windowBounds: winBounds, aboveWindows: aboveIgnored + [occluder]),
               "Overlapping visible window above forces single-window fallback")

        ring.clear()
        expect(ring.latest() == nil && ring.stats.count == 0, "clear() immediately releases all buffered hot frames")
        print("\(checks) preview lifecycle/error/size and hot-frame buffer checks passed; no capture or GUI access")
    }
}
