import AppKit
@preconcurrency import ScreenCaptureKit
import CoreMedia
import CoreVideo

/// Screen-only preview of the owned display. Normal window screenshots keep their
/// independent exact-window path in MacObserver. No picker, recording or fallback.
@MainActor
final class AgentDesktopCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private var lastStreamID: ObjectIdentifier?
    private var generation = 0
    private var stopping = false
    @MainActor private final class StopResult {
        var completed = false
        var failure: String?
    }
    private var policy = AgentDesktopCapturePolicy()
    private var configuration: SCStreamConfiguration?
    private var nativeSize = (width: 0, height: 0)
    private final class SharedStreamState: @unchecked Sendable {
        private let lock = NSLock()
        private var displayID: CGDirectDisplayID = 0
        private var displayBounds: CGRect = .zero
        private var previewFitSize = CGSize(width: 960, height: CGFloat.greatestFiniteMagnitude)
        private var subscribers: [UUID: @Sendable (UInt64) -> Void] = [:]

        func configure(displayID: CGDirectDisplayID, displayBounds: CGRect, fitSize: CGSize) {
            lock.withLock {
                self.displayID = displayID
                self.displayBounds = displayBounds
                self.previewFitSize = fitSize
            }
        }

        func setFitSize(_ size: CGSize) {
            lock.withLock { self.previewFitSize = size }
        }

        func subscribe(_ listener: @escaping @Sendable (UInt64) -> Void) -> UUID {
            let id = UUID()
            lock.withLock { subscribers[id] = listener }
            return id
        }

        func unsubscribe(_ id: UUID) {
            lock.withLock { _ = subscribers.removeValue(forKey: id) }
        }

        func clear() {
            lock.withLock {
                displayID = 0
                displayBounds = .zero
                subscribers.removeAll()
            }
        }

        func snapshot() -> (displayID: CGDirectDisplayID, displayBounds: CGRect, fitSize: CGSize, subscribers: [@Sendable (UInt64) -> Void]) {
            lock.withLock { (displayID, displayBounds, previewFitSize, Array(subscribers.values)) }
        }
    }

    /// Bounded 1x crisp hot-frame ring buffer shared with FrameGate, Vision OCR and 1x screenshots.
    let hotFrames = HotFrameRingBuffer(capacity: 3)
    private let shared = SharedStreamState()
    /// The preview's on-screen pixel size; preview frames scale to it while the hot buffer stays crisp 1x.
    private(set) var fitSize = CGSize(width: 960, height: CGFloat.greatestFiniteMagnitude)

    /// SCK callbacks may outlive cancellation. Waiting is bounded and never keeps
    /// the native control lane hostage to a shareable-content/start callback.
    private func bounded<T>(_ begin: (@escaping (Result<T, Error>) -> Void) -> Void) async throws -> T {
        var outcome: Result<T, Error>?
        begin { result in Task { @MainActor in outcome = result } }
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        while outcome == nil {
            try Task.checkCancellation()
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw OpenCUError("AGENT_DESKTOP_UNAVAILABLE", "Preview capture setup timed out. No reconnect was attempted.")
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        try Task.checkCancellation()
        return try outcome!.get()
    }
    private(set) var frames = 0
    private(set) var running = false
    var onFrame: ((CGImage) -> Void)?
    var onPersonStop: (() -> Void)?
    var onFailure: ((OpenCUError) -> Void)?
    var mayDisplayFrame: (() -> Bool)?
    private let queue = DispatchQueue(label: "dev.opencu.agent-desktop.preview")

    func subscribeHotFrames(_ listener: @escaping @Sendable (UInt64) -> Void) -> UUID {
        shared.subscribe(listener)
    }

    func unsubscribeHotFrames(_ id: UUID) {
        shared.unsubscribe(id)
    }

    var hotBufferSummary: Arguments {
        let s = hotFrames.stats
        var out: Arguments = [
            "bufferedFrames": s.count,
            "capacity": s.capacity,
            "latestSequence": s.latestSequence,
            "totalFramesReceived": s.totalFramesReceived,
        ]
        if let w = s.latestWidth, let h = s.latestHeight {
            out["width"] = w
            out["height"] = h
        }
        return out
    }

    func start(displayID: CGDirectDisplayID, displayBounds: CGRect? = nil) async throws {
        try EngineResponsibility.requireCapture()
        frames = 0; stopping = false; policy.begin()
        hotFrames.clear()
        let content: SCShareableContent = try await bounded { complete in
            SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { content, error in
                if let error { complete(.failure(error)) }
                else if let content { complete(.success(content)) }
                else { complete(.failure(OpenCUError("SCREENSHOT_UNAVAILABLE", "No capture content was returned."))) }
            }
        }
        try Task.checkCancellation()
        try EngineResponsibility.requireCapture()
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw OpenCUError("AGENT_DESKTOP_UNAVAILABLE", "The owned virtual display is not available for preview capture.")
        }
        let resolvedBounds = displayBounds ?? CGDisplayBounds(displayID)
        shared.configure(displayID: displayID, displayBounds: resolvedBounds, fitSize: fitSize)
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let configuration = SCStreamConfiguration()
        let scale = NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32) == displayID }?.backingScaleFactor ?? 1
        nativeSize = (Int(Double(display.width) * scale), Int(Double(display.height) * scale))
        let size = AgentDesktopCapturePolicy.hotBufferSize(
            logicalWidth: display.width,
            logicalHeight: display.height,
            nativeWidth: nativeSize.width,
            nativeHeight: nativeSize.height
        )
        configuration.width = size.width
        configuration.height = size.height
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 20)
        configuration.queueDepth = 3
        configuration.capturesAudio = false
        configuration.showsCursor = false
        self.configuration = configuration
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        self.stream = stream
        lastStreamID = ObjectIdentifier(stream)
        generation += 1
        let epoch = generation
        try EngineResponsibility.requireCapture()
        try await bounded { (complete: @escaping (Result<Void, Error>) -> Void) in
            stream.startCapture { error in
                Task { @MainActor [weak self] in
                    // A cancelled start may complete late; never leave that stream running.
                    if self?.generation != epoch {
                        if error == nil { stream.stopCapture(completionHandler: nil) }
                    } else if error != nil { self?.policy.stopped() }
                    if let error { complete(.failure(error)) } else { complete(.success(())) }
                }
            }
        }
        guard epoch == generation, policy.started() else { throw CancellationError() }
        running = true
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while frames == 0 {
            try Task.checkCancellation()
            guard running, ProcessInfo.processInfo.systemUptime < deadline else {
                throw OpenCUError("AGENT_DESKTOP_LOST", "Agent desktop preview did not deliver a valid frame.")
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }
    func fit(_ pixels: CGSize) {
        guard pixels.width >= 1, pixels.height >= 1 else { return }
        fitSize = pixels
        shared.setFitSize(pixels)
    }
    func stop() async -> String? {
        generation += 1; running = false; stopping = true
        hotFrames.clear()
        shared.clear()
        guard let old = stream else { return nil }
        let needsStop = policy.requestStop()
        stream = nil
        defer { try? old.removeStreamOutput(self, type: .screen) }
        // Never-started, failed-start and terminal streams have no running capture.
        // A late start callback retains its own stream and stops it separately.
        guard needsStop else { return nil }
        let result = StopResult()
        old.stopCapture { [weak self] error in
            Task { @MainActor in
                if let error, AgentDesktopCapturePolicy.personStopped(error) { self?.onPersonStop?() }
                result.failure = error.flatMap { AgentDesktopCapturePolicy.alreadyStopped($0) ? nil : $0.localizedDescription }
                result.completed = true
            }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while !result.completed && ProcessInfo.processInfo.systemUptime < deadline {
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        guard result.completed else { return "Preview stream stop was not confirmed within three seconds." }
        if let failure = result.failure { return failure }
        return nil
    }
    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int else { return }
        if status == SCFrameStatus.idle.rawValue {
            hotFrames.noteIdleConfirmed(at: ProcessInfo.processInfo.systemUptime)
            return
        }
        guard status == SCFrameStatus.complete.rawValue,
              let buffer = sampleBuffer.imageBuffer else { return }
        // Copy the 1x crisp BGRA buffer so CVPixelBuffer returns to SCK's pool immediately.
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let bytes = Data(bytes: base, count: stride * height)
        guard let provider = CGDataProvider(data: bytes as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue).union(.byteOrder32Little),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return }
        let state = shared.snapshot()
        guard state.displayID != 0, state.displayBounds.width > 0, state.displayBounds.height > 0 else { return }
        let pushed = hotFrames.push(
            displayID: state.displayID,
            displayBounds: state.displayBounds,
            image: image,
            capturedAt: ProcessInfo.processInfo.systemUptime
        )
        for notify in state.subscribers { notify(pushed.sequence) }
        // Scale down only for the watch-only preview window; keep the 1x hot buffer untouched and zero JPEG encoding.
        let target = AgentDesktopCapturePolicy.previewSize(width: width, height: height, fit: state.fitSize)
        let previewImage: CGImage
        if target.width < width || target.height < height {
            previewImage = HotFrameGeometry.resize(image, width: target.width, height: target.height, quality: .low) ?? image
        } else {
            previewImage = image
        }
        Task { @MainActor [weak self] in
            guard let self, !self.stopping, self.stream === stream, self.mayDisplayFrame?() == true else { return }
            self.frames += 1
            self.onFrame?(previewImage)
        }
    }
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor [weak self] in
            guard let self, self.lastStreamID == ObjectIdentifier(stream) else { return }
            let personStop = AgentDesktopCapturePolicy.personStopped(error)
            // A person's stop wins even if it races a tool-initiated teardown.
            guard personStop || !self.stopping && self.stream === stream else { return }
            self.running = false
            self.policy.stopped()
            self.stream = nil
            self.hotFrames.clear()
            self.shared.clear()
            try? stream.removeStreamOutput(self, type: .screen)
            if personStop { self.onPersonStop?(); return }
            self.onFailure?(OpenCUError("AGENT_DESKTOP_LOST", "Agent desktop preview stopped: \(error.localizedDescription)"))
        }
    }
}
