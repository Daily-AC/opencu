import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

@main
/// Pure deterministic unit tests and FrameGate micro-benchmark for Issue #5
/// local `wait_for_change` and native in-Swift `run_actions`.
/// Never touches live GUI, AX trees, ScreenCaptureKit, or clipboard.
struct OpenCUChangeWatcherChecks {
    @MainActor static func main() {
        Task { @MainActor in
            do {
                let semanticCount = try checkSemanticMatching()
                let specCount = try checkWaitSpecValidation()
                let frameGateCount = try checkFrameGateNoiseAndShifts()
                let issue5Count = try await checkIssue5Counterexamples()
                let batchCount = try await checkBatchRunnerSafetyAndDrift()
                let guardCount = try await checkStepGuardsAndHotFrameWake()
                let bench = try benchmarkFrameGate160x120()
                let total = semanticCount + specCount + frameGateCount + issue5Count + batchCount + guardCount
                print("\(total) ChangeWatcher, FrameGate & BatchRunner checks passed (all Issue #5 + StepGuard counterexamples verified, 0 live GUI calls)")
                print(bench)
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("FAIL: \(error)\n".utf8))
                exit(1)
            }
        }
        RunLoop.main.run()
    }

    static func expect(_ condition: @autoclosure () throws -> Bool, _ note: String, counter: inout Int) throws {
        guard try condition() else {
            throw OpenCUError("TEST_FAILED", note)
        }
        counter += 1
    }

    static func expectError(_ expectedCode: String, _ note: String, counter: inout Int, _ body: () throws -> Void) throws {
        do {
            try body()
            throw OpenCUError("TEST_FAILED", "Expected \(expectedCode): \(note)")
        } catch let error as OpenCUError {
            guard error.code == expectedCode else {
                throw OpenCUError("TEST_FAILED", "\(note): expected \(expectedCode), got \(error.code) (\(error.message))")
            }
            counter += 1
        }
    }

    static func expectAsyncError(
        _ expectedCode: String,
        _ note: String,
        counter: inout Int,
        _ body: () async throws -> Void
    ) async throws -> OpenCUError {
        do {
            try await body()
            throw OpenCUError("TEST_FAILED", "Expected \(expectedCode): \(note)")
        } catch let error as OpenCUError {
            guard error.code == expectedCode else {
                throw OpenCUError("TEST_FAILED", "\(note): expected \(expectedCode), got \(error.code) (\(error.message))")
            }
            counter += 1
            return error
        }
    }

    // MARK: - 1. Semantic Target Matching

    static func checkSemanticMatching() throws -> Int {
        var c = 0
        try expectError("INVALID_ARGUMENT", "Empty target rejected", counter: &c) {
            _ = try SemanticTarget.parse([:])
        }
        try expectError("INVALID_ARGUMENT", "Unknown field rejected", counter: &c) {
            _ = try SemanticTarget.parse(["role": "AXButton", "xpath": "//button"])
        }
        try expectError("INVALID_ARGUMENT", "Whitespace-only title rejected", counter: &c) {
            _ = try SemanticTarget.parse(["title": "   "])
        }

        let elements: [ObservedElementSummary] = [
            ObservedElementSummary(index: 1, role: kAXButtonRole, title: "Send", identifier: "btn-send", enabled: true),
            ObservedElementSummary(index: 2, role: kAXButtonRole, title: "Cancel", identifier: "btn-cancel", enabled: true),
            ObservedElementSummary(index: 3, role: kAXButtonRole, title: "Delete", identifier: "btn-del-1", enabled: true),
            ObservedElementSummary(index: 4, role: kAXButtonRole, title: "Delete", identifier: "btn-del-2", enabled: true),
            ObservedElementSummary(index: 5, role: kAXButtonRole, title: "Submit", identifier: "btn-submit", enabled: false),
            ObservedElementSummary(index: 6, role: kAXStaticTextRole, title: nil, description: "Status Ready", value: "Ready", enabled: true),
        ]

        // Normalized role + title matches uniquely
        let sendTarget = try SemanticTarget.parse(["role": "Button", "title": "Send"])
        let matched = try SemanticMatcher.requireUnique(sendTarget, in: elements, stepNumber: 1, stepsCompleted: 0)
        try expect(matched.index == 1, "Normalized role 'Button' matches AXButton uniquely", counter: &c)

        // Description fallback for title + Static Text role normalization
        let textTarget = try SemanticTarget.parse(["role": "Static Text", "title": "Status Ready"])
        let matchedText = try SemanticMatcher.requireUnique(textTarget, in: elements)
        try expect(matchedText.index == 6, "Normalized 'Static Text' matches AXStaticText by description", counter: &c)

        // Missing -> MACRO_DRIFT
        let missingTarget = try SemanticTarget.parse(["role": "AXButton", "title": "Nonexistent"])
        try expectError("MACRO_DRIFT", "0 matches fails closed with MACRO_DRIFT", counter: &c) {
            _ = try SemanticMatcher.requireUnique(missingTarget, in: elements, stepNumber: 2, stepsCompleted: 1)
        }

        // Disabled -> MACRO_DRIFT
        let disabledTarget = try SemanticTarget.parse(["role": "AXButton", "title": "Submit"])
        try expectError("MACRO_DRIFT", "Disabled button fails closed with MACRO_DRIFT", counter: &c) {
            _ = try SemanticMatcher.requireUnique(disabledTarget, in: elements, stepNumber: 2, stepsCompleted: 1)
        }

        // Ambiguous (2 matches) -> MACRO_DRIFT
        let ambiguousTarget = try SemanticTarget.parse(["role": "AXButton", "title": "Delete"])
        do {
            _ = try SemanticMatcher.requireUnique(ambiguousTarget, in: elements, stepNumber: 3, stepsCompleted: 2)
            throw OpenCUError("TEST_FAILED", "Expected MACRO_DRIFT for ambiguous target")
        } catch let error as OpenCUError {
            try expect(error.code == "MACRO_DRIFT", "Ambiguous match returns MACRO_DRIFT", counter: &c)
            try expect(error.details?["driftReason"] as? String == "ambiguous", "driftReason is ambiguous", counter: &c)
            try expect(error.details?["matchCount"] as? Int == 2, "matchCount is 2", counter: &c)
            try expect(error.details?["stepsCompleted"] as? Int == 2, "stepsCompleted preserved", counter: &c)
        }

        // Disambiguating with identifier succeeds cleanly
        let uniqueDel = try SemanticTarget.parse(["role": "AXButton", "title": "Delete", "identifier": "btn-del-2"])
        let matchedDel = try SemanticMatcher.requireUnique(uniqueDel, in: elements)
        try expect(matchedDel.index == 4, "Identifier disambiguates duplicate titles", counter: &c)

        return c
    }

    // MARK: - 2. WaitSpec Validation

    static func checkWaitSpecValidation() throws -> Int {
        var c = 0
        try expectError("INVALID_ARGUMENT", "Empty wait predicates rejected", counter: &c) {
            _ = try WaitSpec.parse(["timeoutMs": 5000])
        }
        try expectError("INVALID_ARGUMENT", "timeoutMs > 30000 rejected (bounded max 30s)", counter: &c) {
            _ = try WaitSpec.parse(["textAppears": ["Done"], "timeoutMs": 30001])
        }
        try expectError("INVALID_ARGUMENT", "Negative timeoutMs rejected", counter: &c) {
            _ = try WaitSpec.parse(["textAppears": ["Done"], "timeoutMs": -1])
        }
        try expectError("INVALID_ARGUMENT", "Threshold 0 rejected", counter: &c) {
            _ = try WaitSpec.parse(["regionChanged": ["threshold": 0]])
        }
        try expectError("INVALID_ARGUMENT", "Threshold > 1 rejected", counter: &c) {
            _ = try WaitSpec.parse(["regionChanged": ["threshold": 1.5]])
        }

        let composite = try WaitSpec.parse([
            "timeoutMs": 30000,
            "anyOf": [
                ["textAppears": ["Done", "Rejected"]],
                ["newDialog": true],
                ["elementEnabled": ["role": "AXButton", "title": "Continue"]],
                ["regionChanged": ["x": 0.1, "y": 0.1, "width": 0.5, "height": 0.5, "threshold": 0.02]],
            ],
        ])
        try expect(composite.timeoutMs == 30000 && composite.anyOf.count == 4, "Composite anyOf parsed with max 30s bound", counter: &c)
        try expect(composite.needsLuma && composite.watchesNewDialog && composite.watchesTextAppears, "Flags reflect parsed clauses", counter: &c)

        return c
    }

    // MARK: - 3. FrameGate 160x120 Noise & Shift Counterexamples

    static func makeFrameWithRect(base: UInt8, rectValue: UInt8, x0: Int, y0: Int, w: Int, h: Int) -> LumaFrame {
        var pixels = [UInt8](repeating: base, count: 160 * 120)
        for y in y0..<min(120, y0 + h) {
            for x in x0..<min(160, x0 + w) {
                pixels[y * 160 + x] = rectValue
            }
        }
        return try! LumaFrame(width: 160, height: 120, pixels: pixels)
    }

    static func checkFrameGateNoiseAndShifts() throws -> Int {
        var c = 0
        let dark = LumaFrame.solid(20)
        let bright = LumaFrame.solid(255)
        let zero = LumaFrame.solid(0)

        try expect(FrameGate.computeMAD(dark, dark) == 0.0, "Identical 160x120 frames have 0 MAD", counter: &c)
        try expect(abs(FrameGate.computeMAD(zero, bright) - 1.0) < 1e-9, "Full inversion has MAD == 1.0", counter: &c)

        // NOISE COUNTEREXAMPLE A: Blinking caret (2x14 px = 28 / 19200 = 0.146% luma MAD < 1%)
        let baseCanvas = LumaFrame.solid(240)
        let caretOn = makeFrameWithRect(base: 240, rectValue: 10, x0: 40, y0: 50, w: 2, h: 14)
        let caretMAD = FrameGate.computeMAD(baseCanvas, caretOn)
        try expect(caretMAD > 0 && caretMAD < 0.005, "Blinking caret produces < 0.5% luma MAD (\(caretMAD))", counter: &c)

        // NOISE COUNTEREXAMPLE B: Ticking clock badge (12x8 px partial digit change ~0.4% MAD < 1%)
        let clockTickA = makeFrameWithRect(base: 240, rectValue: 40, x0: 140, y0: 4, w: 10, h: 8)
        let clockMAD = FrameGate.computeMAD(baseCanvas, clockTickA)
        try expect(clockMAD > 0 && clockMAD < FrameGate.defaultThreshold, "Ticking clock stays below 1% MAD threshold (\(clockMAD))", counter: &c)

        var changeGate = FrameGate.ChangeGate(threshold: FrameGate.defaultThreshold)
        changeGate.seed(baseCanvas)
        var falseWakes = 0
        for step in 0..<20 {
            let noisyFrame = (step % 3 == 0) ? caretOn : (step % 3 == 1 ? clockTickA : baseCanvas)
            if changeGate.evaluate(noisyFrame).changed { falseWakes += 1 }
        }
        try expect(falseWakes == 0, "FrameGate produces 0 false wakes over 20 blinking-caret / ticking-clock frames", counter: &c)

        // GENUINE VISUAL SHIFT: 48x40 dialog card (1920 / 19200 = 10% area, ~8.6% MAD >> 1%)
        let stateShift = makeFrameWithRect(base: 240, rectValue: 20, x0: 50, y0: 35, w: 48, h: 40)
        let shiftEval = changeGate.evaluate(stateShift)
        try expect(shiftEval.changed && shiftEval.mad >= 0.05, "Genuine visual state shift wakes FrameGate immediately (MAD=\(shiftEval.mad))", counter: &c)

        // SUB-ROI ISOLATION: huge change outside normalized ROI does NOT false-wake
        let roi = try NormalizedROI(x: 0.0, y: 0.0, width: 0.5, height: 0.5) // top-left quadrant
        var roiGate = FrameGate.ChangeGate(threshold: 0.01, roi: roi)
        roiGate.seed(baseCanvas)
        let outsideChange = makeFrameWithRect(base: 240, rectValue: 0, x0: 90, y0: 70, w: 60, h: 45)
        let outsideEval = roiGate.evaluate(outsideChange)
        try expect(!outsideEval.changed && outsideEval.mad == 0.0, "Change outside ROI has 0 MAD and 0 false wakes", counter: &c)
        let insideChange = makeFrameWithRect(base: 240, rectValue: 0, x0: 10, y0: 10, w: 30, h: 20)
        let insideEval = roiGate.evaluate(insideChange)
        try expect(insideEval.changed && insideEval.mad > 0.1, "Change inside ROI wakes immediately", counter: &c)

        // 8x8 TILE-AWARE LOCAL CHANGE GATING (light-mode desktop UI transitions < 1% full MAD)
        // Positive A: light-mode chat room highlight across 2x2 tiles (~0.45% full MAD)
        let roomSwitch = makeFrameWithRect(base: 240, rectValue: 212, x0: 2, y0: 20, w: 36, h: 22)
        let roomDiff = FrameGate.evaluateDiff(baseCanvas, roomSwitch, threshold: FrameGate.defaultThreshold)
        try expect(roomDiff.mad > 0.004 && roomDiff.mad < FrameGate.defaultThreshold,
                   "Light-mode room switch has full MAD ~0.45% < 1% (\(roomDiff.mad))", counter: &c)
        try expect(roomDiff.changed && roomDiff.changedTiles >= 2,
                   "8x8 tile-aware FrameGate detects light-mode room switch (\(roomDiff.changedTiles) dirty tiles)", counter: &c)

        // Positive B: light-mode composer focus ring (thin border across 6 horizontal tiles, ~0.37% full MAD)
        var focusPixels = baseCanvas.pixels
        for x in 44..<156 {
            focusPixels[80 * 160 + x] = 170
            focusPixels[99 * 160 + x] = 170
        }
        for y in 80..<100 {
            focusPixels[y * 160 + 44] = 170
            focusPixels[y * 160 + 155] = 170
        }
        let focusRing = try LumaFrame(width: 160, height: 120, pixels: focusPixels)
        let focusDiff = FrameGate.evaluateDiff(baseCanvas, focusRing, threshold: FrameGate.defaultThreshold)
        try expect(focusDiff.mad > 0.003 && focusDiff.mad < 0.005,
                   "Composer focus ring stays ~0.37% full MAD (\(focusDiff.mad))", counter: &c)
        try expect(focusDiff.changed && focusDiff.changedTiles >= 2,
                   "8x8 tile-aware FrameGate catches composer focus ring (\(focusDiff.changedTiles) dirty tiles)", counter: &c)

        // Positive C: short text paste across 2 tiles (~0.22% full MAD)
        let shortText = makeFrameWithRect(base: 240, rectValue: 190, x0: 44, y0: 80, w: 36, h: 6)
        let shortDiff = FrameGate.evaluateDiff(baseCanvas, shortText, threshold: FrameGate.defaultThreshold)
        try expect(shortDiff.mad >= 0.002 && shortDiff.mad < 0.003,
                   "Short text edit has full MAD ~0.22% (\(shortDiff.mad))", counter: &c)
        try expect(shortDiff.changed && shortDiff.changedTiles == 2,
                   "8x8 tile-aware FrameGate catches ~0.22% 2-tile short text edit (\(shortDiff.changedTiles) tiles)", counter: &c)

        // Verify ChangeGate exposes tile-aware detection cleanly
        var localGate = FrameGate.ChangeGate(threshold: FrameGate.defaultThreshold)
        localGate.seed(baseCanvas)
        try expect(!localGate.evaluate(baseCanvas).changed && localGate.lastChangedTiles == 0,
                   "Static frame produces 0 false wakes and 0 dirty tiles", counter: &c)
        let singleTileCaret = makeFrameWithRect(base: 240, rectValue: 20, x0: 42, y0: 78, w: 2, h: 10)
        try expect(!localGate.evaluate(singleTileCaret).changed && localGate.lastChangedTiles <= 1,
                   "Single-tile blinking caret produces 0 false wakes (\(localGate.lastChangedTiles) tiles)", counter: &c)
        try expect(localGate.evaluate(shortText).changed && localGate.lastChangedTiles >= 2,
                   "ChangeGate wakes on 2-tile ~0.22% short text edit", counter: &c)
        try expect(localGate.evaluate(roomSwitch).changed && localGate.lastChangedTiles >= 2,
                   "ChangeGate wakes on multi-tile ~0.45% room switch", counter: &c)

        // Counterexample: custom high threshold is strictly respected (does NOT wake on subtle 0.22%-0.62% changes)
        var strictGate = FrameGate.ChangeGate(threshold: 0.05)
        strictGate.seed(baseCanvas)
        try expect(!strictGate.evaluate(shortText).changed, "Custom high threshold (5%) ignores 0.22% short text", counter: &c)
        try expect(!strictGate.evaluate(focusRing).changed, "Custom high threshold (5%) ignores 0.37% focus ring", counter: &c)
        try expect(!strictGate.evaluate(roomSwitch).changed, "Custom high threshold (5%) ignores 0.45% room switch", counter: &c)

        // SETTLE GATE: blinking caret does not break quiet window, real animation does
        var settleGate = FrameGate.SettleGate(threshold: 0.01, settleMs: 300, requireChange: true)
        settleGate.seed(baseCanvas, atMs: 0)
        try expect(!settleGate.evaluate(caretOn, atMs: 350).settled, "requireChange=true does not settle on caret noise alone", counter: &c)
        try expect(!settleGate.evaluate(stateShift, atMs: 400).settled, "Real shift marks motion and resets quiet clock at t=400", counter: &c)
        let shiftPlusCaret = makeFrameWithRect(base: 240, rectValue: 20, x0: 50, y0: 35, w: 48, h: 40)
        var caretPixels = shiftPlusCaret.pixels
        for y in 10..<24 { for x in 10..<12 { caretPixels[y * 160 + x] = 10 } }
        let shiftedWithCaret = try LumaFrame(pixels: caretPixels)
        try expect(!settleGate.evaluate(shiftedWithCaret, atMs: 600).settled, "Still before 300ms settle window (quiet=200ms)", counter: &c)
        let settled = settleGate.evaluate(shiftedWithCaret, atMs: 710)
        try expect(settled.settled && settled.quietMs >= 300, "Settles after 300ms quiet even with blinking caret (<1% MAD)", counter: &c)

        // SETTLE GATE + 8x8 TILE-AWARE LOCAL MOTION: ongoing <1% multi-tile updates must NOT settle early, then settle once quiet
        var localSettle = FrameGate.SettleGate(threshold: 0.01, settleMs: 300, requireChange: true)
        localSettle.seed(baseCanvas, atMs: 0)
        try expect(!localSettle.evaluate(singleTileCaret, atMs: 350).settled,
                   "requireChange=true does not settle on single-tile caret", counter: &c)
        let localStep1 = localSettle.evaluate(shortText, atMs: 400)
        try expect(!localStep1.settled && localStep1.quietMs == 0 && localSettle.sawChange,
                   "Subtle 2-tile change (~0.22% MAD) marks motion and resets SettleGate at t=400", counter: &c)
        // Second subtle multi-tile update at t=580 (still < 1% MAD) extends motion and prevents settling at t=700!
        var textStep2Px = shortText.pixels
        for y in 80..<86 { for x in 80..<116 { textStep2Px[y * 160 + x] = 190 } }
        let shortTextStep2 = try LumaFrame(width: 160, height: 120, pixels: textStep2Px)
        let localStep2 = localSettle.evaluate(shortTextStep2, atMs: 580)
        try expect(!localStep2.settled && localStep2.quietMs == 0,
                   "Continued subtle 2-tile update at t=580 prevents premature settle", counter: &c)
        try expect(!localSettle.evaluate(shortTextStep2, atMs: 750).settled,
                   "Does not settle at t=750 (only 170ms since t=580 local update)", counter: &c)
        // Blinking single-tile caret after typing finishes does not block settling at t=890 (quiet=310ms >= 300ms)
        var step2PlusCaretPx = shortTextStep2.pixels
        for y in 78..<88 { for x in 122..<124 { step2PlusCaretPx[y * 160 + x] = 20 } }
        let step2PlusCaret = try LumaFrame(width: 160, height: 120, pixels: step2PlusCaretPx)
        let localSettled = localSettle.evaluate(step2PlusCaret, atMs: 890)
        try expect(localSettled.settled && localSettled.quietMs >= 300,
                   "Settles cleanly after local 2+ tile changes stop (quiet=\(Int(localSettled.quietMs))ms)", counter: &c)

        // CoreGraphics offscreen CGImage downscaleToLuma check (in-memory only, zero GUI)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        func renderSolidImage(r: CGFloat, g: CGFloat, b: CGFloat) throws -> CGImage {
            guard let ctx = CGContext(
                data: nil, width: 640, height: 480, bitsPerComponent: 8, bytesPerRow: 0,
                space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { throw OpenCUError("TEST_FAILED", "Failed to create offscreen CGContext") }
            ctx.setFillColor(red: r, green: g, blue: b, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 480))
            guard let img = ctx.makeImage() else { throw OpenCUError("TEST_FAILED", "Failed to create CGImage") }
            return img
        }
        let imgDark = try renderSolidImage(r: 0.1, g: 0.1, b: 0.1)
        let imgLight = try renderSolidImage(r: 0.9, g: 0.9, b: 0.9)
        let lumaDark = FrameGate.downscaleToLuma(image: imgDark)
        let lumaLight = FrameGate.downscaleToLuma(image: imgLight)
        try expect(lumaDark?.width == 160 && lumaDark?.height == 120 && lumaDark?.pixels.count == 19200,
                   "CGImage downscales to exact 160x120 luma buffer", counter: &c)
        if let lumaDark, let lumaLight {
            let mad = FrameGate.computeMAD(lumaDark, lumaLight)
            try expect(mad > 0.7 && mad <= 1.0, "Offscreen dark vs light CGImage MAD ~0.8 (\(mad))", counter: &c)
        }

        return c
    }

    // MARK: - 4. Issue #5 Counterexamples (State Machine + Async Runner)

    @MainActor
    static func checkIssue5Counterexamples() async throws -> Int {
        var c = 0

        // COUNTEREXAMPLE 1: Delayed success after noisy progress ticks (10% -> 99% -> 100%).
        // Expect: 0 extra wakes during progress ticks; wakes once on completion.
        do {
            let spec = try WaitSpec(
                anyOf: [.textAppears(["Upload complete", "Rejected"]), .newDialog],
                timeoutMs: 5000,
                pollIntervalMs: 100,
                coalesceMs: 100
            )
            var sm = ChangeWatcherStateMachine(spec: spec, startedAtMs: 0)
            let initial = WindowStateProbe(
                windowIdentity: "wid:100",
                elements: [ObservedElementSummary(index: 1, role: "AXProgressIndicator", value: "0%", lineText: "[1] Progress Indicator value=\"0%\"")],
                timestampMs: 0
            )
            try expect(try sm.ingestBaseline(initial) == nil, "Baseline does not match before completion", counter: &c)

            var wakesDuringProgress = 0
            for pct in 10...100 {
                let t = Double((pct - 9) * 10) // 10ms intervals: t=10..910ms
                let ev = WatchNotificationEvent(
                    name: kAXValueChangedNotification,
                    role: "AXProgressIndicator",
                    value: "\(pct)%",
                    timestampMs: t
                )
                let decision = try sm.ingestEvent(ev)
                switch decision {
                case .matched, .alreadyLatched:
                    wakesDuringProgress += 1
                case .probeCoalesced, .probeImmediately:
                    let p = WindowStateProbe(
                        windowIdentity: "wid:100",
                        elements: [ObservedElementSummary(index: 1, role: "AXProgressIndicator", value: "\(pct)%", lineText: "[1] Progress Indicator value=\"\(pct)%\"")],
                        timestampMs: t
                    )
                    if try sm.evaluateProbe(p) != nil { wakesDuringProgress += 1 }
                case .coalesced:
                    break
                }
            }
            try expect(wakesDuringProgress == 0 && sm.wakeCount == 0, "0 wakes during 91 noisy progress ticks", counter: &c)
            try expect(sm.coalescedNoiseCount >= 75, "Most progress ticks were coalesced (\(sm.coalescedNoiseCount))", counter: &c)

            let completionProbe = WindowStateProbe(
                windowIdentity: "wid:100",
                elements: [ObservedElementSummary(index: 1, role: kAXStaticTextRole, value: "Upload complete", lineText: "[1] Static Text value=\"Upload complete\"")],
                timestampMs: 1100
            )
            let match = try sm.evaluateProbe(completionProbe)
            try expect(match?.reason == "text_appears" && sm.wakeCount == 1, "Wakes once on delayed completion", counter: &c)
        }

        // CRITICAL COUNTEREXAMPLE 2A (AXObserver Event Path):
        // Progress hits 100%, then 200ms later a transient 600ms rejection alert appears and disappears.
        // Even inside an active coalesce window, the rejection alert MUST latch immediately with 0 drops!
        do {
            let spec = try WaitSpec(
                anyOf: [.textAppears(["Upload complete", "Rejected"]), .newDialog],
                timeoutMs: 5000,
                pollIntervalMs: 100,
                coalesceMs: 250 // Intentionally wide coalesce window to prove anti-coalescing bypass!
            )
            var sm = ChangeWatcherStateMachine(spec: spec, startedAtMs: 0)
            _ = try sm.ingestBaseline(WindowStateProbe(windowIdentity: "wid:200", timestampMs: 0))

            // Progress hits 100% at t=900ms, resetting coalesce timer until t=1150ms.
            _ = try sm.evaluateProbe(WindowStateProbe(
                windowIdentity: "wid:200",
                elements: [ObservedElementSummary(index: 1, role: "AXProgressIndicator", value: "100%")],
                timestampMs: 900
            ))
            try expect(sm.wakeCount == 0, "100% progress alone does not wake", counter: &c)

            // 200ms later (t=1100ms, STILL inside the 250ms coalesce window!), transient 600ms rejection alert arrives!
            let alertEvent = WatchNotificationEvent(
                name: kAXSheetCreatedNotification,
                role: "AXAlert",
                subrole: "AXDialog",
                title: "Upload Rejected",
                value: "Rejected: checksum mismatch",
                timestampMs: 1100
            )
            let decision = try sm.ingestEvent(alertEvent)
            if case .matched(let m) = decision {
                try expect(m.reason == "text_appears", "Rejection alert bypassed 250ms coalesce window and latched text_appears immediately", counter: &c)
                try expect(m.matchedAtMs == 1100, "Zero debounce latency on rejection alert", counter: &c)
            } else {
                throw OpenCUError("TEST_FAILED", "Rejection alert was NOT latched immediately: \(decision)")
            }

            // At t=1700ms (600ms later) the transient alert disappears — latch MUST remain intact!
            let afterVanished = WindowStateProbe(
                windowIdentity: "wid:200",
                elements: [ObservedElementSummary(index: 1, role: "AXProgressIndicator", value: "100%")],
                dialogs: [],
                timestampMs: 1800
            )
            let sticky = try sm.evaluateProbe(afterVanished)
            try expect(sticky?.reason == "text_appears" && sticky?.detail["text"] == "Rejected",
                       "Latched transient alert survives after alert vanishes at t=1700ms", counter: &c)
            let finalResult = sm.makeResult(endedAtMs: 1800)
            try expect(finalResult.matched && finalResult.elapsedMs == 1100, "Result preserves exact latch time (1100ms)", counter: &c)
        }

        // CRITICAL COUNTEREXAMPLE 2B (Fallback 100ms Poll Path, zero AXObserver events!):
        // Progress hits 100% at t=300ms, +200ms later (t=500ms..1100ms) a 600ms transient rejection alert
        // appears and disappears at t=1100ms. Async ChangeWatcherRunner with 100ms fallback poll MUST catch it!
        do {
            let spec = try WaitSpec(
                anyOf: [.textAppears(["Upload complete", "Rejected"]), .newDialog],
                timeoutMs: 3000,
                pollIntervalMs: 100,
                coalesceMs: 100
            )
            var virtualMs = 0.0
            let result = try await ChangeWatcherRunner.run(
                spec: spec,
                checkSafety: {},
                probe: { _ in
                    // Progress ticks 0..300ms -> 100% at t=300ms -> quiet t=300..500ms ->
                    // transient 600ms rejection alert ONLY visible in [500ms, 1100ms) -> vanishes at >= 1100ms!
                    if virtualMs >= 500.0 && virtualMs < 1100.0 {
                        return WindowStateProbe(
                            sameWindow: true,
                            windowIdentity: "wid:201",
                            elements: [ObservedElementSummary(index: 1, role: "AXProgressIndicator", value: "100%")],
                            dialogs: [DialogSummary(id: "alert-transient", role: "AXAlert", title: "Rejected", text: "Rejected by server")],
                            timestampMs: virtualMs
                        )
                    }
                    let pct = min(100, Int(virtualMs / 3.0))
                    return WindowStateProbe(
                        sameWindow: true,
                        windowIdentity: "wid:201",
                        elements: [ObservedElementSummary(index: 1, role: "AXProgressIndicator", value: "\(pct)%")],
                        dialogs: [],
                        timestampMs: virtualMs
                    )
                },
                eventStream: nil,
                nowMs: { virtualMs },
                sleepMs: { step in
                    virtualMs += step
                    await Task.yield()
                }
            )
            try expect(result.matched, "100ms fallback poll catches transient 600ms rejection alert with 0 drops", counter: &c)
            try expect(result.reason == "text_appears", "Matched text_appears on transient rejection alert", counter: &c)
            try expect(result.elapsedMs == 500, "Caught at first poll after alert appeared (500ms, well before 1100ms dismissal)", counter: &c)
            try expect(result.latchedDetail?["dialogId"] == "alert-transient", "Latched transient dialog identity preserved", counter: &c)
        }

        // CRITICAL COUNTEREXAMPLE 2C (Priority Latch Preempts regionSettled Countdown):
        // Visual frames go quiet at t=100ms (starting 500ms settle window -> would settle at t=600ms),
        // then at t=300ms (+200ms) a transient 600ms rejection alert pops up -> MUST preempt settle and latch alert!
        do {
            let spec = try WaitSpec(
                anyOf: [
                    .regionSettled(try RegionSettleConfig(threshold: 0.01, settleMs: 500, requireChange: false)),
                    .newDialog,
                    .textAppears(["Rejected"]),
                ],
                timeoutMs: 3000,
                pollIntervalMs: 100,
                coalesceMs: 100
            )
            var sm = ChangeWatcherStateMachine(spec: spec, startedAtMs: 0)
            let frame = LumaFrame.solid(200)
            _ = try sm.ingestBaseline(WindowStateProbe(windowIdentity: "wid:202", lumaFrame: frame, timestampMs: 0))
            try expect(try sm.evaluateProbe(WindowStateProbe(windowIdentity: "wid:202", lumaFrame: frame, timestampMs: 200)) == nil,
                       "Settle countdown still active at 200ms", counter: &c)
            let alertProbe = WindowStateProbe(
                windowIdentity: "wid:202",
                dialogs: [DialogSummary(id: "alert-reject", role: "AXSheet", title: "Error", text: "Rejected")],
                lumaFrame: frame,
                timestampMs: 300
            )
            let match = try sm.evaluateProbe(alertProbe)
            try expect(match?.reason == "text_appears", "Rejection alert preempts regionSettled countdown immediately", counter: &c)
        }

        // COUNTEREXAMPLE 3: Window replacement mid-wait -> immediate WINDOW_CHANGED
        do {
            let spec = try WaitSpec(anyOf: [.textAppears(["Never"])], timeoutMs: 5000, pollIntervalMs: 100)
            var virtualMs = 0.0
            var polls = 0
            _ = try await expectAsyncError("WINDOW_CHANGED", "Swapped window mid-wait terminates immediately with WINDOW_CHANGED", counter: &c) {
                _ = try await ChangeWatcherRunner.run(
                    spec: spec,
                    checkSafety: {},
                    probe: { _ in
                        polls += 1
                        if polls >= 3 {
                            return WindowStateProbe(sameWindow: false, windowIdentity: "wid:999", timestampMs: virtualMs)
                        }
                        return WindowStateProbe(sameWindow: true, windowIdentity: "wid:300", timestampMs: virtualMs)
                    },
                    nowMs: { virtualMs },
                    sleepMs: { step in virtualMs += step; await Task.yield() }
                )
            }
            try expect(polls == 3, "Terminated immediately on the exact poll detecting window swap", counter: &c)
        }

        // COUNTEREXAMPLE 3B: AXObserver window destruction event -> immediate WINDOW_CHANGED (without waiting for poll!)
        do {
            let spec = try WaitSpec(anyOf: [.textAppears(["Never"])], timeoutMs: 5000, pollIntervalMs: 500)
            var sm = ChangeWatcherStateMachine(spec: spec, startedAtMs: 0)
            _ = try sm.ingestBaseline(WindowStateProbe(windowIdentity: "wid:301", timestampMs: 0))
            try expectError("WINDOW_CHANGED", "AXUIElementDestroyed on target window triggers WINDOW_CHANGED immediately", counter: &c) {
                _ = try sm.ingestEvent(WatchNotificationEvent(
                    name: kAXUIElementDestroyedNotification,
                    role: kAXWindowRole,
                    isTargetWindowDestroyed: true,
                    timestampMs: 42
                ))
            }
        }

        // COUNTEREXAMPLE 4: Early STOPPED_BY_PERSON / SCREEN_LOCKED during wait -> immediate abort
        for code in ["STOPPED_BY_PERSON", "SCREEN_LOCKED"] {
            let spec = try WaitSpec(anyOf: [.textAppears(["Never"])], timeoutMs: 5000, pollIntervalMs: 100)
            var virtualMs = 0.0
            var checks = 0
            _ = try await expectAsyncError(code, "\(code) aborts wait_for_change immediately", counter: &c) {
                _ = try await ChangeWatcherRunner.run(
                    spec: spec,
                    checkSafety: {
                        checks += 1
                        if checks >= 3 {
                            throw OpenCUError(code, "Simulated \(code)")
                        }
                    },
                    probe: { _ in WindowStateProbe(sameWindow: true, windowIdentity: "wid:400", timestampMs: virtualMs) },
                    nowMs: { virtualMs },
                    sleepMs: { step in virtualMs += step; await Task.yield() }
                )
            }
        }

        // COUNTEREXAMPLE 4B: Real AsyncStream immediate wakeup (mid-poll) + Task cancellation abort
        do {
            let spec = try WaitSpec(anyOf: [.newDialog, .textAppears(["Rejected"])], timeoutMs: 5000, pollIntervalMs: 500)
            var streamCont: AsyncStream<WatchNotificationEvent>.Continuation?
            let stream = AsyncStream<WatchNotificationEvent> { streamCont = $0 }
            let pushTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 25_000_000)
                streamCont?.yield(WatchNotificationEvent(
                    name: kAXSheetCreatedNotification,
                    role: "AXAlert",
                    title: "Rejected",
                    value: "Rejected immediately via AsyncStream",
                    timestampMs: ProcessInfo.processInfo.systemUptime * 1000.0
                ))
            }
            defer { pushTask.cancel(); streamCont?.finish() }
            let t0 = ProcessInfo.processInfo.systemUptime
            let res = try await ChangeWatcherRunner.run(
                spec: spec,
                checkSafety: {},
                probe: { _ in WindowStateProbe(sameWindow: true, windowIdentity: "wid:450", timestampMs: ProcessInfo.processInfo.systemUptime * 1000.0) },
                eventStream: stream
            )
            let wallMs = (ProcessInfo.processInfo.systemUptime - t0) * 1000.0
            try expect(res.matched && res.reason == "text_appears" && wallMs < 250,
                       "AsyncStream event wakes runner immediately (<250ms, wall=\(Int(wallMs))ms) without waiting for 500ms poll", counter: &c)

            // Task cancellation aborts in-flight wait immediately
            let cancelSpec = try WaitSpec(anyOf: [.textAppears(["Never"])], timeoutMs: 10000, pollIntervalMs: 500)
            let waitTask = Task { @MainActor in
                try await ChangeWatcherRunner.run(
                    spec: cancelSpec,
                    checkSafety: {},
                    probe: { _ in WindowStateProbe(sameWindow: true, windowIdentity: "wid:451", timestampMs: ProcessInfo.processInfo.systemUptime * 1000.0) }
                )
            }
            try await Task.sleep(nanoseconds: 30_000_000)
            waitTask.cancel()
            do {
                _ = try await waitTask.value
                throw OpenCUError("TEST_FAILED", "Expected CancellationError on cancelled waitTask")
            } catch is CancellationError {
                c += 1
            }
        }

        // COUNTEREXAMPLE 5: elementEnabled, elementGone, textGone, and timeout
        do {
            let target = try SemanticTarget(role: "AXButton", title: "Confirm")
            let spec = try WaitSpec(anyOf: [.elementEnabled(target), .textGone(["Loading..."])], timeoutMs: 1000, pollIntervalMs: 100)
            var virtualMs = 0.0
            let res = try await ChangeWatcherRunner.run(
                spec: spec,
                checkSafety: {},
                probe: { _ in
                    let ready = virtualMs >= 200
                    return WindowStateProbe(
                        sameWindow: true,
                        windowIdentity: "wid:500",
                        elements: [
                            ObservedElementSummary(index: 1, role: kAXStaticTextRole, value: "Loading...", lineText: "[1] Static Text value=\"Loading...\""),
                            ObservedElementSummary(index: 2, role: kAXButtonRole, title: "Confirm", enabled: ready),
                        ],
                        timestampMs: virtualMs
                    )
                },
                nowMs: { virtualMs },
                sleepMs: { step in virtualMs += step; await Task.yield() }
            )
            try expect(res.matched && res.reason == "element_enabled" && res.elapsedMs == 200, "elementEnabled wakes at 200ms", counter: &c)

            // Timeout case returns matched: false cleanly
            let timeoutSpec = try WaitSpec(anyOf: [.elementGone(target)], timeoutMs: 300, pollIntervalMs: 100)
            virtualMs = 0
            let timedOut = try await ChangeWatcherRunner.run(
                spec: timeoutSpec,
                checkSafety: {},
                probe: { _ in
                    WindowStateProbe(
                        sameWindow: true,
                        windowIdentity: "wid:500",
                        elements: [ObservedElementSummary(index: 2, role: kAXButtonRole, title: "Confirm", enabled: true)],
                        timestampMs: virtualMs
                    )
                },
                nowMs: { virtualMs },
                sleepMs: { step in virtualMs += step; await Task.yield() }
            )
            try expect(!timedOut.matched && timedOut.reason == "timeout" && timedOut.elapsedMs >= 300,
                       "Bounded timeout returns matched=false with reason=timeout", counter: &c)
        }

        return c
    }

    // MARK: - 5. Native In-Swift BatchRunner Safety & Drift Counterexamples

    @MainActor
    static func checkBatchRunnerSafetyAndDrift() async throws -> Int {
        var c = 0

        // HAPPY PATH: 3-step batch with semantic targets + inline `until` executed in-process
        do {
            let steps = try BatchStep.parseSteps([
                [
                    "method": "click",
                    "target": ["role": "AXButton", "title": "Open Editor"],
                    "until": ["textAppears": ["Editor Ready"], "timeoutMs": 1000],
                ],
                [
                    "method": "set_value",
                    "target": ["identifier": "editor-input"],
                    "value": "Hello Issue #5",
                ],
                [
                    "method": "click",
                    "target": ["role": "Button", "title": "Save"],
                    "until": ["textGone": ["Unsaved"], "timeoutMs": 1000],
                ],
            ])
            var executed: [(String, Int?)] = []
            let outcome = try await BatchRunner.run(
                steps: steps,
                hasFreshScreenshot: false,
                checkSafety: {},
                checkWindowState: { _, _ in
                    BatchWindowCheck(sameWindow: true, windowIdentity: "wid:1", elements: [
                        ObservedElementSummary(index: 10, role: kAXButtonRole, title: "Open Editor", enabled: true),
                        ObservedElementSummary(index: 11, role: kAXTextFieldRole, identifier: "editor-input", enabled: true),
                        ObservedElementSummary(index: 12, role: kAXButtonRole, title: "Save", enabled: true),
                    ])
                },
                executeStep: { step, _, resolvedIndex in
                    executed.append((step.method, resolvedIndex))
                    return .ok
                },
                runUntil: { spec, idx in
                    WaitResult(matched: true, reason: idx == 0 ? "text_appears" : "text_gone", elapsedMs: 15, deltaSummary: "ok", latchedDetail: nil, wakeCount: 1, coalescedNoiseCount: 0, probeCount: 1)
                }
            )
            if case .completed(let completed, let attempted, let waits) = outcome {
                try expect(completed == 3 && attempted == 3 && waits.count == 2, "3-step semantic batch + 2 inline waits succeeded in-process", counter: &c)
                try expect(executed.map(\.1) == [10, 11, 12], "Semantic matcher resolved exact live indexes [10, 11, 12]", counter: &c)
            } else {
                throw OpenCUError("TEST_FAILED", "Expected .completed outcome")
            }
        }

        // MACRO DRIFT COUNTEREXAMPLE A: 0 matches at step 2 -> MACRO_DRIFT with stepsCompleted=1, zero guesses
        do {
            let steps = try BatchStep.parseSteps([
                ["method": "press_key", "key": "Tab"],
                ["method": "click", "target": ["role": "AXButton", "title": "Vanished Button"]],
                ["method": "type_text", "text": "must-never-run"],
            ])
            var executedSteps: [Int] = []
            let err = try await expectAsyncError("MACRO_DRIFT", "0 semantic matches halts with MACRO_DRIFT", counter: &c) {
                _ = try await BatchRunner.run(
                    steps: steps,
                    hasFreshScreenshot: false,
                    checkSafety: {},
                    checkWindowState: { _, _ in
                        BatchWindowCheck(sameWindow: true, elements: [
                            ObservedElementSummary(index: 1, role: kAXButtonRole, title: "Other Button", enabled: true),
                        ])
                    },
                    executeStep: { _, idx, _ in executedSteps.append(idx); return .ok },
                    runUntil: { _, _ in fatalError("unexpected") }
                )
            }
            try expect(executedSteps == [0], "Step 2 and 3 NEVER executed on 0-match drift", counter: &c)
            try expect(err.details?["stepsCompleted"] as? Int == 1 && err.details?["failedStep"] as? Int == 2,
                       "MACRO_DRIFT reports stepsCompleted=1, failedStep=2", counter: &c)
            try expect(err.details?["driftReason"] as? String == "missing" && err.details?["matchCount"] as? Int == 0,
                       "MACRO_DRIFT reports driftReason=missing, matchCount=0", counter: &c)
        }

        // MACRO DRIFT COUNTEREXAMPLE B: 2 matches (ambiguity) at step 2 -> MACRO_DRIFT with stepsCompleted=1, zero guesses
        do {
            let steps = try BatchStep.parseSteps([
                ["method": "press_key", "key": "Tab"],
                ["method": "click", "target": ["role": "AXButton", "title": "Confirm"]],
                ["method": "press_key", "key": "Return"],
            ])
            var executedSteps: [Int] = []
            let err = try await expectAsyncError("MACRO_DRIFT", "2 ambiguous matches halts with MACRO_DRIFT", counter: &c) {
                _ = try await BatchRunner.run(
                    steps: steps,
                    hasFreshScreenshot: false,
                    checkSafety: {},
                    checkWindowState: { _, _ in
                        BatchWindowCheck(sameWindow: true, elements: [
                            ObservedElementSummary(index: 3, role: kAXButtonRole, title: "Confirm", enabled: true),
                            ObservedElementSummary(index: 8, role: kAXButtonRole, title: "Confirm", enabled: true),
                        ])
                    },
                    executeStep: { _, idx, _ in executedSteps.append(idx); return .ok },
                    runUntil: { _, _ in fatalError("unexpected") }
                )
            }
            try expect(executedSteps == [0], "Ambiguous step and later steps NEVER executed", counter: &c)
            try expect(err.details?["stepsCompleted"] as? Int == 1 && err.details?["driftReason"] as? String == "ambiguous" && err.details?["matchCount"] as? Int == 2,
                       "Ambiguous MACRO_DRIFT preserves exact count and stepsCompleted", counter: &c)
        }

        // UNEXPECTED DIALOG COUNTEREXAMPLE: unexpected AXSheet appears before step 2 -> UNEXPECTED_DIALOG halt
        do {
            let steps = try BatchStep.parseSteps([
                ["method": "press_key", "key": "super+s"],
                ["method": "type_text", "text": "must-not-type-behind-sheet"],
            ])
            var executedSteps: [Int] = []
            let err = try await expectAsyncError("UNEXPECTED_DIALOG", "Unexpected AXSheet halts step 2", counter: &c) {
                _ = try await BatchRunner.run(
                    steps: steps,
                    hasFreshScreenshot: false,
                    baselineDialogIDs: [],
                    checkSafety: {},
                    checkWindowState: { _, _ in
                        let dialogs: [DialogSummary] = executedSteps.isEmpty ? [] : [
                            DialogSummary(id: "sheet-1", role: kAXSheetRole, title: "Overwrite file?"),
                        ]
                        return BatchWindowCheck(sameWindow: true, dialogs: dialogs)
                    },
                    executeStep: { _, idx, _ in executedSteps.append(idx); return .ok },
                    runUntil: { _, _ in fatalError("unexpected") }
                )
            }
            try expect(executedSteps == [0] && err.details?["stepsCompleted"] as? Int == 1,
                       "Step 2 never runs when unexpected AXSheet opens", counter: &c)
        }

        // EXPECTED DIALOG via `until: { newDialog: true }` is acknowledged, while a SECOND unexpected alert still halts!
        do {
            let steps = try BatchStep.parseSteps([
                ["method": "press_key", "key": "super+s", "until": ["newDialog": true, "timeoutMs": 1000]],
                ["method": "type_text", "text": "report.pdf"],
                ["method": "press_key", "key": "Return"],
            ])
            var executedSteps: [Int] = []
            let err = try await expectAsyncError("UNEXPECTED_DIALOG", "Second unexpected alert still halts after expected dialog", counter: &c) {
                _ = try await BatchRunner.run(
                    steps: steps,
                    hasFreshScreenshot: false,
                    baselineDialogIDs: [],
                    checkSafety: {},
                    checkWindowState: { _, _ in
                        if executedSteps.count == 0 {
                            return BatchWindowCheck(sameWindow: true, dialogs: [])
                        } else if executedSteps.count == 1 {
                            return BatchWindowCheck(sameWindow: true, dialogs: [DialogSummary(id: "save-sheet", role: kAXSheetRole, title: "Save")])
                        } else {
                            return BatchWindowCheck(sameWindow: true, dialogs: [
                                DialogSummary(id: "save-sheet", role: kAXSheetRole, title: "Save"),
                                DialogSummary(id: "err-alert", role: "AXAlert", title: "Disk Full"),
                            ])
                        }
                    },
                    executeStep: { _, idx, _ in executedSteps.append(idx); return .ok },
                    runUntil: { _, _ in
                        WaitResult(matched: true, reason: "new_dialog", elapsedMs: 25, deltaSummary: "Save sheet",
                                   latchedDetail: ["dialogId": "save-sheet", "role": kAXSheetRole], wakeCount: 1, coalescedNoiseCount: 0, probeCount: 1)
                    }
                )
            }
            try expect(executedSteps == [0, 1] && err.details?["stepsCompleted"] as? Int == 2,
                       "Step 2 proceeded on expected Save sheet; step 3 halted on unexpected Disk Full alert", counter: &c)
        }

        // WINDOW_CHANGED BETWEEN STEPS
        do {
            let steps = try BatchStep.parseSteps([
                ["method": "press_key", "key": "Tab"],
                ["method": "press_key", "key": "Return"],
            ])
            var executedSteps: [Int] = []
            let err = try await expectAsyncError("WINDOW_CHANGED", "Window swap before step 2 halts batch", counter: &c) {
                _ = try await BatchRunner.run(
                    steps: steps,
                    hasFreshScreenshot: false,
                    checkSafety: {},
                    checkWindowState: { _, _ in BatchWindowCheck(sameWindow: executedSteps.isEmpty) },
                    executeStep: { _, idx, _ in executedSteps.append(idx); return .ok },
                    runUntil: { _, _ in fatalError("unexpected") }
                )
            }
            try expect(executedSteps == [0] && err.details?["stepsCompleted"] as? Int == 1, "Halts with stepsCompleted=1 on WINDOW_CHANGED", counter: &c)
        }

        // EARLY PERSON STOP & SCREEN LOCKED -> IMMEDIATE ABORT, ZERO REPLAY
        for code in ["STOPPED_BY_PERSON", "SCREEN_LOCKED"] {
            let steps = try BatchStep.parseSteps([
                ["method": "press_key", "key": "Tab"],
                ["method": "type_text", "text": "must-not-run"],
                ["method": "press_key", "key": "Return"],
            ])
            var executedSteps: [Int] = []
            let err = try await expectAsyncError(code, "\(code) before step 2 aborts with zero replay", counter: &c) {
                _ = try await BatchRunner.run(
                    steps: steps,
                    hasFreshScreenshot: false,
                    checkSafety: {
                        if executedSteps.count >= 1 { throw OpenCUError(code, "Simulated \(code)") }
                    },
                    checkWindowState: { _, _ in BatchWindowCheck(sameWindow: true) },
                    executeStep: { _, idx, _ in executedSteps.append(idx); return .ok },
                    runUntil: { _, _ in fatalError("unexpected") }
                )
            }
            try expect(executedSteps == [0] && err.details?["stepsCompleted"] as? Int == 1, "\(code) stops at step 1, zero replay", counter: &c)
        }

        // ACTION_OUTCOME_UNKNOWN (kAXErrorCannotComplete) -> HARD STOP, ZERO RETRY, NO `until` OR LATER STEPS
        do {
            let steps = try BatchStep.parseSteps([
                ["method": "press_key", "key": "Tab"],
                ["method": "click", "element_index": 1, "until": ["textAppears": ["Done"], "timeoutMs": 1000]],
                ["method": "type_text", "text": "must-not-run"],
            ])
            var executedSteps: [Int] = []
            var untilCalled = false
            let outcome = try await BatchRunner.run(
                steps: steps,
                hasFreshScreenshot: false,
                checkSafety: {},
                checkWindowState: { _, _ in BatchWindowCheck(sameWindow: true) },
                executeStep: { _, idx, _ in
                    executedSteps.append(idx)
                    if idx == 1 { return .unknownOutcome(message: MenuEffect.unconfirmedMessage) }
                    return .ok
                },
                runUntil: { _, _ in untilCalled = true; fatalError("until must not run after unknown outcome") }
            )
            if case .unknownOutcome(let completed, let attempted, let failedStep, _, _) = outcome {
                try expect(completed == 1 && attempted == 2 && failedStep == 2,
                           "Unknown outcome halts cleanly with completed=1, attempted=2, failedStep=2", counter: &c)
                try expect(executedSteps == [0, 1] && !untilCalled,
                           "Zero retry, zero inline until, zero later actions after ACTION_OUTCOME_UNKNOWN", counter: &c)
            } else {
                throw OpenCUError("TEST_FAILED", "Expected .unknownOutcome")
            }

            // Explicit thrown ACTION_OUTCOME_UNKNOWN error also halts immediately with zero replay
            var thrownExecuted: [Int] = []
            let thrownErr = try await expectAsyncError("ACTION_OUTCOME_UNKNOWN", "Thrown ACTION_OUTCOME_UNKNOWN halts with zero replay", counter: &c) {
                _ = try await BatchRunner.run(
                    steps: steps,
                    hasFreshScreenshot: false,
                    checkSafety: {},
                    checkWindowState: { _, _ in BatchWindowCheck(sameWindow: true) },
                    executeStep: { _, idx, _ in
                        thrownExecuted.append(idx)
                        if idx == 1 { throw OpenCUError("ACTION_OUTCOME_UNKNOWN", "Provider did not confirm action") }
                        return .ok
                    },
                    runUntil: { _, _ in fatalError("until must not run") }
                )
            }
            try expect(thrownExecuted == [0, 1] && thrownErr.details?["stepsCompleted"] as? Int == 1 && thrownErr.details?["actionsAttempted"] as? Int == 2,
                       "Thrown ACTION_OUTCOME_UNKNOWN stops at step 2 with zero replay", counter: &c)
        }

        // INLINE `until` TIMEOUT -> WAIT_TIMEOUT HALT, LATER STEPS NEVER RUN
        do {
            let steps = try BatchStep.parseSteps([
                ["method": "click", "element_index": 1, "until": ["textAppears": ["Ready"], "timeoutMs": 200]],
                ["method": "type_text", "text": "must-not-run"],
            ])
            var executedSteps: [Int] = []
            let err = try await expectAsyncError("WAIT_TIMEOUT", "Inline until timeout halts batch", counter: &c) {
                _ = try await BatchRunner.run(
                    steps: steps,
                    hasFreshScreenshot: false,
                    checkSafety: {},
                    checkWindowState: { _, _ in BatchWindowCheck(sameWindow: true) },
                    executeStep: { _, idx, _ in executedSteps.append(idx); return .ok },
                    runUntil: { _, _ in
                        WaitResult(matched: false, reason: "timeout", elapsedMs: 200, deltaSummary: "timed out", latchedDetail: nil, wakeCount: 0, coalescedNoiseCount: 0, probeCount: 2)
                    }
                )
            }
            try expect(executedSteps == [0] && err.details?["stepsCompleted"] as? Int == 1, "Step 2 skipped on inline until timeout", counter: &c)
        }

        // PREFLIGHT COORDINATES AFTER STEP 0 -> SCREENSHOT_REQUIRED, 0 ACTIONS SENT
        do {
            let steps = try BatchStep.parseSteps([
                ["method": "wait", "ms": 50],
                ["method": "click", "x": 10, "y": 10],
            ])
            var executed = 0
            _ = try await expectAsyncError("SCREENSHOT_REQUIRED", "Coordinate action after wait rejected preflight", counter: &c) {
                _ = try await BatchRunner.run(
                    steps: steps,
                    hasFreshScreenshot: true,
                    checkSafety: {},
                    checkWindowState: { _, _ in BatchWindowCheck(sameWindow: true) },
                    executeStep: { _, _, _ in executed += 1; return .ok },
                    runUntil: { _, _ in fatalError("unexpected") }
                )
            }
            try expect(executed == 0, "Zero actions executed on coordinate preflight refusal", counter: &c)
        }

        return c
    }

    // MARK: - 5b. Locally-Guarded Batch Coordinates, OCR Targets & Reactive Hot-Frame Wakeup

    @MainActor
    static func checkStepGuardsAndHotFrameWake() async throws -> Int {
        var c = 0

        // 1. StepGuard parsing & anti-bypass validation (empty guard or regionChanged:false MUST fail!)
        let parsedContains = try StepGuard.parse(["ocrContains": "林小夏", "region": ["x": 0.25, "y": 0.0, "width": 0.75, "height": 0.12]])
        try expect(parsedContains.ocrContains == ["林小夏"] && parsedContains.needsOCR && !parsedContains.needsLuma,
                   "StepGuard parses shorthand string ocrContains + region", counter: &c)
        let parsedMulti = try StepGuard.parse(["ocrContains": ["林小夏", "在线"], "ocrNotContains": ["群聊"], "ocrExact": "林小夏", "regionChanged": true, "threshold": 0.02])
        try expect(parsedMulti.ocrContains.count == 2 && parsedMulti.ocrNotContains == ["群聊"] && parsedMulti.ocrExact == "林小夏" && parsedMulti.regionChanged,
                   "StepGuard parses full OCR + regionChanged combination", counter: &c)
        for badGuard: Any in [
            Arguments(),
            ["regionChanged": false] as Arguments,
            ["region": ["x": 0, "y": 0, "width": 100, "height": 50]] as Arguments,
            ["ocrContains": "   "] as Arguments,
            ["ocrContains": []] as Arguments,
            ["ocrExact": ""] as Arguments,
            ["ocrContains": "OK", "threshold": 0.0] as Arguments,
            ["ocrContains": "OK", "threshold": 1.5] as Arguments,
            ["ocrContains": "OK", "extra": true] as Arguments,
        ] {
            try expectError("INVALID_ARGUMENT", "Reject empty/invalid StepGuard: \(badGuard)", counter: &c) {
                _ = try StepGuard.parse(badGuard)
            }
        }

        // 2. StepGuard.evaluate positive & negative cases (region-scoped OCR + luma change)
        let winSize = CGSize(width: 860, height: 652)
        let lines = [
            OCRLine(text: "林小夏", confidence: 0.99, bounds: CGRect(x: 260, y: 40, width: 70, height: 22)),
            OCRLine(text: "产品讨论群", confidence: 0.98, bounds: CGRect(x: 30, y: 120, width: 90, height: 20)),
        ]
        let headerRegion = ScreenshotRegion(x: 240, y: 0, width: 620, height: 90)
        let headerGuard = try StepGuard(ocrContains: ["林小夏"], ocrNotContains: ["产品讨论群"], region: headerRegion)
        let okEval = headerGuard.evaluate(ocrLines: lines, ocrSignature: "ocr1:abc", windowSize: winSize)
        if case .passed = okEval { c += 1 } else { throw OpenCUError("TEST_FAILED", "Expected headerGuard .passed") }

        let wrongHeaderLines = [
            OCRLine(text: "产品讨论群", confidence: 0.99, bounds: CGRect(x: 260, y: 40, width: 90, height: 22)),
            OCRLine(text: "林小夏", confidence: 0.98, bounds: CGRect(x: 30, y: 120, width: 70, height: 20)),
        ]
        let failEval = headerGuard.evaluate(ocrLines: wrongHeaderLines, ocrSignature: "ocr1:def", windowSize: winSize)
        if case .failed(let reason, _, let details) = failEval {
            try expect(reason == "ocr_missing" && (details["observedOCR"] as? [String]) == ["产品讨论群"],
                       "Misrouted header fails guard with ocr_missing and observed header OCR", counter: &c)
        } else {
            throw OpenCUError("TEST_FAILED", "Expected headerGuard .failed on wrong header")
        }

        let lumaGuard = try StepGuard(regionChanged: true, threshold: 0.01)
        let frameA = LumaFrame.solid(100)
        let frameB = LumaFrame.solid(160)
        if case .passed = lumaGuard.evaluate(ocrLines: nil, lumaBaseline: frameA, lumaCurrent: frameB, windowSize: winSize) {
            c += 1
        } else {
            throw OpenCUError("TEST_FAILED", "Expected regionChanged guard .passed when MAD >= threshold")
        }
        let lumaFail = lumaGuard.evaluate(ocrLines: nil, lumaBaseline: frameA, lumaCurrent: frameA, windowSize: winSize)
        if case .failed(let reason, _, _) = lumaFail {
            try expect(reason == "region_unchanged", "regionChanged guard fails when luma frame is unchanged", counter: &c)
        } else {
            throw OpenCUError("TEST_FAILED", "Expected regionChanged guard .failed when unchanged")
        }
        let lightBase = LumaFrame.solid(240)
        let lightLocalSwitch = makeFrameWithRect(base: 240, rectValue: 212, x0: 2, y0: 20, w: 36, h: 22)
        if case .passed = lumaGuard.evaluate(ocrLines: nil, lumaBaseline: lightBase, lumaCurrent: lightLocalSwitch, windowSize: winSize) {
            c += 1
        } else {
            throw OpenCUError("TEST_FAILED", "Expected regionChanged guard .passed on 8x8 tile-aware light-mode local change")
        }
        let lightCaretOnly = makeFrameWithRect(base: 240, rectValue: 20, x0: 42, y0: 78, w: 2, h: 10)
        if case .failed(let reason, _, _) = lumaGuard.evaluate(ocrLines: nil, lumaBaseline: lightBase, lumaCurrent: lightCaretOnly, windowSize: winSize) {
            try expect(reason == "region_unchanged", "regionChanged guard ignores single-tile blinking caret", counter: &c)
        } else {
            throw OpenCUError("TEST_FAILED", "Expected regionChanged guard .failed on single-tile caret")
        }

        // 3. BatchRunner preflight: blind later coords still blocked; guarded later coords allowed ONLY with fresh screenshot; ocrTarget needs no screenshot
        let guardedSteps = try BatchStep.parseSteps([
            ["method": "click", "x": 100, "y": 50],
            ["method": "paste", "text": "林小夏", "format": "text"],
            ["method": "click", "ocrTarget": ["text": "林小夏", "region": ["x": 0, "y": 80, "width": 240, "height": 500]]],
            ["method": "click", "x": 420, "y": 560, "guard": ["ocrContains": "林小夏", "region": ["x": 240, "y": 0, "width": 620, "height": 90]]],
            ["method": "paste", "text": "你好", "format": "text"],
            ["method": "click", "ocrTarget": ["text": "发送", "match": "exact"]],
        ])
        try expectError("SCREENSHOT_REQUIRED", "Guarded coords still require a pre-batch fresh screenshot", counter: &c) {
            try BatchRunner.preflight(steps: guardedSteps, hasFreshScreenshot: false)
        }
        try BatchRunner.preflight(steps: guardedSteps, hasFreshScreenshot: true)
        c += 1

        let ocrOnlySteps = try BatchStep.parseSteps([
            ["method": "press_key", "key": "Tab"],
            ["method": "click", "ocrTarget": "发送"],
        ])
        try BatchRunner.preflight(steps: ocrOnlySteps, hasFreshScreenshot: false)
        c += 1

        // 4. BatchRunner.run positive (guard passes -> all 6 steps run) vs counterexample (guard fails -> ZERO paste/send!)
        var ranPositive: [Int] = []
        let posOutcome = try await BatchRunner.run(
            steps: guardedSteps,
            hasFreshScreenshot: true,
            checkSafety: {},
            checkWindowState: { _, _ in BatchWindowCheck(sameWindow: true) },
            checkGuard: { _, idx in
                try expect(idx == 3, "checkGuard invoked on step 4 (index 3)", counter: &c)
                return okEval
            },
            executeStep: { _, idx, _ in ranPositive.append(idx); return .ok },
            runUntil: { _, _ in fatalError("unexpected") }
        )
        if case .completed(let completed, _, _) = posOutcome {
            try expect(completed == 6 && ranPositive == [0, 1, 2, 3, 4, 5],
                       "Guarded chat batch runs all 6 steps in-process when guard passes", counter: &c)
        } else {
            throw OpenCUError("TEST_FAILED", "Expected .completed on positive guarded batch")
        }

        var ranNegative: [Int] = []
        let negErr = try await expectAsyncError("MACRO_GUARD_FAILED", "Misrouted chat halts immediately at guard step before paste/send", counter: &c) {
            _ = try await BatchRunner.run(
                steps: guardedSteps,
                hasFreshScreenshot: true,
                checkSafety: {},
                checkWindowState: { _, _ in BatchWindowCheck(sameWindow: true) },
                checkGuard: { _, _ in failEval },
                executeStep: { _, idx, _ in ranNegative.append(idx); return .ok },
                runUntil: { _, _ in fatalError("unexpected") }
            )
        }
        let negCompleted = negErr.details?["stepsCompleted"] as? Int
        let negFailedStep = negErr.details?["failedStep"] as? Int
        let negReason = negErr.details?["guardReason"] as? String
        try expect(ranNegative == [0, 1, 2] && negCompleted == 3 && negFailedStep == 4 && negReason == "ocr_missing",
                   "Counterexample: failed guard blocks click(composer), paste, and click(Send) with zero mis-send", counter: &c)

        // 5. ChangeWatcherRunner reactive frameWakeStream wakes immediately on new hot frame (without waiting full 1000ms pollInterval)
        do {
            let spec = try WaitSpec.parse([
                "regionChanged": ["threshold": 0.01],
                "timeoutMs": 3000,
                "pollIntervalMs": 1000, // Deliberately slow poll interval to prove frameWakeStream drives wakeup!
                "coalesceMs": 0,
            ])
            var changed = false
            let frameStream = AsyncStream<UInt64> { cont in
                Task {
                    try? await Task.sleep(nanoseconds: 35_000_000)
                    changed = true
                    cont.yield(42)
                    cont.finish()
                }
            }
            let t0 = ProcessInfo.processInfo.systemUptime
            let res = try await ChangeWatcherRunner.run(
                spec: spec,
                checkSafety: {},
                probe: { _ in
                    WindowStateProbe(
                        sameWindow: true,
                        windowIdentity: "wid:hot",
                        lumaFrame: changed ? frameB : frameA,
                        timestampMs: (ProcessInfo.processInfo.systemUptime - t0) * 1000.0
                    )
                },
                eventStream: nil,
                frameWakeStream: frameStream
            )
            let wallMs = (ProcessInfo.processInfo.systemUptime - t0) * 1000.0
            try expect(res.matched && res.reason == "region_changed" && wallMs < 400,
                       "Hot-frame wake stream matched regionChanged in \(Int(wallMs)) ms (<400 ms despite 1000 ms pollInterval)", counter: &c)
        }

        return c
    }

    // MARK: - 6. FrameGate 160x120 Luma MAD Micro-Benchmark

    static func currentResidentKB() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let kerr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), intPtr, &count)
            }
        }
        return kerr == KERN_SUCCESS ? info.resident_size / 1024 : 0
    }

    static func benchmarkFrameGate160x120() throws -> String {
        let frameA = makeFrameWithRect(base: 220, rectValue: 40, x0: 10, y0: 10, w: 40, h: 30)
        let frameB = makeFrameWithRect(base: 220, rectValue: 180, x0: 25, y0: 20, w: 50, h: 35)
        let iterations = 1000

        // Warmup
        for _ in 0..<50 { _ = FrameGate.evaluateDiff(frameA, frameB) }

        let rssBefore = currentResidentKB()
        var samplesNs = [UInt64]()
        samplesNs.reserveCapacity(iterations)
        var acc = 0.0
        let totalStart = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<iterations {
            let t0 = DispatchTime.now().uptimeNanoseconds
            acc += FrameGate.evaluateDiff(frameA, frameB).mad
            let t1 = DispatchTime.now().uptimeNanoseconds
            samplesNs.append(t1 &- t0)
        }
        let totalElapsedNs = DispatchTime.now().uptimeNanoseconds &- totalStart
        let rssAfter = currentResidentKB()
        samplesNs.sort()

        let meanMs = Double(totalElapsedNs) / Double(iterations) / 1_000_000.0
        let p50Ms = Double(samplesNs[iterations / 2]) / 1_000_000.0
        let p99Ms = Double(samplesNs[Int(Double(iterations) * 0.99)]) / 1_000_000.0
        let rssDeltaKB = Int64(rssAfter) - Int64(rssBefore)

        guard acc > 0 else { throw OpenCUError("TEST_FAILED", "Benchmark checksum invalid") }
        guard meanMs < 1.0 && p99Ms < 1.0 else {
            throw OpenCUError("BENCH_FAILED", "FrameGate 160x120 MAD exceeded 1.0 ms target: mean=\(meanMs)ms p99=\(p99Ms)ms")
        }
        return String(
            format: "FrameGate 160x120 luma MAD micro-bench (%d iters, %d bytes/frame): mean=%.4f ms, p50=%.4f ms, p99=%.4f ms (<1.0 ms PASS), rssDelta=%+lld KB (rss=%llu KB)",
            iterations, frameA.pixels.count, meanMs, p50Ms, p99Ms, rssDeltaKB, rssAfter
        )
    }
}
