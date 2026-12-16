import CoreGraphics
import Foundation

/// Per-connection policy, independent of AppKit and wall-clock adjustments.
struct PresenceState {
    static let inputMethods: Set<String> = [
        "wait", "wait_for_change", "run_actions", "click", "drag", "press_key",
        "type_text", "paste", "scroll", "set_value", "select_text",
        "perform_secondary_action", "activate_app",
    ]
    static let menuHoldDuration: TimeInterval = 15

    private(set) var stopped = false
    private(set) var connected = true
    private(set) var target: String?
    private(set) var callInFlight = false
    private(set) var lastCall: TimeInterval?

    mutating func call(target: String, now: TimeInterval) {
        self.target = target
        lastCall = now
        callInFlight = true
    }

    mutating func finished(now: TimeInterval) {
        callInFlight = false
        if lastCall != nil { lastCall = now }
    }

    mutating func stop() { stopped = true }
    mutating func disconnect() { connected = false; callInFlight = false; lastCall = nil }

    func menuVisible(at now: TimeInterval) -> Bool {
        connected && (callInFlight || lastCall.map { now - $0 < Self.menuHoldDuration } == true)
    }

    /// Remaining seconds until the idle status-bar item should be removed, or `nil`
    /// when it should stay indefinitely (in-flight) or be removed immediately.
    func menuDismissDelay(at now: TimeInterval) -> TimeInterval? {
        guard connected, !callInFlight, let lastCall else { return nil }
        let remaining = Self.menuHoldDuration - (now - lastCall)
        return remaining > 0 ? remaining : 0
    }

    // Creating a display or moving a window onto it rearranges the person's screen.
    // Restore and destroy undo that work and stay allowed after a stop.
    static let screenChangingMethods: Set<String> = ["agent_desktop_start"]
    static func requiresPermissionToContinue(_ method: String, screenshot: Bool) -> Bool {
        inputMethods.contains(method) || screenChangingMethods.contains(method) || (method == "get_app_state" && screenshot)
    }

    func requireAllowed(_ method: String, screenshot: Bool = false) throws {
        if stopped && Self.requiresPermissionToContinue(method, screenshot: screenshot) { throw Self.stopError }
    }

    static var stopError: OpenCUError {
        OpenCUError("STOPPED_BY_PERSON", "The person stopped OpenCU on this Mac. Do not reconnect or retry on your own. Wait for the person's explicit permission. Text-only state can still be read.")
    }
}

enum ScreenGeometry {
    static func screenPoint(pixel: CGPoint, pixels: CGSize, bounds: CGRect) -> CGPoint {
        CGPoint(
            x: bounds.minX + pixel.x * bounds.width / pixels.width,
            y: bounds.minY + pixel.y * bounds.height / pixels.height
        )
    }
}

struct PermissionStatus {
    var accessibility: Bool
    var screenRecording: Bool
    var reconnect: Bool = false
    var ready: Bool { accessibility && screenRecording && !reconnect }
}
