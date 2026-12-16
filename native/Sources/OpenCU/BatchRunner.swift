import Foundation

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
    let until: WaitSpec?

    var usesCoordinates: Bool {
        if method == "drag" { return true }
        if method == "click" || method == "scroll" {
            return params["element_index"] == nil && target == nil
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

            if (method == "click" || method == "scroll"), parsedTarget == nil {
                let hasIndex = params["element_index"] != nil
                let hasX = params["x"] != nil
                let hasY = params["y"] != nil
                if hasIndex && (hasX || hasY) {
                    throw OpenCUError("INVALID_ARGUMENT", "Action \(index + 1) cannot specify both element_index and coordinates; no input was sent.")
                }
                if !hasIndex && (!hasX || !hasY) {
                    throw OpenCUError("INVALID_ARGUMENT", "Action \(index + 1) requires element_index, target, or both x and y; no input was sent.")
                }
            }

            if ["set_value", "select_text", "perform_secondary_action"].contains(method),
               parsedTarget == nil, params["element_index"] == nil {
                throw OpenCUError("INVALID_ARGUMENT", "Action \(index + 1) (\(method)) requires element_index or target; no input was sent.")
            }

            steps.append(BatchStep(method: method, params: params, target: parsedTarget, until: parsedUntil))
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
            if index > 0 {
                throw OpenCUError(
                    "SCREENSHOT_REQUIRED",
                    "Action \(index + 1) uses coordinates after an earlier UI action or wait. No actions were sent. End this batch before that action, call get_app_state with includeScreenshot: true, and inspect the new screenshot before continuing.",
                    details: ["stepsCompleted": 0, "failedStep": index + 1]
                )
            }
            if !hasFreshScreenshot {
                throw OpenCUError(
                    "SCREENSHOT_REQUIRED",
                    "Coordinate input requires a fresh screenshot. No actions were sent. Call get_app_state with includeScreenshot: true before using coordinates.",
                    details: ["stepsCompleted": 0, "failedStep": 1]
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
