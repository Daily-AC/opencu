import AppKit
import ApplicationServices

@main
// Pure logic and in-memory rich-text checks. No input events are posted, and
// NSPasteboard.general and the production CLI entry point are never accessed.
struct OpenCUInputLogicChecks {
    @MainActor static func main() {
        // Fake metadata child for offline posix_spawn transport checks. Never
        // execute OnlineDisplays.current(), which would query the real desktop.
        if CommandLine.arguments.dropFirst().first == "--fake-online-displays" {
            switch CommandLine.arguments.last {
            case "valid": print("{\"schemaVersion\":1,\"displays\":[]}")
            case "failure": exit(23)
            case "hang": Thread.sleep(forTimeInterval: 5)
            case "oversized": print(String(repeating: "x", count: 70_000))
            default: print("not JSON")
            }
            return
        }
        Task { @MainActor in
            do {
                try run()
                try await checkDisplayRemoval()
                try checkAppNames()
                try await checkMultiAgentCollaboration()
                try await checkFastPathAndAdaptiveScreenshots()
                try await checkVisionOCRClipboardFocusLatchAndSharing()
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("FAIL: \(error)\n".utf8))
                exit(1)
            }
        }
        RunLoop.main.run()
    }

    // Synthetic bundles in a temporary directory; no installed app is read.
    static func checkAppNames() throws {
        var checked = 0
        func expect(_ value: Bool, _ message: String) throws {
            guard value else { throw OpenCUError("TEST_FAILED", message) }
            checked += 1
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("opencu-appnames-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func app(_ name: String, files: [String: Any]) throws -> URL {
            let url = root.appendingPathComponent("\(name).app")
            for (path, value) in files {
                let file = url.appendingPathComponent("Contents/Resources/\(path)")
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                if let table = value as? [String: Any] {
                    try PropertyListSerialization.data(fromPropertyList: table, format: .binary, options: 0).write(to: file)
                }
            }
            try FileManager.default.createDirectory(at: url.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
            return url
        }
        let zh = ["zh-Hans"], en = ["en"]
        let table = try app("Table", files: ["InfoPlist.loctable": ["en": ["CFBundleName": "Table"], "zh_CN": ["CFBundleName": "表格"],
                                                                     "LocProvenance": ["en": 1]],
                                             "InfoPlist.strings": ["CFBundleDisplayName": "Unlocalized"]])
        try expect(AppNames.name(appURL: table, info: [:], preferences: zh) == "表格", "Loctable picks the preferred localization")
        try expect(AppNames.name(appURL: table, info: [:], preferences: en) == "Table", "Loctable falls back by preference")
        let lproj = try app("Lproj", files: ["zh-Hans.lproj/InfoPlist.strings": ["CFBundleDisplayName": "本地化"],
                                             "en.lproj/InfoPlist.strings": ["CFBundleDisplayName": "Localized"]])
        try expect(AppNames.name(appURL: lproj, info: ["CFBundleName": "Plain"], preferences: zh) == "本地化", "Best .lproj strings win")
        try expect(AppNames.name(appURL: lproj, info: ["CFBundleName": "Plain"], preferences: en) == "Localized", "English .lproj strings")
        let fallback = try app("Fallback", files: ["InfoPlist.strings": ["CFBundleDisplayName": "Wi-Fi"]])
        try FileManager.default.createDirectory(at: fallback.appendingPathComponent("Contents/Resources/zh_CN.lproj"), withIntermediateDirectories: true)
        try expect(AppNames.name(appURL: fallback, info: ["CFBundleName": "WiFiAgent"], preferences: zh) == "Wi-Fi",
                   "Unlocalized InfoPlist.strings applies when no localization has strings")
        let plain = try app("Plain", files: [:])
        try expect(AppNames.name(appURL: plain, info: ["CFBundleDisplayName": "Display", "CFBundleName": "Name"], preferences: zh) == "Display",
                   "Info.plist display name without localizations")
        try expect(AppNames.name(appURL: plain, info: [:], preferences: zh) == "Plain", "File name is the last resort")
        print("\(checked) application name checks passed on synthetic bundles; no installed app was read")
    }

    @MainActor static func checkDisplayRemoval() async throws {
        var checked = 0
        func expect(_ value: Bool, _ message: String) throws {
            guard value else { throw OpenCUError("TEST_FAILED", message) }
            checked += 1
        }
        let main = OnlineDisplay(id: 1, frame: CGRect(x: 0, y: 0, width: 1728, height: 1117),
                                 main: true, mirrored: false, pixelWidth: 3456, pixelHeight: 2234)
        let agent = OnlineDisplay(id: 8, frame: CGRect(x: 1728, y: 1117, width: 1728, height: 1117),
                                  main: false, mirrored: false, pixelWidth: 3456, pixelHeight: 2234)
        let decoded = try OnlineDisplays.parse(OnlineDisplays.encode([agent, main]))
        try expect(decoded == [main, agent], "Fresh display JSON preserves IDs, frames, flags and pixels and sorts by ID")
        try expect(try OnlineDisplays.parse(Data("{\"schemaVersion\":1,\"displays\":[]}".utf8)).isEmpty, "Valid empty list is accepted")
        let validJSON = String(decoding: try OnlineDisplays.encode([main]), as: UTF8.self)
        let invalid = ["", "not JSON", "{\"error\":\"query failed\"}",
                       validJSON.replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":2"),
                       validJSON.replacingOccurrences(of: "\"id\":1", with: "\"id\":true"),
                       validJSON.replacingOccurrences(of: "\"id\":1", with: "\"id\":4294967296"),
                       validJSON.replacingOccurrences(of: "\"width\":1728", with: "\"width\":-1"),
                       validJSON.replacingOccurrences(of: "\"main\":true", with: "\"main\":1"),
                       validJSON + "garbage", String(repeating: " ", count: 65_537)]
        for value in invalid {
            do { _ = try OnlineDisplays.parse(Data(value.utf8)); throw OpenCUError("TEST_FAILED", "Invalid fresh list was accepted") }
            catch let error as OpenCUError { try expect(error.code == "AGENT_DISPLAY_LIST_INVALID", "Reject malformed fresh lists") }
        }
        do { _ = try OnlineDisplays.parse(OnlineDisplays.encode([main, main])); throw OpenCUError("TEST_FAILED", "Duplicate IDs accepted") }
        catch let error as OpenCUError { try expect(error.code == "AGENT_DISPLAY_LIST_INVALID", "Duplicate IDs refused") }

        var time = 10.0, calls = 0, budgets: [Double] = []
        let delayed = await DisplayRemovalPoll.wait(for: 8, started: time, now: { time }, sleep: { time += $0 }) { budget in
            calls += 1; budgets.append(budget); time += 0.02
            return calls < 3 ? [main, agent] : [main]
        }
        try expect(delayed.removed && delayed.checks == 3 && delayed.displays == [main], "Poll uses each injected fresh result, not the owner's stale list")
        try expect(abs(delayed.elapsedMs - 560) < 0.01 && delayed.error == nil, "Measured time includes child-query latency and polling intervals")
        try expect(budgets.allSatisfy { $0 > 0 && $0 <= 2 }, "Each child gets a bounded deadline")

        time = 0; calls = 0
        let gone = await DisplayRemovalPoll.wait(for: 8, started: 0, now: { time }, sleep: { _ in
            throw OpenCUError("TEST_FAILED", "Should not sleep after confirmation")
        }) { _ in calls += 1; return [main] }
        try expect(gone.removed && gone.checks == 1 && calls == 1, "Immediate/duplicate removal completes in one check")

        time = 0; budgets = []
        let timeout = await DisplayRemovalPoll.wait(for: 8, started: 0, now: { time }, sleep: { time += $0 }) { budget in
            budgets.append(budget); return [main, agent]
        }
        try expect(!timeout.removed && timeout.checks == 40 && abs(timeout.elapsedMs - 10_000) < 0.01,
                   "Display still listed by fresh processes is a real ten-second failure")
        try expect(timeout.displays == [main, agent] && timeout.error?.contains("still list display 8") == true, "Timeout keeps last fresh evidence")
        try expect(budgets.last == 0.25, "Final process cannot exceed the overall deadline")

        time = 0
        let failed = await DisplayRemovalPoll.wait(for: 8, started: 0, now: { time }, sleep: { time += $0 }) { _ in
            throw OpenCUError("AGENT_DISPLAY_LIST_INVALID", "malformed child JSON")
        }
        try expect(!failed.removed && failed.checks == 1 && failed.displays == nil && failed.error != nil,
                   "Query/parsing failure cannot falsely confirm removal")
        let expired = await DisplayRemovalPoll.wait(for: 8, started: 0, now: { 10 }, sleep: { _ in }) { _ in
            throw OpenCUError("TEST_FAILED", "Must not launch a child after deadline")
        }
        try expect(!expired.removed && expired.checks == 0, "Expired budget launches no children")
        time = 0
        let late = await DisplayRemovalPoll.wait(for: 8, started: 0, now: { time }, sleep: { time += $0 }) { _ in
            time = 11; return [main]
        }
        try expect(!late.removed && late.error?.contains("deadline") == true, "An over-budget lister cannot report timely removal")

        let executable = CommandLine.arguments[0]
        let bytes = try FreshOnlineDisplays.run(executable: executable, arguments: ["--fake-online-displays", "valid"], timeout: 2)
        try expect(try OnlineDisplays.parse(bytes).isEmpty, "Actual posix_spawn pipe transports fake metadata without GUI access")
        for mode in ["failure", "hang", "oversized"] {
            do {
                _ = try FreshOnlineDisplays.run(executable: executable, arguments: ["--fake-online-displays", mode], timeout: mode == "hang" ? 0.1 : 2)
                throw OpenCUError("TEST_FAILED", "Child failure was ignored")
            } catch let error as OpenCUError {
                try expect(error.code == "AGENT_DISPLAY_LIST_FAILED", "Child exit, timeout and output limit fail closed and reap the child")
            }
        }
        print("\(checked) fresh-display parsing, injected removal polling and fake-child transport checks passed; no display enumeration or GUI access")
    }

    @MainActor static func run() throws {
        var checked = 0
        func expect(_ condition: @autoclosure () -> Bool, _ note: String) {
            guard condition() else {
                FileHandle.standardError.write(Data("FAIL: \(note)\n".utf8))
                exit(1)
            }
            checked += 1
        }
        func fails(_ code: String, _ body: () throws -> Void) {
            do { try body(); expect(false, "Expected \(code)") }
            catch let error as OpenCUError { expect(error.code == code, "\(error.code) != \(code)") }
            catch { expect(false, "Unexpected error: \(error)") }
        }
        // The exact indexed tree reported by the reviewer; no AX reads or window
        // decoration attribute identities are involved in these regressions.
        typealias ObservedRow = (index: Int, trait: ObservedElementTraits, path: [Int])
        func opaque(_ rows: [ObservedRow], window: Int? = 1) -> Bool {
            observedWindowIsOpaque(window: window,
                elements: Dictionary(uniqueKeysWithValues: rows.map { ($0.index, $0.index) }),
                paths: Dictionary(uniqueKeysWithValues: rows.map { ($0.index, $0.path) }),
                traits: Dictionary(uniqueKeysWithValues: rows.map { ($0.index, $0.trait) }))
        }
        let reviewerWindow: [ObservedRow] = [
            (1, .init(role: kAXWindowRole, hasLabel: true, actions: [kAXRaiseAction]), [1]),
            (2, .init(role: kAXButtonRole, actions: [kAXPressAction]), [1, 2]),
            (3, .init(role: kAXButtonRole, actions: [kAXPressAction, "AXZoomWindow"]), [1, 3]),
            (4, .init(role: kAXGroupRole, hasLabel: true), [1, 3, 4]), // kind="group"
            (5, .init(role: kAXGroupRole, hasLabel: true), [1, 3, 4, 5]), // kind="group"
            (6, .init(role: kAXButtonRole, actions: [kAXPressAction]), [1, 6]),
        ]
        expect(opaque(reviewerWindow), "blender_observed_chrome_tree_is_opaque")
        fails("BACKGROUND_INPUT_UNSUPPORTED") {
            try InputController.requireBackgroundDelivery(isFrontmost: false, unsupportedWindow: opaque(reviewerWindow))
        }
        let observedMenu: [ObservedRow] = [
            (7, .init(role: kAXMenuBarRole), [7]),
            (8, .init(role: kAXMenuBarItemRole, hasLabel: true, actions: [kAXPressAction]), [7, 8]),
        ]
        expect(opaque(reviewerWindow + observedMenu), "separate_menu_bar_does_not_make_window_content")
        expect(!opaque(reviewerWindow + [(9, .init(role: kAXButtonRole, hasLabel: true, actions: [kAXPressAction]), [1, 9])]),
               "ordinary_labelled_button_window_is_not_opaque")
        expect(!opaque(reviewerWindow + [(9, .init(role: kAXStaticTextRole, hasLabel: true), [1, 9])]),
               "ordinary_static_text_window_is_not_opaque")
        let root = [reviewerWindow[0]]
        expect(!opaque(root + [(9, .init(role: kAXGroupRole, hasLabel: true), [1, 9])]),
               "empty_but_labelled_content_window_is_not_opaque")
        expect(!opaque(root + [(9, .init(role: kAXTextFieldRole), [1, 9])]),
               "single_unlabelled_text_field_window_is_not_opaque")
        expect(!opaque(root + [(9, .init(role: "AXWebArea"), [1, 9])]),
               "ordinary_web_content_window_is_not_opaque")
        expect(!opaque(root + [(9, .init(role: kAXButtonRole, actions: [kAXPressAction, kAXIncrementAction]), [1, 9])]),
               "button_with_content_action_is_not_title_bar_chrome")
        expect(!opaque(root + [(9, .init(role: kAXGroupRole, hasLabel: true), [1, 9]),
                               (10, .init(role: kAXButtonRole, actions: [kAXPressAction]), [1, 9, 10])]),
               "button_inside_content_group_is_not_title_bar_chrome")
        expect(opaque(root), "window_title_and_raise_action_alone_are_not_content")
        expect(!opaque(observedMenu, window: nil), "windowless_menu_shortcuts_remain_supported")
        expect(!opaque(observedMenu), "missing_observed_window_is_not_classified_as_opaque")
        // Unindexed layout wrappers were removed by the normal observation filter.
        let wrapped = reviewerWindow.map { row -> ObservedRow in
            (row.index, row.trait, row.path.count > 1 ? [1, 99] + row.path.dropFirst() : row.path)
        }
        expect(opaque(wrapped), "filtered_wrappers_do_not_change_visible_chrome_classification")
        expect(!opaque(root + [(9, .init(role: kAXTextFieldRole), [1, 99, 9])]),
               "content_below_filtered_wrapper_is_not_opaque")
        for frontmost in [false, true] {
            for unsupportedWindow in [false, true] {
                let delivery = {
                    try InputController.requireBackgroundDelivery(isFrontmost: frontmost, unsupportedWindow: unsupportedWindow)
                }
                if !frontmost && unsupportedWindow { fails("BACKGROUND_INPUT_UNSUPPORTED", delivery) }
                else { try delivery(); expect(true, "Foreground and content-bearing windows retain their input path") }
            }
        }
        // Fail-closed opaque opt-in policy matrix (outside desktop vs admitted desktop vs focus-steal latch).
        for frontmost in [false, true] {
            for unsupportedWindow in [false, true] {
                for admitted in [false, true] {
                    for latched in [false, true] {
                        let delivery = {
                            try InputController.requireBackgroundDelivery(
                                isFrontmost: frontmost,
                                unsupportedWindow: unsupportedWindow,
                                agentDesktopAdmitted: admitted,
                                focusStealLatched: latched
                            )
                        }
                        if !frontmost && unsupportedWindow {
                            if latched {
                                fails("OPAQUE_FOCUS_STOLE", delivery)
                            } else if !admitted {
                                fails("BACKGROUND_INPUT_UNSUPPORTED", delivery)
                            } else {
                                try delivery()
                                expect(true, "Admitted agent_desktop opaque window permitted before latch trips")
                            }
                        } else {
                            try delivery()
                            expect(true, "Foreground and content-bearing windows unaffected by opaque opt-in policy")
                        }
                    }
                }
            }
        }
        // OpaqueFocusStealState pure state-machine transitions.
        do {
            var state = OpaqueFocusStealState()
            try state.begin(targetPID: 4001, frontmostPID: 1000)
            expect(!state.hasTrippedActiveGuard, "Normal start does not pre-trip")
            expect(state.observeFrontmost(pid: 1000, now: 10.0, recentHumanInputSeconds: 5.0) == .none,
                   "Same frontmost app does not trip")
            let fin = state.finish(currentFrontmostPID: 1000, now: 10.1, recentHumanInputSeconds: 5.0)
            expect(!fin.tripped && fin.restorePID == nil && !state.isLatched(pid: 4001),
                   "Normal background opaque action stays unlatched")

            try state.begin(targetPID: 4001, frontmostPID: 1000)
            let act1 = state.observeFrontmost(pid: 4001, now: 11.0, recentHumanInputSeconds: 5.0)
            expect(act1 == .tripAndRestore(previousPID: 1000), "Active steal trips latch and requests restore to prior PID")
            expect(state.hasTrippedActiveGuard && state.isLatched(pid: 4001), "Target PID is immediately latched")
            expect(state.observeFrontmost(pid: 4001, now: 11.02, recentHumanInputSeconds: 5.0) == .none,
                   "Duplicate activation notification is idempotent")
            let finStolen = state.finish(currentFrontmostPID: 1000, now: 11.1, recentHumanInputSeconds: 5.0)
            expect(finStolen.tripped && finStolen.restorePID == nil,
                   "Finish still reports tripped even after prior restore brought previous app back")
            fails("OPAQUE_FOCUS_STOLE") { try state.begin(targetPID: 4001, frontmostPID: 1000) }
            state.cancelWatching()
            expect(state.isLatched(pid: 4001) && !state.isLatched(pid: 4002), "Session latch persists per target PID")

            try state.begin(targetPID: 4002, frontmostPID: 1000)
            let finPoll = state.finish(currentFrontmostPID: 4002, now: 12.0, recentHumanInputSeconds: 5.0)
            expect(finPoll == .init(tripped: true, restorePID: 1000) && state.isLatched(pid: 4002),
                   "Finish poll catches steal and restores previous PID")

            try state.begin(targetPID: 4003, frontmostPID: 1000)
            expect(state.observeFrontmost(pid: 4003, now: 13.0, recentHumanInputSeconds: 0.15) == .none,
                   "Recent human click cancels guard without false tripping")
            let finHuman = state.finish(currentFrontmostPID: 4003, now: 13.1, recentHumanInputSeconds: 0.25)
            expect(!finHuman.tripped && !state.isLatched(pid: 4003), "Human click leaves target unlatched")

            try state.begin(targetPID: 4004, frontmostPID: 1000)
            expect(state.observeFrontmost(pid: 2000, now: 14.0, recentHumanInputSeconds: 5.0) == .none,
                   "Third app activation does not trip")
            expect(state.observeFrontmost(pid: 4004, now: 14.05, recentHumanInputSeconds: 5.0) == .tripWithoutRestore,
                   "Steal after third-party activation trips without yanking focus back to stale prior app")
            expect(state.isLatched(pid: 4004), "Target PID still latches when restore target was cleared")

            try state.begin(targetPID: 4005, frontmostPID: 1000)
            let finPost = state.finish(currentFrontmostPID: 1000, now: 15.0, recentHumanInputSeconds: 5.0, postWatchSeconds: 2.0)
            expect(!finPost.tripped && !state.isLatched(pid: 4005), "Clean finish arms post-watch")
            let delayed = state.observeFrontmost(pid: 4005, now: 15.8, recentHumanInputSeconds: 5.0)
            expect(delayed == .tripAndRestore(previousPID: 1000) && state.isLatched(pid: 4005),
                   "Delayed post-action focus steal trips latch and restores prior PID")
            fails("OPAQUE_FOCUS_STOLE") { try state.begin(targetPID: 4005, frontmostPID: 1000) }

            try state.begin(targetPID: 4006, frontmostPID: 1000)
            _ = state.finish(currentFrontmostPID: 1000, now: 20.0, recentHumanInputSeconds: 5.0, postWatchSeconds: 2.0)
            expect(state.observeFrontmost(pid: 4006, now: 22.5, recentHumanInputSeconds: 5.0) == .none && !state.isLatched(pid: 4006),
                   "Expired post-action watch does not false-trip")

            try state.begin(targetPID: 4007, frontmostPID: 4007)
            expect(state.activeGuard == nil, "Frontmost target does not arm background steal guard")
        }
        do {
            let frontPID: pid_t = 9001
            var restoredPIDs: [pid_t] = []
            var trippedCallbacks = 0
            let latch = OpaqueFocusStealLatch(
                observeWorkspace: false,
                frontmostProvider: { (frontPID, "com.example.userapp") },
                humanInputAgeProvider: { 10.0 },
                nowProvider: { 100.0 },
                restoreFrontmostApp: { pid in restoredPIDs.append(pid); return true }
            )
            latch.onTrip = { trippedCallbacks += 1 }
            let targetPID: pid_t = 9002
            try latch.checkNotLatched(pid: targetPID)
            latch.handleActivation(pid: getpid(), bundleID: "dev.opencu.engine")
            expect(!latch.isLatched(pid: targetPID) && restoredPIDs.isEmpty && trippedCallbacks == 0,
                   "Presence process activation never triggers opaque focus-steal latch")
        }
        for frontmost in [false, true] {
            for isPanel in [false, true] {
                let delivery = { try InputController.requirePointerDelivery(isFrontmost: frontmost, isFilePanel: isPanel) }
                if !frontmost && isPanel { fails("BACKGROUND_REMOTE_FOCUS", delivery) }
                else { try delivery(); expect(true, "Foreground panels and ordinary background windows retain pointer delivery") }
            }
        }
        let panelBounds = CGRect(x: 10, y: 10, width: 20, height: 20)
        for (start, end, intersects) in [
            (CGPoint(x: 15, y: 15), CGPoint(x: 15, y: 15), true),
            (CGPoint(x: 5, y: 15), CGPoint(x: 5, y: 15), false),
            (CGPoint(x: 0, y: 20), CGPoint(x: 40, y: 20), true),
            (CGPoint(x: 40, y: 20), CGPoint(x: 0, y: 20), true),
            (CGPoint(x: 20, y: 0), CGPoint(x: 20, y: 40), true),
            (CGPoint(x: 0, y: 40), CGPoint(x: 40, y: 0), true),
            (CGPoint(x: 0, y: 20), CGPoint(x: 20, y: 0), true), // Touching edge.
            (CGPoint(x: 0, y: 15), CGPoint(x: 15, y: 0), false), // Bounding boxes overlap, segment misses.
        ] {
            expect(InputController.pointerIntersectsPanel(from: start, to: end, bounds: panelBounds) == intersects,
                   "Pointer path correctly targets the panel")
        }
        expect(!InputController.pointerIntersectsPanel(from: .zero, to: .zero, bounds: .zero), "Empty panel bounds do not qualify")

        expect(AXError.cannotComplete.rawValue == -25204, "Reported AX error matches cannotComplete")
        for action in [kAXPressAction, kAXConfirmAction, kAXIncrementAction, "customAction"] {
            let outcome = try InputController.actionEffect(.cannotComplete, action: action, confirmed: .chose)
            expect(outcome.requiresObservation, "An unconfirmed AX action requires a fresh read")
            expect(outcome.actionResult["ok"] as? Bool == true && outcome.actionResult["outcome"] as? String == "unknown",
                   "Unknown outcome is not an action failure or a completion claim")
            expect(outcome.actionResult["message"] as? String == "The app did not confirm the action. Read state before continuing; do not repeat the action automatically.",
                   "Unknown outcome wording is stable")
        }
        let confirmed = try InputController.actionEffect(.success, action: kAXPressAction, confirmed: .chose)
        if case .chose = confirmed { expect(true, "Confirmed menu choice retained") }
        else { expect(false, "Successful action lost menu effect") }
        expect(!confirmed.requiresObservation && confirmed.actionResult["outcome"] == nil, "Ordinary success retains its result")
        for (error, code) in [(AXError.invalidUIElement, "STALE_ELEMENT"), (.apiDisabled, "ACCESSIBILITY_PERMISSION_REQUIRED"),
                              (.actionUnsupported, "ACCESSIBILITY_ERROR"), (.failure, "ACCESSIBILITY_ERROR")] {
            fails(code) { _ = try InputController.actionEffect(error, action: kAXPressAction, confirmed: .none) }
        }
        fails("ACCESSIBILITY_ERROR") { try InputController.checkAXResult(.cannotComplete, operation: "set element value") }
        for result in [AXError.success, .attributeUnsupported] {
            fails("TEXT_SELECTION_UNSUPPORTED") {
                try InputController.checkSettable(result, settable: false, attribute: kAXSelectedTextRangeAttribute)
            }
        }
        try InputController.checkSettable(.success, settable: true, attribute: kAXSelectedTextRangeAttribute)
        expect(true, "Settable text selection remains supported")
        fails("ATTRIBUTE_NOT_SETTABLE") { try InputController.checkSettable(.success, settable: false, attribute: kAXValueAttribute) }
        fails("ACCESSIBILITY_ERROR") { try InputController.checkSettable(.cannotComplete, settable: false, attribute: kAXSelectedTextRangeAttribute) }
        fails("ACCESSIBILITY_PERMISSION_REQUIRED") { try InputController.checkSettable(.apiDisabled, settable: false, attribute: kAXSelectedTextRangeAttribute) }
        expect(FocusGuard.isPresenceProcess(pid: getpid(), bundleID: nil), "Own process is never a foreground restoration target")
        expect(FocusGuard.isPresenceProcess(pid: -1, bundleID: "dev.opencu.engine"), "Separate setup process is a person's focus choice")
        expect(!FocusGuard.isPresenceProcess(pid: -1, bundleID: "dev.opencu.fixture"), "Ordinary target remains guarded")
        for ms in [1, 15000] {
            let parsed = try waitMilliseconds(["ms": ms])
            expect(parsed == UInt64(ms), "Wait includes boundary")
        }
        for ms: Any in [0, -1, 15001, 1.5, "1", true, NSNull()] {
            fails("INVALID_ARGUMENT") { _ = try waitMilliseconds(["ms": ms]) }
        }
        fails("INVALID_ARGUMENT") { _ = try waitMilliseconds([:]) }
        expect(PresenceState.requiresPermissionToContinue("wait", screenshot: false), "Wait participates in stop cancellation")
        expect(PresenceState.requiresPermissionToContinue("wait_for_change", screenshot: false), "wait_for_change participates in stop cancellation")
        expect(PresenceState.requiresPermissionToContinue("run_actions", screenshot: false), "run_actions participates in stop cancellation")
        var presence = PresenceState()
        expect(!presence.menuVisible(at: 0), "No status item before app calls")
        presence.call(target: "fixture", now: 10)
        presence.finished(now: 10)
        expect(presence.menuVisible(at: 24.999), "Menu remains before 15-second deadline")
        expect(!presence.menuVisible(at: 25), "Menu expires exactly at 15 seconds")
        expect(abs((presence.menuDismissDelay(at: 23.0) ?? -1) - 2.0) < 0.001, "One-shot menu dismiss schedules exact remaining delay")
        presence.call(target: "fixture", now: 20)
        presence.finished(now: 20)
        expect(presence.menuVisible(at: 34.999), "Subsequent calls extend menu visibility")
        var longCall = PresenceState()
        longCall.call(target: "fixture", now: 0)
        expect(longCall.menuVisible(at: 30) && longCall.menuDismissDelay(at: 30) == nil, "Stop remains accessible throughout a long in-flight operation")
        longCall.finished(now: 30)
        expect(longCall.menuVisible(at: 44.999) && !longCall.menuVisible(at: 45), "Idle timeout starts after the operation finishes")
        presence.stop()
        for method in ["wait", "wait_for_change", "run_actions", "click", "drag", "press_key", "type_text", "paste", "scroll",
                       "set_value", "select_text", "perform_secondary_action", "activate_app"] {
            fails("STOPPED_BY_PERSON") { try presence.requireAllowed(method) }
        }
        fails("STOPPED_BY_PERSON") { try presence.requireAllowed("get_app_state", screenshot: true) }
        for method in ["agent_desktop_start"] {
            fails("STOPPED_BY_PERSON") { try presence.requireAllowed(method) }
        }
        for method in ["get_app_state", "doctor", "list_apps", "agent_desktop_status", "agent_desktop_stop"] { try presence.requireAllowed(method) }
        presence.call(target: "other", now: 30)
        expect(presence.stopped, "Calls cannot clear the stop latch")
        presence.disconnect()
        expect(!presence.menuVisible(at: 30), "Disconnect removes status item")
        var disconnected = PresenceState()
        disconnected.call(target: "fixture", now: 0); disconnected.disconnect()
        disconnected.call(target: "fixture", now: 1)
        expect(!disconnected.menuVisible(at: 1), "Queued callbacks cannot reshow after EOF")
        try PresenceState().requireAllowed("click")
        expect(!PresenceState().stopped, "New connection starts fresh")
        for scale: CGFloat in [1, 2] {
            let bounds = CGRect(x: -800, y: -300, width: 600, height: 400)
            let point = ScreenGeometry.screenPoint(pixel: CGPoint(x: 150 * scale, y: 100 * scale),
                                                   pixels: CGSize(width: 600 * scale, height: 400 * scale), bounds: bounds)
            expect(point == CGPoint(x: -650, y: -200), "Screenshot pixels map to screen points at 1x and 2x on secondary display")
        }
        for ax in [false, true] { for screen in [false, true] { for reconnect in [false, true] {
            expect(PermissionStatus(accessibility: ax, screenRecording: screen, reconnect: reconnect).ready == (ax && screen && !reconnect),
                   "Ready requires both grants and no restart")
        } } }
        for responsible: Int32? in [nil, -1, 0, 20] {
            fails("CAPTURE_RESPONSIBILITY_UNVERIFIED") {
                try CaptureSafety.requireVerifiedEngine(worker: true, pid: 10, responsiblePID: responsible)
            }
        }
        fails("CAPTURE_RESPONSIBILITY_UNVERIFIED") {
            try CaptureSafety.requireVerifiedEngine(worker: false, pid: 10, responsiblePID: 10)
        }
        try CaptureSafety.requireVerifiedEngine(worker: true, pid: 10, responsiblePID: 10)
        expect(true, "Only a independent worker and OS-verified self-responsible engine qualifies")
        fails("SCREEN_RECORDING_PERMISSION_REQUIRED") { try CaptureSafety.requireScreenRecordingGrant(false) }
        try CaptureSafety.requireScreenRecordingGrant(true)
        expect(true, "An existing grant allows capture by a verified engine")
        let mainDisplay = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let offstageFrame = CGRect(x: 160, y: 255, width: 700, height: 782)
        typealias Candidate = AgentDisplayWindowIdentity.Candidate
        let hidden = Candidate(id: 71, pid: 10, title: "Fixture", frame: offstageFrame, onScreen: false)
        let hiddenMatch = try AgentDisplayWindowIdentity.resolve(pid: 10, title: "Fixture", frame: offstageFrame,
            exactID: nil, candidates: [hidden])
        expect(hiddenMatch.id == 71, "Offscreen windows remain eligible for identity matching")
        let thumbnail = Candidate(id: 71, pid: 10, title: "Fixture", frame: CGRect(x: 16, y: 300, width: 80, height: 90), onScreen: true)
        let transformed = try AgentDisplayWindowIdentity.resolve(pid: 10, title: "Fixture", frame: offstageFrame,
            exactID: nil, candidates: [thumbnail])
        expect(transformed.id == 71 && transformed.source.contains("unique-title"), "Unique PID/title bridges Stage Manager transformed geometry")
        let unnamed = Candidate(id: 72, pid: 10, title: nil, frame: offstageFrame, onScreen: false)
        let unnamedMatch = try AgentDisplayWindowIdentity.resolve(pid: 10, title: "Fixture", frame: offstageFrame,
            exactID: nil, candidates: [unnamed])
        expect(unnamedMatch.id == 72, "Unique bounds match when CG hides window title")
        fails("AGENT_DISPLAY_WINDOW_ID_UNAVAILABLE") {
            _ = try AgentDisplayWindowIdentity.resolve(pid: 11, title: "Fixture", frame: offstageFrame, exactID: 71, candidates: [hidden])
        }
        fails("AGENT_DISPLAY_AMBIGUOUS_WINDOW") {
            _ = try AgentDisplayWindowIdentity.resolve(pid: 10, title: "Fixture", frame: offstageFrame, exactID: nil,
                candidates: [hidden, Candidate(id: 72, pid: 10, title: "Fixture", frame: offstageFrame, onScreen: true)])
        }
        fails("AGENT_DISPLAY_WINDOW_ID_UNAVAILABLE") {
            _ = try AgentDisplayWindowIdentity.resolve(pid: 10, title: "Other", frame: offstageFrame, exactID: nil, candidates: [hidden])
        }
        let exactMatch = try AgentDisplayWindowIdentity.resolve(pid: 10, title: "Other", frame: offstageFrame,
            exactID: 71, candidates: [hidden])
        expect(exactMatch.id == 71, "Exact AX identity wins over stale title")
        let agentSize = CGSize(width: 1728, height: 1117)
        let bottomRight = try AgentDisplayGeometry.placement(main: mainDisplay, others: [], size: agentSize)
        expect(bottomRight.origin == CGPoint(x: 1728, y: 1117), "Agent display touches the main display at one corner")
        let alternate = try AgentDisplayGeometry.placement(main: mainDisplay, others: [bottomRight], size: agentSize)
        expect(alternate.origin == CGPoint(x: -1728, y: 1117), "Occupied corner uses a free corner without translating existing displays")
        let edgeBlocked = try AgentDisplayGeometry.placement(main: mainDisplay,
            others: [CGRect(x: 1728, y: 0, width: 1728, height: 1117)], size: agentSize)
        expect(edgeBlocked.origin == CGPoint(x: -1728, y: 1117), "Do not expose a wide pointer crossing from another display")
        let offset = try AgentDisplayGeometry.placement(main: CGRect(x: -100, y: -200, width: 1000, height: 700), others: [], size: agentSize)
        expect(offset.origin == CGPoint(x: 900, y: 500), "Placement handles negative Quartz coordinates")
        fails("AGENT_DISPLAY_GEOMETRY") {
            _ = try AgentDisplayGeometry.placement(main: mainDisplay,
                others: [CGRect(x: -2000, y: -2000, width: 6000, height: 6000)], size: agentSize)
        }
        fails("AGENT_DISPLAY_GEOMETRY") {
            _ = try AgentDisplayGeometry.placement(main: mainDisplay, others: [], size: CGSize(width: 0, height: 20))
        }
        fails("AGENT_DISPLAY_GEOMETRY") {
            _ = try AgentDisplayGeometry.placement(main: CGRect(x: Double.infinity, y: 0, width: 10, height: 10), others: [], size: agentSize)
        }
        let originalFrame = CGRect(x: 120, y: 80, width: 700, height: 782)
        let movedFrame = try AgentDisplayGeometry.destination(original: originalFrame, display: bottomRight)
        expect(movedFrame.size == originalFrame.size && bottomRight.contains(movedFrame), "Move preserves a fitting window's size")
        let clamped = try AgentDisplayGeometry.destination(original: CGRect(x: 0, y: 0, width: 4000, height: 2000), display: bottomRight)
        expect(bottomRight.contains(clamped) && clamped.width == 1600, "Oversized target is fitted within display margins")
        // Restoration write order, cross-display convergence, clamping and oversized-window boundaries.
        let restoreTarget = CGRect(x: 190, y: 255, width: 1160, height: 762)
        let virtualDisplay = CGRect(x: 1728, y: 1117, width: 1728, height: 1085)
        expect(AgentDisplayRestorePolicy.initialWrites(
            current: CGRect(x: 1792, y: 1181, width: 1160, height: 762), target: restoreTarget
        ) == [.position(restoreTarget.origin)], "Unchanged size moves directly without redundant size writes")
        expect(AgentDisplayRestorePolicy.initialWrites(
            current: CGRect(x: 1729, y: 1148, width: 1726, height: 1053), target: restoreTarget
        ) == [.size(restoreTarget.size), .position(restoreTarget.origin)],
               "Near-fullscreen window shrinks on the virtual display before crossing back")
        let nearFullTarget = CGRect(x: 0, y: 33, width: 1728, height: 1019)
        expect(AgentDisplayRestorePolicy.initialWrites(
            current: CGRect(x: 1792, y: 1181, width: 1600, height: 957), target: nearFullTarget
        ) == [.position(nearFullTarget.origin), .size(nearFullTarget.size), .position(nearFullTarget.origin)],
               "Growing window crosses before expanding so the virtual display does not clamp")
        expect(AgentDisplayRestorePolicy.initialWrites(
            current: CGRect(x: 1729, y: 1181, width: 1726, height: 500), target: restoreTarget
        ) == [.size(CGSize(width: 1160, height: 500)), .position(restoreTarget.origin),
              .size(restoreTarget.size), .position(restoreTarget.origin)],
               "Mixed-axis restore shrinks oversized width first, then grows height on destination")
        expect(!AgentDisplayRestorePolicy.leftAgentDisplay(
            CGRect(x: 1728, y: 1147, width: 1928, height: 1055), agent: virtualDisplay, others: [mainDisplay]
        ), "Expanding past an outer edge of the virtual display into void keeps restoration")
        expect(AgentDisplayRestorePolicy.leftAgentDisplay(
            CGRect(x: 1700, y: 1100, width: 700, height: 700), agent: virtualDisplay, others: [mainDisplay]
        ), "Overlapping another display revokes admission and restoration")
        expect(AgentDisplayRestorePolicy.leftAgentDisplay(
            CGRect(x: 80, y: 80, width: 1160, height: 762), agent: virtualDisplay, others: [mainDisplay]
        ), "Manual return to main display revokes admission and restoration")
        expect(AgentDisplayRestorePolicy.leftAgentDisplay(
            CGRect(x: 5000, y: 5000, width: 700, height: 700), agent: virtualDisplay, others: [mainDisplay]
        ), "Moving completely off the virtual display revokes admission and restoration")
        // Simulate macOS AppKit returning a stale/clamped size immediately after cross-display AXPosition.
        var converge = AgentDisplayRestorePolicy.Convergence(target: restoreTarget, targetDisplay: mainDisplay, agentDisplay: virtualDisplay)
        let stuckMain = CGRect(x: 190, y: 255, width: 1562, height: 1019)
        let staleVirtual = CGRect(x: 1729, y: 1148, width: 1726, height: 1053)
        expect(converge.observe(axFrame: stuckMain, cgFrame: staleVirtual) == .wait,
               "Wait for WindowServer to commit the cross-display move before re-applying AXSize")
        expect(converge.observe(axFrame: stuckMain, cgFrame: stuckMain) == .write([.size(restoreTarget.size), .position(restoreTarget.origin)]),
               "Once WindowServer reflects the move, re-apply AXSize and AXPosition")
        expect(converge.observe(axFrame: restoreTarget, cgFrame: restoreTarget) == .restored,
               "Converges cleanly once the re-applied frame lands")
        // Simulate app minSize clamping (including slight bottom-right corner overlap with the virtual display).
        var clampedConv = AgentDisplayRestorePolicy.Convergence(target: restoreTarget, targetDisplay: mainDisplay, agentDisplay: virtualDisplay)
        let minClamped = CGRect(x: 190, y: 255, width: 1600, height: 1000)
        expect(clampedConv.observe(axFrame: minClamped, cgFrame: minClamped) == .write([.size(restoreTarget.size), .position(restoreTarget.origin)]),
               "First corrective pass runs after commit")
        expect(clampedConv.observe(axFrame: minClamped, cgFrame: minClamped) == .wait, "Wait one poll before second correction")
        expect(clampedConv.observe(axFrame: minClamped, cgFrame: minClamped) == .write([.size(restoreTarget.size), .position(restoreTarget.origin)]),
               "Second corrective pass confirms clamp")
        expect(clampedConv.observe(axFrame: minClamped, cgFrame: minClamped) == .wait, "Confirm frame stays static after last correction")
        expect(clampedConv.observe(axFrame: minClamped, cgFrame: minClamped) == .clamped(actual: minClamped),
               "Static app-clamped window reports honest clamped verdict early")
        // Anti-false-positive: a window stuck on the virtual display never reports restored or clamped.
        var stranded = AgentDisplayRestorePolicy.Convergence(target: restoreTarget, targetDisplay: mainDisplay, agentDisplay: virtualDisplay)
        var strandedVerdicts: [AgentDisplayRestorePolicy.Verdict] = []
        for _ in 0..<12 { strandedVerdicts.append(stranded.observe(axFrame: staleVirtual, cgFrame: staleVirtual)) }
        expect(!strandedVerdicts.contains(.restored) && !strandedVerdicts.contains(where: { if case .clamped = $0 { return true }; return false }),
               "Window still on virtual display cannot be mistaken for restored or clamped")
        // Offscreen saved frame restores on exact match without requiring overlap with mainDisplay.
        let offscreenTarget = CGRect(x: -900, y: -400, width: 700, height: 500)
        var offscreenConv = AgentDisplayRestorePolicy.Convergence(target: offscreenTarget, targetDisplay: mainDisplay, agentDisplay: virtualDisplay)
        expect(offscreenConv.observe(axFrame: offscreenTarget, cgFrame: offscreenTarget) == .restored,
               "Offscreen saved frame still converges immediately on match")
        var ledger = AgentDisplayLedger()
        expect(ledger.cleanupSteps.isEmpty, "Cleanup before creation is idempotent")
        try ledger.created(42)
        expect(ledger.cleanupSteps == [.releaseDisplay], "Created display alone needs release")
        fails("AGENT_DISPLAY_BUSY") { try ledger.created(43) }
        let savedFrame = AgentDisplayLedger.SavedFrame(windowID: 21, displayID: 1, frame: originalFrame)
        try ledger.remember(savedFrame)
        expect(ledger.pending == [savedFrame] && ledger.restorePending, "Frame committed before any AX mutation")
        fails("AGENT_DISPLAY_BUSY") {
            try ledger.remember(savedFrame)
        }
        expect(ledger.pending == [savedFrame], "Repeated/other-window move cannot overwrite original frame")
        expect(ledger.cleanupSteps == [.restore, .releaseDisplay], "Disconnect and failure restore before release")
        ledger.released() // Simulated failed restore: still release the display.
        expect(ledger.restorePending && ledger.pending == [savedFrame] && ledger.cleanupSteps == [.restore], "Failed restoration retains recovery state after release")
        fails("AGENT_DISPLAY_BUSY") { try ledger.created(43) }
        ledger.restored()
        ledger.released()
        expect(ledger.cleanupSteps.isEmpty, "Successful restoration plus repeated destroy is idempotent")
        try ledger.created(43)
        expect(ledger.pending.isEmpty, "Fresh display clears completed bookkeeping")
        try ledger.remember(savedFrame)
        ledger.restored()
        expect(ledger.cleanupSteps == [.releaseDisplay], "Explicit restore prevents duplicate window writes at shutdown")
        var desktop = AgentDesktopState()
        desktop.change(.starting)
        desktop.change(.running)
        expect(desktop.ready, "Desktop is ready only after startup")
        let generation = desktop.generation
        expect(desktop.lock(true) && !desktop.ready, "Lock suspends desktop without losing ownership")
        fails("SCREEN_LOCKED") { try desktop.requireRunning() }
        expect(desktop.ownsDesktop && desktop.generation > generation, "Lock invalidates observations, retaining cleanup")
        _ = desktop.lock(false)
        desktop.stopByPerson()
        desktop.change(.inactive)
        desktop.change(.running)
        fails("STOPPED_BY_PERSON") { try desktop.requireRunning() }
        expect(desktop.phase == .stopped, "A late start or cleanup cannot clear the person latch")
        var consent = AgentDesktopConsent()
        let firstConsent = try consent.begin(window: "pid:birth:window1", now: 100)!
        fails("AGENT_DISPLAY_BUSY") { _ = try consent.begin(window: "window2", now: 101) }
        expect(!consent.decide(token: UUID(), approve: true, now: 102), "Wrong consent token cannot approve")
        expect(!consent.decide(token: firstConsent.token, approve: false, now: 103), "Decline does not approve")
        let declinedAgain = try consent.begin(window: "pid:birth:window1", now: 110)
        expect(declinedAgain == nil, "Declined windows cannot be prompted again")
        let secondConsent = try consent.begin(window: "window2", now: 200)!
        expect(!consent.decide(token: secondConsent.token, approve: true, now: 260), "Deadline wins over late approval")
        expect(consent.reduced["window2"] == "expired", "Expiry remains reduced for this lifetime")
        let thirdConsent = try consent.begin(window: "window3", now: 300)!
        consent.cancel()
        expect(!consent.decide(token: thirdConsent.token, approve: true, now: 301), "EOF/cancel prevents latent approval")
        let fourthConsent = try consent.begin(window: "window4", now: 400)!
        expect(consent.decide(token: fourthConsent.token, approve: true, now: 401), "Timely exact approval succeeds once")
        expect(!consent.decide(token: fourthConsent.token, approve: true, now: 402), "Approval is consumed once")
        consent.returned("window4")
        let returnedAgain = try consent.begin(window: "window4", now: 410)
        expect(returnedAgain == nil, "Manual return cannot be automatically undone")
        for enabled in [false, true] {
            for ordinary in [false, true] {
                let needsCard = AgentDesktopAdmissionPolicy.needsCard(.askMove, allowMoves: enabled, ordinaryWindow: ordinary)
                expect(needsCard == !(enabled && ordinary), "Only an opt-in for an ordinary move can skip the card")
                expect(AgentDesktopAdmissionPolicy.needsCard(.askUse, allowMoves: enabled, ordinaryWindow: ordinary),
                       "Existing-display use by another process still needs approval")
            }
        }
        for window in ["pid:birth:window1", "window2", "window4"] {
            let choice = AgentDesktopAdmissionPolicy.choice(admitted: false, onDisplay: false, sameProcess: true,
                sticky: consent.reduced[window] != nil, explicit: true)
            expect(choice == .reduced, "Declined, expired and returned windows stay reduced before consulting preferences")
        }
        var multi = AgentDisplayLedger()
        try multi.created(44)
        try multi.remember(savedFrame)
        let anotherFrame = AgentDisplayLedger.SavedFrame(windowID: 22, displayID: 2, frame: movedFrame)
        try multi.remember(anotherFrame)
        fails("AGENT_DISPLAY_BUSY") { try multi.remember(savedFrame) }
        expect(multi.pending == [savedFrame, anotherFrame], "Multiple originals survive without substitution")
        multi.restored(22)
        multi.released()
        expect(multi.pending == [savedFrame], "Partial cleanup retains the failed original after display release")
        multi.restored(21)
        expect(multi.cleanupSteps.isEmpty, "Per-window completion is idempotent")
        // A move refusal is local: rollback selects that exact ledger entry only.
        var rollback = AgentDisplayLedger(); try rollback.created(50)
        try rollback.remember(savedFrame); try rollback.remember(anotherFrame)
        expect(rollback.restorations(windowID: 22) == [anotherFrame], "Interrupted second move never restores the first window")
        rollback.restored(22)
        expect(rollback.pending == [savedFrame], "First window stays admitted with its original recovery frame")
        expect(rollback.restorations(windowID: 99).isEmpty, "An interruption before any write restores nothing")
        for interruption in ["AGENT_DISPLAY_PERSON_ACTIVE", "SCREEN_LOCKED"] {
            expect(!AgentDesktopAdmissionPolicy.tearsDownDesktop(interruption), "Input interruptions preserve desktop ownership")
        }
        expect(AgentDesktopAdmissionPolicy.tearsDownDesktop("AGENT_DISPLAY_LAYOUT_CHANGED"), "A real layout failure still cleans up")
        expect(AgentDisplayGeometry.size(screen: CGSize(width: 1728, height: 1117), topInset: 32) == CGSize(width: 1728, height: 1085), "Agent display matches a notched screen's full-screen area")
        expect(AgentDisplayGeometry.size(screen: CGSize(width: 1440, height: 900), topInset: 0) == CGSize(width: 1728, height: 1080), "Agent display keeps a notch-free screen's shape")
        expect(!AgentDesktopAdmissionPolicy.usableWindow(role: "AXWindow", minimized: true, fullScreen: false, onDisplay: false), "Minimized windows reduce without moving")
        expect(!AgentDesktopAdmissionPolicy.usableWindow(role: "AXWindow", minimized: false, fullScreen: true, onDisplay: true), "Full-screen windows reduce without moving")
        expect(!AgentDesktopAdmissionPolicy.usableWindow(role: "AXSheet", minimized: false, fullScreen: false, onDisplay: false), "Focused off-display sheets reduce without moving")
        expect(AgentDesktopAdmissionPolicy.usableWindow(role: "AXSheet", minimized: false, fullScreen: false, onDisplay: true), "Sheets already on display can use process admission without geometry writes")
        let missingReadBounds = try AgentDesktopAdmissionPolicy.readBounds(nil, reduced: true)
        expect(missingReadBounds == .zero, "Unavailable bounds still permit reduced text traversal")
        fails("WINDOW_BOUNDS_UNAVAILABLE") { _ = try AgentDesktopAdmissionPolicy.readBounds(nil, reduced: false) }
        for reason in ["AGENT_DISPLAY_UNSUPPORTED_WINDOW", "AGENT_DISPLAY_AX_BOUNDS_UNAVAILABLE", "AGENT_DISPLAY_WINDOW_ID_UNAVAILABLE", "AGENT_DISPLAY_AMBIGUOUS_WINDOW", "AGENT_DISPLAY_ORIGINAL_DISPLAY_MISSING"] {
            expect(AgentDesktopAdmissionPolicy.reducedReason(OpenCUError(reason, "fixture")) == reason, "Move-only failure becomes a reduced read with its reason")
        }
        expect(AgentDesktopAdmissionPolicy.reducedReason(OpenCUError("ACCESSIBILITY_PERMISSION_REQUIRED", "fixture")) == nil, "Permission failures are not masked as move refusals")
        for explicit in [false, true] {
            expect(AgentDesktopAdmissionPolicy.choice(admitted: false, onDisplay: true, sameProcess: true, sticky: false, explicit: explicit) == .inheritProcess, "Same-process windows already on display need no movement consent, including final reads")
            expect(AgentDesktopAdmissionPolicy.choice(admitted: false, onDisplay: true, sameProcess: false, sticky: false, explicit: explicit) == (explicit ? .askUse : .reduced), "Other-process window uses a card only on an explicit read")
            expect(AgentDesktopAdmissionPolicy.choice(admitted: false, onDisplay: false, sameProcess: true, sticky: false, explicit: explicit) == (explicit ? .askMove : .reduced), "Same process never authorizes a new move implicitly")
            expect(AgentDesktopAdmissionPolicy.choice(admitted: false, onDisplay: true, sameProcess: true, sticky: true, explicit: explicit) == .reduced, "A declined/returned window cannot inherit admission")
        }
        for reason in ["lock", "MCP cancel", "tool stop"] {
            var cancelled = AgentDesktopConsent()
            let request = try cancelled.begin(window: reason, now: 0)!
            cancelled.cancel()
            expect(!cancelled.decide(token: request.token, approve: true, now: 1), "Cancelled approval cannot commit later")
            let next = try cancelled.begin(window: reason, now: 2)
            expect(next != nil && cancelled.reduced.isEmpty, "Lock/cancel/stop are not declines; another explicit read may ask")
        }
        fails("OBSERVATION_REQUIRED") { try AgentDesktopAdmissionPolicy.requireSnapshot(admitted: true, fresh: false) }
        fails("AGENT_DESKTOP_CONSENT_REQUIRED") { try AgentDesktopAdmissionPolicy.requireSnapshot(admitted: false, fresh: true) }
        try AgentDesktopAdmissionPolicy.requireSnapshot(admitted: true, fresh: true)
        expect(!AgentDesktopState.stopError.message.contains("Text-only"), "Desktop stop never promises text reads")
        var observedDesktop = AgentDesktopState(); observedDesktop.change(.running)
        let beforeRead = observedDesktop.generation
        try observedDesktop.requireGeneration(beforeRead)
        observedDesktop.invalidate()
        fails("OBSERVATION_REQUIRED") { try observedDesktop.requireGeneration(beforeRead) }
        var queued = AgentDesktopRequestQueue()
        try queued.enqueue("1"); queued.cancel("1")
        do { try queued.begin("1"); expect(false, "Queued cancellation must precede dispatch") } catch is CancellationError { expect(true, "Early cancellation is retained") }
        queued.cancel("1"); try queued.enqueue("2"); try queued.begin("2")
        for index in 0..<128 { try queued.enqueue("limit-\(index)") }
        fails("INVALID_REQUEST") { try queued.enqueue("overflow") }
        var monitorCursor = 0
        let manyWindows = Array(UInt32(1)...UInt32(100))
        var visited = Set<UInt32>()
        for _ in 0..<100 {
            let batch = AgentDesktopMonitoring.batch(ids: manyWindows, cursor: &monitorCursor, observed: 90)
            expect(batch.count <= 2 && Set(batch).count == batch.count, "Every monitor tick has at most two bounded AX targets")
            visited.formUnion(batch)
        }
        expect(visited.count == 100, "Bounded monitor rotates through every admitted window")
        // The same remote focus works in the foreground and must be refused in
        // the background. A host-PID panel proxy must also be refused; unknown
        // focus in ordinary apps keeps the existing PID-targeted path.
        for frontmost in [false, true] {
            for isFilePanel in [false, true] {
                for owner: pid_t? in [nil, 10, 20] {
                    let code = !frontmost && (isFilePanel || owner == 20) ? "BACKGROUND_REMOTE_FOCUS" : nil
                    let checkDelivery = {
                        try InputController.requireKeyboardDelivery(isFrontmost: frontmost, isFilePanel: isFilePanel,
                                                                    targetPID: 10, focusedPID: owner)
                    }
                    if let code { fails(code, checkDelivery) }
                    else { try checkDelivery(); expect(true, "Keyboard delivery policy") }
                }
            }
        }
        // Observed identifiers, not localized titles or process names. A sheet
        // without a file-panel identifier is still an ordinary local input target.
        for role in [kAXWindowRole, kAXSheetRole] {
            for identifier in ["save-panel", "open-panel"] {
                expect(InputController.isFilePanel(role: role, identifier: identifier), "File-panel proxy recognized without its PID")
            }
            expect(!InputController.isFilePanel(role: role, identifier: "acceptanceWindow"), "Ordinary window/sheet still allows background typing")
            expect(!InputController.isFilePanel(role: role, identifier: nil), "Unknown identifier is not proof of a file panel")
        }
        expect(!InputController.isFilePanel(role: kAXTextFieldRole, identifier: "save-panel"), "Only a window/sheet root identifies a panel")
        expect(!InputController.isFilePanel(role: nil, identifier: "open-panel"), "Missing role is not proof of a file panel")
        // Roles seen in the paired benchmark: Safari selected its save sheet,
        // while Finder selected a desktop scroll area rather than a window.
        expect(axIsWindowRole(kAXSheetRole), "Selected save sheet remains a window root")
        expect(axIsWindowRole(kAXWindowRole), "Document window remains a window root")
        expect(!axIsWindowRole(kAXScrollAreaRole), "Finder desktop is windowless")
        expect(!axIsWindowRole(nil), "Missing role cannot grant window input")
        // Model the live AX attachment graph. Remote service nodes deliberately
        // share neither PID nor window identity with their presenting app.
        struct Node: Equatable { let pid: Int; let id: String }
        let window = Node(pid: 10, id: "document")
        let sibling = Node(pid: 10, id: "other-document")
        let menu = Node(pid: 10, id: "menu")
        let item = Node(pid: 10, id: "new")
        let sheet = Node(pid: 20, id: "remote-sheet")
        let field = Node(pid: 20, id: "filename")
        let unrelated = Node(pid: 30, id: "unrelated-window")
        let otherPanel = Node(pid: 20, id: "same-service-other-panel")
        var edges = ["document": [sheet], "remote-sheet": [field], "menu": [item],
                     "other-document": [otherPanel], "same-service-other-panel": [field]]
        func attached(_ path: [Node], roots: [Node] = []) -> Bool {
            attachedPath(path, to: roots.isEmpty ? [window, menu] : roots, equal: ==,
                         children: { edges[$0.id] ?? [] })
        }
        expect(attached([window, sheet, field]), "Attached remote field accepted")
        expect(attached([menu, item], roots: [menu]), "Windowless menu accepted")
        expect(!attached([sibling, otherPanel, field]), "Same-PID sibling window refused")
        expect(!attached([unrelated, field]), "Unrelated app refused")
        expect(!attached([window, otherPanel, field]), "Same remote service is not proof of attachment")
        expect(!attached([window, field]), "Missing attachment edge refused")
        expect(!attached([]), "Empty path refused")
        edges["document"] = []
        expect(!attached([window, sheet, field]), "Dismissed sheet refused even with live remote descendants")
        edges["document"] = [sheet]
        edges["remote-sheet"] = []
        expect(!attached([window, sheet, field]), "Detached control refused")
        expect(!attached([window, sheet], roots: [menu]), "Old window path refused in windowless state")
        let emoji = try InputController.textRange(in: "a🧑🏽‍💻b", text: "🧑🏽‍💻", prefix: nil, suffix: nil)
        expect(emoji.location == 1 && emoji.length == 7, "UTF-16 emoji range")
        let context = try InputController.textRange(in: "one target; two target", text: "target", prefix: "two ", suffix: nil)
        expect(context.location == 16 && context.length == 6, "Adjacent prefix")
        let suffix = try InputController.textRange(in: "one target; two target", text: "target", prefix: nil, suffix: ";")
        expect(suffix.location == 4 && suffix.length == 6, "Adjacent suffix")
        let cursor = try InputController.textRange(in: "ab", text: "", prefix: "a", suffix: "b")
        expect(cursor.location == 1 && cursor.length == 0, "Context-only cursor")
        let composed = try InputController.textRange(in: "é e\u{301}", text: "e\u{301}", prefix: nil, suffix: nil)
        expect(composed.location == 2 && composed.length == 2, "Literal Unicode match")
        fails("AMBIGUOUS_TEXT") { _ = try InputController.textRange(in: "banana", text: "ana", prefix: nil, suffix: nil) }
        fails("AMBIGUOUS_TEXT") { _ = try InputController.textRange(in: "😀", text: "", prefix: nil, suffix: nil) }
        fails("TEXT_NOT_FOUND") { _ = try InputController.textRange(in: "target", text: "target", prefix: "no", suffix: nil) }
        let shifted = try OpenCUKeyChord.parse("Shift_L+Return")
        expect(shifted.code == 36 && shifted.modifiers.contains { $0.flag == .maskShift }, "Shift+Return")
        let shortcut = try OpenCUKeyChord.parse("Control_L+Alt_R+Delete")
        expect(shortcut.code == 117 && shortcut.modifiers.count == 2, "Control+Alt+Delete")
        let tab = try OpenCUKeyChord.parse("ISO_Left_Tab")
        expect(tab.code == 48 && tab.modifiers.contains { $0.flag == .maskShift }, "Reverse Tab")
        let mods = try OpenCUKeyChord.parse("Control_L+Shift_R")
        expect(mods.code == nil && mods.unicode == nil && mods.modifiers.count == 2, "Modifier-only chord")
        let unicode = try OpenCUKeyChord.parse("U1F600")
        expect(unicode.unicode == "😀", "Unicode keysym")
        let plus = try OpenCUKeyChord.parse("super++")
        expect(plus.code != nil && plus.modifiers.contains { $0.flag == .maskCommand }, "Literal plus chord")
        fails("INVALID_ARGUMENT") { _ = try OpenCUKeyChord.parse("a+b") }
        fails("UNSUPPORTED_KEY") { _ = try OpenCUKeyChord.parse("invented_key") }
        fails("UNSUPPORTED_KEY_CHORD") { _ = try OpenCUKeyChord.parse("super+U1F600") }
        let textValue = try InputController.typedValue("001", current: "old" as CFString, role: kAXTextFieldRole)
        expect((textValue as? String) == "001", "AX strings stay strings")
        let number = try InputController.typedValue("2.5", current: NSNumber(value: 0), role: kAXSliderRole)
        expect((number as? NSNumber)?.doubleValue == 2.5, "AX numeric value")
        let boolean = try InputController.typedValue("false", current: kCFBooleanTrue, role: kAXCheckBoxRole)
        expect(CFGetTypeID(boolean) == CFBooleanGetTypeID() && !(boolean as! NSNumber).boolValue, "AX boolean value")
        let checkbox = try InputController.typedValue("true", current: NSNumber(value: 0), role: kAXCheckBoxRole)
        expect((checkbox as? NSNumber)?.intValue == 1, "AX numeric checkbox")
        for invalid in ["nan", "inf", "-inf", "1e1000"] {
            fails("INVALID_ARGUMENT") { _ = try InputController.typedValue(invalid, current: NSNumber(value: 0), role: kAXSliderRole) }
        }
        fails("INVALID_ARGUMENT") { _ = try InputController.typedValue("true", current: NSNumber(value: 0), role: kAXSliderRole) }
        fails("INVALID_ARGUMENT") { _ = try InputController.typedValue("2", current: kCFBooleanTrue, role: kAXCheckBoxRole) }
        fails("UNSUPPORTED_VALUE_TYPE") { _ = try InputController.typedValue("x", current: [] as CFArray, role: nil) }
        let copy = "Name:拷贝\nTarget:0x0\nSelector:(null)"
        expect(axActionLabel(copy) == "拷贝", "Custom action shows its label")
        expect(axActionLabel("AXPress") == "AXPress", "Standard action name unchanged")
        expect(axResolveAction("拷贝", in: ["AXPress", copy]) == copy, "Label resolves to the custom action")
        expect(axResolveAction(copy, in: ["AXPress", copy]) == copy, "Exact custom action name still accepted")
        expect(axResolveAction("拷贝", in: [copy, "Name:拷贝\nTarget:0x1\nSelector:copy:"]) == nil, "Ambiguous label refused")
        expect(axResolveAction("粘贴", in: [copy]) == nil, "Unknown label refused")
        let markdown = try InputController.markdownRepresentation("# Heading\n\n**Bold** and *italic* and `code`\n\n- one\n- two\n\n[x](https://example.com)")
        expect(markdown.plain == "Heading\nBold and italic and code\n•\tone\n•\ttwo\nx", "Markdown plain text preserves blocks")
        let decoded = try NSAttributedString(data: markdown.rtf, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil)
        expect(decoded.string == markdown.plain, "Markdown RTF text survives decode")
        let boldRange = (decoded.string as NSString).range(of: "Bold")
        let italicRange = (decoded.string as NSString).range(of: "italic")
        expect(boldRange.location != NSNotFound && italicRange.location != NSNotFound, "RTF emphasis text present")
        let boldFont = decoded.attribute(.font, at: boldRange.location, effectiveRange: nil) as! NSFont
        let italicFont = decoded.attribute(.font, at: italicRange.location, effectiveRange: nil) as! NSFont
        expect(NSFontManager.shared.traits(of: boldFont).contains(.boldFontMask), "Markdown RTF bold survives decode")
        expect(NSFontManager.shared.traits(of: italicFont).contains(.italicFontMask), "Markdown RTF italic survives decode")
        expect(String(data: markdown.html, encoding: .utf8)?.contains("https://example.com") == true, "Markdown HTML link")
        print("\(checked) presence, stop policy, agent-display geometry/cleanup, attachment identity, input parsing, UTF-16, AX type, and rich Markdown checks passed; no input, GUI actions or clipboard writes")
    }

    @MainActor static func checkMultiAgentCollaboration() async throws {
        var checked = 0
        func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
            guard condition() else { throw OpenCUError("TEST_FAILED", message) }
            checked += 1
        }

        // 1. Config path expansion & lock path checks.
        let envDefaults = ["HOME": "/tmp/fake-home"]
        try expect(AgentConfig.hubDirectory(environment: envDefaults) == "/tmp/fake-home/.opencu/hub", "Default hub dir")
        try expect(AgentConfig.hubDirectory(environment: ["HOME": "/tmp/fake-home", "OPENCU_HUB_DIR": "~/custom/hub"]) == "/tmp/fake-home/custom/hub", "Tilde hub dir")
        try expect(ProcessLiveness.alive(getpid()), "Current process is alive")
        try expect(!ProcessLiveness.alive(-1), "Negative PID is not alive")

        let shortRoot = URL(fileURLWithPath: "/tmp/ocu-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: shortRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: shortRoot) }

        let hubDir = shortRoot.appendingPathComponent("hub").path
        let hub = AgentHub(hubDirectory: hubDir)
        let clipLock = hub.clipboardLockPath
        let pidLockA = hub.pidLockPath(4321)
        let pidLockB = hub.pidLockPath(8765)

        // 2. AdvisoryFileLock coordination: clipboard serialization, cross-app parallelism & same-app queuing.
        var eventsOrder: [String] = []
        var clipContended = false
        let clipLease1 = try await AdvisoryFileLock.acquire(
            path: clipLock, timeout: 5.0, pollInterval: 0.015,
            errorCode: "CLIPBOARD_BUSY", errorMessage: "busy"
        )
        try expect(AdvisoryFileLock.isContended(path: clipLock), "Held flock is detected as contended")
        eventsOrder.append("clip1-acquired")
        let waiterTask = Task { @MainActor in
            let lease2 = try await AdvisoryFileLock.acquire(
                path: clipLock, timeout: 5.0, pollInterval: 0.015,
                errorCode: "CLIPBOARD_BUSY", errorMessage: "busy",
                onContended: { clipContended = true }
            )
            eventsOrder.append("clip2-acquired")
            lease2.release()
        }
        try await Task.sleep(nanoseconds: 60_000_000)
        try expect(clipContended && eventsOrder == ["clip1-acquired"], "Second paste waits cleanly while first holds clipboard.lock")
        eventsOrder.append("clip1-releasing")
        clipLease1.release()
        try await waiterTask.value
        try expect(eventsOrder == ["clip1-acquired", "clip1-releasing", "clip2-acquired"], "Clipboard critical sections strictly serialized")
        try expect(!AdvisoryFileLock.isContended(path: clipLock), "Released flock is no longer contended")

        let appALease1 = try await AdvisoryFileLock.acquire(
            path: pidLockA, timeout: 10.0, pollInterval: 0.015,
            errorCode: "TARGET_BUSY", errorMessage: "busy"
        )
        var sameAppWaitingFired = false
        var contendedOnMainThread = false
        var checkAllowedOnMainThread = false
        let sameAppTask = Task { @MainActor in
            let lease = try await AdvisoryFileLock.acquire(
                path: pidLockA, timeout: 10.0, pollInterval: 0.015,
                errorCode: "TARGET_BUSY", errorMessage: "busy",
                checkAllowed: { checkAllowedOnMainThread = Thread.isMainThread },
                onContended: {
                    sameAppWaitingFired = true
                    contendedOnMainThread = Thread.isMainThread
                }
            )
            defer { lease.release() }
            return "same-app-done"
        }
        let crossStart = AdvisoryFileLock.monotonicNow
        let appBLease = try await AdvisoryFileLock.acquire(
            path: pidLockB, timeout: 10.0, pollInterval: 0.015,
            errorCode: "TARGET_BUSY", errorMessage: "busy"
        )
        let crossElapsed = AdvisoryFileLock.monotonicNow - crossStart
        appBLease.release()
        try expect(crossElapsed < 0.03, "Different target PID lock acquires immediately in parallel")
        try await Task.sleep(nanoseconds: 50_000_000)
        try expect(sameAppWaitingFired && contendedOnMainThread && checkAllowedOnMainThread, "Contended hooks run strictly on MainActor")
        appALease1.release()
        let sameResult = try await sameAppTask.value
        try expect(sameResult == "same-app-done", "Contended same-PID turn completes once holder releases")

        try expect(WorkerJob.decodeWaitStatus(0) == (0, nil), "Clean exit(0) decodes to 0")
        try expect(WorkerJob.decodeWaitStatus(42 << 8) == (42, nil), "exit(42) decodes to 42")
        try expect(WorkerJob.decodeWaitStatus(SIGTRAP) == (128 + SIGTRAP, SIGTRAP), "SIGTRAP crash decodes to 133 with signal 5")
        try expect(WorkerJob.decodeWaitStatus(SIGSEGV) == (128 + SIGSEGV, SIGSEGV), "SIGSEGV crash decodes to 139 with signal 11")

        let heldForever = try await AdvisoryFileLock.acquire(
            path: pidLockA, timeout: 1.0, pollInterval: 0.01,
            errorCode: "TARGET_BUSY", errorMessage: "busy"
        )
        defer { heldForever.release() }
        do {
            _ = try await AdvisoryFileLock.acquire(
                path: pidLockA, timeout: 0.06, pollInterval: 0.015,
                errorCode: "TARGET_BUSY", errorMessage: "Target still busy"
            )
            throw OpenCUError("TEST_FAILED", "Expected TARGET_BUSY timeout")
        } catch let error as OpenCUError {
            try expect(error.code == "TARGET_BUSY", "Lock timeout surfaces exact OpenCUError code")
        }

        // Smooth drag curve monotonicity check.
        try expect(abs(InputController.smoothDragProgress(0.0) - 0.0) < 1e-9, "Smooth drag starts at 0")
        try expect(abs(InputController.smoothDragProgress(0.5) - 0.5) < 1e-9, "Smooth drag hits 0.5 at midpoint")
        try expect(abs(InputController.smoothDragProgress(1.0) - 1.0) < 1e-9, "Smooth drag ends at 1.0")
        var prevDragP = 0.0
        for step in 1...60 {
            let curDragP = InputController.smoothDragProgress(Double(step) / 60.0)
            try expect(curDragP > prevDragP, "Smooth drag curve is strictly monotonic at step \(step)")
            prevDragP = curDragP
        }

        // 3. Real 4-concurrent-worker `launchd` startup test.
        let repoRoot = URL(fileURLWithPath: CommandLine.arguments[1]).deletingLastPathComponent().deletingLastPathComponent()
        let builtEngine = repoRoot.appendingPathComponent(".build/OpenCU.app/Contents/MacOS/opencu-engine")
        if FileManager.default.isExecutableFile(atPath: builtEngine.path) {
            let launchHub = shortRoot.appendingPathComponent("parallel-hub").path
            struct WorkerResult: Sendable {
                let index: Int
                let status: Int32
                let stdout: String
                let stderr: String
            }
            let results = await withTaskGroup(of: WorkerResult.self) { group -> [WorkerResult] in
                for index in 0..<4 {
                    group.addTask {
                        let proc = Process()
                        proc.executableURL = builtEngine
                        proc.arguments = ["serve"]
                        var env = ProcessInfo.processInfo.environment
                        env["OPENCU_HUB_DIR"] = launchHub
                        proc.environment = env
                        let stdinPipe = Pipe(), stdoutPipe = Pipe(), stderrPipe = Pipe()
                        proc.standardInput = stdinPipe
                        proc.standardOutput = stdoutPipe
                        proc.standardError = stderrPipe
                        do {
                            try proc.run()
                            let req = "{\"id\":1,\"method\":\"doctor\",\"params\":{}}\n"
                            stdinPipe.fileHandleForWriting.write(Data(req.utf8))
                            try? stdinPipe.fileHandleForWriting.close()
                            let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                            let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                            proc.waitUntilExit()
                            return WorkerResult(
                                index: index,
                                status: proc.terminationStatus,
                                stdout: String(decoding: outData, as: UTF8.self),
                                stderr: String(decoding: errData, as: UTF8.self)
                            )
                        } catch {
                            return WorkerResult(index: index, status: -1, stdout: "", stderr: "\(error)")
                        }
                    }
                }
                var collected: [WorkerResult] = []
                for await item in group { collected.append(item) }
                return collected.sorted { $0.index < $1.index }
            }
            var workerPIDs = Set<Int>()
            for res in results {
                let index = res.index
                try expect(res.status == 0, "Parallel worker \(index) exited cleanly (status=\(res.status), stderr=\(res.stderr))")
                let firstLine = res.stdout.split(separator: "\n").first.map(String.init) ?? ""
                let parsed = try JSONSerialization.jsonObject(with: Data(firstLine.utf8)) as? [String: Any]
                let doctor = parsed?["result"] as? [String: Any]
                try expect(doctor?["launchedBy"] as? String == "launchd", "Parallel worker \(index) launched via launchd")
                if let wpid = doctor?["workerPID"] as? Int, wpid > 0 {
                    workerPIDs.insert(wpid)
                }
            }
            try expect(workerPIDs.count == 4, "4 concurrent workers received 4 distinct launchd worker PIDs without race")
        }

        // 4. Async OpaqueFocusStealLatch.guardOpaqueTarget verification (zero GUI/OS side effects).
        do {
            var currentFront: pid_t = 7001
            var restored: [pid_t] = []
            var localTrips = 0
            var globalTrips = 0
            let latch = OpaqueFocusStealLatch(
                observeWorkspace: false,
                frontmostProvider: { (currentFront, currentFront == 7001 ? "com.example.front" : "com.example.opaque") },
                humanInputAgeProvider: { 10.0 },
                nowProvider: { 50.0 },
                restoreFrontmostApp: { pid in restored.append(pid); currentFront = pid; return true }
            )
            latch.onTrip = { globalTrips += 1 }

            var ranSafe = 0
            let val = try await latch.guardOpaqueTarget(
                targetPID: 7002, isOpaque: true, isFrontmost: false, settleNanoseconds: 5_000_000,
                onTrip: { localTrips += 1 }
            ) {
                ranSafe += 1
                return "ok"
            }
            try expect(val == "ok" && ranSafe == 1 && !latch.isLatched(pid: 7002) && restored.isEmpty && localTrips == 0,
                       "Safe opaque background action succeeds without latching or restoring")

            var ranSteal = 0
            do {
                _ = try await latch.guardOpaqueTarget(
                    targetPID: 7003, isOpaque: true, isFrontmost: false, settleNanoseconds: 5_000_000,
                    onTrip: { localTrips += 1 }
                ) {
                    ranSteal += 1
                    currentFront = 7003
                    latch.handleActivation(pid: 7003, bundleID: "com.example.opaque")
                    return "should-not-succeed"
                }
                throw OpenCUError("TEST_FAILED", "Expected OPAQUE_FOCUS_STOLE on stealing target")
            } catch let err as OpenCUError {
                try expect(err.code == "OPAQUE_FOCUS_STOLE", "Stealing target throws OPAQUE_FOCUS_STOLE")
            }
            try expect(ranSteal == 1 && latch.isLatched(pid: 7003) && restored == [7001] && currentFront == 7001
                       && latch.restoredCount == 1 && localTrips >= 1 && globalTrips >= 1,
                       "Stealing target trips latch once and restores prior frontmost app")

            var ranAfterLatch = 0
            do {
                _ = try await latch.guardOpaqueTarget(
                    targetPID: 7003, isOpaque: true, isFrontmost: false, settleNanoseconds: 5_000_000,
                    onTrip: { localTrips += 1 }
                ) {
                    ranAfterLatch += 1
                    return "blocked"
                }
                throw OpenCUError("TEST_FAILED", "Expected second action to be blocked by session latch")
            } catch let err as OpenCUError {
                try expect(err.code == "OPAQUE_FOCUS_STOLE", "Latched PID blocks second call with OPAQUE_FOCUS_STOLE")
            }
            try expect(ranAfterLatch == 0, "Latched PID never executes operation closure on subsequent calls")
        }

        print("\(checked) multi-agent flock concurrency, OpaqueFocusStealLatch, and launchd worker checks passed")
    }

    @MainActor static func checkFastPathAndAdaptiveScreenshots() async throws {
        var checked = 0
        func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
            guard condition() else { throw OpenCUError("TEST_FAILED", message) }
            checked += 1
        }
        func fails(_ code: String, _ body: () throws -> Void) throws {
            do { try body(); try expect(false, "Expected \(code)") }
            catch let error as OpenCUError { try expect(error.code == code, "\(error.code) != \(code)") }
        }

        // 1. AXWebArea polling: early exit vs timeout vs BFS pruning.
        var clock: TimeInterval = 100.0
        var sleeps = 0
        let immediate = try await WebAccessibilityPoll.waitForWebArea(
            timeout: 1.0, interval: 0.025,
            now: { clock },
            sleep: { _ in sleeps += 1; throw OpenCUError("TEST_FAILED", "Must not sleep on immediate AXWebArea") },
            probe: { true }
        )
        try expect(immediate.ready && immediate.checks == 1 && immediate.elapsedMs == 0 && sleeps == 0,
                   "Immediate AXWebArea exits with 0 ms sleep")

        clock = 0
        var attempts = 0
        var sleepIntervals: [TimeInterval] = []
        let early = try await WebAccessibilityPoll.waitForWebArea(
            timeout: 1.0, interval: 0.025,
            now: { clock },
            sleep: { dt in sleepIntervals.append(dt); clock += dt },
            probe: { attempts += 1; return attempts == 3 }
        )
        try expect(early.ready && early.checks == 3 && abs(early.elapsedMs - 50) < 0.01 && sleepIntervals == [0.025, 0.025],
                   "AXWebArea early-exits at 50 ms on check 3 instead of sleeping 700 ms")

        clock = 0
        var timeoutChecks = 0
        let timedOut = try await WebAccessibilityPoll.waitForWebArea(
            timeout: 1.0, interval: 0.025,
            now: { clock },
            sleep: { dt in clock += dt },
            probe: { timeoutChecks += 1; return false }
        )
        try expect(!timedOut.ready && timedOut.checks == timeoutChecks && timedOut.checks == 41 && abs(timedOut.elapsedMs - 1000) < 0.01,
                   "Missing AXWebArea exits cleanly at 1000 ms timeout")

        let roles: [Int: String] = [
            1: "AXWindow", 2: "AXToolbar", 3: "AXGroup", 4: "AXButton",
            5: "AXScrollArea", 6: "AXWebArea", 7: "AXWebArea",
        ]
        let treeEdges: [Int: [Int]] = [1: [2, 3], 2: [4], 3: [5], 4: [7], 5: [6]]
        var visitedRoles: [Int] = []
        let foundWeb = WebAccessibilityPoll.hasWebArea(
            root: 1,
            role: { id in visitedRoles.append(id); return roles[id] },
            children: { id, limit in Array((treeEdges[id] ?? []).prefix(limit)) }
        )
        try expect(foundWeb && !visitedRoles.contains(4) && !visitedRoles.contains(7),
                   "BFS finds AXWebArea while pruning AXToolbar/leaf subtrees")
        let noWebTree: [Int: [Int]] = [1: [2], 2: [4], 4: [7]]
        let prunedOnly = WebAccessibilityPoll.hasWebArea(
            root: 1,
            role: { roles[$0] },
            children: { id, limit in Array((noWebTree[id] ?? []).prefix(limit)) }
        )
        try expect(!prunedOnly, "Counterexample: AXToolbar leaf children are not descended")

        // 2. ScreenshotGeometry & 0 px coordinate drift across 2x PNG, 1x JPEG, <=1280px JPEG, and ROI crops.
        let retinaBounds = CGRect(x: -800, y: -300, width: 1107, height: 806)
        let plan2xPng = try ScreenshotGeometry.plan(bounds: retinaBounds, scale: 2.0, options: CaptureOptions(lossless: true))
        try expect(plan2xPng.outputWidth == 2214 && plan2xPng.outputHeight == 1612 && plan2xPng.cropRect == nil && plan2xPng.screenshotBounds == retinaBounds,
                   "lossless: true preserves full 2x Retina 2214x1612 resolution")

        let plan1xJpeg = try ScreenshotGeometry.plan(bounds: retinaBounds, scale: 2.0, options: CaptureOptions(lossless: false))
        try expect(plan1xJpeg.outputWidth == 1107 && plan1xJpeg.outputHeight == 806 && plan1xJpeg.cropRect == nil && plan1xJpeg.screenshotBounds == retinaBounds,
                   "Default capture uses 1x logical resolution when long edge <= 1280")

        let largeBounds = CGRect(x: 120, y: 40, width: 1728, height: 1080)
        let planCapped = try ScreenshotGeometry.plan(bounds: largeBounds, scale: 2.0, options: CaptureOptions(lossless: false))
        try expect(planCapped.outputWidth == 1280 && planCapped.outputHeight == 800 && planCapped.screenshotBounds == largeBounds,
                   "Windows wider than 1280 pt cap long edge to 1280 px while preserving aspect ratio")

        let tallBounds = CGRect(x: 0, y: 0, width: 700, height: 1600)
        let planTall = try ScreenshotGeometry.plan(bounds: tallBounds, scale: 2.0, options: CaptureOptions(lossless: false))
        try expect(planTall.outputWidth == 560 && planTall.outputHeight == 1280, "Portrait windows cap height to 1280 px")

        func verifyZeroDrift(bounds: CGRect, target: CGPoint, plan: ScreenshotGeometry.CapturePlan, label: String) throws {
            let px = (target.x - plan.screenshotBounds.minX) * CGFloat(plan.outputWidth) / plan.screenshotBounds.width
            let py = (target.y - plan.screenshotBounds.minY) * CGFloat(plan.outputHeight) / plan.screenshotBounds.height
            try expect(px >= 0 && px < CGFloat(plan.outputWidth) && py >= 0 && py < CGFloat(plan.outputHeight),
                       "\(label): target lies inside planned image")
            let mapped = ScreenGeometry.screenPoint(
                pixel: CGPoint(x: px, y: py),
                pixels: CGSize(width: plan.outputWidth, height: plan.outputHeight),
                bounds: plan.screenshotBounds
            )
            let drift = hypot(mapped.x - target.x, mapped.y - target.y)
            try expect(drift < 1e-9, "\(label): coordinate drift \(drift) pt exceeds 0")
        }

        let targetRetina = CGPoint(x: retinaBounds.minX + 412.5, y: retinaBounds.minY + 318.25)
        try verifyZeroDrift(bounds: retinaBounds, target: targetRetina, plan: plan2xPng, label: "2x PNG")
        try verifyZeroDrift(bounds: retinaBounds, target: targetRetina, plan: plan1xJpeg, label: "1x JPEG")

        let normRegion = ScreenshotRegion(x: 0.1, y: 0.1, width: 0.5, height: 0.5)
        let planNormJpeg = try ScreenshotGeometry.plan(bounds: retinaBounds, scale: 2.0, options: CaptureOptions(lossless: false, region: normRegion))
        let planNormPng = try ScreenshotGeometry.plan(bounds: retinaBounds, scale: 2.0, options: CaptureOptions(lossless: true, region: normRegion))
        try expect(planNormJpeg.outputWidth <= 1280 && planNormJpeg.outputHeight <= 1280 && planNormJpeg.cropRect != nil,
                   "Normalized ROI crops cleanly at 1x")
        try expect(planNormPng.outputWidth == 1107 && planNormPng.outputHeight == 806 && planNormPng.cropRect != nil,
                   "Normalized lossless ROI crops at full 2x Retina")
        try verifyZeroDrift(bounds: retinaBounds, target: targetRetina, plan: planNormJpeg, label: "Normalized ROI 1x JPEG")
        try verifyZeroDrift(bounds: retinaBounds, target: targetRetina, plan: planNormPng, label: "Normalized ROI 2x PNG")

        let pxRegion = ScreenshotRegion(x: 200, y: 150, width: 400, height: 300)
        let planPxJpeg = try ScreenshotGeometry.plan(bounds: retinaBounds, scale: 2.0, options: CaptureOptions(lossless: false, region: pxRegion))
        try expect(planPxJpeg.outputWidth == 400 && planPxJpeg.outputHeight == 300, "Pixel ROI preserves 1x dimensions")
        try verifyZeroDrift(bounds: retinaBounds, target: targetRetina, plan: planPxJpeg, label: "Pixel ROI 1x JPEG")

        let targetLarge = CGPoint(x: largeBounds.minX + 900, y: largeBounds.minY + 520)
        try verifyZeroDrift(bounds: largeBounds, target: targetLarge, plan: planCapped, label: "Capped <=1280px JPEG")
        let hugeBounds = CGRect(x: 0, y: 0, width: 3000, height: 2000)
        let hugeRegion = ScreenshotRegion(x: 0.0, y: 0.0, width: 0.8, height: 0.8)
        let planHugeRoi = try ScreenshotGeometry.plan(bounds: hugeBounds, scale: 2.0, options: CaptureOptions(lossless: false, region: hugeRegion))
        try expect(max(planHugeRoi.outputWidth, planHugeRoi.outputHeight) <= 1280, "Large ROI long edge stays <= 1280 px")
        try verifyZeroDrift(bounds: hugeBounds, target: CGPoint(x: 1234, y: 789), plan: planHugeRoi, label: "Huge ROI <=1280px JPEG")

        for badArgs: Arguments in [
            ["lossless": "yes"],
            ["lossless": 1],
            ["region": "0,0,10,10"],
            ["region": ["x": -1, "y": 0, "width": 10, "height": 10]],
            ["region": ["x": 0, "y": 0, "width": 0, "height": 10]],
            ["region": ["x": 0, "y": 0, "width": 10, "height": 10, "extra": 1]],
        ] {
            try fails("INVALID_ARGUMENT") { _ = try CaptureOptions.parse(badArgs) }
        }
        for badRegion in [
            ScreenshotRegion(x: 0.6, y: 0.1, width: 0.5, height: 0.5),
            ScreenshotRegion(x: 900, y: 0, width: 300, height: 100),
        ] {
            try fails("INVALID_ARGUMENT") {
                _ = try ScreenshotGeometry.plan(bounds: retinaBounds, scale: 2.0, options: CaptureOptions(region: badRegion))
            }
        }

        // 3. Offscreen CGContext crop orientation & ImageIO PNG/JPEG encode check.
        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let ctx = CGContext(data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: bitmapInfo)!
        ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1); ctx.fill(CGRect(x: 0, y: 50, width: 100, height: 50))
        ctx.setFillColor(red: 0, green: 1, blue: 0, alpha: 1); ctx.fill(CGRect(x: 100, y: 50, width: 100, height: 50))
        ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: 100, height: 50))
        ctx.setFillColor(red: 1, green: 1, blue: 0, alpha: 1); ctx.fill(CGRect(x: 100, y: 0, width: 100, height: 50))
        let quadImg = ctx.makeImage()!
        let brPlan = try ScreenshotGeometry.plan(bounds: CGRect(x: 0, y: 0, width: 200, height: 100), scale: 1.0,
                                                 options: CaptureOptions(lossless: false, region: ScreenshotRegion(x: 0.5, y: 0.5, width: 0.5, height: 0.5)))
        let brCropped = try ScreenshotEncoder.cropIfNeeded(quadImg, plan: brPlan)
        var pxRGBA = [UInt8](repeating: 0, count: 4)
        let probeCtx = CGContext(data: &pxRGBA, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        probeCtx.draw(brCropped, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        try expect(pxRGBA[0] > 240 && pxRGBA[1] > 240 && pxRGBA[2] < 15,
                   "Bottom-right normalized ROI (0.5, 0.5) crops top-left-origin yellow quadrant (got \(pxRGBA))")
        let jpegOut = try ScreenshotEncoder.encode(brCropped, lossless: false)
        try expect(jpegOut.mimeType == "image/jpeg" && jpegOut.width == 100 && jpegOut.height == 50
                   && jpegOut.data.prefix(2) == Data([0xFF, 0xD8]) && jpegOut.data.suffix(2) == Data([0xFF, 0xD9]),
                   "Default encoder emits valid JPEG framing")
        let pngOut = try ScreenshotEncoder.encode(brCropped, lossless: true)
        try expect(pngOut.mimeType == "image/png" && pngOut.width == 100 && pngOut.height == 50
                   && pngOut.data.prefix(8) == Data([137, 80, 78, 71, 13, 10, 26, 10]),
                   "lossless: true encoder emits valid PNG framing")

        print("\(checked) AXWebArea polling, adaptive 1x/<=1280px/ROI zero-drift geometry, and offscreen JPEG/PNG encoding checks passed")
    }

    @MainActor static func checkVisionOCRClipboardFocusLatchAndSharing() async throws {
        var checked = 0
        func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
            guard condition() else { throw OpenCUError("TEST_FAILED", message) }
            checked += 1
        }
        func fails(_ code: String, _ body: () throws -> Void) throws {
            do { try body(); try expect(false, "Expected \(code)") }
            catch let error as OpenCUError { try expect(error.code == code, "\(error.code) != \(code)") }
        }

        // 1. Vision OCR pure geometry, canonical sort, jitter-stable signatures, diffs, and fail-closed targeting.
        let roi = CGRect(x: 100, y: 50, width: 400, height: 200)
        // Vision bottom-left (0.25, 0.25, 0.5, 0.25) -> top-left norm y = 1 - 0.25 - 0.25 = 0.50 -> y = 50 + 100 = 150
        let localRect = VisionOCR.windowLocalRect(visionBox: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.25), in: roi)
        try expect(abs(localRect.minX - 200) < 0.01 && abs(localRect.minY - 150) < 0.01
                   && abs(localRect.width - 200) < 0.01 && abs(localRect.height - 50) < 0.01,
                   "Vision bottom-left normalized box maps cleanly into top-left window-local points")

        let l1 = OCRLine(text: "林小夏", confidence: 0.99, bounds: CGRect(x: 40, y: 60, width: 80, height: 20))
        let l2 = OCRLine(text: "发送", confidence: 0.98, bounds: CGRect(x: 760, y: 600, width: 56, height: 28))
        let l1Jitter = OCRLine(text: "林小夏", confidence: 0.97, bounds: CGRect(x: 41, y: 61, width: 80, height: 20))
        let sig1 = VisionOCR.computeSignature(lines: [l2, l1])
        let sig2 = VisionOCR.computeSignature(lines: [l1Jitter, l2])
        let sig3 = VisionOCR.computeSignature(lines: [l1, OCRLine(text: "新消息", confidence: 0.95, bounds: CGRect(x: 280, y: 200, width: 90, height: 20)), l2])
        try expect(sig1.hasPrefix("ocr1:") && sig1 == sig2 && sig1 != sig3,
                   "OCR signature is order/jitter stable and changes when text changes")

        let ocrRes = OCRResult(lines: [l1, l2], signature: sig1, elapsedMs: 12, source: "hot_frame", regionPoints: nil)
        let unchangedPayload = VisionOCR.formatPayload(result: ocrRes, sinceSignature: sig1, previousLines: [l1, l2])
        try expect(unchangedPayload.json["changed"] as? Bool == false
                   && unchangedPayload.json["lines"] == nil
                   && unchangedPayload.json["ocrSignature"] as? String == sig1
                   && unchangedPayload.summaryText.contains("OCR unchanged"),
                   "Matching ocrSinceSignature returns compact payload with zero redundant lines")

        let updatedRes = OCRResult(lines: [l1, OCRLine(text: "新消息", confidence: 0.95, bounds: CGRect(x: 280, y: 200, width: 90, height: 20)), l2],
                                   signature: sig3, elapsedMs: 14, source: "hot_frame", regionPoints: nil)
        let diffPayload = VisionOCR.formatPayload(result: updatedRes, sinceSignature: sig1, previousLines: [l1, l2])
        try expect(diffPayload.json["changed"] as? Bool == true
                   && (diffPayload.json["added"] as? [String]) == ["新消息"]
                   && (diffPayload.json["lines"] as? [Arguments])?.count == 3,
                   "Changed OCR signature emits structured lines plus added/removed diff")

        // Fail-closed OCRTarget matching: unique match succeeds, missing -> OCR_NOT_FOUND, duplicate -> OCR_AMBIGUOUS (never clicks first!)
        let winSize = CGSize(width: 860, height: 652)
        let uniqueMatch = try VisionOCR.matchTarget(try OCRTarget(text: "发送", match: .exact), in: [l1, l2], windowSize: winSize)
        try expect(uniqueMatch == l2, "Unique exact OCRTarget matches expected button")
        try fails("OCR_NOT_FOUND") {
            _ = try VisionOCR.matchTarget(try OCRTarget(text: "不存在按钮"), in: [l1, l2], windowSize: winSize)
        }
        let dupLines = [
            OCRLine(text: "林小夏", confidence: 0.99, bounds: CGRect(x: 40, y: 120, width: 70, height: 22)),
            OCRLine(text: "林小夏", confidence: 0.99, bounds: CGRect(x: 260, y: 40, width: 70, height: 22)),
        ]
        do {
            _ = try VisionOCR.matchTarget(try OCRTarget(text: "林小夏"), in: dupLines, windowSize: winSize)
            try expect(false, "Ambiguous OCR target must throw OCR_AMBIGUOUS")
        } catch let err as OpenCUError {
            try expect(err.code == "OCR_AMBIGUOUS"
                       && (err.details?["candidates"] as? [Arguments])?.count == 2,
                       "Ambiguous OCRTarget fails closed with OCR_AMBIGUOUS listing both candidates")
        }
        // Region disambiguates the two "林小夏" matches cleanly!
        let disambiguated = try VisionOCR.matchTarget(
            try OCRTarget(text: "林小夏", match: .exact, region: ScreenshotRegion(x: 0, y: 80, width: 200, height: 200)),
            in: dupLines,
            windowSize: winSize
        )
        try expect(disambiguated == dupLines[0], "Region disambiguates multiple identical OCR lines cleanly")

        // Real offscreen Apple Vision VNRecognizeTextRequest (Chinese + English) without any GUI window!
        do {
            let width = 640, height = 320
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            )!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSColor.white.setFill()
            NSRect(x: 0, y: 0, width: width, height: height).fill()
            let titleFont = NSFont.systemFont(ofSize: 28, weight: .semibold)
            let attrs: [NSAttributedString.Key: Any] = [.font: titleFont, .foregroundColor: NSColor.black]
            // AppKit NSBitmapImageRep origin is bottom-left: y=240 is near top (~y=50 top-left), y=40 is near bottom (~y=250 top-left)
            NSAttributedString(string: "林小夏", attributes: attrs).draw(at: NSPoint(x: 40, y: 240))
            NSAttributedString(string: "OpenCU 2026", attributes: attrs).draw(at: NSPoint(x: 40, y: 140))
            NSAttributedString(string: "发送", attributes: attrs).draw(at: NSPoint(x: 500, y: 40))
            NSGraphicsContext.restoreGraphicsState()
            let testImage = rep.cgImage!
            let recognized = try await VisionOCR.recognize(
                image: testImage,
                windowSize: CGSize(width: width, height: height),
                source: "offscreen_test"
            )
            try expect(recognized.lines.contains(where: { $0.text.contains("林小夏") }),
                       "Apple Vision recognizes zh-Hans Chinese text offscreen (saw: \(recognized.lines.map(\.text)))")
            try expect(recognized.lines.contains(where: { $0.text.contains("OpenCU") }),
                       "Apple Vision recognizes en-US English text offscreen")
            let sendHit = try VisionOCR.matchTarget(try OCRTarget(text: "发送", match: .exact), in: recognized.lines, windowSize: CGSize(width: width, height: height))
            try expect(sendHit.center.x > 480 && sendHit.center.y > 220,
                       "Recognized '发送' maps to bottom-right top-left coords (\(sendHit.center))")
        }

        // 2. Full-UTI atomic ClipboardTransaction tests on isolated NSPasteboard.withUniqueName() (never touches general pasteboard!)
        do {
            func tempStringItem(_ text: String) -> [NSPasteboardItem] {
                let item = NSPasteboardItem()
                item.setString(text, forType: .string)
                return [item]
            }

            // (a) Plain text CJK lossless backup & restore
            let pbText = NSPasteboard.withUniqueName()
            defer { pbText.releaseGlobally() }
            pbText.clearContents()
            let origText = "原始中文剪贴板\n第二行 🚀"
            pbText.setString(origText, forType: .string)
            let snap1 = try ClipboardTransaction.capture(from: pbText)
            let cc1 = try ClipboardTransaction.writeTemporary(tempStringItem("临时粘贴内容"), to: pbText)
            try expect(pbText.string(forType: .string) == "临时粘贴内容", "Temporary paste content written cleanly")
            try expect(ClipboardTransaction.restoreIfUnchanged(snap1, ownedChangeCount: cc1, to: pbText),
                       "Unchanged changeCount restores original plain-text clipboard")
            try expect(pbText.string(forType: .string) == origText, "Original CJK plain text restored bit-for-bit")

            // (b) Multi-UTI (binary PNG + RTF + HTML + custom binary UTI) + multi-item lossless backup & restore
            let pbRich = NSPasteboard.withUniqueName()
            defer { pbRich.releaseGlobally() }
            pbRich.clearContents()
            let customType = NSPasteboard.PasteboardType("dev.opencu.test.binary")
            let pngBytes = Data([137, 80, 78, 71, 13, 10, 26, 10, 0xDE, 0xAD, 0xBE, 0xEF, 1, 2, 3, 4])
            let rtfBytes = Data("{\\rtf1\\ansi Hello \\b OpenCU\\b0}".utf8)
            let htmlBytes = Data("<p>Hello <b>OpenCU</b></p>".utf8)
            let customBytes = Data([0x00, 0x01, 0xFF, 0x7F, 0x42, 0x99])
            let item1 = NSPasteboardItem()
            item1.setData(pngBytes, forType: .png)
            item1.setData(rtfBytes, forType: .rtf)
            item1.setData(htmlBytes, forType: .html)
            item1.setData(customBytes, forType: customType)
            item1.setString("Fallback text", forType: .string)
            let item2 = NSPasteboardItem()
            item2.setString("Second pasteboard item", forType: .string)
            pbRich.writeObjects([item1, item2])
            let snap2 = try ClipboardTransaction.capture(from: pbRich)
            let cc2 = try ClipboardTransaction.writeTemporary(tempStringItem("Temp paste payload"), to: pbRich)
            try expect(pbRich.data(forType: .png) == nil, "Temp write replaced rich pasteboard during paste")
            try expect(ClipboardTransaction.restoreIfUnchanged(snap2, ownedChangeCount: cc2, to: pbRich),
                       "Rich multi-UTI multi-item pasteboard restored when changeCount unchanged")
            let restoredItems = pbRich.pasteboardItems ?? []
            try expect(restoredItems.count == 2, "Restored exact multi-item count (\(restoredItems.count))")
            try expect(restoredItems[0].data(forType: .png) == pngBytes, "Restored binary PNG UTI bit-for-bit")
            try expect(restoredItems[0].data(forType: .rtf) == rtfBytes, "Restored RTF UTI bit-for-bit")
            try expect(restoredItems[0].data(forType: .html) == htmlBytes, "Restored HTML UTI bit-for-bit")
            try expect(restoredItems[0].data(forType: customType) == customBytes, "Restored custom binary UTI bit-for-bit")
            try expect(restoredItems[0].string(forType: .string) == "Fallback text"
                       && restoredItems[1].string(forType: .string) == "Second pasteboard item",
                       "Restored text UTIs across both items")

            // (c) Concurrent modification (changeCount advanced) preserves user's new content without overwriting
            let pbConcurrent = NSPasteboard.withUniqueName()
            defer { pbConcurrent.releaseGlobally() }
            pbConcurrent.clearContents()
            pbConcurrent.setString("Before paste", forType: .string)
            let snap3 = try ClipboardTransaction.capture(from: pbConcurrent)
            let cc3 = try ClipboardTransaction.writeTemporary(tempStringItem("Agent pasted"), to: pbConcurrent)
            // Simulate user copying something else while paste settles
            pbConcurrent.clearContents()
            pbConcurrent.setString("User newly copied secret", forType: .string)
            try expect(!ClipboardTransaction.restoreIfUnchanged(snap3, ownedChangeCount: cc3, to: pbConcurrent),
                       "Concurrent clipboard edit skips restore (returns false)")
            try expect(pbConcurrent.string(forType: .string) == "User newly copied secret",
                       "User's concurrent clipboard content is preserved untouched")

            // (d) Empty clipboard stays empty after restore
            let pbEmpty = NSPasteboard.withUniqueName()
            defer { pbEmpty.releaseGlobally() }
            pbEmpty.clearContents()
            let snap4 = try ClipboardTransaction.capture(from: pbEmpty)
            let cc4 = try ClipboardTransaction.writeTemporary(tempStringItem("Temp"), to: pbEmpty)
            try expect(ClipboardTransaction.restoreIfUnchanged(snap4, ownedChangeCount: cc4, to: pbEmpty)
                       && (pbEmpty.pasteboardItems ?? []).isEmpty,
                       "Empty clipboard is cleanly cleared back to empty on restore")
        }

        // 3. OpaqueFocusStealLatch: granular triggeringAction diagnostics + clean resetSession()
        do {
            var currentFront: pid_t = 9001
            let latch = OpaqueFocusStealLatch(
                observeWorkspace: false,
                frontmostProvider: { (currentFront, currentFront == 9001 ? "com.example.user" : "com.example.chat") },
                humanInputAgeProvider: { 10.0 },
                restoreFrontmostApp: { pid in currentFront = pid; return true }
            )
            do {
                _ = try await latch.guardOpaqueTarget(
                    targetPID: 9002, isOpaque: true, isFrontmost: false,
                    actionDescription: "press_key(Return)",
                    settleNanoseconds: 5_000_000,
                    onTrip: {}
                ) {
                    currentFront = 9002
                    latch.handleActivation(pid: 9002, bundleID: "com.example.chat")
                    return "blocked"
                }
                try expect(false, "Expected OPAQUE_FOCUS_STOLE with triggeringAction")
            } catch let err as OpenCUError {
                try expect(err.code == "OPAQUE_FOCUS_STOLE"
                           && err.message.contains("press_key(Return)")
                           && err.details?["triggeringAction"] as? String == "press_key(Return)"
                           && (err.details?["guidance"] as? String)?.contains("agent_desktop") == true,
                           "OPAQUE_FOCUS_STOLE reports exact triggeringAction and actionable guidance")
            }
            try expect(latch.latchRecord(pid: 9002)?.triggeringAction == "press_key(Return)",
                       "Latch retains structured OpaqueFocusStealRecord for status/observation")
            latch.cancelWatching()
            try expect(latch.isLatched(pid: 9002), "cancelWatching preserves safety latch mid-session")
            latch.resetSession()
            try expect(!latch.isLatched(pid: 9002) && latch.latchRecord(pid: 9002) == nil && latch.allLatchRecords.isEmpty,
                       "resetSession cleanly resets latch and records for next virtual-display session")
        }

        // 4. WindowSharingPolicy: explicit NSWindowSharingNone (kCGWindowSharingState == 0) diagnosis
        do {
            try expect(WindowSharingPolicy.isCaptureProtected(0)
                       && !WindowSharingPolicy.isCaptureProtected(1)
                       && !WindowSharingPolicy.isCaptureProtected(2)
                       && !WindowSharingPolicy.isCaptureProtected(nil),
                       "WindowSharingPolicy flags only kCGWindowSharingNone (0)")
            try WindowSharingPolicy.requireCapturable(sharingState: 1, appName: "NormalApp")
            try WindowSharingPolicy.requireCapturable(sharingState: nil, appName: "UnknownApp")
            do {
                try WindowSharingPolicy.requireCapturable(sharingState: 0, appName: "WeChat")
                try expect(false, "Expected SCREEN_CAPTURE_PROTECTED for sharingState == 0")
            } catch let err as OpenCUError {
                try expect(err.code == "SCREEN_CAPTURE_PROTECTED"
                           && err.message.contains("NSWindowSharingNone")
                           && err.message.contains("Screen Recording permission is granted")
                           && err.details?["sharingState"] as? Int == 0
                           && err.details?["reason"] as? String == "window_sharing_none"
                           && err.details?["screenRecordingGranted"] as? Bool == true,
                           "SCREEN_CAPTURE_PROTECTED distinguishes app capture protection from missing Screen Recording permission")
            }
        }

        print("\(checked) Vision OCR (pure + offscreen zh-Hans/en-US), full-UTI ClipboardTransaction, OpaqueFocusStealLatch granularity, and SCREEN_CAPTURE_PROTECTED checks passed")
    }
}
