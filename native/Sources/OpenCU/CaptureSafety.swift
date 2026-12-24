import Foundation
import Darwin
import CoreGraphics

/// Pure policy. A spawn marker is not evidence of the OS's responsible process.
enum CaptureSafety {
    static func requireVerifiedEngine(worker: Bool, pid: Int32, responsiblePID: Int32?) throws {
        guard worker, pid > 0, responsiblePID == pid else {
            throw OpenCUError("CAPTURE_RESPONSIBILITY_UNVERIFIED",
                "Screen capture refused before ScreenCaptureKit: OpenCU has not verified its independent worker responsibility (pid \(pid), responsible PID \(responsiblePID.map(String.init) ?? "unavailable")). No capture or permission request was made.")
        }
    }

    // Preflight checks TCC only. On macOS 15+ the system may still show its periodic
    // private-picker reminder for the verified responsible app; that is expected.
    static func requireScreenRecordingGrant(_ granted: Bool) throws {
        guard granted else {
            throw OpenCUError("SCREEN_RECORDING_PERMISSION_REQUIRED", "Screenshots need OpenCU's Screen Recording grant. Use opencu setup explicitly; no permission request was made by capture.")
        }
    }
}

/// Pure diagnosis for macOS `NSWindow.SharingType.none` (`kCGWindowSharingState == 0`).
/// Distinguishes target-app capture protection (e.g. WeChat 4.2.0) from missing OpenCU
/// Screen Recording permission so the engine never silently returns desktop wallpaper.
enum WindowSharingPolicy {
    static let sharingNoneRawValue = Int(CGWindowSharingType.none.rawValue)

    static func isCaptureProtected(_ sharingState: Int?) -> Bool {
        sharingState == sharingNoneRawValue
    }

    static func captureProtectedError(appName: String, sharingState: Int = sharingNoneRawValue) -> OpenCUError {
        OpenCUError(
            "SCREEN_CAPTURE_PROTECTED",
            "\(appName)'s window has screen-capture protection enabled (NSWindowSharingNone / kCGWindowSharingState=\(sharingState)), so macOS blocks capturing its contents. OpenCU's Screen Recording permission is granted, but the target app itself forbids capture (for example WeChat 4.2.0 privacy protection). Disable capture protection in the target app if available, or use exposed accessibility controls.",
            details: [
                "sharingState": sharingState,
                "reason": "window_sharing_none",
                "screenRecordingGranted": true,
            ]
        )
    }

    static func requireCapturable(sharingState: Int?, appName: String) throws {
        if isCaptureProtected(sharingState) {
            throw captureProtectedError(appName: appName, sharingState: sharingState ?? sharingNoneRawValue)
        }
    }
}

enum EngineResponsibility {
    // Set only after attaching the worker transport; independently corroborated by the OS.
    static var worker = false

    static func responsiblePID() -> pid_t? {
        guard let library = dlopen("/usr/lib/system/libquarantine.dylib", RTLD_LAZY | RTLD_LOCAL) else { return nil }
        defer { dlclose(library) }
        guard let symbol = dlsym(library, "responsibility_get_pid_responsible_for_pid") else { return nil }
        typealias GetResponsiblePID = @convention(c) (pid_t) -> pid_t
        let result = unsafeBitCast(symbol, to: GetResponsiblePID.self)(getpid())
        return result > 0 ? result : nil
    }

    static var verified: Bool { worker && responsiblePID() == getpid() }
    static var json: Arguments {
        ["pid": getpid(), "responsiblePID": responsiblePID().map { $0 as Any } ?? NSNull(),
         "workerMarkerSeen": worker, "launchedBy": worker ? "launchd" : "direct", "verifiedSelfResponsible": verified,
         "capturePolicy": "verified-engine-and-existing-grant"]
    }

    static func requireCapture() throws {
        do {
            try CaptureSafety.requireVerifiedEngine(worker: worker, pid: getpid(), responsiblePID: responsiblePID())
            try CaptureSafety.requireScreenRecordingGrant(CGPreflightScreenCaptureAccess())
        } catch let error as OpenCUError {
            throw OpenCUError(error.code, error.message, details: ["captureContext": json])
        }
    }
}
