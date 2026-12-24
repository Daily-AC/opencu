import CoreGraphics
import Foundation
import ImageIO

/// Bounded polling for Chromium/Electron `AXWebArea` availability instead of a blind sleep.
enum WebAccessibilityPoll {
    static let defaultInterval: TimeInterval = 0.025
    static let defaultTimeout: TimeInterval = 1.0

    /// Leaf and chrome roles that cannot contain an `AXWebArea`.
    static let nonWebContainerRoles: Set<String> = [
        "AXButton", "AXStaticText", "AXImage", "AXTextField", "AXTextArea",
        "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
        "AXMenuBar", "AXMenuBarItem", "AXMenu", "AXMenuItem", "AXToolbar",
        "AXIncrementor", "AXSlider", "AXProgressIndicator", "AXValueIndicator",
        "AXScrollBar", "AXSplitter", "AXBusyIndicator", "AXRuler", "AXMatte",
    ]

    struct Outcome: Equatable {
        let ready: Bool
        let checks: Int
        let elapsedMs: Double
    }

    static func hasWebArea<Node: Hashable>(
        root: Node,
        maxDepth: Int = 16,
        maxNodes: Int = 256,
        maxChildren: Int = 64,
        role: (Node) -> String?,
        children: (Node, Int) -> [Node]
    ) -> Bool {
        var queue: [(Node, Int)] = [(root, 0)]
        var head = 0
        var visited: Set<Node> = [root]
        while head < queue.count, visited.count <= maxNodes {
            let (node, depth) = queue[head]
            head += 1
            guard let nodeRole = role(node) else { continue }
            if nodeRole == "AXWebArea" { return true }
            if depth >= maxDepth || nonWebContainerRoles.contains(nodeRole) { continue }
            let remaining = maxNodes - visited.count
            if remaining <= 0 { break }
            let limit = min(maxChildren, remaining)
            for child in children(node, limit) {
                if visited.insert(child).inserted {
                    queue.append((child, depth + 1))
                }
            }
        }
        return false
    }

    static func waitForWebArea(
        timeout: TimeInterval = defaultTimeout,
        interval: TimeInterval = defaultInterval,
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        sleep: (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        },
        probe: () throws -> Bool
    ) async throws -> Outcome {
        let started = now()
        let deadline = started + max(0, timeout)
        var checks = 0
        while true {
            try Task.checkCancellation()
            checks += 1
            if try probe() {
                return Outcome(ready: true, checks: checks, elapsedMs: max(0, (now() - started) * 1000))
            }
            let remaining = deadline - now()
            if remaining <= 0 {
                return Outcome(ready: false, checks: checks, elapsedMs: max(0, (now() - started) * 1000))
            }
            try await sleep(min(max(0.001, interval), remaining))
        }
    }
}

struct ScreenshotRegion: Equatable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    static func parse(_ raw: Any?) throws -> ScreenshotRegion? {
        guard let raw, !(raw is NSNull) else { return nil }
        guard let dict = raw as? Arguments else {
            throw OpenCUError("INVALID_ARGUMENT", "region must be an object with finite x, y, width and height")
        }
        let allowed: Set<String> = ["x", "y", "width", "height"]
        if dict.keys.contains(where: { !allowed.contains($0) }) {
            throw OpenCUError("INVALID_ARGUMENT", "region accepts only x, y, width and height")
        }
        let x = try finiteNumber(dict, "x")
        let y = try finiteNumber(dict, "y")
        let width = try finiteNumber(dict, "width")
        let height = try finiteNumber(dict, "height")
        guard x >= 0, y >= 0, width > 0, height > 0 else {
            throw OpenCUError("INVALID_ARGUMENT", "region requires x >= 0, y >= 0, width > 0 and height > 0")
        }
        return ScreenshotRegion(x: x, y: y, width: width, height: height)
    }

    /// Resolves either normalized [0, 1] or window-local point coordinates into a window-local rect.
    func resolve(in bounds: CGRect) throws -> CGRect {
        guard bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0 else {
            throw OpenCUError("WINDOW_BOUNDS_UNAVAILABLE", "Window bounds are required to resolve a screenshot region")
        }
        let epsilon = 1e-6
        if x <= 1.0 && y <= 1.0 && width <= 1.0 && height <= 1.0 {
            guard x + width <= 1.0 + epsilon, y + height <= 1.0 + epsilon else {
                throw OpenCUError("INVALID_ARGUMENT", "Normalized region coordinates must satisfy x + width <= 1 and y + height <= 1")
            }
            let clampedW = min(1.0 - x, width)
            let clampedH = min(1.0 - y, height)
            guard clampedW > 0, clampedH > 0 else {
                throw OpenCUError("INVALID_ARGUMENT", "region width and height must be positive")
            }
            return CGRect(
                x: x * bounds.width,
                y: y * bounds.height,
                width: clampedW * bounds.width,
                height: clampedH * bounds.height
            )
        }
        guard x < bounds.width, y < bounds.height,
              x + width <= bounds.width + 1.0, y + height <= bounds.height + 1.0 else {
            throw OpenCUError("INVALID_ARGUMENT", "region must lie within the observed window bounds (\(Int(bounds.width.rounded())) x \(Int(bounds.height.rounded())) points)")
        }
        let right = min(bounds.width, x + width)
        let bottom = min(bounds.height, y + height)
        guard right > x, bottom > y else {
            throw OpenCUError("INVALID_ARGUMENT", "region width and height must be positive")
        }
        return CGRect(x: x, y: y, width: right - x, height: bottom - y)
    }
}

struct CaptureOptions: Equatable {
    var lossless: Bool = false
    var region: ScreenshotRegion? = nil

    static func parse(_ args: Arguments) throws -> CaptureOptions {
        var lossless = false
        if let raw = args["lossless"], !(raw is NSNull) {
            guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                throw OpenCUError("INVALID_ARGUMENT", "lossless must be a boolean")
            }
            lossless = number.boolValue
        }
        let region = try ScreenshotRegion.parse(args["region"])
        return CaptureOptions(lossless: lossless, region: region)
    }
}

struct OCROptions: Equatable {
    var includeOCR: Bool = false
    var sinceSignature: String? = nil

    var requested: Bool { includeOCR || sinceSignature != nil }

    static func parse(_ args: Arguments) throws -> OCROptions {
        var includeOCR = false
        if let raw = args["includeOCR"], !(raw is NSNull) {
            guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                throw OpenCUError("INVALID_ARGUMENT", "includeOCR must be a boolean")
            }
            includeOCR = number.boolValue
        }
        var since: String? = nil
        if let raw = args["ocrSinceSignature"], !(raw is NSNull) {
            guard let str = raw as? String, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw OpenCUError("INVALID_ARGUMENT", "ocrSinceSignature must be a nonempty string")
            }
            since = str.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return OCROptions(includeOCR: includeOCR, sinceSignature: since)
    }
}

enum ScreenshotGeometry {
    static let maxDefaultEdge: Int = 1280
    static let defaultJpegQuality: CGFloat = 0.80
    static let maxCaptureEdge: Int = 16_384
    static let maxCapturePixels: Int = 64_000_000

    struct CapturePlan: Equatable {
        let captureWidth: Int
        let captureHeight: Int
        let cropRect: CGRect?
        let outputWidth: Int
        let outputHeight: Int
        let screenshotBounds: CGRect
        let localRegionPoints: CGRect?
        let lossless: Bool
    }

    static func plan(bounds: CGRect, scale: CGFloat, options: CaptureOptions = CaptureOptions()) throws -> CapturePlan {
        guard scale.isFinite, scale > 0,
              bounds.origin.x.isFinite, bounds.origin.y.isFinite,
              bounds.width.isFinite, bounds.height.isFinite,
              bounds.width > 0, bounds.height > 0 else {
            throw OpenCUError("SCREENSHOT_TOO_LARGE", "This window has unusable dimensions for capture.")
        }
        let localRegion = try options.region?.resolve(in: bounds)

        let captureWidth: Int
        let captureHeight: Int
        if options.lossless {
            captureWidth = Int((bounds.width * scale).rounded())
            captureHeight = Int((bounds.height * scale).rounded())
        } else {
            let referenceEdge = localRegion.map { max($0.width, $0.height) } ?? max(bounds.width, bounds.height)
            let desiredScale: CGFloat = referenceEdge > CGFloat(maxDefaultEdge)
                ? CGFloat(maxDefaultEdge) / referenceEdge
                : 1.0
            let effectiveScale = min(scale, desiredScale)
            captureWidth = max(1, Int((bounds.width * effectiveScale).rounded()))
            captureHeight = max(1, Int((bounds.height * effectiveScale).rounded()))
        }

        guard captureWidth >= 1, captureHeight >= 1,
              captureWidth <= maxCaptureEdge, captureHeight <= maxCaptureEdge,
              captureWidth * captureHeight <= maxCapturePixels else {
            throw OpenCUError("SCREENSHOT_TOO_LARGE", "This window is too large to capture. Resize the intended window or request text-only state.")
        }

        guard let local = localRegion else {
            return CapturePlan(
                captureWidth: captureWidth,
                captureHeight: captureHeight,
                cropRect: nil,
                outputWidth: captureWidth,
                outputHeight: captureHeight,
                screenshotBounds: bounds,
                localRegionPoints: nil,
                lossless: options.lossless
            )
        }

        let sx = CGFloat(captureWidth) / bounds.width
        let sy = CGFloat(captureHeight) / bounds.height
        let cropX = min(captureWidth - 1, max(0, Int((local.minX * sx).rounded())))
        let cropY = min(captureHeight - 1, max(0, Int((local.minY * sy).rounded())))
        let rawW = max(1, Int((local.width * sx).rounded()))
        let rawH = max(1, Int((local.height * sy).rounded()))
        let cropW = min(captureWidth - cropX, options.lossless ? rawW : min(maxDefaultEdge, rawW))
        let cropH = min(captureHeight - cropY, options.lossless ? rawH : min(maxDefaultEdge, rawH))

        let cropRect = CGRect(x: cropX, y: cropY, width: cropW, height: cropH)
        // Derive screenshotBounds directly from the exact integer pixel crop so
        // CursorMotion.screenPoint maps cropped pixels back to screen points with 0 drift.
        let screenshotBounds = CGRect(
            x: bounds.minX + CGFloat(cropX) * bounds.width / CGFloat(captureWidth),
            y: bounds.minY + CGFloat(cropY) * bounds.height / CGFloat(captureHeight),
            width: CGFloat(cropW) * bounds.width / CGFloat(captureWidth),
            height: CGFloat(cropH) * bounds.height / CGFloat(captureHeight)
        )
        return CapturePlan(
            captureWidth: captureWidth,
            captureHeight: captureHeight,
            cropRect: cropRect,
            outputWidth: cropW,
            outputHeight: cropH,
            screenshotBounds: screenshotBounds,
            localRegionPoints: CGRect(
                x: screenshotBounds.minX - bounds.minX,
                y: screenshotBounds.minY - bounds.minY,
                width: screenshotBounds.width,
                height: screenshotBounds.height
            ),
            lossless: options.lossless
        )
    }
}

enum ScreenshotEncoder {
    struct EncodedImage {
        let data: Data
        let mimeType: String
        let width: Int
        let height: Int
    }

    static func cropIfNeeded(_ image: CGImage, plan: ScreenshotGeometry.CapturePlan) throws -> CGImage {
        guard let cropRect = plan.cropRect else { return image }
        guard let cropped = image.cropping(to: cropRect),
              cropped.width == plan.outputWidth, cropped.height == plan.outputHeight else {
            throw OpenCUError("SCREENSHOT_ENCODING_FAILED", "Could not crop the captured window image to the requested region.")
        }
        return cropped
    }

    static func encode(_ image: CGImage, lossless: Bool, quality: CGFloat = ScreenshotGeometry.defaultJpegQuality) throws -> EncodedImage {
        let data = NSMutableData()
        let uti: CFString = lossless ? ("public.png" as CFString) : ("public.jpeg" as CFString)
        let mimeType = lossless ? "image/png" : "image/jpeg"
        guard let destination = CGImageDestinationCreateWithData(data, uti, 1, nil) else {
            throw OpenCUError("SCREENSHOT_ENCODING_FAILED", "Could not prepare the window \(lossless ? "PNG" : "JPEG") image.")
        }
        let properties: CFDictionary? = lossless ? nil : ([kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        CGImageDestinationAddImage(destination, image, properties)
        guard CGImageDestinationFinalize(destination) else {
            throw OpenCUError("SCREENSHOT_ENCODING_FAILED", "Could not encode the window \(lossless ? "PNG" : "JPEG") image.")
        }
        return EncodedImage(data: data as Data, mimeType: mimeType, width: image.width, height: image.height)
    }
}
