import AppKit
import ApplicationServices
import Foundation

@MainActor
final class Engine {
    private let observer = MacObserver()
    private let input = InputController()
    private var snapshot: WindowSnapshot?
    private var scopes = ScopeSelection<MacScopeRoot>()
    private let focusGuard = FocusGuard()
    private let agentDisplay = AgentDisplay()
    private var desktopOwner: AgentDesktopController?
    private var desktop: AgentDesktopController { desktopOwner! }
    private var ownsDesktop: Bool { desktopOwner?.ownsDesktop == true }
    private var requestQueue = AgentDesktopRequestQueue()
    private var activeRequestID: String?
    private var activeInterruption: OpenCUError?
    private var desktopCleanup: Task<Void, Never>?

    private let hub = AgentHub()
    private let presence = PresenceController()
    private var activeTask: Task<Any, Error>?
    private var activeSensitive = false

    init() {
        input.hub = hub
        input.onOpaqueFocusStolen = { [weak self] in self?.focusGuard.cancel() }
        input.requireInputAllowed = { [weak self] in
            guard let self else { throw CancellationError() }
            try self.requireAllowed("click")
            if self.ownsDesktop { try self.desktop.requireContinuation() }
        }
        input.requirePointerAllowed = { [weak self] _ in
            guard let self, self.ownsDesktop else { return }
            try self.desktop.requireContinuation()
            guard let snapshot = self.snapshot, let window = snapshot.window,
                  let frame = axRect(window), self.agentDisplay.frame?.contains(frame) == true else {
                throw OpenCUError("AGENT_DESKTOP_CONSENT_REQUIRED", "The target left the agent display. No pointer input was sent.")
            }
            guard AgentDisplayGeometry.close(frame, snapshot.bounds) else {
                throw OpenCUError("OBSERVATION_REQUIRED", "The window moved or resized. Read fresh state before pointer input.")
            }
        }
        observer.requireCaptureAllowed = { [weak self] in
            guard let self else { throw CancellationError() }
            try self.requireAllowed("get_app_state", screenshot: true)
            if self.ownsDesktop { try self.desktop.state.requireRunning() }
        }
        observer.hotFrameProvider = { [weak self] in
            self?.desktopOwner?.latestHotFrame()
        }
        presence.onPersonInteraction = { [weak self] in
            self?.focusGuard.cancel()
            self?.input.cancelOpaqueFocusWatch()
        }
        presence.onStop = { [weak self] in
            guard let self else { return }
            if self.activeSensitive { self.activeTask?.cancel() }
            self.input.releaseFocus()
            self.input.cancelOpaqueFocusWatch()
            if self.desktopOwner != nil {
                self.desktop.latchPersonStop()
                self.scheduleDesktopCleanup(keepFailure: true)
            }
        }
    }

    private func initializeDesktop() {
        guard desktopOwner == nil else { return }
        desktopOwner = AgentDesktopController(display: agentDisplay)
        input.onActivity = { [weak self] action, point in
            self?.desktopOwner?.showActivity(action, at: point)
        }
        desktop.onInvalidate = { [weak self] in
            self?.snapshot = nil
            self?.input.releaseFocus()
            self?.input.cancelOpaqueFocusWatch()
            self?.focusGuard.cancel()
        }
        desktop.onPersonStop = { [weak self] in self?.presence.stop() }
        presence.onShowDesktop = { [weak self] in self?.desktopOwner?.showWindow() }
        desktop.onFailure = { [weak self] in self?.scheduleDesktopCleanup(keepFailure: true) }
        desktop.onInputPause = { [weak self] in
            self?.activeInterruption = self?.desktopOwner?.inputPause
            self?.activeTask?.cancel()
            self?.input.releaseFocus()
            self?.input.cancelOpaqueFocusWatch()
            self?.focusGuard.cancel()
        }
    }

    func enqueue(_ id: String) throws { try requestQueue.enqueue(id) }

    private func requireAllowed(_ method: String, screenshot: Bool = false) throws {
        if desktopOwner?.state.stoppedByPerson == true { throw AgentDesktopState.stopError }
        try presence.state.requireAllowed(method, screenshot: screenshot)
    }

    private func scheduleDesktopCleanup(keepFailure: Bool) {
        activeTask?.cancel(); desktop.cancelConsent()
        guard desktopCleanup == nil else { return }
        let operation = activeTask
        desktopCleanup = Task { [weak self] in
            _ = await operation?.result
            guard let self else { return }
            _ = await self.desktop.stop(keepFailure: keepFailure)
            self.presence.desktopVisible = false
            self.desktopCleanup = nil
        }
    }

    func preview(_ args: Arguments) {
        guard args.count == 2, let sequence = MCPProtocol.asSafeInt(args["sequence"]),
              let active = MCPProtocol.asBool(args["active"]) else { return }
        desktopOwner?.preview(sequence: sequence, active: active)
    }

    func control(_ method: String, _ args: Arguments) async throws -> Any {
        if method == "agent_desktop_cancel" || method == "cancel_request" {
            if let id = args["requestID"] as? String {
                requestQueue.cancel(id)
                if id == activeRequestID {
                    activeTask?.cancel()
                    desktopOwner?.cancelConsent()
                    desktopOwner?.clearActivity()
                    desktopOwner?.work(nil)
                }
            }
            return ["ok": true]
        }
        guard let desktop = desktopOwner else {
            return ["state": "inactive", "stoppedByPerson": presence.state.stopped, "parentLocked": desktopLocked(),
                    "ready": false, "workerPID": getpid(), "cleanup": ["ok": true, "cleanupErrors": []]]
        }
        if method == "agent_desktop_status" {
            var status = desktop.status()
            status["opaqueFocusLatches"] = input.allOpaqueFocusLatchRecords.map(\.json)
            return status
        }
        desktop.requestStop(); activeTask?.cancel()
        _ = await activeTask?.result
        if let desktopCleanup { await desktopCleanup.value }
        let result = await desktop.stop()
        if !desktop.state.stoppedByPerson && (result["state"] as? String) == "inactive" {
            input.resetOpaqueFocusLatch()
        }
        presence.desktopVisible = false
        return result
    }

    func disconnected() {
        presence.disconnect()
        if activeSensitive || ownsDesktop { activeTask?.cancel() }
        desktopOwner?.cancelConsent()
        desktopOwner?.endSupervision()
        focusGuard.cancel()
        input.cancelOpaqueFocusWatch()
    }

    func shutdown() async {
        disconnected()
        input.releaseFocus()
        observer.restoreAccessibilityModes()
        if let desktopCleanup { await desktopCleanup.value }
        let cleanup: Arguments
        if ownsDesktop {
            let status = await desktop.stop()
            cleanup = status["cleanup"] as? Arguments ?? ["ok": false]
        } else { cleanup = ["ok": true] }
        if cleanup["ok"] as? Bool == false {
            FileHandle.standardError.write(Data("Agent display cleanup errors: \(cleanup["cleanupErrors"] ?? []); removal: \(cleanup["lastRemoval"] ?? [:])\n".utf8))
        }
    }

    func dispatch(_ method: String, _ args: Arguments, requestID: String) async throws -> Any {
        try requestQueue.begin(requestID)
        activeRequestID = requestID
        activeInterruption = nil
        defer { activeRequestID = nil; activeInterruption = nil }
        if desktopOwner?.state.stoppedByPerson == true { throw AgentDesktopState.stopError }
        let screenshot = (args["includeScreenshot"] as? Bool ?? false)
            || (args["includeOCR"] as? Bool ?? false)
            || (args["ocrSinceSignature"] != nil && !(args["ocrSinceSignature"] is NSNull))
            || (method == "click" && args["ocrTarget"] != nil && !(args["ocrTarget"] is NSNull))
        let appCall = PresenceState.inputMethods.contains(method) || method == "get_app_state"
        defer { if appCall { presence.finishedCall() } }
        if presence.state.connected, let query = args["app"] as? String, appCall {
            presence.beginCall(query: query)
        }
        try requireAllowed(method, screenshot: screenshot)
        activeSensitive = ownsDesktop || method == "agent_desktop_start" || PresenceState.requiresPermissionToContinue(method, screenshot: screenshot)
        let task = Task { try await self.perform(method, args) }
        activeTask = task
        var completed = false, timedOut = false
        defer {
            activeTask = nil; activeSensitive = false
            desktopOwner?.finishWork(completed: completed, timedOut: timedOut)
        }
        do {
            let value = try await task.value
            try requireAllowed(method, screenshot: screenshot)
            completed = !task.isCancelled
            timedOut = method == "wait_for_change" && (value as? Arguments)?["reason"] as? String == "timeout"
            return value
        } catch {
            timedOut = (error as? OpenCUError)?.code == "WAIT_TIMEOUT"
            // A rejected target or stale observation can fail before input.perform.
            if appCall { desktopOwner?.clearActivity() }
            try requireAllowed(method, screenshot: screenshot)
            if error is CancellationError, let pause = activeInterruption { throw pause }
            let failure = error as? OpenCUError ?? OpenCUError("ENGINE_ERROR", error.localizedDescription)
            if ownsDesktop || method == "agent_desktop_start" { throw failure }
            throw presence.permissionFailure(failure)
        }
    }

    @MainActor
    private func acquireTargetLease(
        app: TargetApp,
        method: String,
        includeScreenshot: Bool
    ) async throws -> (lease: AdvisoryFileLock.Lease, wasContended: Bool) {
        dispatchPrecondition(condition: .onQueue(.main))
        var contended = false
        let lease = try await AdvisoryFileLock.acquire(
            path: hub.pidLockPath(app.pid),
            timeout: 10.0,
            pollInterval: 0.025,
            errorCode: "TARGET_BUSY",
            errorMessage: "Another OpenCU agent is still operating \(app.name) after 10 seconds. No input was sent.",
            checkAllowed: { [weak self] in
                guard let self else { throw CancellationError() }
                try self.requireAllowed(method, screenshot: includeScreenshot)
                if self.ownsDesktop { try self.desktop.requireContinuation() }
            },
            onContended: { contended = true }
        )
        return (lease, contended)
    }

    private func perform(_ method: String, _ args: Arguments) async throws -> Any {
        try Task.checkCancellation()
        if method == "agent_desktop_start" {
            initializeDesktop()
            presence.desktopVisible = true
            do { return try await desktop.start() }
            catch { presence.desktopVisible = false; throw error }
        }
        if ownsDesktop {
            try desktop.state.requireRunning()
            if method == "activate_app" {
                throw OpenCUError("BACKGROUND_INPUT_UNSUPPORTED", "Agent desktop is watch-only and uses background input. activate_app would take the person's foreground.")
            }
        }
        if method == "doctor" { return permissions() }
        if method == "list_apps" { return observer.listApps() }
        if method == "wait" {
            let ms = try waitMilliseconds(args)
            guard presence.state.connected else { throw OpenCUError("ENGINE_DISCONNECTED", "The client disconnected. No input was sent.") }
            // Time can invalidate pixels while retaining the observed element objects.
            if let current = snapshot {
                snapshot = current.withoutScreenshot()
            }
            desktopOwner?.work(.delay)
            try await Task.sleep(nanoseconds: ms * 1_000_000)
            return ["ok": true]
        }
        let actions = ["click", "drag", "press_key", "type_text", "paste", "scroll", "set_value", "select_text", "perform_secondary_action"]
        guard actions.contains(method) || ["get_app_state", "activate_app", "wait_for_change", "run_actions"].contains(method) else {
            throw OpenCUError("METHOD_NOT_FOUND", "Unknown OpenCU operation: \(method)")
        }
        guard presence.state.connected else { throw OpenCUError("ENGINE_DISCONNECTED", "The client disconnected. No input was sent.") }
        let query = try requiredString(args, "app")
        try requireAccessibility()
        let app = try await observer.resolveApp(query, launch: !presence.state.stopped && (method == "get_app_state" || method == "activate_app"))
        try Task.checkCancellation()
        guard app.pid != getpid(), app.id != "dev.opencu.engine" else {
            throw OpenCUError("INVALID_TARGET", "OpenCU's own interface is reserved for the person and cannot be targeted.")
        }

        presence.called(target: String(app.pid), name: app.name)

        if method == "wait_for_change" {
            return try await performWaitForChange(args, query: query, app: app)
        }

        if method == "run_actions" {
            return try await performRunActions(args, query: query, app: app)
        }

        // Read-only `get_app_state` never acquires `pid-<pid>.lock`.
        if method == "get_app_state" || method == "activate_app" {
            var activationLease: AdvisoryFileLock.Lease?
            defer { activationLease?.release() }
            if method == "activate_app" {
                let acquired = try await acquireTargetLease(
                    app: app,
                    method: method,
                    includeScreenshot: args["includeScreenshot"] as? Bool ?? false
                )
                activationLease = acquired.lease
                input.noteTurnAcquired(contended: acquired.wasContended)
                input.releaseFocus()
                focusGuard.cancel()
                guard app.application.activate(options: []) else {
                    throw OpenCUError("ACTIVATION_FAILED", "The application could not be activated. No input was sent.")
                }
                for _ in 0..<25 {
                    if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.pid { break }
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.pid else {
                    throw OpenCUError("ACTIVATION_FAILED", "The application did not become frontmost. No input was sent.")
                }
                // Stage Manager animates the rendered window after focus changes.
                try await Task.sleep(nanoseconds: 250_000_000)
            }
            let scope = try resolveScopeSelection(args: args, app: app, query: query)
            let captureOptions = try CaptureOptions.parse(args)
            let ocrOptions = try OCROptions.parse(args)
            // A failed read must not leave a previous window usable for input.
            snapshot = nil
            let admitted = ownsDesktop ? try await desktop.prepareObservation(app, explicit: args["desktopExplicitObservation"] as? Bool == true) : true
            observer.requireWindowAllowed = ownsDesktop && admitted ? { [weak self] candidate in
                try self?.agentDisplay.requireAdmitted(candidate)
            } : nil
            defer { observer.requireWindowAllowed = nil }
            let observedGeneration = ownsDesktop ? desktop.state.generation : nil
            if admitted { desktopOwner?.work(.reading) }
            let state = try await observer.observe(
                app,
                includeScreenshot: admitted && (args["includeScreenshot"] as? Bool ?? false),
                captureOptions: captureOptions,
                ocrOptions: admitted ? ocrOptions : OCROptions(),
                reduced: ownsDesktop && !admitted,
                scope: scope,
                agentDesktopAdmitted: ownsDesktop && admitted,
                opaqueFocusLatched: input.isOpaqueFocusLatched(pid: app.pid),
                opaqueFocusLatchRecord: input.opaqueFocusLatchRecord(pid: app.pid)
            )
            if let observedGeneration { try desktop.state.requireGeneration(observedGeneration) }
            var result = state.json
            if ownsDesktop {
                if admitted { try desktop.observed(state.snapshot, generation: observedGeneration!) }
                else {
                    result["text"] = state.text + "\nAgent desktop: reduced, read-only. Reason: \(desktop.observationConsent). No screenshot or input is allowed. Declined/expired windows stay reduced until tool stop and a new start."
                }
                result["agentDesktop"] = ["windowState": admitted ? "admitted" : "reduced", "consent": desktop.observationConsent, "generation": desktop.state.generation]
            }
            snapshot = admitted ? state.snapshot : nil
            return result
        }

        if ownsDesktop { try desktop.requireInput(app, snapshot: snapshot) }
        defer { if ownsDesktop { desktop.endInput() } }
        guard let current = snapshot, current.app.pid == app.pid, current.app.id == app.id else {
            throw OpenCUError("OBSERVATION_REQUIRED", "Read this application's state before sending input. No input was sent.")
        }
        // An action may change geometry even when it ultimately reports failure.
        snapshot = current.withoutScreenshot()
        var resolvedScreenPoint: CGPoint? = nil
        var actionDescriptionOverride: String? = nil
        if method == "click", let rawOCRTarget = args["ocrTarget"], !(rawOCRTarget is NSNull) {
            let ocrTarget = try OCRTarget.parse(rawOCRTarget)
            try requireAllowed("click", screenshot: true)
            let (ocrResult, liveBounds) = try await observer.recognizeWindowOCR(
                snapshot: current,
                region: ocrTarget.region,
                locateSubstring: ocrTarget.match == .contains ? ocrTarget.text : nil
            )
            let matched = try VisionOCR.matchTarget(ocrTarget, in: ocrResult.lines, windowSize: liveBounds.size)
            resolvedScreenPoint = CGPoint(x: liveBounds.minX + matched.center.x, y: liveBounds.minY + matched.center.y)
            actionDescriptionOverride = "click(ocr:\(ocrTarget.text.prefix(24)))"
        }
        let effect = try await executeSingleInput(
            method: method,
            args: args,
            app: app,
            current: current,
            resolvedScreenPoint: resolvedScreenPoint,
            actionDescriptionOverride: actionDescriptionOverride
        )
        if effect.requiresObservation { snapshot = nil }
        var result = effect.actionResult
        if input.lastActionWasSynchronous && !effect.requiresObservation {
            result["synchronous"] = true
        }
        result["app"] = app.json
        return result
    }

    @MainActor
    private func executeSingleInput(
        method: String,
        args: Arguments,
        app: TargetApp,
        current: WindowSnapshot,
        resolvedScreenPoint: CGPoint? = nil,
        actionDescriptionOverride: String? = nil
    ) async throws -> MenuEffect {
        try requireAllowed(method)
        if ownsDesktop { try desktop.requireContinuation() }

        // Hold `pid-<pid>.lock` ONLY around the atomic input delivery.
        let acquired = try await acquireTargetLease(
            app: app,
            method: method,
            includeScreenshot: false
        )
        let pidLease = acquired.lease
        defer { pidLease.release() }
        input.noteTurnAcquired(contended: acquired.wasContended)
        input.releaseFocus(unlessTarget: app.pid)
        if current.isOpaque && !current.app.isFrontmost {
            focusGuard.cancel()
        } else {
            focusGuard.protect(target: app.pid)
        }
        do {
            desktopOwner?.work(.operating)
            let effect = try await input.perform(method: method, args: args, snapshot: current, resolvedScreenPoint: resolvedScreenPoint, actionDescriptionOverride: actionDescriptionOverride)
            observer.noteInputCompleted()
            if effect.requiresObservation { desktopOwner?.clearActivity() }
            observer.record(effect, pid: app.pid)
            return effect
        } catch {
            desktopOwner?.clearActivity()
            throw error
        }
    }

    @MainActor
    private func resolveScopeSelection(
        args: Arguments,
        app: TargetApp,
        query: String
    ) throws -> ScopeSelection<MacScopeRoot>.Selection? {
        guard args["scope"] != nil else {
            scopes.clearRequest()
            return nil
        }
        let index = try finiteNumber(args, "scope")
        guard index >= 1, index < Double(Int.max), index.rounded(.towardZero) == index else {
            throw OpenCUError("INVALID_ARGUMENT", "scope must be a positive integer.")
        }
        var elements: [Int: MacScopeRoot] = [:]
        if let current = snapshot, current.app.pid == app.pid, current.app.id == app.id,
           current.app.application.launchDate == app.application.launchDate,
           let element = current.elements[Int(index)], let path = current.elementPaths[Int(index)] {
            elements[Int(index)] = MacScopeRoot(identity: AXIdentity(element), path: path, windowIsOpaque: current.isOpaque)
        }
        return scopes.select(
            index: Int(index),
            request: args["scopeRequest"] as? String,
            app: "\(app.pid):\(String(describing: app.application.launchDate)):\(query)",
            elements: elements
        )
    }

    @MainActor
    private func observeSettledState(
        app: TargetApp,
        args: Arguments,
        includeScreenshot: Bool,
        scope: ScopeSelection<MacScopeRoot>.Selection?
    ) async throws -> Arguments {
        let captureOptions = try CaptureOptions.parse(args)
        let ocrOptions = try OCROptions.parse(args)
        snapshot = nil
        let admitted = ownsDesktop ? try await desktop.prepareObservation(app, explicit: false) : true
        observer.requireWindowAllowed = ownsDesktop && admitted ? { [weak self] candidate in
            try self?.agentDisplay.requireAdmitted(candidate)
        } : nil
        defer { observer.requireWindowAllowed = nil }
        let observedGeneration = ownsDesktop ? desktop.state.generation : nil
        if admitted { desktopOwner?.work(.reading) }
        let state = try await observer.observe(
            app,
            includeScreenshot: admitted && includeScreenshot,
            captureOptions: captureOptions,
            ocrOptions: admitted ? ocrOptions : OCROptions(),
            reduced: ownsDesktop && !admitted,
            scope: scope,
            agentDesktopAdmitted: ownsDesktop && admitted,
            opaqueFocusLatched: input.isOpaqueFocusLatched(pid: app.pid),
            opaqueFocusLatchRecord: input.opaqueFocusLatchRecord(pid: app.pid)
        )
        if let observedGeneration { try desktop.state.requireGeneration(observedGeneration) }
        var result = state.json
        if ownsDesktop {
            if admitted { try desktop.observed(state.snapshot, generation: observedGeneration!) }
            else {
                result["text"] = state.text + "\nAgent desktop: reduced, read-only. Reason: \(desktop.observationConsent). No screenshot or input is allowed. Declined/expired windows stay reduced until tool stop and a new start."
            }
            result["agentDesktop"] = ["windowState": admitted ? "admitted" : "reduced", "consent": desktop.observationConsent, "generation": desktop.state.generation]
        }
        snapshot = admitted ? state.snapshot : nil
        return result
    }

    @MainActor
    private func performWaitForChange(
        _ args: Arguments,
        query: String,
        app: TargetApp
    ) async throws -> Any {
        let spec = try WaitSpec.parse(args)
        _ = try CaptureOptions.parse(args)
        try requireAllowed("wait_for_change", screenshot: spec.needsLuma || spec.includeScreenshot)
        // A standalone wait has no preceding input step to establish the
        // generation. Use the same exact-window admission as an inline wait.
        if ownsDesktop { try desktop.requireInput(app, snapshot: snapshot) }
        defer { if ownsDesktop { desktop.endInput() } }

        guard let current = snapshot,
              current.app.pid == app.pid,
              current.app.id == app.id,
              current.app.application.launchDate == app.application.launchDate else {
            throw OpenCUError("OBSERVATION_REQUIRED", "Read this application's state before calling wait_for_change.")
        }
        guard let targetWindow = current.window else {
            throw OpenCUError("NO_ACCESSIBLE_WINDOW", "wait_for_change requires one previously observed window.")
        }

        let scope = try resolveScopeSelection(args: args, app: app, query: query)
        // Waiting invalidates prior pixel coordinates until a fresh screenshot is requested.
        snapshot = current.withoutScreenshot()

        let eventSource = AXChangeEventSource(pid: app.pid, window: targetWindow)
        defer { eventSource.stop() }
        var frameSubID: UUID?
        let frameWakeStream: AsyncStream<UInt64>? = (ownsDesktop && spec.needsLuma) ? AsyncStream<UInt64> { continuation in
            let id = desktop.subscribeHotFrames { seq in continuation.yield(seq) }
            frameSubID = id
            continuation.onTermination = { _ in
                Task { @MainActor [weak self] in self?.desktopOwner?.unsubscribeHotFrames(id) }
            }
        } : nil
        defer { if let frameSubID { desktopOwner?.unsubscribeHotFrames(frameSubID) } }

        let waitResult: WaitResult
        desktopOwner?.work(.watching)
        do {
            waitResult = try await ChangeWatcherRunner.run(
                spec: spec,
                checkSafety: { [weak self] in
                    guard let self else { throw CancellationError() }
                    guard self.presence.state.connected else {
                        throw OpenCUError("ENGINE_DISCONNECTED", "The client disconnected while waiting for change.")
                    }
                    try self.requireAllowed("wait_for_change", screenshot: spec.needsLuma)
                    if desktopLocked() {
                        throw OpenCUError("SCREEN_LOCKED", "macOS is locked. Unlock this Mac before waiting for window changes.")
                    }
                    if self.ownsDesktop { try self.desktop.requireContinuation() }
                    try Task.checkCancellation()
                },
                probe: { [weak self] needLuma in
                    guard let self else { throw CancellationError() }
                    return try await self.observer.probeWindowState(
                        snapshot: current,
                        scope: scope,
                        captureLuma: needLuma,
                        roi: spec.primaryCaptureROI,
                        nowMs: ProcessInfo.processInfo.systemUptime * 1000.0
                    )
                },
                eventStream: eventSource.stream,
                frameWakeStream: frameWakeStream
            )
        } catch let error as OpenCUError where error.code == "WINDOW_CHANGED" {
            snapshot = nil
            throw error
        }

        let ocrOptions = try OCROptions.parse(args)
        try requireAllowed("wait_for_change", screenshot: spec.includeScreenshot || ocrOptions.requested)
        try Task.checkCancellation()

        let settled = try await observeSettledState(
            app: app,
            args: args,
            includeScreenshot: spec.includeScreenshot,
            scope: scope
        )
        var response = settled
        for (key, value) in waitResult.json {
            response[key] = value
        }
        return response
    }

    @MainActor
    private func performRunActions(
        _ args: Arguments,
        query: String,
        app: TargetApp
    ) async throws -> Any {
        let steps = try BatchStep.parseSteps(args["actions"])
        _ = try CaptureOptions.parse(args)
        let ocrOptions = try OCROptions.parse(args)
        // Even a wait-only desktop batch needs an admitted generation for
        // checkSafety. A normal worker still allows a delay without a snapshot.
        let needsSnapshot = ownsDesktop || steps.contains { $0.method != "wait" || $0.until != nil || $0.stepGuard != nil }
        if ownsDesktop { try desktop.requireInput(app, snapshot: snapshot) }
        defer { if ownsDesktop { desktop.endInput() } }

        var activeSnapshot: WindowSnapshot?
        if needsSnapshot {
            guard let current = snapshot,
                  current.app.pid == app.pid,
                  current.app.id == app.id,
                  current.app.application.launchDate == app.application.launchDate else {
                throw OpenCUError("OBSERVATION_REQUIRED", "Read this application's state before sending input. No input was sent.")
            }
            activeSnapshot = current
        } else if let current = snapshot, current.app.pid == app.pid, current.app.id == app.id {
            activeSnapshot = current
        }

        let scope = try resolveScopeSelection(args: args, app: app, query: query)
        let hasFreshScreenshot = activeSnapshot?.screenshotWidth != nil && activeSnapshot?.screenshotHeight != nil
        let initialCoordSnapshot = hasFreshScreenshot ? activeSnapshot : nil
        let baselineDialogs = Set(activeSnapshot?.activeDialogs.map(\.id) ?? [])
        var lastStepSynchronous = false
        let batchNeedsLumaGuard = steps.contains { $0.stepGuard?.needsLuma == true }
        var batchLumaBaseline: LumaFrame? = nil
        if batchNeedsLumaGuard, let initial = activeSnapshot {
            try requireAllowed("run_actions", screenshot: true)
            batchLumaBaseline = try await observer.sampleLumaFrame(snapshot: initial, roi: .fullWindow)
        }

        let outcome = try await BatchRunner.run(
            steps: steps,
            hasFreshScreenshot: hasFreshScreenshot,
            baselineDialogIDs: baselineDialogs,
            checkSafety: { [weak self] in
                guard let self else { throw CancellationError() }
                guard self.presence.state.connected else {
                    throw OpenCUError("ENGINE_DISCONNECTED", "The client disconnected. No further input was sent.")
                }
                try self.requireAllowed("run_actions")
                if desktopLocked() {
                    throw OpenCUError("SCREEN_LOCKED", "macOS is locked. Unlock this Mac before continuing.")
                }
                if self.ownsDesktop { try self.desktop.requireContinuation() }
                try Task.checkCancellation()
            },
            checkWindowState: { [weak self] step, needElements in
                guard let self else { throw CancellationError() }
                guard let current = activeSnapshot else {
                    if step.method == "wait" && step.until == nil && step.stepGuard == nil {
                        return BatchWindowCheck(sameWindow: true)
                    }
                    throw OpenCUError("OBSERVATION_REQUIRED", "Read this application's state before sending input.")
                }
                let result = try self.observer.checkBatchWindowState(for: current, needElements: needElements)
                if let refreshed = result.refreshedSnapshot {
                    activeSnapshot = refreshed
                    self.snapshot = refreshed
                }
                return result.check
            },
            checkGuard: { [weak self] stepGuard, _ in
                guard let self else { throw CancellationError() }
                guard let current = activeSnapshot else {
                    throw OpenCUError("OBSERVATION_REQUIRED", "Read this application's state before evaluating local guard.")
                }
                try self.requireAllowed("run_actions", screenshot: true)
                var ocrLines: [OCRLine]? = nil
                var ocrSig: String? = nil
                var liveBounds = current.bounds
                if stepGuard.needsOCR {
                    let ocr = try await self.observer.recognizeWindowOCR(
                        snapshot: current,
                        region: stepGuard.region,
                        waitForFreshHotFrame: true
                    )
                    ocrLines = ocr.result.lines
                    ocrSig = ocr.result.signature
                    liveBounds = ocr.liveBounds
                }
                var lumaCurrent: LumaFrame? = nil
                if stepGuard.needsLuma {
                    lumaCurrent = try await self.observer.sampleLumaFrame(
                        snapshot: current,
                        roi: .fullWindow,
                        waitForFreshHotFrame: true
                    )
                }
                return stepGuard.evaluate(
                    ocrLines: ocrLines,
                    ocrSignature: ocrSig,
                    lumaBaseline: batchLumaBaseline,
                    lumaCurrent: lumaCurrent,
                    windowSize: liveBounds.size
                )
            },
            executeStep: { [weak self] step, stepIndex, resolvedElementIndex in
                guard let self else { throw CancellationError() }
                if step.method == "wait" {
                    lastStepSynchronous = true
                    if let cur = activeSnapshot {
                        let noShot = cur.withoutScreenshot()
                        activeSnapshot = noShot
                        self.snapshot = noShot
                    }
                    let ms = try waitMilliseconds(step.params)
                    self.desktopOwner?.work(.delay)
                    try await Task.sleep(nanoseconds: ms * 1_000_000)
                    return .ok
                }
                guard let baseSnapshot = activeSnapshot else {
                    throw OpenCUError("OBSERVATION_REQUIRED", "Read this application's state before sending input.")
                }
                var stepArgs = step.params
                if let resolvedElementIndex {
                    stepArgs["element_index"] = resolvedElementIndex
                }
                // For guarded index > 0 raw coordinate steps, re-attach the verified pre-batch
                // screenshot geometry strictly for this step AFTER its local guard has passed;
                // self.snapshot remains screenshot-less outside the batch.
                let stepSnapshot: WindowSnapshot
                if stepIndex > 0, step.usesCoordinates, step.stepGuard != nil, let ref = initialCoordSnapshot {
                    stepSnapshot = WindowSnapshot(
                        app: baseSnapshot.app,
                        window: baseSnapshot.window,
                        bounds: ref.bounds,
                        windowID: baseSnapshot.windowID,
                        elements: baseSnapshot.elements,
                        elementPaths: baseSnapshot.elementPaths,
                        elementTraits: baseSnapshot.elementTraits,
                        screenshotWidth: ref.screenshotWidth,
                        screenshotHeight: ref.screenshotHeight,
                        screenshotBounds: ref.screenshotBounds,
                        windowIsOpaque: baseSnapshot.windowIsOpaque,
                        agentDesktopAdmitted: baseSnapshot.agentDesktopAdmitted,
                        elementSummaries: baseSnapshot.elementSummaries,
                        activeDialogs: baseSnapshot.activeDialogs
                    )
                } else {
                    stepSnapshot = baseSnapshot
                }

                var resolvedScreenPoint: CGPoint? = nil
                var actionDescOverride: String? = nil
                if let ocrTarget = step.ocrTarget {
                    try self.requireAllowed("run_actions", screenshot: true)
                    let (ocrResult, liveBounds) = try await self.observer.recognizeWindowOCR(
                        snapshot: baseSnapshot,
                        region: ocrTarget.region,
                        locateSubstring: ocrTarget.match == .contains ? ocrTarget.text : nil,
                        waitForFreshHotFrame: true
                    )
                    let matched = try VisionOCR.matchTarget(
                        ocrTarget,
                        in: ocrResult.lines,
                        windowSize: liveBounds.size,
                        stepNumber: stepIndex + 1,
                        stepsCompleted: stepIndex
                    )
                    resolvedScreenPoint = CGPoint(x: liveBounds.minX + matched.center.x, y: liveBounds.minY + matched.center.y)
                    actionDescOverride = "click(ocr:\(ocrTarget.text.prefix(24)))"
                }

                let consumed = baseSnapshot.withoutScreenshot()
                activeSnapshot = consumed
                self.snapshot = consumed

                let effect = try await self.executeSingleInput(
                    method: step.method,
                    args: stepArgs,
                    app: app,
                    current: stepSnapshot,
                    resolvedScreenPoint: resolvedScreenPoint,
                    actionDescriptionOverride: actionDescOverride
                )
                lastStepSynchronous = self.input.lastActionWasSynchronous && !effect.requiresObservation
                if effect.requiresObservation {
                    activeSnapshot = nil
                    self.snapshot = nil
                    return .unknownOutcome(message: MenuEffect.unconfirmedMessage)
                }
                return .ok
            },
            runUntil: { [weak self] untilSpec, _ in
                guard let self else { throw CancellationError() }
                guard let current = activeSnapshot, let targetWindow = current.window else {
                    throw OpenCUError("NO_ACCESSIBLE_WINDOW", "Inline until wait requires an observed window.")
                }
                let eventSource = AXChangeEventSource(pid: app.pid, window: targetWindow)
                defer { eventSource.stop() }
                var frameSubID: UUID?
                let frameWakeStream: AsyncStream<UInt64>? = (self.ownsDesktop && untilSpec.needsLuma) ? AsyncStream<UInt64> { continuation in
                    let id = self.desktop.subscribeHotFrames { seq in continuation.yield(seq) }
                    frameSubID = id
                    continuation.onTermination = { _ in
                        Task { @MainActor [weak self] in self?.desktopOwner?.unsubscribeHotFrames(id) }
                    }
                } : nil
                defer { if let frameSubID { self.desktopOwner?.unsubscribeHotFrames(frameSubID) } }
                self.desktopOwner?.work(.watching)
                let waitResult = try await ChangeWatcherRunner.run(
                    spec: untilSpec,
                    checkSafety: { [weak self] in
                        guard let self else { throw CancellationError() }
                        guard self.presence.state.connected else {
                            throw OpenCUError("ENGINE_DISCONNECTED", "The client disconnected while waiting in run_actions.")
                        }
                        try self.requireAllowed("run_actions", screenshot: untilSpec.needsLuma)
                        if desktopLocked() {
                            throw OpenCUError("SCREEN_LOCKED", "macOS is locked. Unlock this Mac before continuing.")
                        }
                        if self.ownsDesktop { try self.desktop.requireContinuation() }
                        try Task.checkCancellation()
                    },
                    probe: { [weak self] needLuma in
                        guard let self else { throw CancellationError() }
                        return try await self.observer.probeWindowState(
                            snapshot: current,
                            scope: nil,
                            captureLuma: needLuma,
                            roi: untilSpec.primaryCaptureROI,
                            nowMs: ProcessInfo.processInfo.systemUptime * 1000.0
                        )
                    },
                    eventStream: eventSource.stream,
                    frameWakeStream: frameWakeStream
                )
                if waitResult.matched, let refreshed = try? self.observer.checkBatchWindowState(for: current, needElements: true).refreshedSnapshot {
                    activeSnapshot = refreshed
                    self.snapshot = refreshed
                }
                return waitResult
            }
        )

        switch outcome {
        case .unknownOutcome(let stepsCompleted, let actionsAttempted, let failedStep, let message, let waitRecords):
            snapshot = nil
            var result: Arguments = [
                "ok": true,
                "outcome": "unknown",
                "code": "ACTION_OUTCOME_UNKNOWN",
                "message": message,
                "stepsCompleted": stepsCompleted,
                "actionsAttempted": actionsAttempted,
                "failedStep": failedStep,
                "app": app.json,
            ]
            if !waitRecords.isEmpty { result["waitEvents"] = waitRecords.map(\.json) }
            return result

        case .completed(let stepsCompleted, let actionsAttempted, let waitRecords):
            var result: Arguments = [
                "ok": true,
                "stepsCompleted": stepsCompleted,
                "actionsAttempted": actionsAttempted,
                "app": app.json,
            ]
            if !waitRecords.isEmpty { result["waitEvents"] = waitRecords.map(\.json) }
            let observeAfter = args["observeAfter"] as? Bool ?? true
            if observeAfter {
                let lastStepHadWait = steps.last?.until != nil || steps.last?.method == "wait"
                if !lastStepHadWait && !lastStepSynchronous {
                    try await Task.sleep(nanoseconds: 15_000_000)
                }
                let includeScreenshot = args["includeScreenshot"] as? Bool ?? false
                do {
                    try requireAllowed("get_app_state", screenshot: includeScreenshot || ocrOptions.requested)
                    result["state"] = try await observeSettledState(
                        app: app,
                        args: args,
                        includeScreenshot: includeScreenshot,
                        scope: scope
                    )
                } catch let error as OpenCUError {
                    var errJSON: Arguments = ["code": error.code, "message": error.message]
                    if let details = error.details { errJSON["data"] = details }
                    result["observationError"] = errJSON
                } catch {
                    result["observationError"] = ["code": "ENGINE_ERROR", "message": error.localizedDescription]
                }
            }
            return result
        }
    }
}

func permissions() -> [String: Any] {
    ["engine": "opencu", "version": "0.9.4", "platform": "macos",
     "accessibility": AXIsProcessTrusted(), "screenRecording": CGPreflightScreenCaptureAccess(), "screenLocked": desktopLocked(),
     "ownPermissions": EngineResponsibility.verified, "captureContext": EngineResponsibility.json,
     "workerPID": getpid(), "responsiblePID": EngineResponsibility.responsiblePID().map { $0 as Any } ?? NSNull(),
     "launchedBy": EngineResponsibility.worker ? "launchd" : "direct",
     "transport": "stdio", "requiresAccount": false, "requiresOfficialRuntime": false]
}

@discardableResult
func emit(_ value: Any) -> Bool {
    do {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed])
        try FileHandle.standardOutput.write(contentsOf: data + Data([10]))
        return true
    } catch {
        try? FileHandle.standardError.write(contentsOf: Data("OpenCU could not encode or deliver a response; closing the connection.\n".utf8))
        return false
    }
}

@main
struct OpenCUMain {
    @MainActor
    static func main() {
        // Hidden one-shot metadata mode. Must precede NSApplication creation,
        // worker launch, doctor/setup, and all permission/AX calls.
        if CommandLine.arguments.dropFirst() == ["--online-displays"] {
            do {
                let data = try OnlineDisplays.encode(OnlineDisplays.current())
                try FileHandle.standardOutput.write(contentsOf: data + Data([10]))
            } catch {
                emit(["error": error.localizedDescription])
                exit(1)
            }
            return
        }
        if CommandLine.arguments.contains("--version") { print("opencu-engine 0.9.4"); return }
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == "mcp" { exit(MCPServer.run(arguments: Array(arguments.dropFirst()))) }
        if arguments == ["serve"] { exit(WorkerLauncher.relay(mode: "serve")) }
        if arguments == ["--doctor"] { exit(WorkerLauncher.relay(mode: "doctor")) }
        let worker = arguments.count == 3 && arguments[0] == "worker" && ["serve", "doctor"].contains(arguments[1])
        if getenv("OPENCU_WORKER_TOKEN") != nil && !worker {
            FileHandle.standardError.write(Data("OpenCU worker: invalid launch context.\n".utf8))
            exit(1)
        }
        if worker {
            do { try WorkerLauncher.attach(mode: arguments[1], path: arguments[2]) }
            catch {
                FileHandle.standardError.write(Data("OpenCU worker: \(error).\n".utf8))
                exit(1)
            }
        }
        // Keep the activity alive through serve's disconnect/shutdown cleanup.
        // Avoid App Nap without inhibiting the person's display or system sleep.
        let activity = worker ? ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep, reason: "OpenCU client connection") : nil
        defer { if let activity { ProcessInfo.processInfo.endActivity(activity) } }
        if worker && arguments[1] == "doctor" { emit(permissions()); return }
        _ = NSApplication.shared
        NSApplication.shared.setActivationPolicy(.accessory)
        if arguments == ["--setup"] {
            let setup = PermissionSetup()
            setup.didClose = { NSApp.stop(nil); wakeApplicationLoop() }
            setup.show(activate: true)
            withExtendedLifetime(setup) { NSApp.run() }
            return
        }
        guard worker && arguments[1] == "serve" else {
            FileHandle.standardError.write(Data("Usage: opencu-engine mcp | serve | --doctor | --setup | --version\n".utf8))
            return
        }
        let engine = Engine()
        Task { await serve(engine); NSApp.stop(nil); wakeApplicationLoop() }
        NSApp.run()
    }

    @MainActor private static func serve(_ engine: Engine) async {
        // Run cleanup on the main actor, never inside a POSIX signal handler.
        // Signals stop accepting queued work; an in-flight action unwinds first.
        signal(SIGPIPE, SIG_IGN)
        var stopping = false
        var finishInput: (() -> Void)?
        var signalSources: [DispatchSourceSignal] = []
        for number in [SIGINT, SIGTERM, SIGHUP] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { stopping = true; engine.disconnected(); finishInput?() }
            source.resume()
            signalSources.append(source)
        }
        let lines = AsyncStream<String> { continuation in
            finishInput = { continuation.finish() }
            Task.detached {
                while let line = readLine() { continuation.yield(line) }
                continuation.finish()
                await MainActor.run { engine.disconnected() }
            }
        }
        var tail: Task<Void, Never>?
        var controls: [UUID: Task<Void, Never>] = [:]
        @MainActor func respond(_ request: Arguments, control: Bool) async {
            let id = request["id"] ?? NSNull()
            do {
                guard let method = request["method"] as? String, let args = request["params"] as? Arguments else {
                    throw OpenCUError("INVALID_REQUEST", "Expected id, method and params.")
                }
                let result: Any
                if control { result = try await engine.control(method, args) }
                else { result = try await engine.dispatch(method, args, requestID: String(describing: id)) }
                if !emit(["id": id, "result": result]) { engine.disconnected(); stopping = true; finishInput?() }
            } catch {
                let failure = error as? OpenCUError ?? OpenCUError("ENGINE_ERROR", error.localizedDescription)
                var errorJSON: Arguments = ["code": failure.code, "message": failure.message]
                if let details = failure.details { errorJSON["data"] = details }
                if !emit(["id": id, "error": errorJSON]) { engine.disconnected(); stopping = true; finishInput?() }
            }
        }
        for await line in lines {
            if stopping { break }
            guard line.utf8.count <= 4_194_304, let data = line.data(using: .utf8),
                  let request = try? JSONSerialization.jsonObject(with: data) as? Arguments,
                  request["id"] != nil || request["method"] as? String == "agent_desktop_preview" else {
                _ = emit(["id": NSNull(), "error": ["code": "INVALID_REQUEST", "message": "Expected a JSON object with id, method and params."]])
                continue
            }
            let method = request["method"] as? String ?? ""
            if method == "agent_desktop_preview", request["id"] == nil {
                if let params = request["params"] as? Arguments { engine.preview(params) }
                continue
            }
            if ["agent_desktop_status", "agent_desktop_stop", "agent_desktop_cancel", "cancel_request"].contains(method) {
                let key = UUID()
                controls[key] = Task { await respond(request, control: true); controls.removeValue(forKey: key) }
            } else {
                do { try engine.enqueue(String(describing: request["id"]!)) }
                catch {
                    _ = emit(["id": request["id"]!, "error": ["code": "INVALID_REQUEST", "message": error.localizedDescription]])
                    continue
                }
                let previous = tail
                tail = Task {
                    await previous?.value
                    if !stopping { await respond(request, control: false) }
                }
            }
        }
        stopping = true
        engine.disconnected()
        await tail?.value
        for task in Array(controls.values) { await task.value }
        await engine.shutdown()
        for source in signalSources { source.cancel() }
    }
}

/// NSApplication.stop only takes effect after the next event. This application-
/// local event wakes an idle run loop without posting any device input.
@MainActor
private func wakeApplicationLoop() {
    if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
                                     timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
        NSApp.postEvent(event, atStart: false)
    }
}
