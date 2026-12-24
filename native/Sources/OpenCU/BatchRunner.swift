import CoreGraphics
import Foundation

// MARK: - Local Pre-Step Guard for Opaque / Multi-Step Batches

/// Lightweight local precondition asserted in-process right before a `run_actions` step executes.
/// Requires at least one active assertion (`ocrContains`, `ocrExact`, `ocrNotContains`, or
/// `regionChanged: true`) so an empty guard can never bypass `SCREENSHOT_REQUIRED`.
struct StepGuard: Equatable {
    let ocrContains: [String]
    let ocrExact: String?
    let ocrNotContains: [String]
    let region: ScreenshotRegion?
    let regionChanged: Bool
    let threshold: Double

    var needsOCR: Bool { !ocrContains.isEmpty || ocrExact != nil || !ocrNotContains.isEmpty }
    var needsLuma: Bool { regionChanged }

    init(
        ocrContains: [String] = [],
        ocrExact: String? = nil,
        ocrNotContains: [String] = [],
        region: ScreenshotRegion? = nil,
        regionChanged: Bool = false,
        threshold: Double = FrameGate.defaultThreshold
    ) throws {
        let cleanContains = ocrContains.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if cleanContains.contains(where: \.isEmpty) {
            throw OpenCUError("INVALID_ARGUMENT", "guard.ocrContains entries must be nonempty strings")
        }
        let cleanNotContains = ocrNotContains.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if cleanNotContains.contains(where: \.isEmpty) {
            throw OpenCUError("INVALID_ARGUMENT", "guard.ocrNotContains entries must be nonempty strings")
        }
        let cleanExact = ocrExact?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cleanExact, cleanExact.isEmpty {
            throw OpenCUError("INVALID_ARGUMENT", "guard.ocrExact must be a nonempty string")
        }
        guard threshold.isFinite, threshold > 0, threshold <= 1.0 else {
            throw OpenCUError("INVALID_ARGUMENT", "guard.threshold must be in (0, 1]")
        }
        guard !cleanContains.isEmpty || cleanExact != nil || !cleanNotContains.isEmpty || regionChanged else {
            throw OpenCUError("INVALID_ARGUMENT", "guard requires at least one active assertion (ocrContains, ocrExact, ocrNotContains, or regionChanged: true)")
        }
        self.ocrContains = cleanContains
        self.ocrExact = cleanExact
        self.ocrNotContains = cleanNotContains
        self.region = region
        self.regionChanged = regionChanged
        self.threshold = threshold
    }

    static func parse(_ raw: Any, fieldName: String = "guard") throws -> StepGuard {
        guard let dict = raw as? Arguments else {
            throw OpenCUError("INVALID_ARGUMENT", "\(fieldName) must be an object with ocrContains, ocrExact, ocrNotContains, or regionChanged")
        }
        let allowed: Set<String> = ["ocrContains", "ocrExact", "ocrNotContains", "region", "regionChanged", "threshold"]
        for key in dict.keys where !allowed.contains(key) {
            throw OpenCUError("INVALID_ARGUMENT", "Unknown field \(key) in \(fieldName); allowed fields are ocrContains, ocrExact, ocrNotContains, region, regionChanged, threshold")
        }
        func parseStringOrList(_ key: String) throws -> [String] {
            guard let val = dict[key], !(val is NSNull) else { return [] }
            if let s = val as? String {
                guard !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw OpenCUError("INVALID_ARGUMENT", "\(fieldName).\(key) must be a nonempty string or array of nonempty strings")
                }
                return [s]
            }
            guard let arr = val as? [Any], !arr.isEmpty else {
                throw OpenCUError("INVALID_ARGUMENT", "\(fieldName).\(key) must be a nonempty string or array of nonempty strings")
            }
            return try arr.map { item in
                guard let s = item as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw OpenCUError("INVALID_ARGUMENT", "\(fieldName).\(key) entries must be nonempty strings")
                }
                return s
            }
        }
        let ocrContains = try parseStringOrList("ocrContains")
        let ocrNotContains = try parseStringOrList("ocrNotContains")
        var ocrExact: String? = nil
        if let rawExact = dict["ocrExact"], !(rawExact is NSNull) {
            guard let s = rawExact as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw OpenCUError("INVALID_ARGUMENT", "\(fieldName).ocrExact must be a nonempty string")
            }
            ocrExact = s
        }
        let region = try ScreenshotRegion.parse(dict["region"])
        var regionChanged = false
        if let rawRC = dict["regionChanged"], !(rawRC is NSNull) {
            guard let num = rawRC as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() else {
                throw OpenCUError("INVALID_ARGUMENT", "\(fieldName).regionChanged must be a boolean")
            }
            regionChanged = num.boolValue
        }
        var threshold = FrameGate.defaultThreshold
        if let rawTh = dict["threshold"], !(rawTh is NSNull) {
            guard let num = rawTh as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID(), num.doubleValue.isFinite else {
                throw OpenCUError("INVALID_ARGUMENT", "\(fieldName).threshold must be a finite number in (0, 1]")
            }
            threshold = num.doubleValue
        }
        return try StepGuard(
            ocrContains: ocrContains,
            ocrExact: ocrExact,
            ocrNotContains: ocrNotContains,
            region: region,
            regionChanged: regionChanged,
            threshold: threshold
        )
    }

    func normalizedROI(for windowSize: CGSize) -> NormalizedROI? {
        guard let region, windowSize.width > 0, windowSize.height > 0,
              let resolved = try? region.resolve(in: CGRect(origin: .zero, size: windowSize)) else {
            return nil
        }
        return try? NormalizedROI(
            x: Double(resolved.minX / windowSize.width),
            y: Double(resolved.minY / windowSize.height),
            width: Double(resolved.width / windowSize.width),
            height: Double(resolved.height / windowSize.height)
        )
    }

    func evaluate(
        ocrLines: [OCRLine]?,
        ocrSignature: String? = nil,
        lumaBaseline: LumaFrame? = nil,
        lumaCurrent: LumaFrame? = nil,
        windowSize: CGSize
    ) -> StepGuardEvaluation {
        if needsOCR {
            guard let rawLines = ocrLines else {
                return .failed(reason: "ocr_unavailable", message: "OCR state was unavailable for local guard check.", details: [:])
            }
            let scoped: [OCRLine]
            if let region, windowSize.width > 0, windowSize.height > 0,
               let rect = try? region.resolve(in: CGRect(origin: .zero, size: windowSize)) {
                scoped = rawLines.filter { rect.contains($0.center) || rect.intersects($0.bounds) }
            } else {
                scoped = rawLines
            }
            let observedTexts = scoped.map(\.text)
            var baseDetails: Arguments = ["observedOCR": Array(observedTexts.prefix(30))]
            if let ocrSignature { baseDetails["ocrSignature"] = ocrSignature }

            for needle in ocrContains {
                if !scoped.contains(where: { $0.text.contains(needle) }) {
                    baseDetails["expected"] = needle
                    return .failed(
                        reason: "ocr_missing",
                        message: "Expected OCR text \(String(reflecting: needle)) was not found (saw: \(observedTexts.prefix(8).map { String(reflecting: $0) }.joined(separator: ", "))).",
                        details: baseDetails
                    )
                }
            }
            if let exact = ocrExact {
                if !scoped.contains(where: { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == exact }) {
                    baseDetails["expected"] = exact
                    return .failed(
                        reason: "ocr_exact_mismatch",
                        message: "Expected exact OCR line \(String(reflecting: exact)) did not match (saw: \(observedTexts.prefix(8).map { String(reflecting: $0) }.joined(separator: ", "))).",
                        details: baseDetails
                    )
                }
            }
            for forbidden in ocrNotContains {
                if scoped.contains(where: { $0.text.contains(forbidden) }) {
                    baseDetails["forbidden"] = forbidden
                    return .failed(
                        reason: "ocr_forbidden_present",
                        message: "Forbidden OCR text \(String(reflecting: forbidden)) is still visible.",
                        details: baseDetails
                    )
                }
            }
        }

        if regionChanged {
            guard let baseline = lumaBaseline, let current = lumaCurrent else {
                return .failed(reason: "luma_unavailable", message: "Visual luma frame was unavailable to verify regionChanged.", details: [:])
            }
            let roi = normalizedROI(for: windowSize)
            let diff = FrameGate.evaluateDiff(baseline, current, threshold: threshold, roi: roi)
            if !diff.changed {
                let pct = String(format: "%.2f%%", diff.mad * 100.0)
                let threshPct = String(format: "%.2f%%", threshold * 100.0)
                return .failed(
                    reason: "region_unchanged",
                    message: "Expected visual change in guarded region, but luma MAD was \(pct) (< \(threshPct), \(diff.changedTiles)/\(diff.totalTiles) dirty tiles).",
                    details: ["mad": diff.mad, "threshold": threshold, "changedTiles": diff.changedTiles]
                )
            }
        }
        return .passed
    }
}

enum StepGuardEvaluation {
    case passed
    case failed(reason: String, message: String, details: Arguments)
}

// MARK: - In-Swift Batch Step & Runner

/// One step inside a native in-Swift `run_actions` batch.
struct BatchStep {
    static let maxSteps = 16
    static let allowedMethods: Set<String> = [
        "click", "drag", "press_key", "type_text", "paste",
        "scroll", "set_value", "select_text", "perform_secondary_action", "wait",
    ]
    static let targetCapableMethods: Set<String> = [
        "click", "scroll", "set_value", "select_text", "perform_secondary_action",
    ]

    let method: String
    let params: Arguments
    let target: SemanticTarget?
    let ocrTarget: OCRTarget?
    let stepGuard: StepGuard?
    let until: WaitSpec?

    var usesCoordinates: Bool {
        if method == "drag" { return true }
        if method == "click" || method == "scroll" {
            return params["element_index"] == nil && target == nil && ocrTarget == nil
        }
        return false
    }

    static func parseSteps(_ raw: Any?) throws -> [BatchStep] {
        guard let list = raw as? [Any], !list.isEmpty else {
            throw OpenCUError("INVALID_ARGUMENT", "actions must be a nonempty array of 1 to \(maxSteps) action objects")
        }
        guard list.count <= maxSteps else {
            throw OpenCUError("INVALID_ARGUMENT", "run_actions accepts at most \(maxSteps) actions per batch")
        }
        var steps: [BatchStep] = []
        steps.reserveCapacity(list.count)

        for (index, item) in list.enumerated() {
            guard let rawDict = item as? Arguments else {
                throw OpenCUError("INVALID_ARGUMENT", "Action \(index + 1) must be a JSON object")
            }
            guard let method = rawDict["method"] as? String, allowedMethods.contains(method) else {
                throw OpenCUError("INVALID_ARGUMENT", "Unknown or unsupported action method at step \(index + 1); no input was sent.")
            }

            var params = rawDict
            params.removeValue(forKey: "method")

            var parsedTarget: SemanticTarget?
            if let rawTarget = params.removeValue(forKey: "target"), !(rawTarget is NSNull) {
                guard targetCapableMethods.contains(method) else {
                    throw OpenCUError("INVALID_ARGUMENT", "Action \(index + 1) (\(method)) does not support semantic target matching; no input was sent.")
                }
                if params["element_index"] != nil {
                    throw OpenCUError("INVALID_ARGUMENT", "Action \(index + 1) cannot specify both target and element_index; no input was sent.")
                }
                if params["x"] != nil || params["y"] != nil {
                    throw OpenCUError("INVALID_ARGUMENT", "Action \(index + 1) cannot specify both target and raw coordinates (x, y); no input was sent.")
                }
                parsedTarget = try SemanticTarget.parse(rawTarget, fieldName: "actions[\(index)].target")
            }

            var parsedOCRTarget: OCRTarget?
            if let rawOCRTarget = params.removeValue(forKey: "ocrTarget"), !(rawOCRTarget is NSNull) {
                guard method == "click" else {
                    throw OpenCUError("INVALID_ARGUMENT", "Action \(index + 1) (\(method)) does not support ocrTarget; only click supports ocrTarget. No input was sent.")
                }
                if parsedTarget != nil {
                    throw OpenCUError("INVALID_ARGUMENT", "Action \(index + 1) cannot specify both ocrTarget and target; no input was sent.")
                }
                if params["element_index"] != nil {
                    throw OpenCUError("INVALID_ARGUMENT", "Action \(index + 1) cannot specify both ocrTarget and element_index; no input was sent.")
                }
                if params["x"] != nil || params["y"] != nil {
                    throw OpenCUError("INVALID_ARGUMENT", "Action \(index + 1) cannot specify both ocrTarget and raw coordinates (x, y); no input was sent.")
                }
                parsedOCRTarget = try OCRTarget.parse(rawOCRTarget, fieldName: "actions[\(index)].ocrTarget")
            }

            var parsedGuard: StepGuard?
            if let rawGuard = params.removeValue(forKey: "guard"), !(rawGuard is NSNull) {
                parsedGuard = try StepGuard.parse(rawGuard, fieldName: "actions[\(index)].guard")
            }

            var parsedUntil: WaitSpec?
            if let rawUntil = params.removeValue(forKey: "until"), !(rawUntil is NSNull) {
                guard let untilDict = rawUntil as? Arguments else {
                    throw OpenCUError("INVALID_ARGUMENT", "Action \(index + 1) until must be a wait predicate object; no input was sent.")
                }
                parsedUntil = try WaitSpec.parse(untilDict)
            }

            if method == "wait" {
                _ = try waitMilliseconds(params)
            }

            if (method == "click" || method == "scroll"), parsedTarget == nil, parsedOCRTarget == nil {
                let hasIndex = params["element_index"] != nil
                let hasX = params["x"] != nil
                let hasY = params["y"] != nil
                if hasIndex && (hasX || hasY) {
                    throw OpenCUError("INVALID_ARGUMENT", "Action \(index + 1) cannot specify both element_index and coordinates; no input was sent.")
                }
                if !hasIndex && (!hasX || !hasY) {
                    throw OpenCUError("INVALID_ARGUMENT", "Action \(index + 1) requires element_index, target, ocrTarget, or both x and y; no input was sent.")
                }
            }

            if ["set_value", "select_text", "perform_secondary_action"].contains(method),
               parsedTarget == nil, params["element_index"] == nil {
                throw OpenCUError("INVALID_ARGUMENT", "Action \(index + 1) (\(method)) requires element_index or target; no input was sent.")
            }

            steps.append(BatchStep(
                method: method,
                params: params,
                target: parsedTarget,
                ocrTarget: parsedOCRTarget,
                stepGuard: parsedGuard,
                until: parsedUntil
            ))
        }

        return steps
    }
}

/// Live window & dialog verification snapshot queried before each step inside a batch.
struct BatchWindowCheck: Equatable {
    let sameWindow: Bool
    let windowIdentity: String
    let elements: [ObservedElementSummary]
    let dialogs: [DialogSummary]

    init(
        sameWindow: Bool = true,
        windowIdentity: String = "",
        elements: [ObservedElementSummary] = [],
        dialogs: [DialogSummary] = []
    ) {
        self.sameWindow = sameWindow
        self.windowIdentity = windowIdentity
        self.elements = elements
        self.dialogs = dialogs
    }
}

enum BatchStepExecutionResult: Equatable {
    case ok
    case unknownOutcome(message: String)
}

struct BatchStepWaitRecord: Equatable {
    let step: Int
    let result: WaitResult

    var json: Arguments {
        var out = result.json
        out["step"] = step
        return out
    }
}

enum BatchRunOutcome: Equatable {
    case completed(stepsCompleted: Int, actionsAttempted: Int, waitRecords: [BatchStepWaitRecord])
    case unknownOutcome(
        stepsCompleted: Int,
        actionsAttempted: Int,
        failedStep: Int,
        message: String,
        waitRecords: [BatchStepWaitRecord]
    )
}

/// Pure-logic in-process batch dispatcher used by `Main.swift` for `run_actions`.
/// Executes steps with zero per-step Node IPC round-trips, enforcing all safety
/// invariants (`STOPPED_BY_PERSON`, `SCREEN_LOCKED`, `WINDOW_CHANGED`, unexpected
/// `AXSheet`/`AXDialog`/`AXAlert`, `MACRO_DRIFT`, `WAIT_TIMEOUT`, and
/// `ACTION_OUTCOME_UNKNOWN`) between every step with zero automatic replay.
enum BatchRunner {
    static func preflight(steps: [BatchStep], hasFreshScreenshot: Bool) throws {
        for (index, step) in steps.enumerated() where step.usesCoordinates {
            if index > 0 && step.stepGuard == nil {
                throw OpenCUError(
                    "SCREENSHOT_REQUIRED",
                    "Action \(index + 1) uses coordinates after an earlier UI action or wait without a local guard. No actions were sent. Add a local guard ({ ocrContains, ocrExact, regionChanged }) or end this batch before that action, call get_app_state with includeScreenshot: true, and inspect the new screenshot before continuing.",
                    details: ["stepsCompleted": 0, "failedStep": index + 1]
                )
            }
            if !hasFreshScreenshot {
                throw OpenCUError(
                    "SCREENSHOT_REQUIRED",
                    "Coordinate input requires a fresh screenshot. No actions were sent. Call get_app_state with includeScreenshot: true before using coordinates.",
                    details: ["stepsCompleted": 0, "failedStep": index + 1]
                )
            }
        }
    }

    @MainActor
    static func run(
        steps: [BatchStep],
        hasFreshScreenshot: Bool,
        baselineDialogIDs: Set<String> = [],
        checkSafety: @MainActor () throws -> Void,
        checkWindowState: @MainActor (_ step: BatchStep, _ needElements: Bool) throws -> BatchWindowCheck,
        checkGuard: (@MainActor (_ stepGuard: StepGuard, _ stepIndex: Int) async throws -> StepGuardEvaluation)? = nil,
        executeStep: @MainActor (_ step: BatchStep, _ stepIndex: Int, _ resolvedElementIndex: Int?) async throws -> BatchStepExecutionResult,
        runUntil: @MainActor (_ spec: WaitSpec, _ stepIndex: Int) async throws -> WaitResult
    ) async throws -> BatchRunOutcome {
        try preflight(steps: steps, hasFreshScreenshot: hasFreshScreenshot)

        var acknowledgedDialogs = baselineDialogIDs
        var waitRecords: [BatchStepWaitRecord] = []
        var stepsCompleted = 0

        for (index, step) in steps.enumerated() {
            let stepNumber = index + 1

            // 1. Pre-step safety invariant: person stop, lock screen, cancellation.
            do {
                try checkSafety()
                try Task.checkCancellation()
            } catch let error as OpenCUError {
                throw annotate(error, stepNumber: stepNumber, stepsCompleted: stepsCompleted, actionsAttempted: stepsCompleted)
            }

            // 2. Pre-step window identity & unexpected modal dialog check.
            let windowCheck: BatchWindowCheck
            do {
                windowCheck = try checkWindowState(step, step.target != nil)
            } catch let error as OpenCUError {
                throw annotate(error, stepNumber: stepNumber, stepsCompleted: stepsCompleted, actionsAttempted: stepsCompleted)
            }

            if !windowCheck.sameWindow {
                throw OpenCUError(
                    "WINDOW_CHANGED",
                    "Action \(stepNumber) halted: the observed window changed or closed before this step. Earlier actions may have run. Read state before continuing.",
                    details: [
                        "stepsCompleted": stepsCompleted,
                        "failedStep": stepNumber,
                        "actionsAttempted": stepsCompleted,
                    ]
                )
            }

            let unexpectedDialogs = windowCheck.dialogs.filter { !acknowledgedDialogs.contains($0.id) }
            if let dialog = unexpectedDialogs.first {
                let label = dialog.title ?? dialog.text ?? dialog.role
                throw OpenCUError(
                    "UNEXPECTED_DIALOG",
                    "Action \(stepNumber) halted: unexpected \(dialog.role) (\(label)) appeared before this step. Earlier actions may have run. Read state before continuing.",
                    details: [
                        "stepsCompleted": stepsCompleted,
                        "failedStep": stepNumber,
                        "actionsAttempted": stepsCompleted,
                        "dialog": dialog.json,
                    ]
                )
            }

            // 2.5. Optional local pre-step guard (OCR / visual luma gate) — halts with MACRO_GUARD_FAILED before any input.
            if let stepGuard = step.stepGuard {
                guard let checkGuard else {
                    throw OpenCUError(
                        "MACRO_GUARD_FAILED",
                        "Action \(stepNumber) halted: local guard evaluator is unavailable. Subsequent actions were not sent.",
                        details: ["stepsCompleted": stepsCompleted, "failedStep": stepNumber, "actionsAttempted": stepsCompleted]
                    )
                }
                let verdict: StepGuardEvaluation
                do {
                    verdict = try await checkGuard(stepGuard, index)
                } catch let error as OpenCUError {
                    throw annotate(error, stepNumber: stepNumber, stepsCompleted: stepsCompleted, actionsAttempted: stepsCompleted)
                }
                if case .failed(let reason, let message, var details) = verdict {
                    details["stepsCompleted"] = stepsCompleted
                    details["failedStep"] = stepNumber
                    details["actionsAttempted"] = stepsCompleted
                    details["guardReason"] = reason
                    throw OpenCUError(
                        "MACRO_GUARD_FAILED",
                        "Action \(stepNumber) halted by local guard: \(message) Subsequent actions were not sent.",
                        details: details
                    )
                }
            }

            // 3. Semantic target resolution: verified live, fail closed with MACRO_DRIFT.
            var resolvedIndex: Int?
            if let semanticTarget = step.target {
                let matched = try SemanticMatcher.requireUnique(
                    semanticTarget,
                    in: windowCheck.elements,
                    requireEnabled: true,
                    stepNumber: stepNumber,
                    stepsCompleted: stepsCompleted
                )
                resolvedIndex = matched.index
            }

            // 4. In-process step execution (zero per-step Node IPC, zero retry).
            let execution: BatchStepExecutionResult
            do {
                execution = try await executeStep(step, index, resolvedIndex)
            } catch let error as OpenCUError {
                throw annotate(error, stepNumber: stepNumber, stepsCompleted: stepsCompleted, actionsAttempted: stepsCompleted + 1)
            }

            switch execution {
            case .unknownOutcome(let message):
                // Hard stop immediately: never replay, never run `until` or later steps.
                return .unknownOutcome(
                    stepsCompleted: stepsCompleted,
                    actionsAttempted: stepsCompleted + 1,
                    failedStep: stepNumber,
                    message: message,
                    waitRecords: waitRecords
                )
            case .ok:
                stepsCompleted = stepNumber
            }

            // 5. Post-step safety check before any inline `until` wait or next step.
            do {
                try checkSafety()
                try Task.checkCancellation()
            } catch let error as OpenCUError {
                throw annotate(error, stepNumber: stepNumber, stepsCompleted: stepsCompleted, actionsAttempted: stepsCompleted)
            }

            // 6. Optional inline `until` local wait right after this step.
            if let untilSpec = step.until {
                let waitResult: WaitResult
                do {
                    waitResult = try await runUntil(untilSpec, index)
                } catch let error as OpenCUError {
                    throw annotate(error, stepNumber: stepNumber, stepsCompleted: stepsCompleted, actionsAttempted: stepsCompleted)
                }
                waitRecords.append(BatchStepWaitRecord(step: stepNumber, result: waitResult))

                guard waitResult.matched else {
                    throw OpenCUError(
                        "WAIT_TIMEOUT",
                        "Action \(stepNumber) completed, but its inline until condition timed out after \(waitResult.elapsedMs) ms: \(waitResult.deltaSummary)",
                        details: [
                            "stepsCompleted": stepsCompleted,
                            "failedStep": stepNumber,
                            "actionsAttempted": stepsCompleted,
                            "elapsedMs": waitResult.elapsedMs,
                            "deltaSummary": waitResult.deltaSummary,
                        ]
                    )
                }

                // If the caller explicitly waited for a new dialog, acknowledge that dialog
                // so the next step can intentionally operate on it while still halting on any
                // *subsequent* unexpected dialog.
                if waitResult.reason == "new_dialog" || untilSpec.watchesNewDialog {
                    if let dialogID = waitResult.latchedDetail?["dialogId"] {
                        acknowledgedDialogs.insert(dialogID)
                    }
                    if let postWaitCheck = try? checkWindowState(step, false) {
                        for dialog in postWaitCheck.dialogs {
                            acknowledgedDialogs.insert(dialog.id)
                        }
                    }
                }
            }
        }

        return .completed(
            stepsCompleted: stepsCompleted,
            actionsAttempted: stepsCompleted,
            waitRecords: waitRecords
        )
    }

    private static func annotate(
        _ error: OpenCUError,
        stepNumber: Int,
        stepsCompleted: Int,
        actionsAttempted: Int
    ) -> OpenCUError {
        var details = error.details ?? [:]
        if details["stepsCompleted"] == nil { details["stepsCompleted"] = stepsCompleted }
        if details["failedStep"] == nil { details["failedStep"] = stepNumber }
        if details["actionsAttempted"] == nil { details["actionsAttempted"] = actionsAttempted }
        let message: String
        if error.message.hasPrefix("Action \(stepNumber) ") {
            message = error.message
        } else {
            let noRetryHint = (error.code == "STOPPED_BY_PERSON" || error.code == "USER_STOPPED" || error.code == "PERSON_ACTIVE" || error.code == "ACTION_OUTCOME_UNKNOWN")
                ? ""
                : " Read state before retrying."
            let earlierHint = stepsCompleted > 0 ? " Earlier actions may have run." : ""
            message = "Action \(stepNumber) failed: \(error.message)\(earlierHint)\(noRetryHint)"
        }
        return OpenCUError(error.code, message, details: details)
    }
}
