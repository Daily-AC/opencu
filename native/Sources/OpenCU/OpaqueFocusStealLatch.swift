import AppKit
import ApplicationServices
import Foundation

/// Pure state machine for per-session focus-steal detection on background opaque windows.
/// No AppKit/AX/clock calls: the runtime wrapper supplies frontmost PIDs, timestamps and human-input age.
struct OpaqueFocusStealState {
    struct ActiveGuard: Equatable {
        let targetPID: pid_t
        var previousFrontmostPID: pid_t?
        var stolenDetected: Bool = false
        var restoreRequested: Bool = false
    }

    struct PostWatch: Equatable {
        let targetPID: pid_t
        var previousFrontmostPID: pid_t?
        let expiresAt: TimeInterval
    }

    enum Action: Equatable {
        case none
        case tripAndRestore(previousPID: pid_t)
        case tripWithoutRestore
    }

    struct FinishResult: Equatable {
        let tripped: Bool
        let restorePID: pid_t?
    }

    static let errorCode = "OPAQUE_FOCUS_STOLE"
    static let defaultHumanInputGraceSeconds: Double = 0.5
    static let defaultPostWatchSeconds: Double = 2.0

    private(set) var latchedPIDs: Set<pid_t> = []
    private(set) var activeGuard: ActiveGuard?
    private(set) var postWatch: PostWatch?

    func isLatched(pid: pid_t) -> Bool {
        latchedPIDs.contains(pid)
    }

    var hasTrippedActiveGuard: Bool {
        activeGuard?.stolenDetected == true
    }

    static func latchedError(alreadyLatched: Bool) -> OpenCUError {
        if alreadyLatched {
            return OpenCUError(
                errorCode,
                "Background input for this custom-drawn window is disabled for the rest of this session because the application previously stole foreground focus. No input was sent."
            )
        }
        return OpenCUError(
            errorCode,
            "This custom-drawn window stole foreground focus during background input. Background input for this application is now latched disabled for the rest of this session."
        )
    }

    mutating func begin(targetPID: pid_t, frontmostPID: pid_t?) throws {
        if latchedPIDs.contains(targetPID) {
            throw Self.latchedError(alreadyLatched: true)
        }
        postWatch = nil
        guard frontmostPID != targetPID else {
            // Target is genuinely frontmost; do not arm a background focus-steal guard.
            activeGuard = nil
            return
        }
        let validPrevious = frontmostPID.flatMap { $0 > 0 && $0 != targetPID ? $0 : nil }
        activeGuard = ActiveGuard(targetPID: targetPID, previousFrontmostPID: validPrevious)
    }

    mutating func observeFrontmost(
        pid: pid_t?,
        now: TimeInterval = 0,
        recentHumanInputSeconds: Double,
        humanInputGraceSeconds: Double = defaultHumanInputGraceSeconds
    ) -> Action {
        if var current = activeGuard {
            if pid == current.targetPID {
                if recentHumanInputSeconds <= humanInputGraceSeconds {
                    activeGuard = nil
                    return .none
                }
                latchedPIDs.insert(current.targetPID)
                current.stolenDetected = true
                if !current.restoreRequested {
                    current.restoreRequested = true
                    activeGuard = current
                    if let prev = current.previousFrontmostPID, prev > 0, prev != current.targetPID {
                        return .tripAndRestore(previousPID: prev)
                    }
                    return .tripWithoutRestore
                }
                activeGuard = current
                return .none
            }
            if let pid, pid > 0, pid != current.previousFrontmostPID {
                // Another app or system confirmation took foreground; do not yank focus back over it.
                current.previousFrontmostPID = nil
                activeGuard = current
            }
            return .none
        }

        guard var watch = postWatch else { return .none }
        if now >= watch.expiresAt {
            postWatch = nil
            return .none
        }
        if pid == watch.targetPID {
            postWatch = nil
            if recentHumanInputSeconds <= humanInputGraceSeconds {
                return .none
            }
            latchedPIDs.insert(watch.targetPID)
            if let prev = watch.previousFrontmostPID, prev > 0, prev != watch.targetPID {
                return .tripAndRestore(previousPID: prev)
            }
            return .tripWithoutRestore
        }
        if let pid, pid > 0, pid != watch.previousFrontmostPID {
            watch.previousFrontmostPID = nil
            postWatch = watch
        }
        return .none
    }

    mutating func finish(
        currentFrontmostPID: pid_t?,
        now: TimeInterval,
        recentHumanInputSeconds: Double,
        humanInputGraceSeconds: Double = defaultHumanInputGraceSeconds,
        postWatchSeconds: Double = defaultPostWatchSeconds
    ) -> FinishResult {
        guard activeGuard != nil else {
            return FinishResult(tripped: false, restorePID: nil)
        }
        let action = observeFrontmost(
            pid: currentFrontmostPID,
            now: now,
            recentHumanInputSeconds: recentHumanInputSeconds,
            humanInputGraceSeconds: humanInputGraceSeconds
        )
        guard let completed = activeGuard else {
            // Cancelled cleanly due to genuine human click on the target.
            return FinishResult(tripped: false, restorePID: nil)
        }
        activeGuard = nil
        if completed.stolenDetected {
            postWatch = nil
            if case .tripAndRestore(let prev) = action {
                return FinishResult(tripped: true, restorePID: prev)
            }
            return FinishResult(tripped: true, restorePID: nil)
        }
        if postWatchSeconds > 0 {
            postWatch = PostWatch(
                targetPID: completed.targetPID,
                previousFrontmostPID: completed.previousFrontmostPID,
                expiresAt: now + postWatchSeconds
            )
        }
        return FinishResult(tripped: false, restorePID: nil)
    }

    /// Cancels in-flight and post-action watching (e.g. on person interaction or disconnect)
    /// without ever clearing already-latched PIDs for this session.
    mutating func cancelWatching() {
        activeGuard = nil
        postWatch = nil
    }
}

/// Runtime focus-steal circuit breaker for background opaque windows.
/// Watches NSWorkspace activation notifications during and briefly after every opaque background
/// input call, immediately latching the offending PID (`OPAQUE_FOCUS_STOLE`) and restoring the
/// prior foreground app when the target steals WindowServer foreground.
@MainActor
final class OpaqueFocusStealLatch {
    private var state = OpaqueFocusStealState()
    nonisolated(unsafe) private var observer: NSObjectProtocol?
    private var activeOnTrip: (() -> Void)?
    private(set) var restoredCount = 0

    var onTrip: (() -> Void)?

    private let frontmostProvider: () -> (pid: pid_t, bundleID: String?)?
    private let humanInputAgeProvider: () -> Double
    private let nowProvider: () -> TimeInterval
    private let restoreFrontmostApp: (pid_t) -> Bool

    init(
        observeWorkspace: Bool = true,
        frontmostProvider: (() -> (pid: pid_t, bundleID: String?)?)? = nil,
        humanInputAgeProvider: (() -> Double)? = nil,
        nowProvider: (() -> TimeInterval)? = nil,
        restoreFrontmostApp: ((pid_t) -> Bool)? = nil
    ) {
        self.frontmostProvider = frontmostProvider ?? {
            guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
            return (app.processIdentifier, app.bundleIdentifier)
        }
        self.humanInputAgeProvider = humanInputAgeProvider ?? {
            [CGEventType.leftMouseDown, .rightMouseDown, .otherMouseDown]
                .map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }
                .min() ?? .infinity
        }
        self.nowProvider = nowProvider ?? { ProcessInfo.processInfo.systemUptime }
        self.restoreFrontmostApp = restoreFrontmostApp ?? { pid in
            guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated,
                  !FocusGuard.isPresenceProcess(pid: pid, bundleID: app.bundleIdentifier),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier != pid else {
                return false
            }
            return AXUIElementSetAttributeValue(
                AXUIElementCreateApplication(pid),
                kAXFrontmostAttribute as CFString,
                kCFBooleanTrue
            ) == .success
        }
        if observeWorkspace {
            observer = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                MainActor.assumeIsolated {
                    self?.handleActivation(pid: app?.processIdentifier, bundleID: app?.bundleIdentifier)
                }
            }
        }
    }

    deinit {
        if let observer {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    func isLatched(pid: pid_t) -> Bool {
        state.isLatched(pid: pid)
    }

    func checkNotLatched(pid: pid_t) throws {
        if state.isLatched(pid: pid) {
            throw OpaqueFocusStealState.latchedError(alreadyLatched: true)
        }
    }

    func cancelWatching() {
        state.cancelWatching()
        activeOnTrip = nil
    }

    func checkActiveTrip(onTrip localOnTrip: (() -> Void)? = nil) throws {
        let current = currentNonPresenceFrontmostPID()
        let action = state.observeFrontmost(
            pid: current,
            now: nowProvider(),
            recentHumanInputSeconds: humanInputAgeProvider()
        )
        apply(action: action, localOnTrip: localOnTrip)
        if state.hasTrippedActiveGuard {
            localOnTrip?()
            onTrip?()
            throw OpaqueFocusStealState.latchedError(alreadyLatched: false)
        }
    }

    func handleActivation(pid: pid_t?, bundleID: String?) {
        if let pid, FocusGuard.isPresenceProcess(pid: pid, bundleID: bundleID) {
            state.cancelWatching()
            return
        }
        let action = state.observeFrontmost(
            pid: pid,
            now: nowProvider(),
            recentHumanInputSeconds: humanInputAgeProvider()
        )
        apply(action: action, localOnTrip: activeOnTrip)
    }

    func guardOpaqueAction<T>(
        snapshot: WindowSnapshot,
        settleNanoseconds: UInt64 = 90_000_000,
        onTrip localOnTrip: @escaping () -> Void,
        operation: () async throws -> T
    ) async throws -> T {
        try await guardOpaqueTarget(
            targetPID: snapshot.app.pid,
            isOpaque: snapshot.isOpaque,
            isFrontmost: snapshot.app.isFrontmost,
            settleNanoseconds: settleNanoseconds,
            onTrip: localOnTrip,
            operation: operation
        )
    }

    func guardOpaqueTarget<T>(
        targetPID: pid_t,
        isOpaque: Bool,
        isFrontmost: Bool,
        settleNanoseconds: UInt64 = 90_000_000,
        onTrip localOnTrip: @escaping () -> Void,
        operation: () async throws -> T
    ) async throws -> T {
        guard isOpaque && !isFrontmost else {
            return try await operation()
        }
        let frontPID = currentNonPresenceFrontmostPID()
        try state.begin(targetPID: targetPID, frontmostPID: frontPID)
        activeOnTrip = localOnTrip
        defer { activeOnTrip = nil }

        var result: Result<T, Error>
        do {
            let value = try await operation()
            result = .success(value)
        } catch {
            result = .failure(error)
        }

        // Skip extra settle wait if already tripped mid-action (e.g. during BackgroundFocus)
        // or if cancelled by person/stop.
        let alreadyTripped: Bool = {
            if state.hasTrippedActiveGuard { return true }
            if case .failure(let err as OpenCUError) = result, err.code == OpaqueFocusStealState.errorCode { return true }
            return false
        }()
        let cancelled: Bool = {
            if case .failure(let err) = result, err is CancellationError { return true }
            return Task.isCancelled
        }()

        if !alreadyTripped && !cancelled && settleNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: settleNanoseconds)
        }

        let finish = state.finish(
            currentFrontmostPID: currentNonPresenceFrontmostPID(),
            now: nowProvider(),
            recentHumanInputSeconds: humanInputAgeProvider()
        )
        if finish.tripped {
            if let prev = finish.restorePID, restoreFrontmostApp(prev) {
                restoredCount += 1
            }
            localOnTrip()
            onTrip?()
            throw OpaqueFocusStealState.latchedError(alreadyLatched: false)
        }

        switch result {
        case .success(let value): return value
        case .failure(let error): throw error
        }
    }

    private func currentNonPresenceFrontmostPID() -> pid_t? {
        guard let front = frontmostProvider() else { return nil }
        if FocusGuard.isPresenceProcess(pid: front.pid, bundleID: front.bundleID) { return nil }
        return front.pid
    }

    private func apply(action: OpaqueFocusStealState.Action, localOnTrip: (() -> Void)?) {
        switch action {
        case .none:
            return
        case .tripAndRestore(let prevPID):
            if restoreFrontmostApp(prevPID) {
                restoredCount += 1
            }
            localOnTrip?()
            onTrip?()
        case .tripWithoutRestore:
            localOnTrip?()
            onTrip?()
        }
    }
}
