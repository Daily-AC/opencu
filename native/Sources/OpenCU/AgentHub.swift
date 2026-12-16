import Darwin
import Foundation

enum ProcessLiveness {
    /// Returns true if `pid` exists and is not a zombie.
    static func alive(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
        return info.pbi_status != UInt32(SZOMB)
    }
}

enum AgentConfig {
    static let forwardedEnvironmentKeys: [String] = [
        "OPENCU_HUB_DIR",
    ]

    static var launchdLockPath: String {
        "/tmp/opencu-launchd-\(getuid()).lock"
    }

    static func homeDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let home = environment["HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines), !home.isEmpty {
            return home
        }
        return NSHomeDirectory()
    }

    static func expandPath(_ raw: String?, defaultRelative: String,
                           environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        let home = homeDirectory(environment: environment)
        if let raw {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                if trimmed == "~" { return home }
                if trimmed.hasPrefix("~/") {
                    return (home as NSString).appendingPathComponent(String(trimmed.dropFirst(2)))
                }
                return trimmed
            }
        }
        return (home as NSString).appendingPathComponent(defaultRelative)
    }

    static func hubDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        expandPath(environment["OPENCU_HUB_DIR"], defaultRelative: ".opencu/hub", environment: environment)
    }
}

enum AdvisoryFileLock {
    private static let cFlock: @Sendable (Int32, Int32) -> Int32 = flock

    final class Lease {
        private var fd: Int32

        init(fd: Int32) {
            self.fd = fd
        }

        func release() {
            guard fd >= 0 else { return }
            _ = AdvisoryFileLock.cFlock(fd, LOCK_UN)
            _ = Darwin.close(fd)
            fd = -1
        }

        deinit {
            release()
        }
    }

    static var monotonicNow: TimeInterval {
        var ts = timespec()
        clock_gettime(CLOCK_MONOTONIC, &ts)
        return Double(ts.tv_sec) + Double(ts.tv_nsec) / 1_000_000_000
    }

    static func ensureDirectory(_ path: String) throws {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
            return
        }
        try FileManager.default.createDirectory(
            atPath: path,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    static func tryAcquire(path: String) -> Lease? {
        let parent = (path as NSString).deletingLastPathComponent
        try? ensureDirectory(parent)
        let fd = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        if cFlock(fd, LOCK_EX | LOCK_NB) == 0 {
            return Lease(fd: fd)
        }
        _ = Darwin.close(fd)
        return nil
    }

    static func acquireSync(path: String, timeout: TimeInterval = 2.0) -> Lease? {
        let parent = (path as NSString).deletingLastPathComponent
        try? ensureDirectory(parent)
        let fd = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        let deadline = monotonicNow + max(0, timeout)
        while true {
            if cFlock(fd, LOCK_EX | LOCK_NB) == 0 {
                return Lease(fd: fd)
            }
            let err = errno
            if err != EWOULDBLOCK && err != EAGAIN && err != EINTR {
                _ = Darwin.close(fd)
                return nil
            }
            if monotonicNow >= deadline {
                _ = Darwin.close(fd)
                return nil
            }
            usleep(2_000)
        }
    }

    /// Returns true if another open file descriptor currently holds an exclusive flock on `path`.
    static func isContended(path: String) -> Bool {
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        if cFlock(fd, LOCK_EX | LOCK_NB) == 0 {
            _ = cFlock(fd, LOCK_UN)
            _ = Darwin.close(fd)
            return false
        }
        let contended = (errno == EWOULDBLOCK || errno == EAGAIN)
        _ = Darwin.close(fd)
        return contended
    }

    @MainActor
    static func acquire(
        path: String,
        timeout: TimeInterval,
        pollInterval: TimeInterval = 0.025,
        errorCode: String,
        errorMessage: String,
        checkAllowed: (@MainActor () throws -> Void)? = nil,
        onContended: (@MainActor () -> Void)? = nil
    ) async throws -> Lease {
        dispatchPrecondition(condition: .onQueue(.main))
        let parent = (path as NSString).deletingLastPathComponent
        do {
            try ensureDirectory(parent)
        } catch {
            throw OpenCUError(errorCode, errorMessage)
        }
        let fd = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw OpenCUError(errorCode, errorMessage)
        }
        if cFlock(fd, LOCK_EX | LOCK_NB) == 0 {
            return Lease(fd: fd)
        }
        let initialErr = errno
        guard initialErr == EWOULDBLOCK || initialErr == EAGAIN || initialErr == EINTR else {
            _ = Darwin.close(fd)
            throw OpenCUError(errorCode, errorMessage)
        }
        onContended?()
        let deadline = monotonicNow + max(0, timeout)
        while monotonicNow < deadline {
            do {
                try Task.checkCancellation()
                try checkAllowed?()
            } catch {
                _ = Darwin.close(fd)
                throw error
            }
            let remaining = deadline - monotonicNow
            if remaining <= 0 { break }
            let waitSeconds = min(pollInterval, remaining)
            do {
                try await Task.sleep(nanoseconds: UInt64(max(1_000_000, waitSeconds * 1_000_000_000)))
            } catch {
                _ = Darwin.close(fd)
                throw error
            }
            if cFlock(fd, LOCK_EX | LOCK_NB) == 0 {
                return Lease(fd: fd)
            }
            let err = errno
            if err != EWOULDBLOCK && err != EAGAIN && err != EINTR {
                _ = Darwin.close(fd)
                throw OpenCUError(errorCode, errorMessage)
            }
        }
        _ = Darwin.close(fd)
        throw OpenCUError(errorCode, errorMessage)
    }
}

/// Multi-agent lock-path coordinator for `pid-<pid>.lock` and `clipboard.lock`.
final class AgentHub {
    let hubDirectory: String

    var locksDirectory: String { (hubDirectory as NSString).appendingPathComponent("locks") }
    var clipboardLockPath: String { (locksDirectory as NSString).appendingPathComponent("clipboard.lock") }
    func pidLockPath(_ pid: pid_t) -> String { (locksDirectory as NSString).appendingPathComponent("pid-\(pid).lock") }

    init(
        hubDirectory: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.hubDirectory = hubDirectory ?? AgentConfig.hubDirectory(environment: environment)
    }
}
