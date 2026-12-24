import CoreGraphics
import CryptoKit
import Foundation
import Vision

/// One OCR text line recognized via Apple Vision (`VNRecognizeTextRequest`),
/// normalized to top-left window-local point coordinates.
struct OCRLine: Equatable, Sendable {
    let text: String
    let confidence: Double
    /// Top-left origin bounding box in window-local points.
    let bounds: CGRect

    var center: CGPoint { CGPoint(x: bounds.midX, y: bounds.midY) }

    var json: Arguments {
        [
            "text": text,
            "x": Self.round1(bounds.minX),
            "y": Self.round1(bounds.minY),
            "width": Self.round1(bounds.width),
            "height": Self.round1(bounds.height),
            "confidence": Self.round3(confidence),
        ]
    }

    private static func round1(_ value: CGFloat) -> Double {
        (Double(value) * 10.0).rounded() / 10.0
    }

    private static func round3(_ value: Double) -> Double {
        (value * 1000.0).rounded() / 1000.0
    }
}

struct OCRResult: Equatable, Sendable {
    let lines: [OCRLine]
    let signature: String
    let elapsedMs: Int
    let source: String
    let regionPoints: CGRect?
}

enum OCRTargetMatchMode: String, Equatable, Sendable {
    case contains
    case exact
    case regex
}

/// Declarative OCR click target supporting either shorthand string (`"Send"`)
/// or structured object (`{ text, match?: "contains"|"exact"|"regex", region?: {...} }`).
/// Fails closed with `OCR_NOT_FOUND` or `OCR_AMBIGUOUS` (never blindly clicks first match).
struct OCRTarget: Equatable, Sendable {
    let text: String
    let match: OCRTargetMatchMode
    let region: ScreenshotRegion?

    init(text: String, match: OCRTargetMatchMode = .contains, region: ScreenshotRegion? = nil) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw OpenCUError("INVALID_ARGUMENT", "ocrTarget.text must be a nonempty string")
        }
        if match == .regex {
            do {
                _ = try NSRegularExpression(pattern: trimmed)
            } catch {
                throw OpenCUError("INVALID_ARGUMENT", "ocrTarget regex is invalid: \(error.localizedDescription)")
            }
        }
        self.text = trimmed
        self.match = match
        self.region = region
    }

    static func parse(_ raw: Any, fieldName: String = "ocrTarget") throws -> OCRTarget {
        if let text = raw as? String {
            return try OCRTarget(text: text)
        }
        guard let dict = raw as? Arguments else {
            throw OpenCUError("INVALID_ARGUMENT", "\(fieldName) must be a nonempty string or object { text, match?, region? }")
        }
        let allowed: Set<String> = ["text", "match", "region"]
        for key in dict.keys where !allowed.contains(key) {
            throw OpenCUError("INVALID_ARGUMENT", "Unknown field \(key) in \(fieldName); allowed fields are text, match, region")
        }
        guard let text = dict["text"] as? String else {
            throw OpenCUError("INVALID_ARGUMENT", "\(fieldName).text must be a nonempty string")
        }
        let mode: OCRTargetMatchMode
        if let rawMatch = dict["match"], !(rawMatch is NSNull) {
            guard let modeStr = rawMatch as? String, let parsed = OCRTargetMatchMode(rawValue: modeStr) else {
                throw OpenCUError("INVALID_ARGUMENT", "\(fieldName).match must be one of contains, exact, regex")
            }
            mode = parsed
        } else {
            mode = .contains
        }
        let region = try ScreenshotRegion.parse(dict["region"])
        return try OCRTarget(text: text, match: mode, region: region)
    }

    var json: Arguments {
        var out: Arguments = ["text": text, "match": match.rawValue]
        if let region {
            out["region"] = ["x": region.x, "y": region.y, "width": region.width, "height": region.height]
        }
        return out
    }

    var summary: String {
        var parts = ["text=\(String(reflecting: text))"]
        if match != .contains { parts.append("match=\(match.rawValue)") }
        if let region {
            parts.append("region=(\(region.x),\(region.y),\(region.width)x\(region.height))")
        }
        return "{\(parts.joined(separator: ", "))}"
    }
}

/// On-device Apple Vision OCR (`zh-Hans` + `en-US`, ANE-accelerated, zero third-party deps)
/// plus deterministic incremental signature and fail-closed target matching.
enum VisionOCR {
    static let defaultLanguages = ["zh-Hans", "en-US"]

    /// Converts a Vision normalized bounding box (bottom-left origin in `[0, 1]`)
    /// into top-left origin window-local points inside `regionPoints`.
    static func windowLocalRect(visionBox: CGRect, in regionPoints: CGRect) -> CGRect {
        let topLeftNormY = 1.0 - visionBox.origin.y - visionBox.size.height
        return CGRect(
            x: regionPoints.minX + visionBox.origin.x * regionPoints.width,
            y: regionPoints.minY + topLeftNormY * regionPoints.height,
            width: visionBox.size.width * regionPoints.width,
            height: visionBox.size.height * regionPoints.height
        )
    }

    /// Canonical reading-order sort (top-to-bottom within 8pt bands, then left-to-right).
    static func canonicalSort(_ lines: [OCRLine]) -> [OCRLine] {
        lines.sorted { lhs, rhs in
            let rowA = Int((lhs.bounds.midY / 8.0).rounded())
            let rowB = Int((rhs.bounds.midY / 8.0).rounded())
            if rowA != rowB { return rowA < rowB }
            if abs(lhs.bounds.minX - rhs.bounds.minX) > 2.0 {
                return lhs.bounds.minX < rhs.bounds.minX
            }
            return lhs.text < rhs.text
        }
    }

    /// Computes a jitter-tolerant SHA-256 signature (`ocr1:<16 hex>`) over sorted text lines
    /// and coarse 16pt vertical bands so identical UI frames produce identical signatures
    /// while text additions, removals or moves always produce a distinct signature.
    static func computeSignature(lines: [OCRLine]) -> String {
        let sorted = canonicalSort(lines)
        let canonical = sorted.map { line -> String in
            let band = Int((line.bounds.midY / 16.0).rounded())
            let cleaned = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return "\(band):\(cleaned)"
        }.joined(separator: "\n")
        let digest = SHA256.hash(data: Data(canonical.utf8))
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return "ocr1:\(hex)"
    }

    /// Computes added and removed text lines between two OCR snapshots (multiset diff).
    static func textDiff(previous: [OCRLine], current: [OCRLine]) -> (added: [String], removed: [String]) {
        var prevCounts: [String: Int] = [:]
        for line in previous {
            let t = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { prevCounts[t, default: 0] += 1 }
        }
        var currCounts: [String: Int] = [:]
        for line in current {
            let t = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { currCounts[t, default: 0] += 1 }
        }
        var added: [String] = []
        var remPrev = prevCounts
        for line in current {
            let t = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { continue }
            if let c = remPrev[t], c > 0 {
                remPrev[t] = c - 1
            } else {
                added.append(t)
            }
        }
        var removed: [String] = []
        var remCurr = currCounts
        for line in previous {
            let t = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { continue }
            if let c = remCurr[t], c > 0 {
                remCurr[t] = c - 1
            } else {
                removed.append(t)
            }
        }
        return (added, removed)
    }

    /// Formats the structured OCR JSON metadata and compact human/LLM text summary.
    /// When `sinceSignature` matches `result.signature`, returns minimal `{ changed: false, ocrSignature }`
    /// with zero redundant line payloads.
    static func formatPayload(
        result: OCRResult,
        sinceSignature: String? = nil,
        previousLines: [OCRLine]? = nil
    ) -> (json: Arguments, summaryText: String) {
        if let since = sinceSignature, since == result.signature {
            let payload: Arguments = [
                "changed": false,
                "ocrSignature": result.signature,
                "lineCount": result.lines.count,
                "elapsedMs": result.elapsedMs,
                "source": result.source,
            ]
            return (payload, "OCR unchanged (signature: \(result.signature), \(result.lines.count) lines).")
        }

        var payload: Arguments = [
            "changed": true,
            "ocrSignature": result.signature,
            "lineCount": result.lines.count,
            "elapsedMs": result.elapsedMs,
            "source": result.source,
            "lines": result.lines.map(\.json),
        ]
        if let region = result.regionPoints {
            payload["region"] = [
                "x": (Double(region.minX) * 10).rounded() / 10,
                "y": (Double(region.minY) * 10).rounded() / 10,
                "width": (Double(region.width) * 10).rounded() / 10,
                "height": (Double(region.height) * 10).rounded() / 10,
            ]
        }
        var diffLines: [String] = []
        if let previousLines {
            let diff = textDiff(previous: previousLines, current: result.lines)
            if !diff.added.isEmpty {
                payload["added"] = diff.added
                diffLines.append("OCR added: \(diff.added.map { String(reflecting: $0) }.joined(separator: ", "))")
            }
            if !diff.removed.isEmpty {
                payload["removed"] = diff.removed
                diffLines.append("OCR removed: \(diff.removed.map { String(reflecting: $0) }.joined(separator: ", "))")
            }
        }

        var textLines = ["OCR (signature: \(result.signature), \(result.lines.count) lines, \(result.elapsedMs) ms, source: \(result.source)):"]
        textLines.append(contentsOf: diffLines)
        for line in result.lines {
            let x = Int(line.bounds.minX.rounded())
            let y = Int(line.bounds.minY.rounded())
            let w = Int(line.bounds.width.rounded())
            let h = Int(line.bounds.height.rounded())
            let conf = String(format: "%.2f", line.confidence)
            textLines.append("  \(String(reflecting: line.text)) @(\(x), \(y), \(w)x\(h), conf=\(conf))")
        }
        return (payload, textLines.joined(separator: "\n"))
    }

    /// Matches an `OCRTarget` against recognized lines. Fails closed on 0 matches (`OCR_NOT_FOUND`)
    /// or >1 matches (`OCR_AMBIGUOUS`, listing all candidates with coordinates — never guesses first).
    static func matchTarget(
        _ target: OCRTarget,
        in lines: [OCRLine],
        windowSize: CGSize,
        stepNumber: Int? = nil,
        stepsCompleted: Int? = nil
    ) throws -> OCRLine {
        let localWindow = CGRect(origin: .zero, size: windowSize)
        let resolvedRegion = try target.region?.resolve(in: localWindow)
        let scoped: [OCRLine]
        if let resolvedRegion {
            scoped = lines.filter { resolvedRegion.contains($0.center) || resolvedRegion.intersects($0.bounds) }
        } else {
            scoped = lines
        }

        let regex: NSRegularExpression? = target.match == .regex ? (try? NSRegularExpression(pattern: target.text)) : nil
        let matches = scoped.filter { line in
            let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            switch target.match {
            case .exact:
                return trimmed == target.text
            case .contains:
                return line.text.contains(target.text)
            case .regex:
                guard let regex else { return false }
                let nsRange = NSRange(line.text.startIndex..<line.text.endIndex, in: line.text)
                return regex.firstMatch(in: line.text, range: nsRange) != nil
            }
        }

        var baseDetails: Arguments = ["ocrTarget": target.json]
        if let stepNumber { baseDetails["failedStep"] = stepNumber }
        if let stepsCompleted { baseDetails["stepsCompleted"] = stepsCompleted }
        let prefix = stepNumber.map { "Action \($0) failed: " } ?? ""

        if matches.isEmpty {
            baseDetails["matchCount"] = 0
            baseDetails["visibleLines"] = Array(scoped.prefix(20).map(\.text))
            throw OpenCUError(
                "OCR_NOT_FOUND",
                "\(prefix)OCR target \(target.summary) matched 0 lines. Halting without guessing; read fresh state or adjust target/region.",
                details: baseDetails
            )
        }
        if matches.count > 1 {
            baseDetails["matchCount"] = matches.count
            baseDetails["candidates"] = matches.map(\.json)
            let preview = matches.prefix(6).map {
                "\(String(reflecting: $0.text))@(\(Int($0.bounds.midX.rounded())),\(Int($0.bounds.midY.rounded())))"
            }.joined(separator: ", ")
            throw OpenCUError(
                "OCR_AMBIGUOUS",
                "\(prefix)OCR target \(target.summary) is ambiguous (\(matches.count) matches: \(preview)). Halting without clicking; refine text, use match: \"exact\", or narrow region.",
                details: baseDetails
            )
        }
        return matches[0]
    }

    /// Runs on-device Apple Vision OCR on a `CGImage` (optionally cropped to `region` first).
    /// When `locateSubstring` is provided, uses `VNRecognizedText.boundingBox(for:)` to return
    /// tight substring bounds for lines containing that substring.
    static func recognize(
        image: CGImage,
        windowSize: CGSize,
        region: ScreenshotRegion? = nil,
        source: String = "image",
        languages: [String] = defaultLanguages,
        locateSubstring: String? = nil
    ) async throws -> OCRResult {
        guard image.width > 0, image.height > 0, windowSize.width > 0, windowSize.height > 0 else {
            throw OpenCUError("OCR_FAILED", "Image or window dimensions are invalid for OCR.")
        }
        let fullLocal = CGRect(origin: .zero, size: windowSize)
        let targetImage: CGImage
        let activeRegionPoints: CGRect
        if let region {
            let local = try region.resolve(in: fullLocal)
            let sx = CGFloat(image.width) / windowSize.width
            let sy = CGFloat(image.height) / windowSize.height
            let cropX = max(0, min(image.width - 1, Int((local.minX * sx).rounded(.down))))
            let cropY = max(0, min(image.height - 1, Int((local.minY * sy).rounded(.down))))
            let cropW = max(1, min(image.width - cropX, Int((local.width * sx).rounded(.up))))
            let cropH = max(1, min(image.height - cropY, Int((local.height * sy).rounded(.up))))
            guard let cropped = image.cropping(to: CGRect(x: cropX, y: cropY, width: cropW, height: cropH)) else {
                throw OpenCUError("OCR_FAILED", "Could not crop image to the requested OCR region.")
            }
            targetImage = cropped
            activeRegionPoints = CGRect(
                x: CGFloat(cropX) / sx,
                y: CGFloat(cropY) / sy,
                width: CGFloat(cropW) / sx,
                height: CGFloat(cropH) / sy
            )
        } else {
            targetImage = image
            activeRegionPoints = fullLocal
        }

        let started = ProcessInfo.processInfo.systemUptime
        let rawLines: [OCRLine] = try await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLanguages = languages
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            let handler = VNImageRequestHandler(cgImage: targetImage, options: [:])
            try handler.perform([request])
            let observations = request.results ?? []
            var out: [OCRLine] = []
            out.reserveCapacity(observations.count)
            for obs in observations {
                guard let candidate = obs.topCandidates(1).first else { continue }
                let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                var visionBox = obs.boundingBox
                if let sub = locateSubstring, !sub.isEmpty,
                   let range = candidate.string.range(of: sub),
                   let subBox = try? candidate.boundingBox(for: range)?.boundingBox {
                    visionBox = subBox
                }
                let localBounds = Self.windowLocalRect(visionBox: visionBox, in: activeRegionPoints)
                out.append(OCRLine(text: text, confidence: Double(candidate.confidence), bounds: localBounds))
            }
            return Self.canonicalSort(out)
        }.value

        let elapsedMs = max(0, Int(((ProcessInfo.processInfo.systemUptime - started) * 1000.0).rounded()))
        let signature = computeSignature(lines: rawLines)
        return OCRResult(
            lines: rawLines,
            signature: signature,
            elapsedMs: elapsedMs,
            source: source,
            regionPoints: region != nil ? activeRegionPoints : nil
        )
    }
}
