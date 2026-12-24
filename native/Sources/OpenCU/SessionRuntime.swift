import Darwin
import Foundation

/// Pure Foundation + Darwin MCP session runtime and stdio server loop.
/// Ports OpenCURuntime, MacAgentDesktopRuntime, and CoordinateState from Node
/// so `opencu-engine mcp` runs natively without Node.js or NSApplication boot.

// MARK: - Cancellation Token (out-of-band notifications/cancelled)

final class MCPCancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var _cancelled = false
    private var handlers: [() -> Void] = []

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _cancelled
    }

    func onCancel(_ handler: @escaping () -> Void) {
        var runNow = false
        lock.lock()
        if _cancelled {
            runNow = true
        } else {
            handlers.append(handler)
        }
        lock.unlock()
        if runNow { handler() }
    }

    func cancel() {
        var toRun: [() -> Void] = []
        lock.lock()
        if !_cancelled {
            _cancelled = true
            toRun = handlers
            handlers.removeAll()
        }
        lock.unlock()
        for handler in toRun { handler() }
    }
}

// MARK: - CoordinateState (exact port of src/coordinate-state.mjs)

struct CoordinateState {
    struct Snapshot {
        let width: Int
        let height: Int
        let window: String?
        let apps: [String]
    }

    private static let pngSignature: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]
    private static let unsupportedJpegSOF: Set<UInt8> = [0xc1, 0xc3, 0xc5, 0xc6, 0xc7, 0xc9, 0xca, 0xcb, 0xcd, 0xce, 0xcf]
    private var snapshot: Snapshot?
    private var reason = "No screenshot has been returned in this connection."

    static func pngImageSize(_ bytes: Data) -> (width: Int, height: Int)? {
        guard bytes.count >= 24 else { return nil }
        for i in 0..<8 where bytes[bytes.startIndex + i] != pngSignature[i] { return nil }
        let s = bytes.startIndex
        let width = (Int(bytes[s + 16]) << 24) | (Int(bytes[s + 17]) << 16) | (Int(bytes[s + 18]) << 8) | Int(bytes[s + 19])
        let height = (Int(bytes[s + 20]) << 24) | (Int(bytes[s + 21]) << 16) | (Int(bytes[s + 22]) << 8) | Int(bytes[s + 23])
        return (width > 0 && height > 0) ? (width, height) : nil
    }

    /// Strict, fail-closed JPEG SOF0/SOF2 parser matching `src/coordinate-state.mjs`.
    static func jpegImageSize(_ bytes: Data) -> (width: Int, height: Int)? {
        let count = bytes.count
        guard count >= 4 else { return nil }
        return bytes.withUnsafeBytes { raw -> (width: Int, height: Int)? in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            guard ptr[0] == 0xff && ptr[1] == 0xd8 else { return nil }
            var offset = 2
            var size: (width: Int, height: Int)?
            var hasScan = false
            while offset < count {
                guard ptr[offset] == 0xff else { return nil }
                while offset < count && ptr[offset] == 0xff { offset += 1 }
                guard offset < count else { return nil }
                let marker = ptr[offset]
                offset += 1
                if marker == 0x00 || marker == 0xd8 { return nil }
                if marker == 0xd9 {
                    return (size != nil && hasScan && offset == count) ? size : nil
                }
                if marker == 0x01 || (marker >= 0xd0 && marker <= 0xd7) { continue }
                if unsupportedJpegSOF.contains(marker) { return nil }
                guard offset + 2 <= count else { return nil }
                let length = (Int(ptr[offset]) << 8) | Int(ptr[offset + 1])
                guard length >= 2 && offset + length <= count else { return nil }
                if marker == 0xc0 || marker == 0xc2 {
                    guard length >= 8 else { return nil }
                    let precision = ptr[offset + 2]
                    let height = (Int(ptr[offset + 3]) << 8) | Int(ptr[offset + 4])
                    let width = (Int(ptr[offset + 5]) << 8) | Int(ptr[offset + 6])
                    let components = Int(ptr[offset + 7])
                    guard (precision == 8 || precision == 12), width > 0, height > 0,
                          components >= 1, components <= 4,
                          length == 8 + 3 * components else { return nil }
                    if let existing = size, (existing.width != width || existing.height != height) { return nil }
                    size = (width, height)
                    offset += length
                } else if marker == 0xda {
                    guard size != nil, length >= 6 else { return nil }
                    let components = Int(ptr[offset + 2])
                    guard components >= 1, components <= 4, length == 6 + 2 * components else { return nil }
                    offset += length
                    hasScan = true
                    var foundMarker = false
                    while offset < count {
                        var ff = offset
                        while ff < count && ptr[ff] != 0xff { ff += 1 }
                        guard ff < count else { return nil }
                        offset = ff
                        while offset < count && ptr[offset] == 0xff { offset += 1 }
                        guard offset < count else { return nil }
                        let next = ptr[offset]
                        if next == 0x00 || (next >= 0xd0 && next <= 0xd7) {
                            offset += 1
                            continue
                        }
                        offset = ff
                        foundMarker = true
                        break
                    }
                    if !foundMarker { return nil }
                } else {
                    offset += length
                }
            }
            return nil
        }
    }

    static func imageSize(_ bytes: Data, mimeType: String? = nil) -> (width: Int, height: Int)? {
        if let mimeType {
            if mimeType == "image/png" { return pngImageSize(bytes) }
            if mimeType == "image/jpeg" { return jpegImageSize(bytes) }
            return nil
        }
        return pngImageSize(bytes) ?? jpegImageSize(bytes)
    }

    private static func points(method: String, args: Arguments) -> [(Double, Double)] {
        if method == "drag" {
            let fx = MCPProtocol.asFiniteNumber(args["from_x"]) ?? .nan
            let fy = MCPProtocol.asFiniteNumber(args["from_y"]) ?? .nan
            let tx = MCPProtocol.asFiniteNumber(args["to_x"]) ?? .nan
            let ty = MCPProtocol.asFiniteNumber(args["to_y"]) ?? .nan
            return [(fx, fy), (tx, ty)]
        }
        if (method == "click" || method == "scroll"),
           args["element_index"] == nil,
           args["target"] == nil,
           !(method == "click" && args["ocrTarget"] != nil) {
            let x = MCPProtocol.asFiniteNumber(args["x"]) ?? .nan
            let y = MCPProtocol.asFiniteNumber(args["y"]) ?? .nan
            return [(x, y)]
        }
        return []
    }

    private static func jsonString(_ value: String) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: [value], options: []),
           let encoded = String(data: data, encoding: .utf8),
           encoded.count >= 2 {
            return String(encoded.dropFirst().dropLast())
        }
        return "\"\(value)\""
    }

    private static func formatCoord(_ value: Double) -> String {
        if value.isFinite, value.rounded(.towardZero) == value, abs(value) < 1e15 {
            return String(Int64(value))
        }
        return String(value)
    }

    mutating func before(method: String, args: Arguments) throws {
        let actions: [Arguments]
        if method == "run_actions", let list = args["actions"] as? [Arguments] {
            actions = list
        } else {
            var single = args
            single["method"] = method
            actions = [single]
        }
        let app = args["app"] as? String ?? ""
        for (index, action) in actions.enumerated() {
            let actionMethod = action["method"] as? String ?? method
            let coords = Self.points(method: actionMethod, args: action)
            if coords.isEmpty { continue }
            if index > 0 && action["guard"] == nil {
                throw OpenCUError("SCREENSHOT_REQUIRED",
                    "Action \(index + 1) uses coordinates after an earlier UI action or wait without a local guard. No actions were sent. End this batch before that action, call get_app_state with includeScreenshot: true, and inspect the new screenshot before continuing (or attach a local guard on macOS).")
            }
            guard let snap = snapshot, snap.apps.contains(app) else {
                let why = snapshot != nil ? "The last screenshot belongs to a different app identifier." : reason
                throw OpenCUError("SCREENSHOT_REQUIRED",
                    "Coordinate input requires a fresh screenshot. \(why) No coordinate action was sent. Call get_app_state with app \(Self.jsonString(app)) and includeScreenshot: true, inspect the returned window, then choose coordinates from that image.")
            }
            for (x, y) in coords {
                if !x.isFinite || !y.isFinite || x < 0 || y < 0 || x >= Double(snap.width) || y >= Double(snap.height) {
                    let windowNote = snap.window.map { ", window \(Self.jsonString($0))" } ?? ""
                    throw OpenCUError("INVALID_ARGUMENT",
                        "Coordinate (\(Self.formatCoord(x)), \(Self.formatCoord(y))) is outside the last screenshot (\(snap.width) x \(snap.height) pixels\(windowNote)). Valid ranges: 0 <= x < \(snap.width), 0 <= y < \(snap.height). No input was sent. Use coordinates from that image, or request a new screenshot.")
                }
            }
        }
        if method != "list_apps" {
            snapshot = nil
            reason = method == "get_app_state"
                ? "The latest state read did not return a usable screenshot."
                : "A UI action was requested after the last screenshot; its window or contents may have changed."
        }
    }

    mutating func after(method: String, args: Arguments, result: MCPProtocol.ToolResult) -> MCPProtocol.ToolResult {
        guard ["get_app_state", "activate_app", "run_actions", "wait_for_change", "click", "drag", "scroll"].contains(method),
              !result.isError else { return result }
        guard let imageItem = result.content.first(where: { ($0["type"] as? String) == "image" && ($0["data"] as? String) != nil }),
              let b64 = imageItem["data"] as? String,
              let decoded = Data(base64Encoded: b64),
              let size = Self.imageSize(decoded, mimeType: imageItem["mimeType"] as? String) else { return result }
        let combinedText = result.content
            .filter { ($0["type"] as? String) == "text" }
            .compactMap { $0["text"] as? String }
            .joined(separator: "\n")
        let windowTitle = Self.extractWindowTitle(from: combinedText)
        let canonical = (result.meta?["opencu/app"] as? Arguments)?["id"] as? String
        var apps: [String] = []
        if let app = args["app"] as? String, !app.isEmpty { apps.append(app) }
        if let canonical, !canonical.isEmpty, !apps.contains(canonical) { apps.append(canonical) }
        snapshot = Snapshot(width: size.width, height: size.height, window: windowTitle, apps: apps)
        let windowNote = windowTitle.map { ", window \(Self.jsonString($0))" } ?? ""
        var updated = result
        updated.content.append([
            "type": "text",
            "text": "Screenshot coordinates: \(size.width) x \(size.height) pixels\(windowNote). Origin is the top-left of this app-window image. Use 0 <= x < \(size.width) and 0 <= y < \(size.height). This image is current after the completed call. After further input, use that action's returned image or request a new screenshot before choosing coordinates.",
        ])
        return updated
    }

    private static func extractWindowTitle(from text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "\\bWindow: \"(.*?)\""),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }
}

// MARK: - Worker Backend Abstraction (launchd in prod, subprocess/mock in headless tests)

protocol WorkerBackendChannel: AnyObject, Sendable {
    var isAlive: Bool { get }
    func sendLine(_ data: Data) throws
    func shutdownInput()
    func terminate()
    func waitForExit(timeout: TimeInterval) async
}

typealias WorkerBackendFactory = @Sendable (
    _ onLine: @escaping @Sendable (Data) -> Void,
    _ onClose: @escaping @Sendable () -> Void
) throws -> WorkerBackendChannel

/// Production macOS backend: spawns a per-connection Interactive launchd job via WorkerLauncher
/// so the worker has OS-verified self-responsibility (`CaptureSafety`).
final class LaunchdWorkerChannel: WorkerBackendChannel, @unchecked Sendable {
    private let worker: LaunchedWorker
    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private var alive = true
    private var inputClosed = false
    private var closedFDs = false
    private var exitWaiters: [CheckedContinuation<Void, Never>] = []
    private var exited = false

    var isAlive: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return alive
    }

    init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        onLine: @escaping @Sendable (Data) -> Void,
        onClose: @escaping @Sendable () -> Void
    ) throws {
        self.worker = try WorkerLauncher.launchWorker(mode: "serve", environment: environment)
        let stdioFD = worker.stdio
        let stderrFD = worker.stderr
        // Ensure blocking mode for dedicated reader/writer threads; ignore SIGPIPE.
        signal(SIGPIPE, SIG_IGN)
        let flags = fcntl(stdioFD, F_GETFL)
        if flags >= 0 { _ = fcntl(stdioFD, F_SETFL, flags & ~O_NONBLOCK) }
        if let errFD = stderrFD {
            let errFlags = fcntl(errFD, F_GETFL)
            if errFlags >= 0 { _ = fcntl(errFD, F_SETFL, errFlags & ~O_NONBLOCK) }
            DispatchQueue.global(qos: .utility).async {
                var buf = [UInt8](repeating: 0, count: 16_384)
                while true {
                    let n = Darwin.read(errFD, &buf, buf.count)
                    if n > 0 { continue }
                    if n < 0 && errno == EINTR { continue }
                    break
                }
            }
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            Self.readLoop(fd: stdioFD, onLine: onLine)
            self?.markExited()
            onClose()
        }
    }

    private static func readLoop(fd: Int32, onLine: (Data) -> Void) {
        var chunk = [UInt8](repeating: 0, count: 65_536)
        var line = [UInt8]()
        line.reserveCapacity(65_536)
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                var start = 0
                for i in 0..<n {
                    if chunk[i] == 10 {
                        if i > start { line.append(contentsOf: chunk[start..<i]) }
                        if line.last == 13 { line.removeLast() }
                        onLine(Data(line))
                        line.removeAll(keepingCapacity: true)
                        start = i + 1
                    }
                }
                if start < n { line.append(contentsOf: chunk[start..<n]) }
            } else if n == 0 {
                if !line.isEmpty {
                    if line.last == 13 { line.removeLast() }
                    onLine(Data(line))
                }
                break
            } else if errno == EINTR {
                continue
            } else {
                break
            }
        }
    }

    private func markExited() {
        stateLock.lock()
        alive = false
        exited = true
        let waiters = exitWaiters
        exitWaiters.removeAll()
        let shouldClose = !closedFDs
        closedFDs = true
        stateLock.unlock()
        if shouldClose {
            Darwin.close(worker.stdio)
            if let errFD = worker.stderr { Darwin.close(errFD) }
            worker.job.remove()
        }
        for waiter in waiters { waiter.resume() }
    }

    func sendLine(_ data: Data) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard isAlive, !inputClosed else {
            throw OpenCUError("ENGINE_DISCONNECTED", "OpenCU engine input closed; no operation was retried.")
        }
        var payload = data
        if payload.last != 10 { payload.append(10) }
        try payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(worker.stdio, base.advanced(by: offset), raw.count - offset)
                if n > 0 { offset += n; continue }
                if n < 0 && errno == EINTR { continue }
                throw OpenCUError("ENGINE_DISCONNECTED", "OpenCU engine input closed; no operation was retried.")
            }
        }
    }

    func shutdownInput() {
        writeLock.lock()
        let already = inputClosed
        inputClosed = true
        writeLock.unlock()
        if !already { _ = Darwin.shutdown(worker.stdio, SHUT_WR) }
    }

    func terminate() {
        if worker.pid > 0 { _ = Darwin.kill(worker.pid, SIGTERM) }
        worker.job.remove()
    }

    func waitForExit(timeout: TimeInterval) async {
        shutdownInput()
        let waitTask = Task {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                self.stateLock.lock()
                if self.exited {
                    self.stateLock.unlock()
                    cont.resume()
                } else {
                    self.exitWaiters.append(cont)
                    self.stateLock.unlock()
                }
            }
        }
        let timerTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(0.01, timeout) * 1_000_000_000))
            if !Task.isCancelled && self.isAlive {
                self.terminate()
            }
        }
        await waitTask.value
        timerTask.cancel()
    }
}

/// Headless test backend: spawns an ordinary stdio subprocess (`<exec> serve`) without launchd or AppKit.
final class SubprocessWorkerChannel: WorkerBackendChannel, @unchecked Sendable {
    private let process: Process
    private let stdinHandle: FileHandle
    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private var alive = true
    private var inputClosed = false
    private var exited = false
    private var exitWaiters: [CheckedContinuation<Void, Never>] = []

    var isAlive: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return alive
    }

    init(
        executable: String,
        arguments: [String] = ["serve"],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        onLine: @escaping @Sendable (Data) -> Void,
        onClose: @escaping @Sendable () -> Void
    ) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        proc.environment = environment
        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        self.process = proc
        self.stdinHandle = inPipe.fileHandleForWriting
        let outFD = outPipe.fileHandleForReading.fileDescriptor
        let errFD = errPipe.fileHandleForReading.fileDescriptor
        DispatchQueue.global(qos: .utility).async {
            var buf = [UInt8](repeating: 0, count: 16_384)
            while true {
                let n = Darwin.read(errFD, &buf, buf.count)
                if n > 0 { continue }
                if n < 0 && errno == EINTR { continue }
                break
            }
            try? errPipe.fileHandleForReading.close()
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var chunk = [UInt8](repeating: 0, count: 65_536)
            var line = [UInt8]()
            line.reserveCapacity(4096)
            while true {
                let n = Darwin.read(outFD, &chunk, chunk.count)
                if n > 0 {
                    var start = 0
                    for i in 0..<n {
                        if chunk[i] == 10 {
                            if i > start { line.append(contentsOf: chunk[start..<i]) }
                            if line.last == 13 { line.removeLast() }
                            onLine(Data(line))
                            line.removeAll(keepingCapacity: true)
                            start = i + 1
                        }
                    }
                    if start < n { line.append(contentsOf: chunk[start..<n]) }
                } else if n == 0 {
                    if !line.isEmpty {
                        if line.last == 13 { line.removeLast() }
                        onLine(Data(line))
                    }
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            try? outPipe.fileHandleForReading.close()
            proc.waitUntilExit()
            self?.markExited()
            onClose()
        }
    }

    private func markExited() {
        stateLock.lock()
        alive = false
        exited = true
        let waiters = exitWaiters
        exitWaiters.removeAll()
        stateLock.unlock()
        for waiter in waiters { waiter.resume() }
    }

    func sendLine(_ data: Data) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        guard isAlive, !inputClosed else {
            throw OpenCUError("ENGINE_DISCONNECTED", "OpenCU engine input closed; no operation was retried.")
        }
        var payload = data
        if payload.last != 10 { payload.append(10) }
        try stdinHandle.write(contentsOf: payload)
    }

    func shutdownInput() {
        writeLock.lock()
        let already = inputClosed
        inputClosed = true
        writeLock.unlock()
        if !already { try? stdinHandle.close() }
    }

    func terminate() {
        if process.isRunning { process.terminate() }
    }

    func waitForExit(timeout: TimeInterval) async {
        shutdownInput()
        let waitTask = Task {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                self.stateLock.lock()
                if self.exited {
                    self.stateLock.unlock()
                    cont.resume()
                } else {
                    self.exitWaiters.append(cont)
                    self.stateLock.unlock()
                }
            }
        }
        let timerTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(0.01, timeout) * 1_000_000_000))
            if !Task.isCancelled && self.isAlive {
                self.terminate()
            }
        }
        await waitTask.value
        timerTask.cancel()
    }
}

// MARK: - WorkerSession (exact port of src/opencu-runtime.mjs)

actor WorkerSession {
    nonisolated let previewID = UUID().uuidString

    // A hint must not start a worker, queue behind a tool or extend its lifetime.
    func preview(sequence: Int64, active: Bool) {
        guard agentDesktop, !closing, let channel, channel.isAlive else { return }
        let hint: Arguments = ["method": "agent_desktop_preview", "params": ["sequence": sequence, "active": active]]
        if let data = try? JSONSerialization.data(withJSONObject: hint) { try? channel.sendLine(data) }
    }

    private static let personStopCodes: Set<String> = ["STOPPED_BY_PERSON", "USER_STOPPED"]
    private static let inputMethods: Set<String> = [
        "click", "drag", "paste", "press_key", "type_text", "scroll",
        "set_value", "select_text", "perform_secondary_action",
    ]
    private static let transientObserveErrors: Set<String> = [
        "NO_ACCESSIBLE_WINDOW", "SCREENSHOT_FAILED", "WINDOW_CHANGED",
    ]

    private struct PendingRequest {
        let continuation: CheckedContinuation<Any, Error>
        let timer: Task<Void, Never>
    }

    private struct CachedText {
        let text: String
        let scope: String?
    }

    struct DesktopEventPayload: Sendable {
        let state: String
        let generation: Int
        let stoppedByPerson: Bool
        let parentLocked: Bool
        let errorCode: String?
        let errorMessage: String?
    }

    private let backendFactory: WorkerBackendFactory
    private let requestTimeoutSeconds: TimeInterval
    private let shutdownGraceSeconds: TimeInterval
    private let allowRestart: Bool
    private let agentDesktop: Bool
    private let onPersonStop: (@Sendable (OpenCUError) -> Void)?
    private let onDesktopEvent: (@Sendable (DesktopEventPayload) -> Void)?

    private var channel: WorkerBackendChannel?
    private var channelID: Int = 0
    private var retiringChannel: WorkerBackendChannel?
    private var retiringChannelID: Int?
    private var nextChannelID: Int = 1
    private var retiringTask: Task<Void, Never>?
    private var pending: [Int: PendingRequest] = [:]
    private var nextID = 1
    private var closing = false
    private var failure: OpenCUError?
    private var personStop: OpenCUError?
    private var needsObservation = false
    private var coordinates = CoordinateState()
    private var lastText: [String: CachedText] = [:]
    private var scopeRequestCounter = 0
    private var desktopGeneration: Int?
    private var desktopLocked = false
    private var tail: Task<Void, Never>?

    init(
        backendFactory: @escaping WorkerBackendFactory,
        requestTimeoutSeconds: TimeInterval = 90.0,
        shutdownGraceSeconds: TimeInterval = 35.0,
        allowRestart: Bool = true,
        agentDesktop: Bool = false,
        onPersonStop: (@Sendable (OpenCUError) -> Void)? = nil,
        onDesktopEvent: (@Sendable (DesktopEventPayload) -> Void)? = nil
    ) {
        self.backendFactory = backendFactory
        self.requestTimeoutSeconds = requestTimeoutSeconds
        self.shutdownGraceSeconds = shutdownGraceSeconds
        self.allowRestart = allowRestart
        self.agentDesktop = agentDesktop
        self.onPersonStop = onPersonStop
        self.onDesktopEvent = onDesktopEvent
    }

    private func ensureActive(_ cancel: MCPCancellationToken?) throws {
        if closing {
            throw OpenCUError("ENGINE_DISCONNECTED", "OpenCU is closing; no further input was sent.")
        }
        if let failure {
            throw personStop ?? failure
        }
        if cancel?.isCancelled == true {
            throw OpenCUError("RUNTIME_ERROR", "The request was cancelled. Earlier input may already have run; inspect state before retrying.")
        }
    }

    private func startIfNeeded() throws {
        if channel != nil { return }
        if let personStop { throw personStop }
        if let failure { throw failure }
        let assignedID = nextChannelID
        nextChannelID += 1
        let ch = try backendFactory(
            { [weak self] lineData in
                guard let self else { return }
                Task { await self.handleLine(lineData, channelID: assignedID) }
            },
            { [weak self] in
                guard let self else { return }
                Task { await self.handleClose(channelID: assignedID) }
            }
        )
        self.channel = ch
        self.channelID = assignedID
    }

    private func handleClose(channelID sourceID: Int) {
        guard channel != nil, channelID == sourceID else { return }
        failConnection(OpenCUError("ENGINE_DISCONNECTED", "OpenCU engine exited; no operation was retried."))
    }

    private func handleLine(_ data: Data, channelID sourceID: Int) {
        let isCurrent = (channel != nil && channelID == sourceID)
        let isRetiring = (retiringChannel != nil && retiringChannelID == sourceID)
        guard isCurrent || isRetiring else { return }
        guard let message = (try? JSONSerialization.jsonObject(with: data)) as? Arguments else {
            if isCurrent {
                failConnection(OpenCUError("RUNTIME_ERROR", "OpenCU returned invalid JSON."))
            }
            return
        }
        if (message["event"] as? String) == "agent_desktop", agentDesktop {
            let validStates: Set<String> = ["inactive", "starting", "running", "stopping", "stopped", "failed"]
            guard let state = message["state"] as? String, validStates.contains(state),
                  let gen = MCPProtocol.asSafeInt(message["generation"]),
                  let stopped = MCPProtocol.asBool(message["stoppedByPerson"]) else {
                if isCurrent {
                    failConnection(OpenCUError("AGENT_DESKTOP_LOST", "Invalid agent desktop event."))
                }
                return
            }
            desktopLocked = MCPProtocol.asBool(message["parentLocked"]) == true
            if desktopGeneration != Int(gen) {
                needsObservation = true
                desktopGeneration = Int(gen)
                coordinates = CoordinateState()
                lastText.removeAll()
            }
            if stopped {
                let err = OpenCUError("STOPPED_BY_PERSON", "The person stopped this macOS connection.")
                if personStop == nil { personStop = err }
                onPersonStop?(personStop!)
            }
            let errDict = message["error"] as? Arguments
            onDesktopEvent?(DesktopEventPayload(
                state: state,
                generation: Int(gen),
                stoppedByPerson: stopped,
                parentLocked: desktopLocked,
                errorCode: errDict?["code"] as? String,
                errorMessage: errDict?["message"] as? String
            ))
            return
        }

        // Preserve a person stop even from an unsolicited event or a retiring worker.
        let stopDict = (message["error"] as? Arguments) ?? ((message["result"] as? Arguments)?["stop"] as? Arguments)
        if let stopCode = stopDict?["code"] as? String, Self.personStopCodes.contains(stopCode) {
            let stopMessage = (stopDict?["message"] as? String) ?? "The person stopped this macOS connection."
            if personStop == nil { personStop = OpenCUError(stopCode, stopMessage) }
            onPersonStop?(personStop!)
        }

        guard let idInt = MCPProtocol.asSafeInt(message["id"]).map(Int.init),
              let req = pending.removeValue(forKey: idInt) else { return }
        req.timer.cancel()

        if let errorObj = message["error"] as? Arguments {
            let code = errorObj["code"] as? String ?? "RUNTIME_ERROR"
            let msg = errorObj["message"] as? String ?? "Unknown engine error"
            let details = errorObj["data"] as? Arguments
            req.continuation.resume(throwing: OpenCUError(code, msg, details: details))
        } else if let result = message["result"] {
            req.continuation.resume(returning: result)
        } else {
            let err = OpenCUError("RUNTIME_ERROR", "OpenCU returned an invalid response.")
            req.continuation.resume(throwing: err)
            if isCurrent { failConnection(err) }
        }
    }

    private func failConnection(_ error: OpenCUError) {
        if failure == nil { failure = error }
        if agentDesktop && !closing {
            onDesktopEvent?(DesktopEventPayload(
                state: personStop != nil ? "stopped" : "failed",
                generation: desktopGeneration ?? 0,
                stoppedByPerson: personStop != nil,
                parentLocked: desktopLocked,
                errorCode: personStop?.code ?? "AGENT_DESKTOP_LOST",
                errorMessage: error.message
            ))
        }
        let all = pending
        pending.removeAll()
        for (_, req) in all {
            req.timer.cancel()
            req.continuation.resume(throwing: personStop ?? error)
        }
    }

    private func handleTimeout(for requestID: Int) {
        guard pending[requestID] != nil else { return }
        let error = OpenCUError("RUNTIME_ERROR",
            "OpenCU engine timed out. Input may already have run. Read fresh state before further input; no operation was retried.")
        if !allowRestart, failure == nil { failure = error }
        let old = channel
        let oldID = channelID
        channel = nil
        channelID = 0
        needsObservation = true
        coordinates = CoordinateState()
        lastText.removeAll()
        retiringChannel = old
        retiringChannelID = old != nil ? oldID : nil
        if let old {
            let grace = shutdownGraceSeconds
            retiringTask = Task {
                await old.waitForExit(timeout: grace)
                self.clearRetiring(oldID)
            }
        }
        let all = pending
        pending.removeAll()
        for (_, req) in all {
            req.timer.cancel()
            req.continuation.resume(throwing: error)
        }
    }

    private func clearRetiring(_ oldID: Int) {
        if retiringChannelID == oldID {
            retiringChannel = nil
            retiringChannelID = nil
        }
    }

    private func request(_ method: String, params: Arguments, cancel: MCPCancellationToken?, control: Bool = false) async throws -> Any {
        if !control { try ensureActive(cancel) }
        if let retiringTask { await retiringTask.value }
        if !control { try ensureActive(cancel) }
        if control, let ch = channel, !ch.isAlive {
            throw failure ?? OpenCUError("AGENT_DESKTOP_LOST", "Agent desktop worker exited; no replacement was started.")
        }
        if control, (failure != nil || personStop != nil), channel == nil {
            throw personStop ?? failure!
        }
        try startIfNeeded()
        if !control { try ensureActive(cancel) }
        guard let ch = channel else {
            throw OpenCUError("ENGINE_DISCONNECTED", "OpenCU engine is unavailable.")
        }

        let id = nextID
        nextID += 1
        let payload = try JSONSerialization.data(withJSONObject: ["id": id, "method": method, "params": params], options: [])

        let supportsOutOfBandCancel = agentDesktop || method == "wait_for_change" || method == "run_actions"
        if let cancel, supportsOutOfBandCancel, !control {
            let cancelMethod = agentDesktop ? "agent_desktop_cancel" : "cancel_request"
            cancel.onCancel { [weak ch] in
                guard let ch else { return }
                let cancelReq: Arguments = [
                    "id": "cancel-\(id)",
                    "method": cancelMethod,
                    "params": ["requestID": String(id)],
                ]
                if let data = try? JSONSerialization.data(withJSONObject: cancelReq, options: []) {
                    try? ch.sendLine(data)
                }
            }
        }

        return try await withCheckedThrowingContinuation { continuation in
            let timeoutSec = self.requestTimeoutSeconds
            let timer = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(max(0.01, timeoutSec) * 1_000_000_000))
                guard !Task.isCancelled else { return }
                await self?.handleTimeout(for: id)
            }
            self.pending[id] = PendingRequest(continuation: continuation, timer: timer)
            do {
                try ch.sendLine(payload)
            } catch {
                if let removed = self.pending.removeValue(forKey: id) {
                    removed.timer.cancel()
                    removed.continuation.resume(throwing: error)
                }
            }
        }
    }

    private func observe(_ initialMethod: String, args: Arguments, cancel: MCPCancellationToken?, explicit initialExplicit: Bool) async throws -> (Arguments, Arguments?) {
        let app = args["app"] as? String ?? ""
        let includeScreenshot = MCPProtocol.asBool(args["includeScreenshot"]) ?? false
        let waitForText = args["waitForText"] as? String
        let waitTimeoutMs = Int(MCPProtocol.asSafeInt(args["waitTimeoutMs"]) ?? 5000)
        let scope = MCPProtocol.asSafeInt(args["scope"]).map(Int.init)
        var captureOptions: Arguments = [:]
        if let lossless = MCPProtocol.asBool(args["lossless"]) { captureOptions["lossless"] = lossless }
        if let region = args["region"] { captureOptions["region"] = region }
        if let includeOCR = MCPProtocol.asBool(args["includeOCR"]) { captureOptions["includeOCR"] = includeOCR }
        if let ocrSince = args["ocrSinceSignature"] as? String { captureOptions["ocrSinceSignature"] = ocrSince }
        var scopeOptions: Arguments = [:]
        if let scope {
            scopeRequestCounter += 1
            scopeOptions["scope"] = scope
            scopeOptions["scopeRequest"] = String(scopeRequestCounter)
        }
        let deadline = ProcessInfo.processInfo.systemUptime + Double(waitTimeoutMs) / 1000.0
        var method = initialMethod
        var explicit = initialExplicit
        var retries = 0

        while true {
            var params: Arguments = ["app": app, "includeScreenshot": includeScreenshot]
            for (k, v) in captureOptions { params[k] = v }
            for (k, v) in scopeOptions { params[k] = v }
            if agentDesktop { params["desktopExplicitObservation"] = explicit }
            let rawResult: Any
            do {
                rawResult = try await request(method, params: params, cancel: cancel)
            } catch let error as OpenCUError {
                explicit = false
                if agentDesktop || !Self.transientObserveErrors.contains(error.code) || retries >= 2 {
                    throw error
                }
                retries += 1
                try? await Task.sleep(nanoseconds: UInt64(150 * retries) * 1_000_000)
                method = "get_app_state"
                continue
            }
            explicit = false
            needsObservation = false
            guard let state = rawResult as? Arguments else {
                throw OpenCUError("RUNTIME_ERROR", "OpenCU returned an invalid state object.")
            }
            let scopeRoot = state["scopeRoot"] as? String
            let scopeGone = scope != nil && (scopeRoot?.hasPrefix("gone:") == true)
            let text = state["text"] as? String ?? ""
            if waitForText == nil || (!scopeGone && Self.elementLineContains(text, target: waitForText!)) {
                return (state, nil)
            }
            if ProcessInfo.processInfo.systemUptime >= deadline {
                return (state, ["WAIT_TIMEOUT": true])
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
            method = "get_app_state"
        }
    }

    private static func elementLineContains(_ text: String, target: String) -> Bool {
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var trimmed = rawLine.drop(while: { $0 == " " || $0 == "\t" })
            guard trimmed.first == "[" else { continue }
            trimmed = trimmed.dropFirst()
            var digits = 0
            while let ch = trimmed.first, ch >= "0" && ch <= "9" {
                digits += 1
                trimmed = trimmed.dropFirst()
            }
            guard digits > 0, trimmed.hasPrefix("] ") else { continue }
            if rawLine.contains(target) { return true }
        }
        return false
    }

    private func stateResult(_ state: Arguments, disableDiff: Bool = false, waitForText: String? = nil) -> MCPProtocol.ToolResult {
        let appObj = state["app"] as? Arguments ?? [:]
        let key = appObj["id"] as? String ?? ""
        let text = state["text"] as? String ?? ""
        let scope = state["scopeRoot"] as? String
        let previous = lastText[key]
        let unchanged = !disableDiff && waitForText == nil && previous?.text == text && previous?.scope == scope
        lastText[key] = CachedText(text: text, scope: scope)

        var displayText: String
        if unchanged {
            let header = text.split(separator: "\n", omittingEmptySubsequences: false).prefix(3).joined(separator: "\n")
            displayText = "\(header)\nNo accessibility changes."
        } else {
            displayText = text
        }
        var ocrMeta: Arguments? = nil
        if var ocr = state["ocr"] as? Arguments {
            let summaryText = ocr.removeValue(forKey: "summaryText") as? String
            ocrMeta = ocr
            let ocrLine: String
            if let summaryText, !summaryText.isEmpty {
                ocrLine = summaryText
            } else {
                let sig = ocr["ocrSignature"] as? String ?? ""
                let count = MCPProtocol.asSafeInt(ocr["lineCount"]).map(Int.init) ?? 0
                ocrLine = (MCPProtocol.asBool(ocr["changed"]) == false)
                    ? "OCR unchanged (signature: \(sig), \(count) lines)."
                    : "OCR (signature: \(sig), \(count) lines)."
            }
            displayText += "\n" + ocrLine
        }
        var content: [Arguments] = [["type": "text", "text": displayText]]
        if let shot = state["screenshot"] as? Arguments,
           let data = shot["data"] as? String,
           let mime = shot["mimeType"] as? String {
            content.append(["type": "image", "data": data, "mimeType": mime])
        }
        var meta: Arguments = ["opencu/app": appObj, "opencu/engine": "independent"]
        if let ad = state["agentDesktop"] { meta["opencu/agentDesktop"] = ad }
        if let ocrMeta { meta["opencu/ocr"] = ocrMeta }
        return MCPProtocol.ToolResult(content: content, isError: false, meta: meta)
    }

    func call(_ method: String, args: Arguments, cancel: MCPCancellationToken?) async throws -> MCPProtocol.ToolResult {
        try ensureActive(cancel)
        let prev = tail
        let op = Task<MCPProtocol.ToolResult, Error> {
            await prev?.value
            return try await self.executeSerialized(method, args: args, cancel: cancel)
        }
        tail = Task { _ = try? await op.value }
        return try await op.value
    }

    private static func matchesWaitForText(_ state: Arguments, scope: Any?, waitForText: String?) -> Bool {
        guard let waitForText else { return true }
        let scopeRoot = state["scopeRoot"] as? String
        let scopeGone = scope != nil && (scopeRoot?.hasPrefix("gone:") == true)
        let text = state["text"] as? String ?? ""
        return !scopeGone && Self.elementLineContains(text, target: waitForText)
    }

    private static func postActionPauseNanoseconds(lastAction: String?, lastResult: Arguments?, options: Arguments) -> UInt64 {
        if let raw = ProcessInfo.processInfo.environment["OPENCU_POST_ACTION_PAUSE_MS"],
           let ms = Double(raw), ms.isFinite, ms >= 0, ms <= 1000 {
            return UInt64((ms * 1_000_000).rounded())
        }
        if options["waitForText"] != nil { return 0 }
        if MCPProtocol.asBool(lastResult?["synchronous"]) == true { return 0 }
        if let lastAction, ["set_value", "select_text", "perform_secondary_action"].contains(lastAction) { return 0 }
        return 15_000_000
    }

    private func executeSerialized(_ method: String, args: Arguments, cancel: MCPCancellationToken?) async throws -> MCPProtocol.ToolResult {
        if let retiringTask { await retiringTask.value }
        try ensureActive(cancel)
        if let stop = personStop, channel == nil { throw stop }
        if method == "list_apps" {
            let raw = try await request("list_apps", params: [:], cancel: cancel)
            let data = try JSONSerialization.data(withJSONObject: raw, options: [])
            let text = String(decoding: data, as: UTF8.self)
            return MCPProtocol.ToolResult(content: [["type": "text", "text": text]], isError: false, meta: nil)
        }
        let isInput = Self.inputMethods.contains(method)
        guard isInput || ["get_app_state", "activate_app", "run_actions", "wait_for_change"].contains(method) else {
            throw OpenCUError("INVALID_ARGUMENT", "Unknown OpenCU tool")
        }
        let includeScreenshot = MCPProtocol.asBool(args["includeScreenshot"]) == true
        let requestsOCR = MCPProtocol.asBool(args["includeOCR"]) == true || args["ocrSinceSignature"] != nil
        if let stop = personStop,
           isInput || method == "activate_app" || method == "run_actions" || method == "wait_for_change"
           || (stop.code == "STOPPED_BY_PERSON" && method == "get_app_state" && (includeScreenshot || requestsOCR)) {
            throw OpenCUError(stop.code, stop.message)
        }
        if agentDesktop && (isInput || method == "run_actions" || method == "wait_for_change") && desktopLocked {
            throw OpenCUError("SCREEN_LOCKED", "macOS is locked. Unlock and read fresh state.")
        }
        if needsObservation && (isInput || method == "activate_app" || method == "run_actions" || method == "wait_for_change") {
            let msg = agentDesktop
                ? "The agent desktop changed. Read fresh app state before input; no operation was retried."
                : "The engine timed out and must restart. Read fresh app state before input; no operation was retried."
            throw OpenCUError("OBSERVATION_REQUIRED", msg)
        }
        if let scopeVal = args["scope"] {
            guard let scopeInt = MCPProtocol.asSafeInt(scopeVal), scopeInt >= 1 else {
                throw OpenCUError("INVALID_ARGUMENT", "scope must be a positive integer.")
            }
        }

        if method == "wait_for_change" {
            try coordinates.before(method: method, args: args)
            var waitParams = args
            let disableDiff = MCPProtocol.asBool(waitParams.removeValue(forKey: "disableDiff")) ?? true
            let scope = MCPProtocol.asSafeInt(waitParams.removeValue(forKey: "scope")).map(Int.init)
            waitParams["includeScreenshot"] = includeScreenshot
            if let scope {
                scopeRequestCounter += 1
                waitParams["scope"] = scope
                waitParams["scopeRequest"] = String(scopeRequestCounter)
            }
            let raw = try await request("wait_for_change", params: waitParams, cancel: cancel)
            needsObservation = false
            guard let result = raw as? Arguments else {
                throw OpenCUError("RUNTIME_ERROR", "OpenCU returned an invalid wait_for_change response.")
            }
            var waitMeta: Arguments = [
                "matched": MCPProtocol.asBool(result["matched"]) == true,
                "reason": result["reason"] as? String ?? "unknown",
                "elapsedMs": result["elapsedMs"] ?? 0,
                "deltaSummary": result["deltaSummary"] as? String ?? "",
            ]
            if let ld = result["latchedDetail"] { waitMeta["latchedDetail"] = ld }
            if let wc = result["wakeCount"] { waitMeta["wakeCount"] = wc }
            if let cnc = result["coalescedNoiseCount"] { waitMeta["coalescedNoiseCount"] = cnc }
            if let pc = result["probeCount"] { waitMeta["probeCount"] = pc }

            var headerObj: Arguments = [
                "matched": waitMeta["matched"]!,
                "reason": waitMeta["reason"]!,
                "elapsedMs": waitMeta["elapsedMs"]!,
                "deltaSummary": waitMeta["deltaSummary"]!,
            ]
            if let ld = waitMeta["latchedDetail"] { headerObj["latchedDetail"] = ld }
            let headerData = (try? JSONSerialization.data(withJSONObject: headerObj, options: [])) ?? Data("{}".utf8)
            let summaryHeader = String(decoding: headerData, as: UTF8.self)

            let settled: MCPProtocol.ToolResult
            if result["app"] is Arguments, result["text"] is String {
                settled = stateResult(result, disableDiff: disableDiff)
            } else {
                var m: Arguments = ["opencu/engine": "independent"]
                if let appObj = result["app"] { m["opencu/app"] = appObj }
                settled = MCPProtocol.ToolResult(content: [], isError: false, meta: m)
            }
            var mergedMeta = settled.meta ?? [:]
            mergedMeta["opencu/wait"] = waitMeta
            let response = MCPProtocol.ToolResult(
                content: [["type": "text", "text": summaryHeader]] + settled.content,
                isError: false,
                meta: mergedMeta
            )
            return coordinates.after(method: method, args: args, result: response)
        }

        try coordinates.before(method: method, args: args)

        var options = args
        var completed = 0
        var lastAction: String?
        var lastResult: Arguments?
        var batchMeta: Arguments = [:]
        if isInput || method == "run_actions" {
            let app = args["app"] as? String ?? ""
            let actions: [Arguments]
            if method == "run_actions" {
                actions = args["actions"] as? [Arguments] ?? []
            } else {
                var single = args
                single.removeValue(forKey: "app")
                single.removeValue(forKey: "scope")
                single["method"] = method
                actions = [single]
                let isOCRClick = method == "click" && args["ocrTarget"] != nil
                var finalOpts: Arguments = [
                    "app": app,
                    "includeScreenshot": (method == "drag") || ((method == "click" || method == "scroll") && args["element_index"] == nil && !isOCRClick),
                ]
                if isOCRClick { finalOpts["includeOCR"] = true }
                if let sc = args["scope"] { finalOpts["scope"] = sc }
                options = finalOpts
            }
            for action in actions {
                let am = action["method"] as? String ?? ""
                guard Self.inputMethods.contains(am) || am == "wait" else {
                    throw OpenCUError("INVALID_ARGUMENT", "Unknown input operation in batch; no input was sent.")
                }
                if am == "wait" {
                    guard let ms = MCPProtocol.asSafeInt(action["ms"]), (1...15000).contains(ms) else {
                        throw OpenCUError("INVALID_ARGUMENT", "wait.ms must be an integer from 1 to 15000; no input was sent.")
                    }
                }
            }
            if method == "run_actions" {
                // Single native IPC call to Swift BatchRunner (zero per-step IPC).
                var batchParams: Arguments = [
                    "app": app,
                    "actions": actions,
                    "includeScreenshot": includeScreenshot,
                    "observeAfter": true,
                ]
                if let lossless = MCPProtocol.asBool(args["lossless"]) { batchParams["lossless"] = lossless }
                if let region = args["region"] { batchParams["region"] = region }
                if let includeOCR = MCPProtocol.asBool(args["includeOCR"]) { batchParams["includeOCR"] = includeOCR }
                if let ocrSince = args["ocrSinceSignature"] as? String { batchParams["ocrSinceSignature"] = ocrSince }
                if let scope = MCPProtocol.asSafeInt(args["scope"]).map(Int.init) {
                    scopeRequestCounter += 1
                    batchParams["scope"] = scope
                    batchParams["scopeRequest"] = String(scopeRequestCounter)
                }
                let batchRaw: Any
                do {
                    batchRaw = try await request("run_actions", params: batchParams, cancel: cancel)
                } catch {
                    let oc = error as? OpenCUError ?? OpenCUError("RUNTIME_ERROR", error.localizedDescription)
                    let isTimeout = oc.code == "RUNTIME_ERROR" && oc.message.contains("timed out")
                    if !isTimeout && !oc.message.hasPrefix("Action ") {
                        let stepNum = MCPProtocol.asSafeInt(oc.details?["failedStep"]).map(Int.init) ?? 1
                        let stepsDone = MCPProtocol.asSafeInt(oc.details?["stepsCompleted"]).map(Int.init) ?? 0
                        let earlier = stepsDone > 0 ? " Earlier actions may have run." : ""
                        let noRetryHint = Self.personStopCodes.contains(oc.code) || oc.code == "PERSON_ACTIVE" || oc.code == "ACTION_OUTCOME_UNKNOWN"
                        let wrapped = "Action \(stepNum) failed: \(oc.message)\(earlier)\(noRetryHint ? "" : " Read state before retrying.")"
                        throw OpenCUError(oc.code, wrapped, details: oc.details)
                    }
                    throw oc
                }
                guard let batchResult = batchRaw as? Arguments else {
                    throw OpenCUError("RUNTIME_ERROR", "OpenCU returned an invalid run_actions response.")
                }
                if let waitEvents = batchResult["waitEvents"] as? [Any], !waitEvents.isEmpty {
                    batchMeta["opencu/waitEvents"] = waitEvents
                }
                if (batchResult["outcome"] as? String) == "unknown" {
                    lastText.removeAll()
                    var meta: Arguments = [
                        "opencu/app": batchResult["app"] ?? [:],
                        "opencu/engine": "independent",
                        "opencu/actionOutcome": "unknown",
                        "opencu/actionOutcomeCode": batchResult["code"] as? String ?? "ACTION_OUTCOME_UNKNOWN",
                        "opencu/actionsAttempted": batchResult["actionsAttempted"] ?? batchResult["stepsCompleted"] ?? 1,
                        "opencu/stepsCompleted": batchResult["stepsCompleted"] ?? 0,
                    ]
                    if let stop = batchResult["stop"] as? Arguments, let code = stop["code"] as? String {
                        meta["opencu/stop"] = code
                    }
                    for (k, v) in batchMeta { meta[k] = v }
                    let msg = batchResult["message"] as? String ?? "The app did not confirm the action. Read state before continuing; do not repeat the action automatically."
                    let unknownRes = MCPProtocol.ToolResult(content: [["type": "text", "text": msg]], isError: false, meta: meta)
                    return coordinates.after(method: method, args: args, result: unknownRes)
                }
                completed = MCPProtocol.asSafeInt(batchResult["stepsCompleted"]).map(Int.init) ?? actions.count
                batchMeta["opencu/stepsCompleted"] = completed
                if let batchState = batchResult["state"] as? Arguments {
                    needsObservation = false
                    let waitForText = options["waitForText"] as? String
                    if Self.matchesWaitForText(batchState, scope: options["scope"], waitForText: waitForText) {
                        let disableDiff = MCPProtocol.asBool(options["disableDiff"]) ?? false
                        var res = stateResult(batchState, disableDiff: disableDiff, waitForText: waitForText)
                        var mergedMeta = res.meta ?? [:]
                        for (k, v) in batchMeta { mergedMeta[k] = v }
                        res.meta = mergedMeta
                        return coordinates.after(method: method, args: args, result: res)
                    }
                    // Caller supplied waitForText not yet satisfied; continue polling without replaying actions.
                } else if let obs = batchResult["observationError"] as? Arguments {
                    let obsCode = obs["code"] as? String ?? "RUNTIME_ERROR"
                    let obsMsg = obs["message"] as? String ?? "Final observation failed."
                    if agentDesktop || !Self.transientObserveErrors.contains(obsCode) {
                        let err = OpenCUError(
                            obsCode,
                            "All \(completed) actions returned, but their final observation failed. Do not repeat them; inspect state. \(obsMsg)",
                            details: obs["data"] as? Arguments
                        )
                        var res = MCPProtocol.ToolResult.error(err)
                        var mergedMeta = res.meta ?? [:]
                        for (k, v) in batchMeta { mergedMeta[k] = v }
                        res.meta = mergedMeta
                        return coordinates.after(method: method, args: args, result: res)
                    }
                    // Transient final observation error: fall through to observe retry without replaying actions.
                }
            } else {
                for (index, action) in actions.enumerated() {
                    let actionMethod = action["method"] as? String ?? ""
                    var params = action
                    params.removeValue(forKey: "method")
                    params["app"] = app
                    do {
                        let raw = try await request(actionMethod, params: params, cancel: cancel)
                        completed += 1
                        lastAction = actionMethod
                        lastResult = raw as? Arguments
                        if let res = raw as? Arguments, (res["outcome"] as? String) == "unknown" {
                            lastText.removeAll()
                            var meta: Arguments = [
                                "opencu/app": res["app"] ?? [:],
                                "opencu/engine": "independent",
                                "opencu/actionOutcome": "unknown",
                                "opencu/actionsAttempted": completed,
                            ]
                            if let stop = res["stop"] as? Arguments, let code = stop["code"] as? String {
                                meta["opencu/stop"] = code
                            }
                            let msg = res["message"] as? String ?? "The app did not confirm the action. Read state before continuing; do not repeat the action automatically."
                            let unknownRes = MCPProtocol.ToolResult(content: [["type": "text", "text": msg]], isError: false, meta: meta)
                            return coordinates.after(method: method, args: args, result: unknownRes)
                        }
                    } catch {
                        let oc = error as? OpenCUError ?? OpenCUError("RUNTIME_ERROR", error.localizedDescription)
                        let noEarlier = index == 0 && oc.message.contains("No pattern was sent.")
                        let noRetryHint = Self.personStopCodes.contains(oc.code) || oc.code == "PERSON_ACTIVE"
                        let wrapped = "Action \(index + 1) failed: \(oc.message)\(noEarlier ? "" : " Earlier actions may have run.")\(noRetryHint ? "" : " Read state before retrying.")"
                        throw OpenCUError(oc.code, wrapped, details: oc.details)
                    }
                }
            }
        }

        var response: MCPProtocol.ToolResult
        do {
            if completed > 0 {
                let settleNs = Self.postActionPauseNanoseconds(lastAction: lastAction, lastResult: lastResult, options: options)
                if settleNs > 0 { try? await Task.sleep(nanoseconds: settleNs) }
            }
            let obsMethod = method == "activate_app" ? "activate_app" : "get_app_state"
            let (state, waitTimeoutFlag) = try await observe(obsMethod, args: options, cancel: cancel, explicit: method == "get_app_state")
            if waitTimeoutFlag != nil {
                var errMsg = "The expected text did not appear. Inspect the returned state before continuing. No additional input was sent."
                if completed > 0 {
                    errMsg = "All \(completed) actions returned, but their final observation failed. Do not repeat them; inspect state. \(errMsg)"
                }
                let errRes = MCPProtocol.ToolResult.error(OpenCUError("WAIT_TIMEOUT", errMsg))
                let stateRes = stateResult(state, disableDiff: true)
                var mergedMeta = stateRes.meta ?? [:]
                for (k, v) in errRes.meta ?? [:] { mergedMeta[k] = v }
                response = MCPProtocol.ToolResult(content: errRes.content + stateRes.content, isError: true, meta: mergedMeta)
            } else {
                let disableDiff = MCPProtocol.asBool(options["disableDiff"]) ?? false
                let waitForText = options["waitForText"] as? String
                response = stateResult(state, disableDiff: disableDiff, waitForText: waitForText)
            }
        } catch {
            var oc = error as? OpenCUError ?? OpenCUError("RUNTIME_ERROR", error.localizedDescription)
            if completed > 0 {
                oc = OpenCUError(oc.code, "All \(completed) actions returned, but their final observation failed. Do not repeat them; inspect state. \(oc.message)", details: oc.details)
            }
            response = MCPProtocol.ToolResult.error(oc)
        }
        if !batchMeta.isEmpty {
            var mergedMeta = response.meta ?? [:]
            for (k, v) in batchMeta { mergedMeta[k] = v }
            response.meta = mergedMeta
        }
        return coordinates.after(method: method, args: args, result: response)
    }

    func desktopControl(_ action: String, params: Arguments = [:], cancel: MCPCancellationToken? = nil) async throws -> Arguments {
        guard ["start", "stop", "status"].contains(action) else {
            throw OpenCUError("INVALID_ARGUMENT", "Invalid native desktop control")
        }
        let raw = try await request("agent_desktop_\(action)", params: params, cancel: cancel, control: action != "start")
        return raw as? Arguments ?? [:]
    }

    func close() async {
        guard !closing else { return }
        closing = true
        if let retiringTask { await retiringTask.value }
        let ch = channel
        channel = nil
        if let ch {
            await ch.waitForExit(timeout: shutdownGraceSeconds)
        }
        let all = pending
        pending.removeAll()
        for (_, req) in all {
            req.timer.cancel()
            req.continuation.resume(throwing: OpenCUError("ENGINE_DISCONNECTED", "OpenCU is closing; no further input was sent."))
        }
    }
}

// MARK: - SessionRuntime (exact port of src/agent-desktop-mac.mjs)

actor SessionRuntime {
    static let defaultIdleSeconds: TimeInterval = 5 * 60.0

    private let backendFactory: WorkerBackendFactory
    private let idleSeconds: TimeInterval
    private let requestTimeoutSeconds: TimeInterval
    private let shutdownGraceSeconds: TimeInterval

    private var normal: WorkerSession?
    private var desktop: WorkerSession?
    private var state = "inactive"
    private var personStop: OpenCUError?
    private var failure: OpenCUError?
    private var closing = false
    private var stoppingTask: Task<MCPProtocol.ToolResult, Error>?
    private var retiringTask: Task<Void, Never>?
    private var lastStatus: Arguments?
    private var epoch = 0
    private var fresh = false
    private var idleWatchTask: Task<Void, Never>?
    private var lastUse: TimeInterval = ProcessInfo.processInfo.systemUptime
    private var inFlight = 0
    private var idleStopped = false
    private var tail: Task<Void, Never>?

    init(
        backendFactory: @escaping WorkerBackendFactory,
        idleSeconds: TimeInterval = SessionRuntime.defaultIdleSeconds,
        requestTimeoutSeconds: TimeInterval = 90.0,
        shutdownGraceSeconds: TimeInterval = 35.0
    ) {
        self.backendFactory = backendFactory
        self.idleSeconds = idleSeconds
        self.requestTimeoutSeconds = requestTimeoutSeconds
        self.shutdownGraceSeconds = shutdownGraceSeconds
    }

    private func normalSession() -> WorkerSession {
        if let normal { return normal }
        let created = makeSession(agentDesktop: false)
        self.normal = created
        return created
    }

    private func makeSession(agentDesktop: Bool) -> WorkerSession {
        let onStop: @Sendable (OpenCUError) -> Void = { [weak self] cause in
            guard let self else { return }
            Task { await self.latchPersonStop(cause) }
        }
        var onEvent: (@Sendable (WorkerSession.DesktopEventPayload) -> Void)? = nil
        if agentDesktop {
            onEvent = { [weak self] event in
                guard let self else { return }
                Task { await self.handleDesktopEvent(event) }
            }
        }
        return WorkerSession(
            backendFactory: backendFactory,
            requestTimeoutSeconds: requestTimeoutSeconds,
            shutdownGraceSeconds: shutdownGraceSeconds,
            allowRestart: !agentDesktop,
            agentDesktop: agentDesktop,
            onPersonStop: onStop,
            onDesktopEvent: onEvent
        )
    }

    private func latchPersonStop(_ cause: OpenCUError) {
        guard cause.code == "STOPPED_BY_PERSON" || cause.code == "USER_STOPPED" else { return }
        if personStop == nil { personStop = cause }
        if state != "inactive" { state = "stopped" }
    }

    private func handleDesktopEvent(_ event: WorkerSession.DesktopEventPayload) {
        if event.stoppedByPerson {
            latchPersonStop(OpenCUError("STOPPED_BY_PERSON",
                "The person stopped this macOS connection. Never reconnect or restart without explicit permission."))
        }
        if let errCode = event.errorCode, personStop == nil, failure == nil {
            failure = OpenCUError(errCode, event.errorMessage ?? "Agent desktop error.")
        }
        state = personStop != nil ? "stopped" : event.state
    }

    func preview(id: String, sequence: Int64, active: Bool) async {
        guard !closing, stoppingTask == nil, state == "running", personStop == nil, failure == nil,
              let desktop, id == desktop.previewID else { return }
        await desktop.preview(sequence: sequence, active: active)
    }

    private static func jsonReply(_ value: Arguments) -> MCPProtocol.ToolResult {
        let data = (try? JSONSerialization.data(withJSONObject: value, options: [])) ?? Data("{}".utf8)
        return MCPProtocol.ToolResult(content: [["type": "text", "text": String(decoding: data, as: UTF8.self)]], isError: false, meta: nil)
    }

    func call(_ method: String, args: Arguments, cancel: MCPCancellationToken? = nil) async throws -> MCPProtocol.ToolResult {
        inFlight += 1
        defer {
            inFlight -= 1
            lastUse = ProcessInfo.processInfo.systemUptime
        }
        if idleStopped {
            if method != "agent_desktop" {
                let mins = max(1, Int((idleSeconds / 60.0).rounded()))
                throw OpenCUError("AGENT_DESKTOP_IDLE_STOPPED",
                    "The agent desktop closed after \(mins) idle minutes; its windows were returned and its display removed. No input was sent. Call agent_desktop start to use it again, or agent_desktop stop to continue without it.")
            }
            idleStopped = false
        }
        if method == "agent_desktop" {
            let action = args["action"] as? String ?? ""
            if args.keys.contains(where: { $0 != "action" }) || !["start", "stop", "status"].contains(action) {
                throw OpenCUError("INVALID_ARGUMENT", "agent_desktop accepts only action: start, stop or status.")
            }
            // Status and stop bypass the ordinary call queue to interrupt pending consent.
            if action == "status" { return try await desktopStatus() }
            if action == "stop" { return try await desktopStop() }
        }

        let currentEpoch = epoch
        let prev = tail
        let op = Task<MCPProtocol.ToolResult, Error> {
            await prev?.value
            return try await self.executeQueued(method, args: args, epoch: currentEpoch, cancel: cancel)
        }
        tail = Task { _ = try? await op.value }
        return try await op.value
    }

    private func executeQueued(_ method: String, args: Arguments, epoch callEpoch: Int, cancel: MCPCancellationToken?) async throws -> MCPProtocol.ToolResult {
        if closing { throw OpenCUError("ENGINE_DISCONNECTED", "OpenCU is closing.") }
        if cancel?.isCancelled == true || callEpoch != epoch {
            throw OpenCUError("OBSERVATION_REQUIRED", "The request was cancelled or the desktop changed. No operation was replayed.")
        }
        if let stop = personStop, (method == "agent_desktop" || state != "inactive") {
            throw stop
        }
        if stoppingTask != nil {
            throw OpenCUError("AGENT_DESKTOP_UNAVAILABLE", "Agent desktop cleanup is in progress. No app operation was sent.")
        }
        if let failure { throw failure }
        if fresh && !["list_apps", "get_app_state", "agent_desktop"].contains(method) {
            throw OpenCUError("OBSERVATION_REQUIRED", "The desktop changed. Read fresh app state before input.")
        }
        if method == "agent_desktop" {
            var result = try await desktopStart(cancel: cancel)
            if state == "running", let desktop { result.meta = ["opencu/preview": desktop.previewID] }
            return result
        }
        let target = desktop ?? normalSession()
        do {
            let result = try await target.call(method, args: args, cancel: cancel)
            if let errCode = result.meta?["opencu/error"] as? String,
               (errCode == "STOPPED_BY_PERSON" || errCode == "USER_STOPPED") {
                let text = (result.content.first?["text"] as? String) ?? "The person stopped this macOS connection."
                let prefix = "\(errCode): "
                let msg = text.hasPrefix(prefix) ? String(text.dropFirst(prefix.count)) : text
                latchPersonStop(OpenCUError(errCode, msg))
            }
            if let stop = personStop, state != "inactive" { throw stop }
            if let failure { throw failure }
            if method == "get_app_state" && !result.isError { fresh = false }
            return result
        } catch {
            if let oc = error as? OpenCUError { latchPersonStop(oc) }
            throw personStop ?? failure ?? error
        }
    }

    private func desktopStart(cancel: MCPCancellationToken?) async throws -> MCPProtocol.ToolResult {
        if state == "running" { return try await desktopStatus() }
        state = "starting"
        fresh = true
        if let normalToClose = normal {
            let retire = Task { await normalToClose.close() }
            retiringTask = retire
            await retire.value
        }
        if closing { throw OpenCUError("ENGINE_DISCONNECTED", "OpenCU is closing.") }
        if let stop = personStop { throw stop }
        let desk = makeSession(agentDesktop: true)
        desktop = desk
        do {
            let status = try await desk.desktopControl("start", cancel: cancel)
            lastStatus = status
            if let stop = personStop { throw stop }
            if let failure { throw failure }
            state = status["state"] as? String ?? "running"
            startIdleWatchdog()
            return Self.jsonReply(status)
        } catch {
            let oc = error as? OpenCUError ?? OpenCUError("AGENT_DESKTOP_UNAVAILABLE", error.localizedDescription)
            latchPersonStop(oc)
            if failure == nil { failure = oc }
            state = personStop != nil ? "stopped" : "failed"
            throw personStop ?? failure!
        }
    }

    private func desktopStatus() async throws -> MCPProtocol.ToolResult {
        if let desktop {
            do {
                let st = try await desktop.desktopControl("status")
                lastStatus = st
                var merged = st
                merged["state"] = personStop != nil ? "stopped" : (st["state"] ?? state)
                merged["stoppedByPerson"] = (personStop != nil) || (MCPProtocol.asBool(st["stoppedByPerson"]) == true)
                return Self.jsonReply(merged)
            } catch {
                let oc = error as? OpenCUError ?? OpenCUError("AGENT_DESKTOP_LOST", error.localizedDescription)
                var details: Arguments = ["state": state, "stoppedByPerson": personStop != nil]
                if let lastStatus { details["lastStatus"] = lastStatus }
                throw OpenCUError(oc.code, oc.message, details: details)
            }
        }
        let st = try await normalSession().desktopControl("status")
        var merged = st
        merged["state"] = state
        merged["stoppedByPerson"] = personStop != nil
        return Self.jsonReply(merged)
    }

    private func startIdleWatchdog() {
        idleWatchTask?.cancel()
        let intervalSec = min(15.0, max(0.01, idleSeconds / 4.0))
        idleWatchTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(intervalSec * 1_000_000_000))
                guard !Task.isCancelled, let self else { break }
                await self.checkIdle()
            }
        }
    }

    private func checkIdle() async {
        guard state == "running" else {
            idleWatchTask?.cancel()
            idleWatchTask = nil
            return
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - lastUse
        guard inFlight == 0, stoppingTask == nil, personStop == nil, elapsed >= idleSeconds, let desktop else { return }
        guard let st = try? await desktop.desktopControl("status") else { return }
        let hasConsent = st["consent"] != nil && !(st["consent"] is NSNull)
        let unlocked = MCPProtocol.asBool(st["parentLocked"]) == false
        let stillIdle = (ProcessInfo.processInfo.systemUptime - lastUse) >= idleSeconds
        guard !hasConsent, unlocked, inFlight == 0, stillIdle else { return }
        if let res = try? await desktopStop(),
           let text = res.content.first?["text"] as? String,
           let data = text.data(using: .utf8),
           let parsed = (try? JSONSerialization.jsonObject(with: data)) as? Arguments,
           (parsed["state"] as? String) == "inactive" {
            idleStopped = true
        }
    }

    private func desktopStop() async throws -> MCPProtocol.ToolResult {
        idleWatchTask?.cancel()
        idleWatchTask = nil
        if let existing = stoppingTask { return try await existing.value }
        epoch += 1
        let task = Task<MCPProtocol.ToolResult, Error> {
            if self.desktop == nil && self.state == "starting", let retire = self.retiringTask {
                await retire.value
            }
            guard let desk = self.desktop else {
                return Self.jsonReply(["state": self.state, "stoppedByPerson": self.personStop != nil])
            }
            let status = try await desk.desktopControl("stop")
            self.lastStatus = status
            if MCPProtocol.asBool(status["stoppedByPerson"]) == true {
                self.latchPersonStop(OpenCUError("STOPPED_BY_PERSON", "The person stopped this macOS connection."))
            }
            let cleanup = status["cleanup"] as? Arguments
            if MCPProtocol.asBool(cleanup?["ok"]) != true {
                let err = OpenCUError("AGENT_DESKTOP_CLEANUP_FAILED",
                    "Window restoration or display removal was not confirmed.", details: cleanup)
                self.failure = err
                throw err
            }
            if let t = self.tail { await t.value }
            if self.personStop != nil {
                self.state = "stopped"
                var merged = status
                merged["state"] = "stopped"
                merged["stoppedByPerson"] = true
                return Self.jsonReply(merged)
            }
            await desk.close()
            self.desktop = nil
            self.normal = self.makeSession(agentDesktop: false)
            self.failure = nil
            self.state = "inactive"
            self.fresh = true
            var merged = status
            merged["state"] = "inactive"
            merged["stoppedByPerson"] = false
            return Self.jsonReply(merged)
        }
        stoppingTask = task
        defer { stoppingTask = nil }
        return try await task.value
    }

    func close() async {
        guard !closing else { return }
        closing = true
        epoch += 1
        idleWatchTask?.cancel()
        idleWatchTask = nil
        if let desk = desktop { await desk.close() }
        if let norm = normal { await norm.close() }
    }
}

final class ActiveCancellations: @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [String: MCPCancellationToken] = [:]

    func register(key: String, token: MCPCancellationToken) {
        lock.withLock { tokens[key] = token }
    }

    func cancel(key: String) {
        let token = lock.withLock { tokens[key] }
        token?.cancel()
    }

    func remove(key: String, matching token: MCPCancellationToken) {
        lock.withLock {
            if tokens[key] === token { tokens.removeValue(forKey: key) }
        }
    }

    func cancelAll() {
        let all = lock.withLock { () -> [MCPCancellationToken] in
            let values = Array(tokens.values)
            tokens.removeAll()
            return values
        }
        for token in all { token.cancel() }
    }
}

final class ShutdownOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var started = false
    var isShuttingDown: Bool { lock.withLock { started } }

    func begin() -> Bool {
        lock.withLock {
            guard !started else { return false }
            started = true
            return true
        }
    }
}

// MARK: - Pure-Swift Stdio MCP Server

enum MCPServer {
    struct Options {
        var fakeBackendPath: String?
        var idleSeconds: TimeInterval = SessionRuntime.defaultIdleSeconds
        var requestTimeoutSeconds: TimeInterval = 90.0
    }

    static func parseOptions(_ args: [String]) throws -> Options {
        var opts = Options()
        var i = 0
        while i < args.count {
            let flag = args[i]
            switch flag {
            case "--test-fake-backend":
                guard i + 1 < args.count else {
                    throw OpenCUError("INVALID_ARGUMENT", "--test-fake-backend requires an executable path")
                }
                opts.fakeBackendPath = args[i + 1]
                i += 2
            case "--test-idle-ms":
                guard i + 1 < args.count, let ms = Double(args[i + 1]), ms > 0 else {
                    throw OpenCUError("INVALID_ARGUMENT", "--test-idle-ms requires a positive number")
                }
                opts.idleSeconds = ms / 1000.0
                i += 2
            case "--test-timeout-ms":
                guard i + 1 < args.count, let ms = Double(args[i + 1]), ms > 0 else {
                    throw OpenCUError("INVALID_ARGUMENT", "--test-timeout-ms requires a positive number")
                }
                opts.requestTimeoutSeconds = ms / 1000.0
                i += 2
            default:
                throw OpenCUError("INVALID_ARGUMENT", "Unknown mcp option: \(flag)")
            }
        }
        return opts
    }

    /// Runs the stdio MCP JSON-RPC 2.0 server synchronously until stdin EOF or signal.
    /// Does not boot NSApplication or launch any worker until the first `tools/call`.
    static func run(arguments: [String]) -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        let options: Options
        do {
            options = try parseOptions(arguments)
        } catch {
            let line = "opencu-engine mcp: \(error.localizedDescription)\n"
            line.withCString { _ = Darwin.write(STDERR_FILENO, $0, strlen($0)) }
            return 2
        }

        let factory: WorkerBackendFactory
        if let fakePath = options.fakeBackendPath {
            factory = { onLine, onClose in
                try SubprocessWorkerChannel(executable: fakePath, onLine: onLine, onClose: onClose)
            }
        } else {
            factory = { onLine, onClose in
                try LaunchdWorkerChannel(onLine: onLine, onClose: onClose)
            }
        }

        let runtime = SessionRuntime(
            backendFactory: factory,
            idleSeconds: options.idleSeconds,
            requestTimeoutSeconds: options.requestTimeoutSeconds
        )
        let activeCancels = ActiveCancellations()
        let group = DispatchGroup()

        let stopSemaphore = DispatchSemaphore(value: 0)
        let shutdownFlag = ShutdownOnce()

        func triggerShutdown() {
            guard shutdownFlag.begin() else { return }
            activeCancels.cancelAll()
            Task.detached {
                await runtime.close()
                stopSemaphore.signal()
            }
        }

        let writer = MCPProtocol.StdioWriter(onDisconnect: triggerShutdown)

        // Handle SIGINT / SIGTERM cleanly without POSIX handler reentrancy issues.
        var signalSources: [DispatchSourceSignal] = []
        for sig in [SIGINT, SIGTERM] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: DispatchQueue.global(qos: .userInitiated))
            source.setEventHandler {
                triggerShutdown()
                _ = stopSemaphore.wait(timeout: .now() + .seconds(5))
                Darwin._exit(0)
            }
            source.resume()
            signalSources.append(source)
        }

        let reader = MCPProtocol.BoundedLineReader(fd: STDIN_FILENO, maxBytes: MCPProtocol.maxFrameBytes)
        loop: while !shutdownFlag.isShuttingDown {
            switch reader.nextFrame() {
            case .eof:
                break loop
            case .oversized:
                _ = writer.sendError(id: NSNull(), code: MCPProtocol.ErrorCode.invalidRequest,
                                     message: "Invalid Request: frame exceeds \(MCPProtocol.maxFrameBytes) bytes")
            case .line(let data):
                if data.allSatisfy({ $0 == 32 || $0 == 9 || $0 == 13 }) { continue }
                let parsed: Any
                do {
                    parsed = try JSONSerialization.jsonObject(with: data, options: [])
                } catch {
                    _ = writer.sendError(id: NSNull(), code: MCPProtocol.ErrorCode.parseError,
                                         message: "Parse error: invalid JSON")
                    continue
                }
                guard let message = parsed as? Arguments else {
                    _ = writer.sendError(id: NSNull(), code: MCPProtocol.ErrorCode.invalidRequest,
                                         message: "Invalid Request: expected JSON object")
                    continue
                }
                let hasID = message.keys.contains("id")
                let idValue = message["id"]
                if hasID && !MCPProtocol.isValidRequestID(idValue) {
                    _ = writer.sendError(id: NSNull(), code: MCPProtocol.ErrorCode.invalidRequest,
                                         message: "Invalid Request: id must be string, number, or null")
                    continue
                }
                guard (message["jsonrpc"] as? String) == "2.0",
                      let method = message["method"] as? String, !method.isEmpty else {
                    if hasID {
                        _ = writer.sendError(id: idValue ?? NSNull(), code: MCPProtocol.ErrorCode.invalidRequest,
                                             message: "Invalid Request: expected jsonrpc 2.0 and method")
                    } else {
                        _ = writer.sendError(id: NSNull(), code: MCPProtocol.ErrorCode.invalidRequest,
                                             message: "Invalid Request: expected jsonrpc 2.0 and method")
                    }
                    continue
                }
                let params = message["params"] as? Arguments ?? [:]

                // Notifications (no id)
                if !hasID {
                    if method == "notifications/cancelled" {
                        if let reqID = params["requestId"], let key = MCPProtocol.requestKey(for: reqID) {
                            activeCancels.cancel(key: key)
                        }
                    } else if method == "notifications/opencu/preview", params.count == 3,
                              let id = params["preview"] as? String, id.utf8.count == 36,
                              let sequence = MCPProtocol.asSafeInt(params["sequence"]), sequence > 0,
                              let active = MCPProtocol.asBool(params["active"]) {
                        Task { await runtime.preview(id: id, sequence: sequence, active: active) }
                    }
                    continue
                }

                let responseID = idValue ?? NSNull()
                switch method {
                case "initialize":
                    let requested = params["protocolVersion"] as? String
                    let negotiated = (requested != nil && MCPProtocol.supportedProtocolVersions.contains(requested!))
                        ? requested! : MCPProtocol.latestProtocolVersion
                    _ = writer.sendResult(id: responseID, result: [
                        "protocolVersion": negotiated,
                        "capabilities": ["tools": ["listChanged": true]],
                        "serverInfo": ["name": "opencu", "version": MCPProtocol.version],
                        "instructions": MCPProtocol.instructions,
                    ])

                case "ping":
                    _ = writer.sendResult(id: responseID, result: Arguments())

                case "tools/list":
                    _ = writer.sendResult(id: responseID, result: ["tools": MCPProtocol.toolsCatalog])

                case "tools/call":
                    guard let toolName = params["name"] as? String, !toolName.isEmpty else {
                        _ = writer.sendError(id: responseID, code: MCPProtocol.ErrorCode.invalidParams,
                                             message: "Invalid params: missing tool name")
                        continue
                    }
                    let rawArgs: Arguments
                    if let argVal = params["arguments"] {
                        guard let dict = argVal as? Arguments else {
                            let err = MCPProtocol.ToolResult.error(OpenCUError("INVALID_ARGUMENT", "Invalid arguments: expected object"))
                            _ = writer.sendResult(id: responseID, result: err.json)
                            continue
                        }
                        rawArgs = dict
                    } else {
                        rawArgs = [:]
                    }
                    guard MCPProtocol.toolNames.contains(toolName) else {
                        let err = MCPProtocol.ToolResult(
                            content: [["type": "text", "text": "MCP error -32602: Tool \(toolName) not found"]],
                            isError: true,
                            meta: ["opencu/error": "INVALID_ARGUMENT"]
                        )
                        _ = writer.sendResult(id: responseID, result: err.json)
                        continue
                    }
                    let normalizedArgs: Arguments
                    do {
                        normalizedArgs = try MCPProtocol.validateAndNormalize(tool: toolName, arguments: rawArgs)
                    } catch {
                        _ = writer.sendResult(id: responseID, result: MCPProtocol.ToolResult.error(error).json)
                        continue
                    }

                    let cancelToken = MCPCancellationToken()
                    let cancelKey = MCPProtocol.requestKey(for: responseID)
                    if let cancelKey {
                        activeCancels.register(key: cancelKey, token: cancelToken)
                    }
                    group.enter()
                    Task.detached {
                        defer {
                            if let cancelKey {
                                activeCancels.remove(key: cancelKey, matching: cancelToken)
                            }
                            group.leave()
                        }
                        let result: MCPProtocol.ToolResult
                        do {
                            result = try await runtime.call(toolName, args: normalizedArgs, cancel: cancelToken)
                        } catch {
                            result = MCPProtocol.ToolResult.error(error)
                        }
                        if !cancelToken.isCancelled {
                            _ = writer.sendResult(id: responseID, result: result.json)
                        }
                    }

                default:
                    _ = writer.sendError(id: responseID, code: MCPProtocol.ErrorCode.methodNotFound,
                                         message: "Method not found")
                }
            }
        }

        triggerShutdown()
        _ = stopSemaphore.wait(timeout: .now() + .seconds(40))
        _ = group.wait(timeout: .now() + .seconds(5))
        for src in signalSources { src.cancel() }
        return 0
    }
}
