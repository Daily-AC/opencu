import Darwin
import Foundation

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
        exit(1)
    }
}

/// In-memory fake backend for deterministic pure-Swift SessionRuntime / WorkerSession tests.
final class MockBackendChannel: WorkerBackendChannel, @unchecked Sendable {
    private let lock = NSLock()
    private var _alive = true
    private let onLine: @Sendable (Data) -> Void
    private let onClose: @Sendable () -> Void
    private let handler: @Sendable (Arguments, MockBackendChannel) -> Void
    private(set) var received: [Arguments] = []
    private(set) var inputClosed = false

    var isAlive: Bool { lock.withLock { _alive } }

    init(
        onLine: @escaping @Sendable (Data) -> Void,
        onClose: @escaping @Sendable () -> Void,
        handler: @escaping @Sendable (Arguments, MockBackendChannel) -> Void
    ) {
        self.onLine = onLine
        self.onClose = onClose
        self.handler = handler
    }

    func emit(_ object: Arguments) {
        if let data = try? JSONSerialization.data(withJSONObject: object, options: []) {
            onLine(data)
        }
    }

    func sendLine(_ data: Data) throws {
        let alive = lock.withLock { _alive && !inputClosed }
        guard alive else { throw OpenCUError("ENGINE_DISCONNECTED", "closed") }
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? Arguments ?? [:]
        lock.withLock { received.append(obj) }
        handler(obj, self)
    }

    func shutdownInput() {
        let shouldClose = lock.withLock { () -> Bool in
            guard _alive else { return false }
            inputClosed = true
            _alive = false
            return true
        }
        if shouldClose { onClose() }
    }

    func terminate() { shutdownInput() }
    func waitForExit(timeout: TimeInterval) async { shutdownInput() }
}

private func makePNG(width: UInt32, height: UInt32) -> String {
    var bytes: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82]
    for shift in stride(from: 24, through: 0, by: -8) { bytes.append(UInt8((width >> shift) & 0xFF)) }
    for shift in stride(from: 24, through: 0, by: -8) { bytes.append(UInt8((height >> shift) & 0xFF)) }
    return Data(bytes).base64EncodedString()
}

private func makeJPEG(width: UInt16, height: UInt16, marker: UInt8 = 0xC0, truncateBeforeEOI: Bool = false) -> Data {
    var bytes: [UInt8] = [0xFF, 0xD8]
    // SOF0 / SOF2 with 3 components (length = 8 + 3*3 = 17)
    bytes += [0xFF, marker, 0x00, 0x11, 0x08]
    bytes += [UInt8((height >> 8) & 0xFF), UInt8(height & 0xFF)]
    bytes += [UInt8((width >> 8) & 0xFF), UInt8(width & 0xFF)]
    bytes += [0x03, 1, 0x11, 0, 2, 0x11, 0, 3, 0x11, 0]
    // SOS with 3 components (length = 6 + 2*3 = 12)
    bytes += [0xFF, 0xDA, 0x00, 0x0C, 0x03, 1, 0, 2, 0, 3, 0, 0, 0x3F, 0]
    // Entropy bytes with stuffed 0xFF 0x00
    bytes += [0x12, 0xFF, 0x00, 0x34]
    if !truncateBeforeEOI { bytes += [0xFF, 0xD9] }
    return Data(bytes)
}

@main
struct MCPRuntimeTests {
    static func main() {
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--test-fake-backend" {
            exit(MCPServer.run(arguments: Array(CommandLine.arguments.dropFirst())))
        }
        Task {
            await runAll()
            exit(0)
        }
        dispatchMain()
    }

    static func runAll() async {
        // 1. BoundedLineReader: normal lines, CRLF, oversized (>maxBytes) rejection & recovery
        var pipeFDs: [Int32] = [0, 0]
        expect(pipe(&pipeFDs) == 0, "pipe")
        let over = String(repeating: "A", count: 64)
        let stream = "{\"ok\":1}\r\n" + over + "\n{\"ok\":2}\n"
        _ = stream.withCString { Darwin.write(pipeFDs[1], $0, strlen($0)) }
        Darwin.close(pipeFDs[1])
        let reader = MCPProtocol.BoundedLineReader(fd: pipeFDs[0], maxBytes: 32)
        if case .line(let d1) = reader.nextFrame() {
            expect(String(decoding: d1, as: UTF8.self) == "{\"ok\":1}", "first valid frame")
        } else { expect(false, "expected first line") }
        if case .oversized = reader.nextFrame() {
        } else { expect(false, "expected oversized frame") }
        if case .line(let d2) = reader.nextFrame() {
            expect(String(decoding: d2, as: UTF8.self) == "{\"ok\":2}", "recovery after oversized frame")
        } else { expect(false, "expected recovered second line") }
        if case .eof = reader.nextFrame() {
        } else { expect(false, "expected EOF") }
        Darwin.close(pipeFDs[0])

        // 2. Catalog (15 tools, <= 16 KB compact bootstrap) & Argument normalization/validation
        expect(MCPProtocol.toolsCatalog.count == 15, "exact 15 tools")
        let catalogData = try! JSONSerialization.data(withJSONObject: ["tools": MCPProtocol.toolsCatalog], options: [])
        let bootstrapBytes = MCPProtocol.instructions.utf8.count + catalogData.count
        expect(bootstrapBytes <= 16_384, "compact macOS bootstrap <= 16 KB (got \(bootstrapBytes))")
        let normalizedClick = try! MCPProtocol.validateAndNormalize(tool: "click", arguments: [
            "app": "Fixture", "element_index": 5, "x": 0, "y": 0, "key": "NONE",
        ])
        expect(normalizedClick["element_index"] as? Int == 5 && normalizedClick["x"] == nil && normalizedClick["key"] == nil,
               "placeholder coords and NONE key stripped")
        let normalizedCoord = try! MCPProtocol.validateAndNormalize(tool: "click", arguments: [
            "app": "Fixture", "element_index": 0, "x": 120, "y": 80,
        ])
        expect(normalizedCoord["element_index"] == nil && (normalizedCoord["x"] as? Double) == 120,
               "non-positive element_index next to coords stripped")
        let normalizedBatch = try! MCPProtocol.validateAndNormalize(tool: "run_actions", arguments: [
            "app": "Fixture",
            "includeScreenshot": true,
            "lossless": false,
            "region": ["x": 0.1, "y": 0.2, "width": 0.5, "height": 0.5],
            "actions": [
                ["method": "click", "target": ["role": "AXButton", "title": "OK"], "x": 0, "y": 0,
                 "until": ["textAppears": ["Done"], "timeoutMs": 1500]],
            ],
        ])
        expect((normalizedBatch["actions"] as? [Arguments])?.count == 1, "native batch with target+until validated")
        let normalizedWait = try! MCPProtocol.validateAndNormalize(tool: "wait_for_change", arguments: [
            "app": "Fixture", "textAppears": ["Ready"], "timeoutMs": 2000, "lossless": true,
            "region": ["x": 0, "y": 0, "width": 100, "height": 100],
        ])
        expect(normalizedWait["timeoutMs"] as? Int == 2000 && normalizedWait["lossless"] as? Bool == true,
               "wait_for_change validated with lossless+region")
        do {
            _ = try MCPProtocol.validateAndNormalize(tool: "wait_for_change", arguments: ["app": "Fixture", "timeoutMs": 1000])
            expect(false, "wait_for_change without predicates must fail")
        } catch let err as OpenCUError { expect(err.code == "INVALID_ARGUMENT", "empty wait_for_change rejected") } catch { expect(false, "unexpected") }
        do {
            _ = try MCPProtocol.validateAndNormalize(tool: "click", arguments: ["app": "Fixture", "element_index": 2, "x": 10, "y": 0])
            expect(false, "conflicting index + coords must fail")
        } catch let err as OpenCUError { expect(err.code == "INVALID_ARGUMENT", "conflict code") } catch { expect(false, "unexpected") }
        let normalizedOCRClick = try! MCPProtocol.validateAndNormalize(tool: "click", arguments: [
            "app": "Fixture", "ocrTarget": ["text": "Send", "match": "exact"], "x": 0, "y": 0, "element_index": 0,
        ])
        expect(normalizedOCRClick["x"] == nil && normalizedOCRClick["element_index"] == nil && normalizedOCRClick["ocrTarget"] != nil,
               "placeholder coords/index stripped next to ocrTarget")
        let normalizedGuardedBatch = try! MCPProtocol.validateAndNormalize(tool: "run_actions", arguments: [
            "app": "Fixture",
            "includeOCR": true,
            "ocrSinceSignature": "ocr1:0000000000000000",
            "actions": [
                ["method": "click", "x": 10, "y": 10],
                ["method": "click", "x": 20, "y": 20, "guard": ["ocrContains": "Ready"]],
            ],
        ])
        expect(normalizedGuardedBatch["includeOCR"] as? Bool == true && normalizedGuardedBatch["ocrSinceSignature"] as? String == "ocr1:0000000000000000",
               "run_actions accepts includeOCR, ocrSinceSignature and step guard")
        do {
            _ = try MCPProtocol.validateAndNormalize(tool: "run_actions", arguments: [
                "app": "Fixture", "actions": [["method": "click", "x": 10, "y": 10, "guard": Arguments()]],
            ])
            expect(false, "empty guard must fail validation")
        } catch let err as OpenCUError { expect(err.code == "INVALID_ARGUMENT", "empty guard rejected") } catch { expect(false, "unexpected") }
        do {
            _ = try MCPProtocol.validateAndNormalize(tool: "click", arguments: ["app": "Fixture", "ocrTarget": "OK", "x": 10, "y": 20])
            expect(false, "ocrTarget + coords must fail")
        } catch let err as OpenCUError { expect(err.code == "INVALID_ARGUMENT", "ocrTarget + coords conflict") } catch { expect(false, "unexpected") }
        do {
            _ = try MCPProtocol.validateAndNormalize(tool: "agent_desktop", arguments: ["action": "start", "extra": true])
            expect(false, "strict agent_desktop must reject extra key")
        } catch let err as OpenCUError { expect(err.code == "INVALID_ARGUMENT", "strict key code") } catch { expect(false, "unexpected") }

        // 3. CoordinateState fail-closed checks (PNG + SOF0/SOF2 JPEG + truncated JPEG + wait_for_change + semantic target)
        let sof0 = makeJPEG(width: 640, height: 480, marker: 0xC0)
        let sof2 = makeJPEG(width: 1280, height: 720, marker: 0xC2)
        let truncJpeg = makeJPEG(width: 640, height: 480, marker: 0xC0, truncateBeforeEOI: true)
        expect(CoordinateState.imageSize(sof0, mimeType: "image/jpeg")! == (640, 480), "SOF0 JPEG parsed")
        expect(CoordinateState.imageSize(sof2, mimeType: "image/jpeg")! == (1280, 720), "SOF2 progressive JPEG parsed")
        expect(CoordinateState.imageSize(truncJpeg, mimeType: "image/jpeg") == nil, "Truncated JPEG fails closed")
        expect(CoordinateState.imageSize(sof0, mimeType: "image/png") == nil, "MIME mismatch fails closed")

        var coords = CoordinateState()
        // Semantic target and ocrTarget actions never require a screenshot
        try! coords.before(method: "run_actions", args: [
            "app": "Fixture",
            "actions": [
                ["method": "press_key", "key": "Tab"],
                ["method": "click", "target": ["title": "OK"]],
                ["method": "click", "ocrTarget": "Send"],
            ],
        ])
        // Guarded index > 0 coordinate action still requires a fresh pre-batch screenshot
        do {
            try coords.before(method: "run_actions", args: [
                "app": "Fixture",
                "actions": [["method": "press_key", "key": "Tab"], ["method": "click", "x": 10.0, "y": 10.0, "guard": ["ocrContains": "OK"]]],
            ])
            expect(false, "guarded coords without fresh screenshot must fail")
        } catch let err as OpenCUError { expect(err.code == "SCREENSHOT_REQUIRED", "guarded coords without screenshot code") } catch { expect(false, "unexpected") }
        do {
            try coords.before(method: "click", args: ["app": "Fixture", "x": 10.0, "y": 10.0])
            expect(false, "missing screenshot must fail")
        } catch let err as OpenCUError { expect(err.code == "SCREENSHOT_REQUIRED", "missing screenshot code") } catch { expect(false, "unexpected") }
        let jpegB64 = sof0.base64EncodedString()
        let jpegObs = coords.after(method: "wait_for_change", args: ["app": "Fixture"], result: MCPProtocol.ToolResult(
            content: [
                ["type": "text", "text": "{\"matched\":true}"],
                ["type": "text", "text": "App: \"Fixture\"\nWindow: \"Main\"\n[1] button Go"],
                ["type": "image", "data": jpegB64, "mimeType": "image/jpeg"],
            ],
            isError: false,
            meta: ["opencu/app": ["id": "dev.opencu.fixture"]]
        ))
        expect(jpegObs.content.count == 4 && (jpegObs.content[3]["text"] as? String)?.contains("640 x 480") == true,
               "wait_for_change JPEG refreshes CoordinateState")
        try! coords.before(method: "click", args: ["app": "Fixture", "x": 639.0, "y": 479.0])
        let pngB64 = makePNG(width: 200, height: 150)
        let obs = coords.after(method: "get_app_state", args: ["app": "Fixture"], result: MCPProtocol.ToolResult(
            content: [
                ["type": "text", "text": "App: \"Fixture\"\nWindow: \"Main\"\n[1] button Go"],
                ["type": "image", "data": pngB64, "mimeType": "image/png"],
            ],
            isError: false,
            meta: ["opencu/app": ["id": "dev.opencu.fixture"]]
        ))
        expect(obs.content.count == 3 && (obs.content[2]["text"] as? String)?.contains("200 x 150") == true, "coordinate guidance appended")
        // Blind index > 0 coordinates still rejected; guarded index > 0 coordinates allowed with fresh screenshot
        do {
            try coords.before(method: "run_actions", args: [
                "app": "Fixture",
                "actions": [["method": "press_key", "key": "Tab"], ["method": "click", "x": 10.0, "y": 10.0]],
            ])
            expect(false, "blind later coords must still fail")
        } catch let err as OpenCUError { expect(err.code == "SCREENSHOT_REQUIRED", "blind later coords code") } catch { expect(false, "unexpected") }
        do {
            try coords.before(method: "click", args: ["app": "Fixture", "x": 200.0, "y": 10.0])
            expect(false, "out-of-bounds must fail")
        } catch let err as OpenCUError { expect(err.code == "INVALID_ARGUMENT", "out-of-bounds code") } catch { expect(false, "unexpected") }
        // Guarded index > 0 coords accepted and bounded against fresh 200x150 snapshot!
        try! coords.before(method: "run_actions", args: [
            "app": "dev.opencu.fixture",
            "actions": [
                ["method": "click", "x": 10.0, "y": 10.0],
                ["method": "click", "x": 199.0, "y": 149.0, "guard": ["ocrContains": "Go"]],
            ],
        ])
        // Now consumed by action!
        do {
            try coords.before(method: "click", args: ["app": "Fixture", "x": 10.0, "y": 10.0])
            expect(false, "consumed screenshot must fail")
        } catch let err as OpenCUError { expect(err.code == "SCREENSHOT_REQUIRED", "consumed screenshot code") } catch { expect(false, "unexpected") }

        // 4. SessionRuntime: diff suppression, STOPPED_BY_PERSON latch, idle desktop watchdog, out-of-band cancel
        final class TestState: @unchecked Sendable {
            private let lock = NSLock()
            var channels: [MockBackendChannel] = []
            var pendingID: Any? = nil
            var cancelledIDs: [String] = []
            func withLock<T>(_ body: () -> T) -> T { lock.withLock(body) }
        }
        let testState = TestState()
        let runtime = SessionRuntime(
            backendFactory: { onLine, onClose in
                let ch = MockBackendChannel(onLine: onLine, onClose: onClose) { req, channel in
                    let id = req["id"] ?? 0
                    let method = req["method"] as? String ?? ""
                    let params = req["params"] as? Arguments ?? [:]
                    switch method {
                    case "agent_desktop_preview":
                        expect(req["id"] == nil && params.count == 2, "one-way hint carries only a flag and sequence")
                    case "agent_desktop_start":
                        channel.emit(["id": id, "result": ["state": "running", "stoppedByPerson": false, "parentLocked": false]])
                    case "agent_desktop_status":
                        let hasConsent = testState.withLock { testState.pendingID != nil }
                        var status: Arguments = ["state": "running", "stoppedByPerson": false, "parentLocked": false]
                        if hasConsent { status["consent"] = ["window": "W"] }
                        channel.emit(["id": id, "result": status])
                    case "agent_desktop_stop":
                        let waiting = testState.withLock { () -> Any? in let v = testState.pendingID; testState.pendingID = nil; return v }
                        if let waiting {
                            channel.emit(["id": waiting, "error": ["code": "ENGINE_ERROR", "message": "cancelled"]])
                        }
                        channel.emit(["id": id, "result": ["state": "inactive", "stoppedByPerson": false, "cleanup": ["ok": true]]])
                    case "agent_desktop_cancel":
                        if let rid = params["requestID"] as? String {
                            testState.withLock { testState.cancelledIDs.append(rid) }
                        }
                        let waiting = testState.withLock { () -> Any? in let v = testState.pendingID; testState.pendingID = nil; return v }
                        if let waiting {
                            channel.emit(["id": waiting, "error": ["code": "ENGINE_ERROR", "message": "cancelled"]])
                        }
                        channel.emit(["id": id, "result": ["ok": true]])
                    case "get_app_state":
                        if (params["app"] as? String) == "HoldConsent" {
                            testState.withLock { testState.pendingID = id }
                            return
                        }
                        channel.emit(["id": id, "result": [
                            "app": ["id": "dev.opencu.fixture", "displayName": "Fixture", "pid": 123],
                            "text": "App: \"Fixture\"\nWindow: \"Main\"\n[1] button Press",
                        ]])
                    case "list_apps":
                        channel.emit(["id": id, "result": []])
                    default:
                        channel.emit(["id": id, "result": ["ok": true]])
                    }
                }
                testState.withLock { testState.channels.append(ch) }
                return ch
            },
            idleSeconds: 0.08
        )

        // Lazy: even a stray host notification cannot launch a worker.
        await runtime.preview(id: UUID().uuidString, sequence: 1, active: true)
        expect(testState.withLock { testState.channels.isEmpty }, "no worker started before first call")
        let firstRead = try! await runtime.call("get_app_state", args: ["app": "Fixture"])
        expect((firstRead.content[0]["text"] as? String)?.contains("[1] button Press") == true, "first read returns full tree")
        let secondRead = try! await runtime.call("get_app_state", args: ["app": "Fixture"])
        expect((secondRead.content[0]["text"] as? String)?.contains("No accessibility changes.") == true, "second identical read uses diff suppression")
        let thirdRead = try! await runtime.call("get_app_state", args: ["app": "Fixture", "disableDiff": true])
        expect((thirdRead.content[0]["text"] as? String)?.contains("[1] button Press") == true, "disableDiff expands full tree")

        // Start agent desktop, verify out-of-band cancellation, then idle watchdog
        let started = try! await runtime.call("agent_desktop", args: ["action": "start"])
        let preview = started.meta!["opencu/preview"] as! String
        let firstDesktop = testState.withLock { testState.channels.last! }
        await runtime.preview(id: preview, sequence: 1, active: true)
        expect(firstDesktop.received.last?["method"] as? String == "agent_desktop_preview", "hint reaches live worker")
        let cancelToken = MCPCancellationToken()
        let pendingTask = Task {
            try await runtime.call("get_app_state", args: ["app": "HoldConsent"], cancel: cancelToken)
        }
        try? await Task.sleep(nanoseconds: 25_000_000)
        cancelToken.cancel()
        _ = try? await pendingTask.value
        expect(testState.withLock { !testState.cancelledIDs.isEmpty }, "out-of-band agent_desktop_cancel delivered")

        // Preview traffic must not postpone the 80ms idle watchdog.
        for i in 2...12 {
            await runtime.preview(id: preview, sequence: Int64(i), active: i.isMultiple(of: 2))
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        do {
            _ = try await runtime.call("get_app_state", args: ["app": "Fixture"])
            expect(false, "expected AGENT_DESKTOP_IDLE_STOPPED")
        } catch let err as OpenCUError {
            expect(err.code == "AGENT_DESKTOP_IDLE_STOPPED", "idle watchdog stopped desktop cleanly")
        } catch { expect(false, "unexpected error \(error)") }

        // Restart desktop and trigger STOPPED_BY_PERSON event latch
        _ = try! await runtime.call("agent_desktop", args: ["action": "start"])
        let deskChannel = testState.withLock { testState.channels.last! }
        await runtime.preview(id: preview, sequence: 13, active: true)
        expect(!deskChannel.received.contains { $0["method"] as? String == "agent_desktop_preview" },
               "late hint from an earlier desktop ignored")
        deskChannel.emit(["event": "agent_desktop", "state": "stopped", "generation": 9, "stoppedByPerson": true, "parentLocked": false])
        try? await Task.sleep(nanoseconds: 30_000_000)
        for method in ["list_apps", "get_app_state", "click"] {
            do {
                _ = try await runtime.call(method, args: ["app": "Fixture", "element_index": 1])
                expect(false, "\(method) must be refused after STOPPED_BY_PERSON")
            } catch let err as OpenCUError {
                expect(err.code == "STOPPED_BY_PERSON", "\(method) refused with STOPPED_BY_PERSON")
            } catch { expect(false, "unexpected error \(error)") }
        }
        let statusAfterStop = try! await runtime.call("agent_desktop", args: ["action": "status"])
        expect((statusAfterStop.content[0]["text"] as? String)?.contains("\"stoppedByPerson\":true") == true, "status remains available after stop")
        await runtime.close()
        print("Pure-Swift MCP runtime checks passed (4 MiB framing, 15-tool <=16KB validation, PNG/JPEG SOF0/SOF2 CoordinateState, diff suppression, out-of-band cancel, idle watchdog, STOPPED_BY_PERSON latch).")
    }
}
