import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

// MARK: - Semantic Element Matching

/// Semantic element selector used by `wait_for_change` predicates and in-Swift
/// `run_actions` steps. Fails closed with `MACRO_DRIFT` when missing, disabled,
/// or ambiguous (> 1 match); never falls back to raw coordinates.
struct SemanticTarget: Equatable, Hashable {
    let role: String?
    let title: String?
    let identifier: String?

    init(role: String? = nil, title: String? = nil, identifier: String? = nil) throws {
        let cleanRole = role?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanID = identifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cleanRole, cleanRole.isEmpty {
            throw OpenCUError("INVALID_ARGUMENT", "target.role must be a nonempty string")
        }
        if let cleanTitle, cleanTitle.isEmpty {
            throw OpenCUError("INVALID_ARGUMENT", "target.title must be a nonempty string")
        }
        if let cleanID, cleanID.isEmpty {
            throw OpenCUError("INVALID_ARGUMENT", "target.identifier must be a nonempty string")
        }
        guard cleanRole != nil || cleanTitle != nil || cleanID != nil else {
            throw OpenCUError("INVALID_ARGUMENT", "Semantic target requires at least one of role, title, or identifier")
        }
        self.role = cleanRole
        self.title = cleanTitle
        self.identifier = cleanID
    }

    static func parse(_ raw: Any, fieldName: String = "target") throws -> SemanticTarget {
        guard let dict = raw as? Arguments else {
            throw OpenCUError("INVALID_ARGUMENT", "\(fieldName) must be an object with role, title, and/or identifier")
        }
        let allowed: Set<String> = ["role", "title", "identifier"]
        for key in dict.keys where !allowed.contains(key) {
            throw OpenCUError("INVALID_ARGUMENT", "Unknown field \(key) in \(fieldName); allowed fields are role, title, identifier")
        }
        func optionalStringField(_ key: String) throws -> String? {
            guard let value = dict[key], !(value is NSNull) else { return nil }
            guard let string = value as? String else {
                throw OpenCUError("INVALID_ARGUMENT", "\(fieldName).\(key) must be a string")
            }
            return string
        }
        return try SemanticTarget(
            role: try optionalStringField("role"),
            title: try optionalStringField("title"),
            identifier: try optionalStringField("identifier")
        )
    }

    /// Normalizes AX roles such as "AXButton", "Button", "Static Text", "AXStaticText".
    static func canonicalRole(_ raw: String) -> String {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if cleaned.hasPrefix("ax") && cleaned.count > 2 {
            cleaned.removeFirst(2)
        }
        return cleaned.filter { $0.isLetter || $0.isNumber }
    }

    func matches(_ element: ObservedElementSummary) -> Bool {
        if let role, Self.canonicalRole(element.role) != Self.canonicalRole(role) {
            return false
        }
        if let title {
            let titleMatches = element.title == title
            let descriptionMatches = element.description == title
            if !titleMatches && !descriptionMatches {
                return false
            }
        }
        if let identifier, element.identifier != identifier {
            return false
        }
        return true
    }

    var json: Arguments {
        var out: Arguments = [:]
        if let role { out["role"] = role }
        if let title { out["title"] = title }
        if let identifier { out["identifier"] = identifier }
        return out
    }

    var summary: String {
        var parts: [String] = []
        if let role { parts.append("role=\(String(reflecting: role))") }
        if let title { parts.append("title=\(String(reflecting: title))") }
        if let identifier { parts.append("identifier=\(String(reflecting: identifier))") }
        return "{\(parts.joined(separator: ", "))}"
    }
}

/// Pure, immutable summary of one observed Accessibility element, populated
/// during `MacObserver` traversal with zero extra AX IPC calls.
struct ObservedElementSummary: Equatable {
    let index: Int
    let role: String
    let subrole: String?
    let title: String?
    let description: String?
    let identifier: String?
    let value: String?
    let enabled: Bool
    let lineText: String
    let frame: CGRect?

    init(
        index: Int,
        role: String,
        subrole: String? = nil,
        title: String? = nil,
        description: String? = nil,
        identifier: String? = nil,
        value: String? = nil,
        enabled: Bool = true,
        lineText: String = "",
        frame: CGRect? = nil
    ) {
        self.index = index
        self.role = role
        self.subrole = subrole
        self.title = title
        self.description = description
        self.identifier = identifier
        self.value = value
        self.enabled = enabled
        self.lineText = lineText
        self.frame = frame
    }

    var isDialogOrAlert: Bool {
        ChangeWatcherPolicy.isDialog(role: role, subrole: subrole)
    }

    func containsText(_ needle: String) -> Bool {
        if !lineText.isEmpty && lineText.contains(needle) { return true }
        if let title, title.contains(needle) { return true }
        if let description, description.contains(needle) { return true }
        if let value, value.contains(needle) { return true }
        return false
    }
}

/// Pure summary of a modal sheet, dialog, or alert attached to or owned by the target app.
struct DialogSummary: Equatable, Hashable {
    let id: String
    let role: String
    let subrole: String?
    let title: String?
    let identifier: String?
    let text: String?

    init(
        id: String,
        role: String,
        subrole: String? = nil,
        title: String? = nil,
        identifier: String? = nil,
        text: String? = nil
    ) {
        self.id = id
        self.role = role
        self.subrole = subrole
        self.title = title
        self.identifier = identifier
        self.text = text
    }

    func containsText(_ needle: String) -> Bool {
        if let title, title.contains(needle) { return true }
        if let text, text.contains(needle) { return true }
        return false
    }

    var json: Arguments {
        var out: Arguments = ["id": id, "role": role]
        if let subrole { out["subrole"] = subrole }
        if let title { out["title"] = title }
        if let identifier { out["identifier"] = identifier }
        if let text { out["text"] = text }
        return out
    }
}

enum SemanticMatchResult: Equatable {
    case matched(ObservedElementSummary)
    case missing
    case disabled(ObservedElementSummary)
    case ambiguous([ObservedElementSummary])
}

enum SemanticMatcher {
    static func findMatches(_ target: SemanticTarget, in elements: [ObservedElementSummary]) -> [ObservedElementSummary] {
        elements.filter { target.matches($0) }
    }

    static func resolve(
        _ target: SemanticTarget,
        in elements: [ObservedElementSummary],
        requireEnabled: Bool = true
    ) -> SemanticMatchResult {
        let matches = findMatches(target, in: elements)
        if matches.isEmpty { return .missing }
        if matches.count > 1 { return .ambiguous(matches) }
        let single = matches[0]
        if requireEnabled && !single.enabled { return .disabled(single) }
        return .matched(single)
    }

    static func requireUnique(
        _ target: SemanticTarget,
        in elements: [ObservedElementSummary],
        requireEnabled: Bool = true,
        stepNumber: Int? = nil,
        stepsCompleted: Int? = nil
    ) throws -> ObservedElementSummary {
        var baseDetails: Arguments = ["target": target.json]
        if let stepNumber { baseDetails["failedStep"] = stepNumber }
        if let stepsCompleted { baseDetails["stepsCompleted"] = stepsCompleted }
        let prefix = stepNumber.map { "Action \($0) failed: " } ?? ""

        switch resolve(target, in: elements, requireEnabled: requireEnabled) {
        case .matched(let element):
            return element
        case .missing:
            baseDetails["driftReason"] = "missing"
            baseDetails["matchCount"] = 0
            throw OpenCUError(
                "MACRO_DRIFT",
                "\(prefix)Semantic target \(target.summary) matched 0 live elements. Halting without guessing coordinates; read fresh state.",
                details: baseDetails
            )
        case .disabled(let element):
            baseDetails["driftReason"] = "disabled"
            baseDetails["matchCount"] = 1
            baseDetails["matchedIndex"] = element.index
            throw OpenCUError(
                "MACRO_DRIFT",
                "\(prefix)Semantic target \(target.summary) matched element [\(element.index)], but it is disabled. Halting without sending input.",
                details: baseDetails
            )
        case .ambiguous(let matches):
            baseDetails["driftReason"] = "ambiguous"
            baseDetails["matchCount"] = matches.count
            baseDetails["matchedIndexes"] = matches.map(\.index)
            throw OpenCUError(
                "MACRO_DRIFT",
                "\(prefix)Semantic target \(target.summary) is ambiguous (\(matches.count) live matches: \(matches.map { "[\($0.index)]" }.joined(separator: ", "))). Halting without guessing; refine role/title/identifier or read fresh state.",
                details: baseDetails
            )
        }
    }
}

enum ChangeWatcherPolicy {
    static let dialogRoles: Set<String> = [kAXSheetRole, "AXDialog", "AXAlert", "AXSystemDialog"]
    static let dialogSubroles: Set<String> = ["AXDialog", "AXSystemDialog", "AXSheet", "AXAlert", "AXStandardDialog"]

    static func isDialog(role: String?, subrole: String?) -> Bool {
        if let role, dialogRoles.contains(role) { return true }
        if let subrole, dialogSubroles.contains(subrole) { return true }
        return false
    }
}

// MARK: - FrameGate (160x120 Luma MAD Visual Gate)

/// Compact 8-bit grayscale luma buffer (default 160x120 = 19,200 bytes) for
/// sub-millisecond local change detection on canvas regions.
struct LumaFrame: Equatable {
    static let defaultWidth = 160
    static let defaultHeight = 120

    let width: Int
    let height: Int
    let pixels: [UInt8]

    init(width: Int = defaultWidth, height: Int = defaultHeight, pixels: [UInt8]) throws {
        guard width > 0, height > 0, pixels.count == width * height else {
            throw OpenCUError("INVALID_ARGUMENT", "LumaFrame dimensions (\(width)x\(height)) must match pixel buffer length (\(pixels.count))")
        }
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    /// Convenience factory for deterministic uniform frames in tests/benchmarks.
    static func solid(_ value: UInt8, width: Int = defaultWidth, height: Int = defaultHeight) -> LumaFrame {
        try! LumaFrame(width: width, height: height, pixels: [UInt8](repeating: value, count: width * height))
    }
}

/// Region of interest normalized to [0, 1] in both axes.
struct NormalizedROI: Equatable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    init(x: Double, y: Double, width: Double, height: Double) throws {
        guard x.isFinite, y.isFinite, width.isFinite, height.isFinite,
              x >= 0, y >= 0, x < 1, y < 1, width > 0, height > 0 else {
            throw OpenCUError("INVALID_ARGUMENT", "Normalized ROI requires 0 <= x,y < 1 and positive width,height")
        }
        self.x = x
        self.y = y
        self.width = min(width, 1.0 - x)
        self.height = min(height, 1.0 - y)
    }

    var isFullFrame: Bool {
        x <= 0.0001 && y <= 0.0001 && width >= 0.9999 && height >= 0.9999
    }
}

enum RegionROI: Equatable {
    case fullWindow
    case normalized(NormalizedROI)
    case pixels(CGRect)

    var normalizedForFrameGate: NormalizedROI? {
        switch self {
        case .fullWindow, .pixels: return nil
        case .normalized(let roi): return roi.isFullFrame ? nil : roi
        }
    }
}

enum FrameGate {
    /// Default MAD threshold: 1% of full [0, 255] luma range (~2.55 luma levels),
    /// ignoring sub-1% noise such as blinking carets or ticking clocks.
    static let defaultThreshold: Double = 0.01
    static let defaultSettleMs: Double = 300.0
    /// 8x8 local tile grid (64 tiles; 20x15 px per tile on 160x120 frames) catches
    /// localized light-mode UI transitions (e.g. 0.2%-0.6% full-frame MAD) while
    /// ignoring single-tile noise and tiny blinking carets.
    static let tileGridCols: Int = 8
    static let tileGridRows: Int = 8
    static let defaultTileThresholdMultiplier: Double = 2.0
    static let defaultLocalMinMADMultiplier: Double = 0.15
    static let defaultMinChangedTiles: Int = 2

    struct DiffMetrics: Equatable {
        let mad: Double
        let changedTiles: Int
        let totalTiles: Int
        let maxTileMAD: Double
        let tileThreshold: Double
        let changed: Bool
    }

    static func tileThreshold(for threshold: Double) -> Double {
        min(1.0, threshold * defaultTileThresholdMultiplier)
    }

    static func localMinMAD(for threshold: Double) -> Double {
        threshold * defaultLocalMinMADMultiplier
    }

    /// Evaluates full-ROI luma MAD together with an 8x8 tile grid in one pass.
    /// Triggers when `fullMAD >= threshold`, OR when at least `minChangedTiles`
    /// tiles exceed `tileThreshold(for: threshold)` and aggregate `fullMAD`
    /// clears `localMinMAD(for: threshold)` (suppressing boundary-straddling
    /// blinking carets and single-tile clock ticks while catching light-mode
    /// room switches, focus rings, and short text edits).
    static func evaluateDiff(
        _ a: LumaFrame,
        _ b: LumaFrame,
        threshold: Double = defaultThreshold,
        roi: NormalizedROI? = nil,
        minChangedTiles: Int = defaultMinChangedTiles
    ) -> DiffMetrics {
        let totalTiles = tileGridCols * tileGridRows
        let tThreshold = tileThreshold(for: threshold)
        guard a.width == b.width, a.height == b.height, a.width > 0, a.height > 0 else {
            return DiffMetrics(
                mad: 1.0,
                changedTiles: totalTiles,
                totalTiles: totalTiles,
                maxTileMAD: 1.0,
                tileThreshold: tThreshold,
                changed: true
            )
        }

        let x0: Int
        let y0: Int
        let x1: Int
        let y1: Int
        if let roi, !roi.isFullFrame {
            x0 = max(0, min(a.width - 1, Int((roi.x * Double(a.width)).rounded(.down))))
            y0 = max(0, min(a.height - 1, Int((roi.y * Double(a.height)).rounded(.down))))
            x1 = max(x0 + 1, min(a.width, Int(((roi.x + roi.width) * Double(a.width)).rounded(.up))))
            y1 = max(y0 + 1, min(a.height, Int(((roi.y + roi.height) * Double(a.height)).rounded(.up))))
        } else {
            x0 = 0
            y0 = 0
            x1 = a.width
            y1 = a.height
        }

        let roiW = x1 - x0
        let roiH = y1 - y0
        let totalPixels = roiW * roiH
        guard totalPixels > 0 else {
            return DiffMetrics(mad: 0.0, changedTiles: 0, totalTiles: 0, maxTileMAD: 0.0, tileThreshold: tThreshold, changed: false)
        }

        // Regions smaller than the 8x8 grid fall back to pure MAD without tile subdivision.
        guard roiW >= tileGridCols, roiH >= tileGridRows else {
            let mad = computeMAD(a, b, roi: roi)
            return DiffMetrics(
                mad: mad,
                changedTiles: 0,
                totalTiles: 0,
                maxTileMAD: mad,
                tileThreshold: tThreshold,
                changed: mad >= threshold
            )
        }

        var totalSum: UInt64 = 0
        var changedTiles = 0
        var maxTileMAD = 0.0

        a.pixels.withUnsafeBufferPointer { bufA in
            b.pixels.withUnsafeBufferPointer { bufB in
                guard let pA = bufA.baseAddress, let pB = bufB.baseAddress else { return }
                let stride = a.width
                for tileRow in 0..<tileGridRows {
                    let ty0 = y0 &+ (tileRow &* roiH) / tileGridRows
                    let ty1 = y0 &+ ((tileRow &+ 1) &* roiH) / tileGridRows
                    for tileCol in 0..<tileGridCols {
                        let tx0 = x0 &+ (tileCol &* roiW) / tileGridCols
                        let tx1 = x0 &+ ((tileCol &+ 1) &* roiW) / tileGridCols
                        let tileW = tx1 &- tx0
                        let tilePixels = tileW &* (ty1 &- ty0)
                        guard tilePixels > 0 else { continue }
                        var tileSum: UInt64 = 0
                        let limit = tileW & ~3
                        for row in ty0..<ty1 {
                            let rowStart = row &* stride &+ tx0
                            var col = 0
                            while col < limit {
                                let idx = rowStart &+ col
                                let d0 = Int(pA[idx]) &- Int(pB[idx]); let m0 = d0 >> 63
                                let d1 = Int(pA[idx &+ 1]) &- Int(pB[idx &+ 1]); let m1 = d1 >> 63
                                let d2 = Int(pA[idx &+ 2]) &- Int(pB[idx &+ 2]); let m2 = d2 >> 63
                                let d3 = Int(pA[idx &+ 3]) &- Int(pB[idx &+ 3]); let m3 = d3 >> 63
                                tileSum &+= UInt64((d0 ^ m0) &- m0)
                                    &+ UInt64((d1 ^ m1) &- m1)
                                    &+ UInt64((d2 ^ m2) &- m2)
                                    &+ UInt64((d3 ^ m3) &- m3)
                                col &+= 4
                            }
                            while col < tileW {
                                let idx = rowStart &+ col
                                let d = Int(pA[idx]) &- Int(pB[idx])
                                let m = d >> 63
                                tileSum &+= UInt64((d ^ m) &- m)
                                col &+= 1
                            }
                        }
                        totalSum &+= tileSum
                        let tileMAD = Double(tileSum) / (Double(tilePixels) * 255.0)
                        if tileMAD > maxTileMAD { maxTileMAD = tileMAD }
                        if tileMAD >= tThreshold { changedTiles &+= 1 }
                    }
                }
            }
        }

        let fullMAD = Double(totalSum) / (Double(totalPixels) * 255.0)
        let changed = fullMAD >= threshold
            || (changedTiles >= minChangedTiles && fullMAD >= localMinMAD(for: threshold))
        return DiffMetrics(
            mad: fullMAD,
            changedTiles: changedTiles,
            totalTiles: totalTiles,
            maxTileMAD: maxTileMAD,
            tileThreshold: tThreshold,
            changed: changed
        )
    }

    /// Computes normalized Mean Absolute Difference in [0.0, 1.0] between two
    /// same-sized luma frames (optionally restricted to a normalized sub-ROI).
    /// Uses a branchless 8x-unrolled unsafe pointer loop for < 1 ms execution
    /// on 160x120 frames in both debug and release builds.
    static func computeMAD(_ a: LumaFrame, _ b: LumaFrame, roi: NormalizedROI? = nil) -> Double {
        guard a.width == b.width, a.height == b.height, a.width > 0, a.height > 0 else {
            return 1.0
        }
        if let roi, !roi.isFullFrame {
            let x0 = max(0, min(a.width - 1, Int((roi.x * Double(a.width)).rounded(.down))))
            let y0 = max(0, min(a.height - 1, Int((roi.y * Double(a.height)).rounded(.down))))
            let x1 = max(x0 + 1, min(a.width, Int(((roi.x + roi.width) * Double(a.width)).rounded(.up))))
            let y1 = max(y0 + 1, min(a.height, Int(((roi.y + roi.height) * Double(a.height)).rounded(.up))))
            let rowWidth = x1 - x0
            let pixelCount = rowWidth * (y1 - y0)
            guard pixelCount > 0 else { return 0.0 }
            var sum: UInt64 = 0
            a.pixels.withUnsafeBufferPointer { bufA in
                b.pixels.withUnsafeBufferPointer { bufB in
                    guard let pA = bufA.baseAddress, let pB = bufB.baseAddress else { return }
                    let stride = a.width
                    for row in y0..<y1 {
                        let rowStart = row &* stride &+ x0
                        var col = 0
                        let limit = rowWidth & ~7
                        while col < limit {
                            let idx = rowStart &+ col
                            let d0 = Int(pA[idx]) &- Int(pB[idx]); let m0 = d0 >> 63
                            let d1 = Int(pA[idx &+ 1]) &- Int(pB[idx &+ 1]); let m1 = d1 >> 63
                            let d2 = Int(pA[idx &+ 2]) &- Int(pB[idx &+ 2]); let m2 = d2 >> 63
                            let d3 = Int(pA[idx &+ 3]) &- Int(pB[idx &+ 3]); let m3 = d3 >> 63
                            let d4 = Int(pA[idx &+ 4]) &- Int(pB[idx &+ 4]); let m4 = d4 >> 63
                            let d5 = Int(pA[idx &+ 5]) &- Int(pB[idx &+ 5]); let m5 = d5 >> 63
                            let d6 = Int(pA[idx &+ 6]) &- Int(pB[idx &+ 6]); let m6 = d6 >> 63
                            let d7 = Int(pA[idx &+ 7]) &- Int(pB[idx &+ 7]); let m7 = d7 >> 63
                            sum &+= UInt64((d0 ^ m0) &- m0)
                                &+ UInt64((d1 ^ m1) &- m1)
                                &+ UInt64((d2 ^ m2) &- m2)
                                &+ UInt64((d3 ^ m3) &- m3)
                                &+ UInt64((d4 ^ m4) &- m4)
                                &+ UInt64((d5 ^ m5) &- m5)
                                &+ UInt64((d6 ^ m6) &- m6)
                                &+ UInt64((d7 ^ m7) &- m7)
                            col &+= 8
                        }
                        while col < rowWidth {
                            let idx = rowStart &+ col
                            let d = Int(pA[idx]) &- Int(pB[idx])
                            let m = d >> 63
                            sum &+= UInt64((d ^ m) &- m)
                            col &+= 1
                        }
                    }
                }
            }
            return Double(sum) / (Double(pixelCount) * 255.0)
        }

        let count = a.pixels.count
        guard count > 0 else { return 0.0 }
        var sum: UInt64 = 0
        a.pixels.withUnsafeBufferPointer { bufA in
            b.pixels.withUnsafeBufferPointer { bufB in
                guard let pA = bufA.baseAddress, let pB = bufB.baseAddress else { return }
                var i = 0
                let limit = count & ~7
                while i < limit {
                    let d0 = Int(pA[i]) &- Int(pB[i]); let m0 = d0 >> 63
                    let d1 = Int(pA[i &+ 1]) &- Int(pB[i &+ 1]); let m1 = d1 >> 63
                    let d2 = Int(pA[i &+ 2]) &- Int(pB[i &+ 2]); let m2 = d2 >> 63
                    let d3 = Int(pA[i &+ 3]) &- Int(pB[i &+ 3]); let m3 = d3 >> 63
                    let d4 = Int(pA[i &+ 4]) &- Int(pB[i &+ 4]); let m4 = d4 >> 63
                    let d5 = Int(pA[i &+ 5]) &- Int(pB[i &+ 5]); let m5 = d5 >> 63
                    let d6 = Int(pA[i &+ 6]) &- Int(pB[i &+ 6]); let m6 = d6 >> 63
                    let d7 = Int(pA[i &+ 7]) &- Int(pB[i &+ 7]); let m7 = d7 >> 63
                    sum &+= UInt64((d0 ^ m0) &- m0)
                        &+ UInt64((d1 ^ m1) &- m1)
                        &+ UInt64((d2 ^ m2) &- m2)
                        &+ UInt64((d3 ^ m3) &- m3)
                        &+ UInt64((d4 ^ m4) &- m4)
                        &+ UInt64((d5 ^ m5) &- m5)
                        &+ UInt64((d6 ^ m6) &- m6)
                        &+ UInt64((d7 ^ m7) &- m7)
                    i &+= 8
                }
                while i < count {
                    let d = Int(pA[i]) &- Int(pB[i])
                    let m = d >> 63
                    sum &+= UInt64((d ^ m) &- m)
                    i &+= 1
                }
            }
        }
        return Double(sum) / (Double(count) * 255.0)
    }

    /// Downscales a `CGImage` (optionally cropped to a ROI) into a 160x120 8-bit
    /// grayscale `LumaFrame` via CoreGraphics.
    static func downscaleToLuma(
        image: CGImage,
        roi: RegionROI = .fullWindow,
        targetWidth: Int = LumaFrame.defaultWidth,
        targetHeight: Int = LumaFrame.defaultHeight
    ) -> LumaFrame? {
        guard targetWidth > 0, targetHeight > 0, image.width > 0, image.height > 0 else { return nil }
        let source: CGImage
        switch roi {
        case .fullWindow:
            source = image
        case .normalized(let norm):
            let cropRect = CGRect(
                x: (norm.x * Double(image.width)).rounded(.down),
                y: (norm.y * Double(image.height)).rounded(.down),
                width: max(1, (norm.width * Double(image.width)).rounded(.up)),
                height: max(1, (norm.height * Double(image.height)).rounded(.up))
            ).intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
            guard !cropRect.isEmpty, let cropped = image.cropping(to: cropRect) else { return nil }
            source = cropped
        case .pixels(let rect):
            let cropRect = rect.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
            guard !cropRect.isEmpty, let cropped = image.cropping(to: cropRect) else { return nil }
            source = cropped
        }

        var pixels = [UInt8](repeating: 0, count: targetWidth * targetHeight)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        let ok = pixels.withUnsafeMutableBytes { rawBuffer -> Bool in
            guard let base = rawBuffer.baseAddress,
                  let context = CGContext(
                      data: base,
                      width: targetWidth,
                      height: targetHeight,
                      bitsPerComponent: 8,
                      bytesPerRow: targetWidth,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return false }
            context.interpolationQuality = .low
            context.draw(source, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
            return true
        }
        guard ok else { return nil }
        return try? LumaFrame(width: targetWidth, height: targetHeight, pixels: pixels)
    }

    struct ChangeGate {
        var baseline: LumaFrame?
        let threshold: Double
        let roi: NormalizedROI?
        private(set) var lastMAD: Double = 0
        private(set) var lastChangedTiles: Int = 0
        private(set) var lastMaxTileMAD: Double = 0

        init(threshold: Double = FrameGate.defaultThreshold, roi: NormalizedROI? = nil) {
            self.threshold = threshold
            self.roi = roi
        }

        mutating func seed(_ frame: LumaFrame) {
            baseline = frame
            lastMAD = 0
            lastChangedTiles = 0
            lastMaxTileMAD = 0
        }

        mutating func evaluate(_ frame: LumaFrame) -> (changed: Bool, mad: Double) {
            guard let baseline else {
                self.baseline = frame
                lastMAD = 0
                lastChangedTiles = 0
                lastMaxTileMAD = 0
                return (false, 0)
            }
            let diff = FrameGate.evaluateDiff(baseline, frame, threshold: threshold, roi: roi)
            lastMAD = diff.mad
            lastChangedTiles = diff.changedTiles
            lastMaxTileMAD = diff.maxTileMAD
            return (diff.changed, diff.mad)
        }
    }

    struct SettleGate {
        var anchor: LumaFrame?
        let threshold: Double
        let settleMs: Double
        let requireChange: Bool
        let roi: NormalizedROI?
        private(set) var lastMotionMs: Double?
        private(set) var sawChange: Bool = false
        private(set) var lastMAD: Double = 0
        private(set) var lastChangedTiles: Int = 0
        private(set) var lastMaxTileMAD: Double = 0

        init(
            threshold: Double = FrameGate.defaultThreshold,
            settleMs: Double = FrameGate.defaultSettleMs,
            requireChange: Bool = false,
            roi: NormalizedROI? = nil
        ) {
            self.threshold = threshold
            self.settleMs = settleMs
            self.requireChange = requireChange
            self.roi = roi
        }

        mutating func seed(_ frame: LumaFrame, atMs nowMs: Double) {
            anchor = frame
            lastMotionMs = nowMs
            lastMAD = 0
            lastChangedTiles = 0
            lastMaxTileMAD = 0
        }

        mutating func evaluate(_ frame: LumaFrame, atMs nowMs: Double) -> (settled: Bool, mad: Double, quietMs: Double) {
            guard let anchor, let lastMotion = lastMotionMs else {
                seed(frame, atMs: nowMs)
                return (false, 0, 0)
            }
            let diff = FrameGate.evaluateDiff(anchor, frame, threshold: threshold, roi: roi)
            lastMAD = diff.mad
            lastChangedTiles = diff.changedTiles
            lastMaxTileMAD = diff.maxTileMAD
            if diff.changed {
                // Visual shift above full or 8x8 local tile gate: advance anchor and reset settle timer.
                self.anchor = frame
                self.lastMotionMs = nowMs
                self.sawChange = true
                return (false, diff.mad, 0)
            }
            // Sub-threshold noise (e.g. blinking caret or single-tile clock): keep anchor and continue quiet clock.
            let quietMs = max(0, nowMs - lastMotion)
            let settled = (!requireChange || sawChange) && quietMs >= settleMs
            return (settled, diff.mad, quietMs)
        }
    }
}

// MARK: - Wait Predicates & Spec

struct RegionConfig: Equatable {
    let roi: RegionROI
    let threshold: Double

    init(roi: RegionROI = .fullWindow, threshold: Double = FrameGate.defaultThreshold) throws {
        guard threshold.isFinite, threshold > 0, threshold <= 1.0 else {
            throw OpenCUError("INVALID_ARGUMENT", "regionChanged.threshold must be in (0, 1]")
        }
        self.roi = roi
        self.threshold = threshold
    }
}

struct RegionSettleConfig: Equatable {
    let roi: RegionROI
    let threshold: Double
    let settleMs: Double
    let requireChange: Bool

    init(
        roi: RegionROI = .fullWindow,
        threshold: Double = FrameGate.defaultThreshold,
        settleMs: Double = FrameGate.defaultSettleMs,
        requireChange: Bool = false
    ) throws {
        guard threshold.isFinite, threshold > 0, threshold <= 1.0 else {
            throw OpenCUError("INVALID_ARGUMENT", "regionSettled.threshold must be in (0, 1]")
        }
        guard settleMs.isFinite, settleMs >= 0, settleMs <= 30_000 else {
            throw OpenCUError("INVALID_ARGUMENT", "regionSettled.settleMs must be between 0 and 30000")
        }
        self.roi = roi
        self.threshold = threshold
        self.settleMs = settleMs
        self.requireChange = requireChange
    }
}

enum WaitPredicate: Equatable {
    case textAppears([String])
    case textGone([String])
    case elementEnabled(SemanticTarget)
    case elementGone(SemanticTarget)
    case newDialog
    case regionChanged(RegionConfig)
    case regionSettled(RegionSettleConfig)

    var needsLuma: Bool {
        switch self {
        case .regionChanged, .regionSettled: return true
        default: return false
        }
    }

    var isPriorityLatch: Bool {
        switch self {
        case .newDialog, .textAppears: return true
        default: return false
        }
    }
}

struct WaitSpec: Equatable {
    static let maxTimeoutMs = 30_000
    static let defaultTimeoutMs = 5_000
    static let defaultPollIntervalMs = 100
    static let defaultCoalesceMs = 100

    let anyOf: [WaitPredicate]
    let timeoutMs: Int
    let pollIntervalMs: Int
    let coalesceMs: Int
    let includeScreenshot: Bool

    init(
        anyOf: [WaitPredicate],
        timeoutMs: Int = defaultTimeoutMs,
        pollIntervalMs: Int = defaultPollIntervalMs,
        coalesceMs: Int = defaultCoalesceMs,
        includeScreenshot: Bool = false
    ) throws {
        guard !anyOf.isEmpty else {
            throw OpenCUError("INVALID_ARGUMENT", "wait_for_change / until requires at least one predicate in anyOf")
        }
        guard (0...Self.maxTimeoutMs).contains(timeoutMs) else {
            throw OpenCUError("INVALID_ARGUMENT", "timeoutMs must be an integer between 0 and \(Self.maxTimeoutMs)")
        }
        guard (25...1000).contains(pollIntervalMs) else {
            throw OpenCUError("INVALID_ARGUMENT", "pollIntervalMs must be an integer between 25 and 1000")
        }
        guard (0...500).contains(coalesceMs) else {
            throw OpenCUError("INVALID_ARGUMENT", "coalesceMs must be an integer between 0 and 500")
        }
        self.anyOf = anyOf
        self.timeoutMs = timeoutMs
        self.pollIntervalMs = pollIntervalMs
        self.coalesceMs = coalesceMs
        self.includeScreenshot = includeScreenshot
    }

    var needsLuma: Bool { anyOf.contains(where: \.needsLuma) }
    var watchesNewDialog: Bool { anyOf.contains(.newDialog) }
    var watchesTextAppears: Bool {
        anyOf.contains {
            if case .textAppears = $0 { return true }
            return false
        }
    }

    var primaryCaptureROI: RegionROI {
        // When multiple region predicates share one capture, crop only if all use the same pixel ROI;
        // otherwise capture full window and let each gate apply its NormalizedROI.
        let rois: [RegionROI] = anyOf.compactMap { predicate in
            switch predicate {
            case .regionChanged(let cfg): return cfg.roi
            case .regionSettled(let cfg): return cfg.roi
            default: return nil
            }
        }
        guard let first = rois.first else { return .fullWindow }
        if rois.allSatisfy({ $0 == first }) { return first }
        return .fullWindow
    }

    static func parse(_ args: Arguments) throws -> WaitSpec {
        let timeoutMs = try optionalInt(args, keys: ["timeoutMs", "timeout_ms"]) ?? defaultTimeoutMs
        let pollIntervalMs = try optionalInt(args, keys: ["pollIntervalMs", "poll_interval_ms"]) ?? defaultPollIntervalMs
        let coalesceMs = try optionalInt(args, keys: ["coalesceMs", "coalesce_ms"]) ?? defaultCoalesceMs
        let includeScreenshot = (args["includeScreenshot"] ?? args["include_screenshot"]) as? Bool ?? false

        var predicates: [WaitPredicate] = []
        if let rawAnyOf = args["anyOf"] ?? args["any_of"] {
            guard let list = rawAnyOf as? [Any], !list.isEmpty else {
                throw OpenCUError("INVALID_ARGUMENT", "anyOf must be a nonempty array of predicate objects")
            }
            for item in list {
                guard let dict = item as? Arguments else {
                    throw OpenCUError("INVALID_ARGUMENT", "Each entry in anyOf must be an object")
                }
                let parsed = try parsePredicateClause(dict)
                guard !parsed.isEmpty else {
                    throw OpenCUError("INVALID_ARGUMENT", "Each entry in anyOf must specify at least one predicate")
                }
                predicates.append(contentsOf: parsed)
            }
        }
        predicates.append(contentsOf: try parsePredicateClause(args))
        return try WaitSpec(
            anyOf: predicates,
            timeoutMs: timeoutMs,
            pollIntervalMs: pollIntervalMs,
            coalesceMs: coalesceMs,
            includeScreenshot: includeScreenshot
        )
    }

    private static func optionalInt(_ args: Arguments, keys: [String]) throws -> Int? {
        for key in keys {
            guard let raw = args[key], !(raw is NSNull) else { continue }
            guard let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else {
                throw OpenCUError("INVALID_ARGUMENT", "\(key) must be an integer")
            }
            let val = num.doubleValue
            guard val.isFinite, val.rounded(.towardZero) == val, val >= Double(Int.min), val <= Double(Int.max) else {
                throw OpenCUError("INVALID_ARGUMENT", "\(key) must be an integer")
            }
            return Int(val)
        }
        return nil
    }

    private static func optionalDouble(_ args: Arguments, keys: [String]) throws -> Double? {
        for key in keys {
            guard let raw = args[key], !(raw is NSNull) else { continue }
            guard let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID(), num.doubleValue.isFinite else {
                throw OpenCUError("INVALID_ARGUMENT", "\(key) must be a finite number")
            }
            return num.doubleValue
        }
        return nil
    }

    private static func parseStringList(_ raw: Any, fieldName: String) throws -> [String] {
        guard let list = raw as? [Any], !list.isEmpty else {
            throw OpenCUError("INVALID_ARGUMENT", "\(fieldName) must be a nonempty array of strings")
        }
        var result: [String] = []
        result.reserveCapacity(list.count)
        for item in list {
            guard let str = item as? String, !str.isEmpty else {
                throw OpenCUError("INVALID_ARGUMENT", "\(fieldName) entries must be nonempty strings")
            }
            result.append(str)
        }
        return result
    }

    private static func parseROI(_ dict: Arguments, fieldName: String) throws -> RegionROI {
        let hasAny = dict["x"] != nil || dict["y"] != nil || dict["width"] != nil || dict["height"] != nil
        guard hasAny else { return .fullWindow }
        guard let x = try optionalDouble(dict, keys: ["x"]),
              let y = try optionalDouble(dict, keys: ["y"]),
              let w = try optionalDouble(dict, keys: ["width"]),
              let h = try optionalDouble(dict, keys: ["height"]),
              w > 0, h > 0, x >= 0, y >= 0 else {
            throw OpenCUError("INVALID_ARGUMENT", "\(fieldName) region requires finite x >= 0, y >= 0, width > 0, height > 0")
        }
        let space = ((dict["coordSpace"] ?? dict["coord_space"]) as? String)?.lowercased()
        if space == "pixel" || (space == nil && (x > 1 || y > 1 || w > 1 || h > 1)) {
            return .pixels(CGRect(x: x, y: y, width: w, height: h))
        }
        return .normalized(try NormalizedROI(x: x, y: y, width: w, height: h))
    }

    private static func parsePredicateClause(_ dict: Arguments) throws -> [WaitPredicate] {
        var clauses: [WaitPredicate] = []
        if let raw = dict["textAppears"] ?? dict["text_appears"], !(raw is NSNull) {
            clauses.append(.textAppears(try parseStringList(raw, fieldName: "textAppears")))
        }
        if let raw = dict["textGone"] ?? dict["text_gone"], !(raw is NSNull) {
            clauses.append(.textGone(try parseStringList(raw, fieldName: "textGone")))
        }
        if let raw = dict["elementEnabled"] ?? dict["element_enabled"], !(raw is NSNull) {
            clauses.append(.elementEnabled(try SemanticTarget.parse(raw, fieldName: "elementEnabled")))
        }
        if let raw = dict["elementGone"] ?? dict["element_gone"], !(raw is NSNull) {
            clauses.append(.elementGone(try SemanticTarget.parse(raw, fieldName: "elementGone")))
        }
        if let raw = dict["newDialog"] ?? dict["new_dialog"], !(raw is NSNull) {
            guard let flag = raw as? Bool else {
                throw OpenCUError("INVALID_ARGUMENT", "newDialog must be a boolean")
            }
            if flag { clauses.append(.newDialog) }
        }
        if let raw = dict["regionChanged"] ?? dict["region_changed"], !(raw is NSNull) {
            if let flag = raw as? Bool {
                if flag { clauses.append(.regionChanged(try RegionConfig())) }
            } else if let cfg = raw as? Arguments {
                let roi = try parseROI(cfg, fieldName: "regionChanged")
                let threshold = try optionalDouble(cfg, keys: ["threshold"]) ?? FrameGate.defaultThreshold
                clauses.append(.regionChanged(try RegionConfig(roi: roi, threshold: threshold)))
            } else {
                throw OpenCUError("INVALID_ARGUMENT", "regionChanged must be a boolean or region config object")
            }
        }
        if let raw = dict["regionSettled"] ?? dict["region_settled"], !(raw is NSNull) {
            if let flag = raw as? Bool {
                if flag { clauses.append(.regionSettled(try RegionSettleConfig())) }
            } else if let cfg = raw as? Arguments {
                let roi = try parseROI(cfg, fieldName: "regionSettled")
                let threshold = try optionalDouble(cfg, keys: ["threshold"]) ?? FrameGate.defaultThreshold
                let settleMs = try optionalDouble(cfg, keys: ["settleMs", "settle_ms"]) ?? FrameGate.defaultSettleMs
                let requireChange = (cfg["requireChange"] ?? cfg["require_change"]) as? Bool ?? false
                clauses.append(.regionSettled(try RegionSettleConfig(
                    roi: roi,
                    threshold: threshold,
                    settleMs: settleMs,
                    requireChange: requireChange
                )))
            } else {
                throw OpenCUError("INVALID_ARGUMENT", "regionSettled must be a boolean or settle config object")
            }
        }
        return clauses
    }
}

// MARK: - Events, Probes & Anti-Coalescing State Machine

/// Normalized AX event delivered either by native `AXObserverCreate` or by
/// synthetic unit-test harnesses.
struct WatchNotificationEvent: Equatable {
    let name: String
    let role: String?
    let subrole: String?
    let title: String?
    let description: String?
    let value: String?
    let identifier: String?
    let isTargetWindowDestroyed: Bool
    let isNewWindowReplacingTarget: Bool
    let timestampMs: Double

    init(
        name: String,
        role: String? = nil,
        subrole: String? = nil,
        title: String? = nil,
        description: String? = nil,
        value: String? = nil,
        identifier: String? = nil,
        isTargetWindowDestroyed: Bool = false,
        isNewWindowReplacingTarget: Bool = false,
        timestampMs: Double
    ) {
        self.name = name
        self.role = role
        self.subrole = subrole
        self.title = title
        self.description = description
        self.value = value
        self.identifier = identifier
        self.isTargetWindowDestroyed = isTargetWindowDestroyed
        self.isNewWindowReplacingTarget = isNewWindowReplacingTarget
        self.timestampMs = timestampMs
    }

    var isDialogEvent: Bool {
        name == kAXSheetCreatedNotification
            || ChangeWatcherPolicy.isDialog(role: role, subrole: subrole)
    }

    func matchingText(in needles: [String]) -> String? {
        for needle in needles {
            if let title, title.contains(needle) { return needle }
            if let description, description.contains(needle) { return needle }
            if let value, value.contains(needle) { return needle }
        }
        return nil
    }
}

/// One sampled state snapshot of the observed window during a wait.
struct WindowStateProbe: Equatable {
    let sameWindow: Bool
    let windowIdentity: String
    let elements: [ObservedElementSummary]
    let dialogs: [DialogSummary]
    let lumaFrame: LumaFrame?
    let timestampMs: Double

    init(
        sameWindow: Bool = true,
        windowIdentity: String,
        elements: [ObservedElementSummary] = [],
        dialogs: [DialogSummary] = [],
        lumaFrame: LumaFrame? = nil,
        timestampMs: Double
    ) {
        self.sameWindow = sameWindow
        self.windowIdentity = windowIdentity
        self.elements = elements
        self.dialogs = dialogs
        self.lumaFrame = lumaFrame
        self.timestampMs = timestampMs
    }
}

struct WaitMatch: Equatable {
    let reason: String
    let deltaSummary: String
    let matchedAtMs: Double
    let detail: [String: String]

    var detailArguments: Arguments {
        var out: Arguments = [:]
        for (k, v) in detail { out[k] = v }
        return out
    }
}

struct WaitResult: Equatable {
    let matched: Bool
    let reason: String
    let elapsedMs: Int
    let deltaSummary: String
    let latchedDetail: [String: String]?
    let wakeCount: Int
    let coalescedNoiseCount: Int
    let probeCount: Int

    var json: Arguments {
        var out: Arguments = [
            "matched": matched,
            "reason": reason,
            "elapsedMs": elapsedMs,
            "deltaSummary": deltaSummary,
            "wakeCount": wakeCount,
            "coalescedNoiseCount": coalescedNoiseCount,
            "probeCount": probeCount,
        ]
        if let latchedDetail, !latchedDetail.isEmpty {
            out["latchedDetail"] = latchedDetail
        }
        return out
    }
}

enum WatchEventDecision: Equatable {
    case alreadyLatched(WaitMatch)
    case matched(WaitMatch)
    case probeImmediately
    case probeCoalesced
    case coalesced
}

/// Deterministic, pure synchronous state machine for `wait_for_change` and inline `until`.
///
/// Key Issue #5 Anti-Coalescing Invariant:
/// - Noisy progress ticks (`kAXValueChangedNotification` not matching a priority
///   predicate) are coalesced within `spec.coalesceMs` with zero false wakes.
/// - Any new `AXSheet`/`AXDialog`/`AXAlert` (`kAXSheetCreatedNotification` or
///   dialog role/subrole) or matching `textAppears` event bypasses coalescing
///   and debounce/settle windows and latches IMMEDIATELY with zero drops.
struct ChangeWatcherStateMachine {
    let spec: WaitSpec
    let startedAtMs: Double

    private(set) var baselineWindowIdentity: String?
    private(set) var baselineDialogIDs: Set<String> = []
    private(set) var latched: WaitMatch?
    private(set) var wakeCount: Int = 0
    private(set) var coalescedNoiseCount: Int = 0
    private(set) var probeCount: Int = 0

    private var changeGates: [Int: FrameGate.ChangeGate] = [:]
    private var settleGates: [Int: FrameGate.SettleGate] = [:]
    private var lastCoalescedProbeMs: Double?

    init(spec: WaitSpec, startedAtMs: Double) {
        self.spec = spec
        self.startedAtMs = startedAtMs
        for (idx, predicate) in spec.anyOf.enumerated() {
            switch predicate {
            case .regionChanged(let cfg):
                changeGates[idx] = FrameGate.ChangeGate(threshold: cfg.threshold, roi: cfg.roi.normalizedForFrameGate)
            case .regionSettled(let cfg):
                settleGates[idx] = FrameGate.SettleGate(
                    threshold: cfg.threshold,
                    settleMs: cfg.settleMs,
                    requireChange: cfg.requireChange,
                    roi: cfg.roi.normalizedForFrameGate
                )
            default:
                break
            }
        }
    }

    mutating func ingestBaseline(_ probe: WindowStateProbe) throws -> WaitMatch? {
        guard probe.sameWindow else {
            throw OpenCUError("WINDOW_CHANGED", "The observed window is no longer active before wait started. Read fresh app state.")
        }
        baselineWindowIdentity = probe.windowIdentity
        baselineDialogIDs = Set(probe.dialogs.map(\.id))
        probeCount += 1
        lastCoalescedProbeMs = probe.timestampMs

        if let frame = probe.lumaFrame {
            for key in changeGates.keys { changeGates[key]?.seed(frame) }
            for key in settleGates.keys { settleGates[key]?.seed(frame, atMs: probe.timestampMs) }
        }

        // Immediate state predicates may already be satisfied at t=0 (e.g. an
        // action completed before wait_for_change started). `newDialog` and
        // `regionChanged` intentionally require a transition after baseline.
        if let match = evaluateImmediateStatePredicates(probe, allowNewDialog: false) {
            return latch(match)
        }
        if let match = evaluateSettleOnlyIfZeroWindow(probe) {
            return latch(match)
        }
        return nil
    }

    /// Processes an AXObserver notification event immediately.
    mutating func ingestEvent(_ event: WatchNotificationEvent) throws -> WatchEventDecision {
        if let latched { return .alreadyLatched(latched) }

        // 1. Priority Anti-Coalescing Latch: dialogs/sheets/alerts NEVER wait for debounce!
        if event.isDialogEvent {
            if let needle = matchingTextAppears(in: event) {
                var detail: [String: String] = ["text": needle, "event": event.name]
                if let role = event.role { detail["role"] = role }
                if let title = event.title { detail["title"] = title }
                let match = WaitMatch(
                    reason: "text_appears",
                    deltaSummary: "Latched textAppears \(String(reflecting: needle)) from immediate dialog event \(event.name)",
                    matchedAtMs: event.timestampMs,
                    detail: detail
                )
                return .matched(latch(match))
            }
            if spec.watchesNewDialog {
                var detail: [String: String] = ["event": event.name]
                if let role = event.role { detail["role"] = role }
                if let subrole = event.subrole { detail["subrole"] = subrole }
                if let title = event.title { detail["title"] = title }
                if let value = event.value { detail["text"] = value }
                let label = event.title ?? event.value ?? event.role ?? "dialog"
                let match = WaitMatch(
                    reason: "new_dialog",
                    deltaSummary: "Latched newDialog (\(label)) immediately on \(event.name)",
                    matchedAtMs: event.timestampMs,
                    detail: detail
                )
                return .matched(latch(match))
            }
            // Even if the alert text lives on a child AXStaticText inside the new sheet,
            // bypass coalescing so we immediately inspect its descendants.
            if spec.watchesTextAppears || hasElementPredicate {
                return .probeImmediately
            }
        }

        // 2. Priority Anti-Coalescing Latch: direct matching textAppears on any event!
        if let needle = matchingTextAppears(in: event) {
            var detail: [String: String] = ["text": needle, "event": event.name]
            if let role = event.role { detail["role"] = role }
            if let title = event.title { detail["title"] = title }
            let match = WaitMatch(
                reason: "text_appears",
                deltaSummary: "Latched textAppears \(String(reflecting: needle)) immediately on \(event.name)",
                matchedAtMs: event.timestampMs,
                detail: detail
            )
            return .matched(latch(match))
        }

        // 3. Target window destroyed or replaced by a non-dialog window -> WINDOW_CHANGED.
        if event.isTargetWindowDestroyed || event.isNewWindowReplacingTarget {
            throw OpenCUError("WINDOW_CHANGED", "The observed window was replaced or closed while waiting for change.")
        }

        // 4. Non-priority notifications (such as noisy 10% -> 99% -> 100% progress ticks)
        //    are coalesced within `spec.coalesceMs` so they cause zero extra wakes.
        if spec.coalesceMs > 0, let last = lastCoalescedProbeMs,
           (event.timestampMs - last) < Double(spec.coalesceMs) {
            coalescedNoiseCount += 1
            return .coalesced
        }
        return .probeCoalesced
    }

    /// Evaluates a full or scoped AX + optional FrameGate luma probe.
    mutating func evaluateProbe(_ probe: WindowStateProbe) throws -> WaitMatch? {
        if let latched { return latched }
        probeCount += 1
        lastCoalescedProbeMs = probe.timestampMs

        // Check priority dialog / dialog-text latches FIRST so a newly opened
        // modal alert that shifts focus while the base window remains alive is
        // latched rather than misclassified as WINDOW_CHANGED.
        let newDialogs = probe.dialogs.filter { !baselineDialogIDs.contains($0.id) }
        if !newDialogs.isEmpty {
            if let textMatch = matchTextAppears(inDialogs: newDialogs, atMs: probe.timestampMs) {
                return latch(textMatch)
            }
            if spec.watchesNewDialog, let first = newDialogs.first {
                var detail: [String: String] = ["role": first.role, "dialogId": first.id]
                if let subrole = first.subrole { detail["subrole"] = subrole }
                if let title = first.title { detail["title"] = title }
                if let text = first.text { detail["text"] = text }
                let label = first.title ?? first.text ?? first.role
                return latch(WaitMatch(
                    reason: "new_dialog",
                    deltaSummary: "Latched newDialog (\(label))",
                    matchedAtMs: probe.timestampMs,
                    detail: detail
                ))
            }
        }

        // Strict same-window identity enforcement.
        guard probe.sameWindow,
              baselineWindowIdentity == nil || probe.windowIdentity == baselineWindowIdentity else {
            throw OpenCUError("WINDOW_CHANGED", "The observed window was replaced or closed while waiting for change.")
        }

        // Priority latches (`newDialog`, `textAppears`) always precede state & visual settle predicates.
        if let match = evaluateImmediateStatePredicates(probe, allowNewDialog: true) {
            return latch(match)
        }

        // Visual FrameGate predicates (160x120 luma MAD).
        if let frame = probe.lumaFrame {
            for (idx, predicate) in spec.anyOf.enumerated() {
                switch predicate {
                case .regionChanged:
                    if var gate = changeGates[idx] {
                        let evaluation = gate.evaluate(frame)
                        changeGates[idx] = gate
                        if evaluation.changed {
                            let pct = String(format: "%.2f%%", evaluation.mad * 100.0)
                            let threshPct = String(format: "%.2f%%", gate.threshold * 100.0)
                            let totalTiles = FrameGate.tileGridCols * FrameGate.tileGridRows
                            let summary = evaluation.mad >= gate.threshold
                                ? "Visual region changed (luma MAD \(pct) >= \(threshPct))"
                                : "Visual region changed locally (\(gate.lastChangedTiles)/\(totalTiles) tiles, luma MAD \(pct))"
                            return latch(WaitMatch(
                                reason: "region_changed",
                                deltaSummary: summary,
                                matchedAtMs: probe.timestampMs,
                                detail: [
                                    "mad": String(format: "%.5f", evaluation.mad),
                                    "threshold": String(format: "%.5f", gate.threshold),
                                    "changedTiles": String(gate.lastChangedTiles),
                                ]
                            ))
                        }
                    }
                case .regionSettled:
                    if var gate = settleGates[idx] {
                        let evaluation = gate.evaluate(frame, atMs: probe.timestampMs)
                        settleGates[idx] = gate
                        if evaluation.settled {
                            let pct = String(format: "%.2f%%", evaluation.mad * 100.0)
                            return latch(WaitMatch(
                                reason: "region_settled",
                                deltaSummary: "Visual region settled for \(Int(evaluation.quietMs.rounded())) ms (luma MAD \(pct))",
                                matchedAtMs: probe.timestampMs,
                                detail: ["mad": String(format: "%.5f", evaluation.mad), "quietMs": String(Int(evaluation.quietMs.rounded()))]
                            ))
                        }
                    }
                default:
                    break
                }
            }
        }
        return nil
    }

    func makeResult(endedAtMs: Double) -> WaitResult {
        let elapsed = max(0, Int((endedAtMs - startedAtMs).rounded()))
        if let latched {
            return WaitResult(
                matched: true,
                reason: latched.reason,
                elapsedMs: max(0, Int((latched.matchedAtMs - startedAtMs).rounded())),
                deltaSummary: latched.deltaSummary,
                latchedDetail: latched.detail.isEmpty ? nil : latched.detail,
                wakeCount: wakeCount,
                coalescedNoiseCount: coalescedNoiseCount,
                probeCount: probeCount
            )
        }
        return WaitResult(
            matched: false,
            reason: "timeout",
            elapsedMs: elapsed,
            deltaSummary: "No predicate matched within \(spec.timeoutMs) ms (\(probeCount) probes, \(coalescedNoiseCount) noise ticks coalesced)",
            latchedDetail: nil,
            wakeCount: wakeCount,
            coalescedNoiseCount: coalescedNoiseCount,
            probeCount: probeCount
        )
    }

    // MARK: - Helpers

    private var hasElementPredicate: Bool {
        spec.anyOf.contains {
            switch $0 {
            case .elementEnabled, .elementGone: return true
            default: return false
            }
        }
    }

    private mutating func latch(_ match: WaitMatch) -> WaitMatch {
        if let existing = latched { return existing }
        latched = match
        wakeCount += 1
        return match
    }

    private func matchingTextAppears(in event: WatchNotificationEvent) -> String? {
        for predicate in spec.anyOf {
            if case .textAppears(let needles) = predicate,
               let found = event.matchingText(in: needles) {
                return found
            }
        }
        return nil
    }

    private func matchTextAppears(inDialogs dialogs: [DialogSummary], atMs timestampMs: Double) -> WaitMatch? {
        for predicate in spec.anyOf {
            if case .textAppears(let needles) = predicate {
                for dialog in dialogs {
                    for needle in needles where dialog.containsText(needle) {
                        var detail: [String: String] = ["text": needle, "role": dialog.role, "dialogId": dialog.id]
                        if let title = dialog.title { detail["title"] = title }
                        return WaitMatch(
                            reason: "text_appears",
                            deltaSummary: "Latched textAppears \(String(reflecting: needle)) in dialog \(dialog.role)",
                            matchedAtMs: timestampMs,
                            detail: detail
                        )
                    }
                }
            }
        }
        return nil
    }

    private func evaluateSettleOnlyIfZeroWindow(_ probe: WindowStateProbe) -> WaitMatch? {
        guard probe.lumaFrame != nil else { return nil }
        for (idx, predicate) in spec.anyOf.enumerated() {
            if case .regionSettled(let cfg) = predicate, !cfg.requireChange, cfg.settleMs == 0,
               let gate = settleGates[idx] {
                return WaitMatch(
                    reason: "region_settled",
                    deltaSummary: "Visual region settled immediately (settleMs=0)",
                    matchedAtMs: probe.timestampMs,
                    detail: ["mad": String(format: "%.5f", gate.lastMAD), "quietMs": "0"]
                )
            }
        }
        return nil
    }

    private func evaluateImmediateStatePredicates(_ probe: WindowStateProbe, allowNewDialog: Bool) -> WaitMatch? {
        // Pass 1: priority textAppears & newDialog predicates.
        for predicate in spec.anyOf {
            switch predicate {
            case .newDialog where allowNewDialog:
                let newDialogs = probe.dialogs.filter { !baselineDialogIDs.contains($0.id) }
                if let first = newDialogs.first {
                    var detail: [String: String] = ["role": first.role, "dialogId": first.id]
                    if let subrole = first.subrole { detail["subrole"] = subrole }
                    if let title = first.title { detail["title"] = title }
                    if let text = first.text { detail["text"] = text }
                    return WaitMatch(
                        reason: "new_dialog",
                        deltaSummary: "Latched newDialog (\(first.title ?? first.text ?? first.role))",
                        matchedAtMs: probe.timestampMs,
                        detail: detail
                    )
                }
            case .textAppears(let needles):
                for needle in needles {
                    if let elem = probe.elements.first(where: { $0.containsText(needle) }) {
                        return WaitMatch(
                            reason: "text_appears",
                            deltaSummary: "Matched textAppears \(String(reflecting: needle)) on [\(elem.index)] \(elem.role)",
                            matchedAtMs: probe.timestampMs,
                            detail: ["text": needle, "elementIndex": String(elem.index), "role": elem.role]
                        )
                    }
                }
            default:
                break
            }
        }

        // Pass 2: non-priority state predicates (`textGone`, `elementEnabled`, `elementGone`).
        for predicate in spec.anyOf {
            switch predicate {
            case .textGone(let needles):
                let allGone = needles.allSatisfy { needle in
                    !probe.elements.contains { $0.containsText(needle) }
                }
                if allGone {
                    return WaitMatch(
                        reason: "text_gone",
                        deltaSummary: "Matched textGone (\(needles.map { String(reflecting: $0) }.joined(separator: ", ")))",
                        matchedAtMs: probe.timestampMs,
                        detail: ["texts": needles.joined(separator: ", ")]
                    )
                }
            case .elementEnabled(let target):
                let matches = SemanticMatcher.findMatches(target, in: probe.elements)
                if let enabledElem = matches.first(where: \.enabled) {
                    return WaitMatch(
                        reason: "element_enabled",
                        deltaSummary: "Matched elementEnabled \(target.summary) on [\(enabledElem.index)]",
                        matchedAtMs: probe.timestampMs,
                        detail: ["elementIndex": String(enabledElem.index), "role": enabledElem.role, "matchCount": String(matches.count)]
                    )
                }
            case .elementGone(let target):
                let matches = SemanticMatcher.findMatches(target, in: probe.elements)
                if matches.isEmpty {
                    return WaitMatch(
                        reason: "element_gone",
                        deltaSummary: "Matched elementGone \(target.summary)",
                        matchedAtMs: probe.timestampMs,
                        detail: ["target": target.summary]
                    )
                }
            default:
                break
            }
        }
        return nil
    }
}

// MARK: - Async ChangeWatcher Runner

enum ChangeWatcherRunner {
    private enum WatchTick {
        case event(WatchNotificationEvent)
        case frameTick
        case pollTick
        case deadline
    }

    @MainActor
    static func run(
        spec: WaitSpec,
        checkSafety: @MainActor @escaping () throws -> Void,
        probe: @MainActor @escaping (_ needLuma: Bool) async throws -> WindowStateProbe,
        eventStream: AsyncStream<WatchNotificationEvent>? = nil,
        frameWakeStream: AsyncStream<UInt64>? = nil,
        nowMs: @MainActor @escaping () -> Double = { ProcessInfo.processInfo.systemUptime * 1000.0 },
        sleepMs: @MainActor @escaping (Double) async throws -> Void = { ms in
            guard ms > 0 else { return }
            try await Task.sleep(nanoseconds: UInt64(ms * 1_000_000))
        }
    ) async throws -> WaitResult {
        try checkSafety()
        try Task.checkCancellation()

        let startMs = nowMs()
        let deadlineMs = startMs + Double(spec.timeoutMs)
        var machine = ChangeWatcherStateMachine(spec: spec, startedAtMs: startMs)

        let baseline = try await probe(spec.needsLuma)
        try checkSafety()
        try Task.checkCancellation()

        if try machine.ingestBaseline(baseline) != nil {
            return machine.makeResult(endedAtMs: nowMs())
        }
        if spec.timeoutMs == 0 || nowMs() >= deadlineMs {
            return machine.makeResult(endedAtMs: nowMs())
        }

        var continuationRef: AsyncStream<WatchTick>.Continuation?
        let merged = AsyncStream<WatchTick> { continuation in
            continuationRef = continuation
        }
        guard let continuation = continuationRef else {
            return machine.makeResult(endedAtMs: nowMs())
        }

        let eventForwarder: Task<Void, Never>? = eventStream.map { stream in
            Task { @MainActor in
                for await event in stream {
                    if Task.isCancelled { break }
                    continuation.yield(.event(event))
                }
            }
        }

        let frameForwarder: Task<Void, Never>? = (spec.needsLuma ? frameWakeStream : nil).map { stream in
            Task { @MainActor in
                for await _ in stream {
                    if Task.isCancelled { break }
                    continuation.yield(.frameTick)
                }
            }
        }

        let pollDriver = Task { @MainActor in
            while !Task.isCancelled {
                let remaining = deadlineMs - nowMs()
                if remaining <= 0 {
                    continuation.yield(.deadline)
                    continuation.finish()
                    return
                }
                let step = min(Double(spec.pollIntervalMs), remaining)
                do {
                    try await sleepMs(step)
                } catch {
                    continuation.finish()
                    return
                }
                if Task.isCancelled { return }
                if nowMs() >= deadlineMs {
                    continuation.yield(.pollTick)
                    continuation.yield(.deadline)
                    continuation.finish()
                    return
                }
                continuation.yield(.pollTick)
            }
        }

        defer {
            eventForwarder?.cancel()
            frameForwarder?.cancel()
            pollDriver.cancel()
            continuation.finish()
        }

        for await tick in merged {
            try checkSafety()
            try Task.checkCancellation()

            switch tick {
            case .event(let event):
                let decision = try machine.ingestEvent(event)
                switch decision {
                case .alreadyLatched, .matched:
                    return machine.makeResult(endedAtMs: nowMs())
                case .probeImmediately, .probeCoalesced:
                    let sampled = try await probe(spec.needsLuma)
                    try checkSafety()
                    try Task.checkCancellation()
                    if try machine.evaluateProbe(sampled) != nil {
                        return machine.makeResult(endedAtMs: nowMs())
                    }
                case .coalesced:
                    // Zero extra wakes or probes for coalesced noise ticks.
                    continue
                }
            case .frameTick, .pollTick:
                let sampled = try await probe(spec.needsLuma)
                try checkSafety()
                try Task.checkCancellation()
                if try machine.evaluateProbe(sampled) != nil {
                    return machine.makeResult(endedAtMs: nowMs())
                }
            case .deadline:
                return machine.makeResult(endedAtMs: nowMs())
            }
        }

        try checkSafety()
        try Task.checkCancellation()
        return machine.makeResult(endedAtMs: nowMs())
    }
}

// MARK: - Native AXObserverCreate Event Source

/// Subscribes to macOS Accessibility notifications via `AXObserverCreate` on the
/// main run loop, translating events into `WatchNotificationEvent` without
/// blocking or coalescing dialog/sheet creation notifications.
@MainActor
final class AXChangeEventSource {
    static let observedNotifications: [String] = [
        kAXWindowCreatedNotification,
        kAXSheetCreatedNotification,
        kAXUIElementDestroyedNotification,
        kAXValueChangedNotification,
        kAXFocusedUIElementChangedNotification,
    ]

    private final class CallbackContext {
        let application: AXUIElement
        let targetWindow: AXUIElement
        let continuation: AsyncStream<WatchNotificationEvent>.Continuation
        var stopped = false

        init(application: AXUIElement, targetWindow: AXUIElement, continuation: AsyncStream<WatchNotificationEvent>.Continuation) {
            self.application = application
            self.targetWindow = targetWindow
            self.continuation = continuation
        }
    }

    let stream: AsyncStream<WatchNotificationEvent>
    private var observer: AXObserver?
    private var appElement: AXUIElement?
    private var windowElement: AXUIElement?
    private var contextPointer: UnsafeMutableRawPointer?
    private var stopped = false

    init(pid: pid_t, window: AXUIElement) {
        var streamContinuation: AsyncStream<WatchNotificationEvent>.Continuation?
        self.stream = AsyncStream<WatchNotificationEvent> { continuation in
            streamContinuation = continuation
        }
        guard let continuation = streamContinuation else { return }

        var created: AXObserver?
        let status = AXObserverCreate(pid, Self.observerCallback, &created)
        guard status == .success, let observer = created else {
            // Partial / unavailable AXObserver gracefully degrades to the 100 ms fallback poll.
            return
        }

        let application = AXUIElementCreateApplication(pid)
        let context = CallbackContext(application: application, targetWindow: window, continuation: continuation)
        let pointer = Unmanaged.passRetained(context).toOpaque()

        self.observer = observer
        self.appElement = application
        self.windowElement = window
        self.contextPointer = pointer

        for name in Self.observedNotifications {
            _ = AXObserverAddNotification(observer, application, name as CFString, pointer)
            _ = AXObserverAddNotification(observer, window, name as CFString, pointer)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        if let observer {
            for name in Self.observedNotifications {
                if let appElement {
                    _ = AXObserverRemoveNotification(observer, appElement, name as CFString)
                }
                if let windowElement {
                    _ = AXObserverRemoveNotification(observer, windowElement, name as CFString)
                }
            }
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        observer = nil
        appElement = nil
        windowElement = nil
        if let pointer = contextPointer {
            let context = Unmanaged<CallbackContext>.fromOpaque(pointer).takeRetainedValue()
            context.stopped = true
            context.continuation.finish()
            contextPointer = nil
        }
    }

    deinit {
        // Ensure run-loop cleanup if caller dropped without explicit stop.
        if let pointer = contextPointer {
            let context = Unmanaged<CallbackContext>.fromOpaque(pointer).takeRetainedValue()
            context.stopped = true
            context.continuation.finish()
            contextPointer = nil
        }
    }

    private static let observerCallback: AXObserverCallback = { _, element, notification, refcon in
        guard let refcon else { return }
        let context = Unmanaged<CallbackContext>.fromOpaque(refcon).takeUnretainedValue()
        guard !context.stopped else { return }
        let name = notification as String
        let nowMs = ProcessInfo.processInfo.systemUptime * 1000.0

        AXUIElementSetMessagingTimeout(element, 0.15)
        let role = axString(element, kAXRoleAttribute)
        let subrole = axString(element, kAXSubroleAttribute)
        let title = axString(element, kAXTitleAttribute)
        let description = axString(element, kAXDescriptionAttribute)
        let identifier = axString(element, kAXIdentifierAttribute)
        let rawValue = axValue(element, kAXValueAttribute)
        let valueText: String? = (rawValue as? String) ?? (rawValue as? NSNumber).map { "\($0)" }

        let destroyedTarget = name == kAXUIElementDestroyedNotification && CFEqual(element, context.targetWindow)
        let isDialog = name == kAXSheetCreatedNotification || ChangeWatcherPolicy.isDialog(role: role, subrole: subrole)
        let replacedByNonDialog = name == kAXWindowCreatedNotification
            && !isDialog
            && !CFEqual(element, context.targetWindow)
            && axSelectedWindow(context.application).map { !CFEqual($0, context.targetWindow) } == true

        context.continuation.yield(WatchNotificationEvent(
            name: name,
            role: role,
            subrole: subrole,
            title: title,
            description: description,
            value: valueText,
            identifier: identifier,
            isTargetWindowDestroyed: destroyedTarget,
            isNewWindowReplacingTarget: replacedByNonDialog,
            timestampMs: nowMs
        ))
    }
}
