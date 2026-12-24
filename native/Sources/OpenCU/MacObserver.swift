import AppKit
import ApplicationServices
import Darwin
import ImageIO
import ScreenCaptureKit

@MainActor
final class MacObserver {
    var willObserveWindow: ((WindowSnapshot) -> Void)?
    var requireWindowAllowed: ((WindowSnapshot) throws -> Void)?
    var requireCaptureAllowed: (() throws -> Void)?
    /// Supplies the latest 1x virtual-display hot frame when an owned virtual display stream is running.
    var hotFrameProvider: (() -> HotFrame?)?
    private let workspace = NSWorkspace.shared
    private let maximumElements = 800
    private let maximumInspected = 8_000
    private let maximumNesting = 120
    private let maximumTextCharacters = 180_000
    /// Capture failures that a retry cannot fix; the text state is returned instead.
    private static let lastingCaptureFailures: Set<String> = ["WINDOW_ID_UNAVAILABLE",
                                                              "SCREENSHOT_WINDOW_UNAVAILABLE", "SCREENSHOT_THUMBNAIL", "SCREENSHOT_TOO_LARGE"]
    private var webAccessibilityRequested: Set<pid_t> = []
    private var enhancedInterface: [pid_t: NSRunningApplication] = [:]
    private var chromiumBundles: [URL: Bool] = [:]
    private var lastInputCompletedAt: TimeInterval = 0
    private var lastLumaCache: (sequence: UInt64, windowID: CGWindowID, bounds: CGRect, roi: RegionROI, frame: LumaFrame)?
    private var ocrHistoryBySignature: [String: [OCRLine]] = [:]
    private var ocrHistoryOrder: [String] = []
    private var lastOCRFrameCache: (sequence: UInt64, windowID: CGWindowID, bounds: CGRect, region: ScreenshotRegion?, result: OCRResult)?

    func noteInputCompleted() {
        lastInputCompletedAt = ProcessInfo.processInfo.systemUptime
        lastOCRFrameCache = nil
    }

    /// Chromium and Electron expose web content only to assistive clients.
    /// Electron accepts AXManualAccessibility, which has no side effects.
    /// Chromium browsers need AXEnhancedUserInterface, which also slows window
    /// moves made by window managers, so OpenCU restores it when it disconnects.
    private func requestWebAccessibility(_ application: AXUIElement, _ app: TargetApp) async throws {
        guard let url = app.application.bundleURL, isChromium(url) else { return }
        var building = webAccessibilityRequested.insert(app.pid).inserted
        if AXUIElementSetAttributeValue(application, "AXManualAccessibility" as CFString, kCFBooleanTrue) != .success {
            var current: CFTypeRef?
            if AXUIElementCopyAttributeValue(application, "AXEnhancedUserInterface" as CFString, &current) != .success
                || current as? Bool != true {
                // Chromium enables its tree but reports this setter as not implemented.
                _ = AXUIElementSetAttributeValue(application, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
                enhancedInterface[app.pid] = app.application
                building = true
            }
        }
        if building {
            _ = try await WebAccessibilityPoll.waitForWebArea(
                timeout: WebAccessibilityPoll.defaultTimeout,
                interval: WebAccessibilityPoll.defaultInterval
            ) {
                self.hasWebArea(application)
            }
        }
    }

    private func hasWebArea(_ application: AXUIElement) -> Bool {
        guard let window = axSelectedWindow(application) else { return false }
        return WebAccessibilityPoll.hasWebArea(
            root: AXIdentity(window),
            role: { identity in
                AXUIElementSetMessagingTimeout(identity.element, 0.2)
                return axString(identity.element, kAXRoleAttribute)
            },
            children: { identity, limit in
                var values: CFArray?
                guard AXUIElementCopyAttributeValues(identity.element, kAXChildrenAttribute as CFString, 0, limit, &values) == .success,
                      let array = values as? [AXUIElement] else { return [] }
                return array.map(AXIdentity.init)
            }
        )
    }

    func restoreAccessibilityModes() {
        for (pid, application) in enhancedInterface where !application.isTerminated {
            _ = AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
        }
        enhancedInterface = [:]
    }

    /// Chromium browsers and Electron apps ship a renderer helper app.
    private func isChromium(_ url: URL) -> Bool {
        if let known = chromiumBundles[url] { return known }
        let files = FileManager.default
        let frameworks = url.appendingPathComponent("Contents/Frameworks")
        let names = (try? files.contentsOfDirectory(atPath: frameworks.path)) ?? []
        let renderer = { (name: String) in name.hasSuffix(" Helper (Renderer).app") }
        let found = names.contains(where: renderer) || names.filter { $0.hasSuffix(".framework") }.contains { framework in
            let helpers = frameworks.appendingPathComponent(framework).appendingPathComponent("Versions/Current/Helpers")
            return ((try? files.contentsOfDirectory(atPath: helpers.path)) ?? []).contains(where: renderer)
        }
        chromiumBundles[url] = found
        return found
    }

    func listApps() -> [[String: Any]] {
        let running = workspace.runningApplications.filter { !$0.isTerminated }
        var records: [String: [String: Any]] = [:]
        for url in installedApplications() {
            let metadata = applicationMetadata(url)
            if metadata.id == "dev.opencu.engine" { continue }
            records[url.path] = ["id": metadata.id, "displayName": metadata.name,
                                 "path": url.path, "isRunning": false]
        }
        for application in running {
            if application.processIdentifier == getpid() || application.bundleIdentifier == "dev.opencu.engine" { continue }
            let target = TargetApp(application: application)
            let key = application.bundleURL.map(canonicalURL)?.path ?? "pid:\(target.pid)"
            // Background agents and web content helpers are not apps to operate;
            // installed menu bar apps are kept.
            guard application.activationPolicy == .regular || records[key] != nil else { continue }
            var record = records[key] ?? ["id": target.id, "displayName": target.name]
            if let url = application.bundleURL { record["path"] = canonicalURL(url).path }
            record["isRunning"] = true
            var pids = record["pids"] as? [Int] ?? []
            pids.append(Int(target.pid))
            record["pids"] = pids.sorted()
            record["pidTargets"] = pids.sorted().map { "pid:\($0)" }
            if pids.count == 1 { record["pid"] = Int(target.pid) }
            else { record.removeValue(forKey: "pid") }
            records[key] = record
        }
        return records.values.sorted {
            let first = $0["displayName"] as? String ?? ""
            let second = $1["displayName"] as? String ?? ""
            if first == second { return String(describing: $0["path"]) < String(describing: $1["path"]) }
            return first.localizedCaseInsensitiveCompare(second) == .orderedAscending
        }
    }

    func resolveApp(_ identifier: String, launch: Bool = true) async throws -> TargetApp {
        let query = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { throw OpenCUError("INVALID_ARGUMENT", "app must be a nonempty name, bundle identifier, application path, or pid:<pid>.") }
        if query.hasPrefix("pid:") {
            guard let pid = AppTarget.processID(query) else {
                throw OpenCUError("INVALID_ARGUMENT", "app pid:<pid> must contain a positive decimal process ID.")
            }
            guard let application = NSRunningApplication(processIdentifier: pid), !application.isTerminated else {
                throw OpenCUError("APP_NOT_RUNNING", "No running application has process ID \(pid).")
            }
            guard pid != getpid(), application.bundleIdentifier != "dev.opencu.engine" else {
                throw OpenCUError("INVALID_TARGET", "OpenCU's own interface is reserved for the person and cannot be targeted.")
            }
            return TargetApp(application: application)
        }
        let running = workspace.runningApplications.filter { !$0.isTerminated }
        if query.contains("/") {
            let url = canonicalURL(URL(fileURLWithPath: (query as NSString).expandingTildeInPath))
            guard url.pathExtension.lowercased() == "app", Bundle(url: url)?.executableURL != nil else {
                throw OpenCUError("APP_NOT_FOUND", "No application bundle exists at \(url.path).")
            }
            return try await resolveURL(url, running: running, launch: launch)
        }

        let bundleMatches = running.filter { matches($0.bundleIdentifier, query) }
        if !bundleMatches.isEmpty { return try uniqueRunningApp(bundleMatches, query: query) }
        let registered = uniqueURLs(workspace.urlsForApplications(withBundleIdentifier: query))
        if !registered.isEmpty {
            guard registered.count == 1 else { throw ambiguousApplication(query, urls: registered) }
            return try await resolveURL(registered[0], running: running, launch: launch)
        }

        let namedRunning = running.filter {
            matches($0.localizedName, query) || matches($0.bundleURL?.deletingPathExtension().lastPathComponent, query)
        }
        var candidates = installedApplications().filter {
            let metadata = applicationMetadata($0)
            return matches(metadata.name, query) || matches($0.deletingPathExtension().lastPathComponent, query)
                || matches(metadata.id, query)
        }
        candidates.append(contentsOf: namedRunning.compactMap(\.bundleURL))
        candidates = uniqueURLs(candidates)
        guard candidates.count <= 1 else { throw ambiguousApplication(query, urls: candidates) }
        if let url = candidates.first { return try await resolveURL(url, running: running, launch: launch) }
        if !namedRunning.isEmpty { return try uniqueRunningApp(namedRunning, query: query) }
        throw OpenCUError("APP_NOT_FOUND", "No application matches \(quoted(query)). Use list_apps or provide its full .app path.")
    }

    /// Menus the caller opened. Their items were populated and validated while
    /// open; AXPress still chooses them after the menu closes.
    private var expandedMenus: Set<AXIdentity> = []
    private var expandedMenusPID: pid_t = 0

    func record(_ effect: MenuEffect, pid: pid_t) {
        switch effect {
        case .none: return
        case .chose, .unconfirmed: expandedMenus = []
        case .opened(let menu):
            // Choosing another menu bar item replaces the previous menu path.
            if expandedMenusPID != pid || axString(menu, kAXRoleAttribute) == kAXMenuBarItemRole { expandedMenus = [] }
            expandedMenusPID = pid
            expandedMenus.insert(AXIdentity(menu))
        }
    }

    func observe(_ app: TargetApp, includeScreenshot: Bool, captureOptions: CaptureOptions = CaptureOptions(),
                 ocrOptions: OCROptions = OCROptions(),
                 reduced: Bool = false, scope: ScopeSelection<MacScopeRoot>.Selection? = nil,
                 agentDesktopAdmitted: Bool = false, opaqueFocusLatched: Bool = false,
                 opaqueFocusLatchRecord: OpaqueFocusStealRecord? = nil) async throws -> Observation {
        try requireAccessibility()
        guard !app.application.isTerminated else { throw OpenCUError("APP_NOT_RUNNING", "\(app.name) is no longer running. Resolve the application again.") }
        let application = AXUIElementCreateApplication(app.pid)
        AXUIElementSetMessagingTimeout(application, 1)
        try await requestWebAccessibility(application, app)
        guard let window = try await observedWindow(application) else {
            let scopePath = liveScopePath(scope?.root, window: nil, application: application)
            let tree = accessibilityTree(window: nil, bounds: .zero, application: application, focused: nil,
                                         expanded: expandedMenusPID == app.pid ? expandedMenus : [], scopePath: scopePath)
            guard axSelectedWindow(application) == nil, axWindows(application).isEmpty else {
                throw OpenCUError("WINDOW_CHANGED", "A window appeared while observing the application; read its state again")
            }
            let note = unexposedWindowHint(app.pid) ?? "No accessible window is open. Use the menu bar or press_key shortcuts (for example Cmd+N or Cmd+O) to open one. Screenshots, coordinate input, typing and paste require a window."
            let scopeNote = scope != nil && scopePath == nil ? ["Scope element is gone; showing the whole window."] : []
            return Observation(text: (["App: \(quoted(app.name)) (\(app.id), pid \(app.pid), \(app.isFrontmost ? "foreground" : "background"))", note] + scopeNote + tree.lines).joined(separator: "\n"),
                               screenshot: nil,
                               snapshot: WindowSnapshot(app: app, window: nil, bounds: .zero, windowID: nil,
                                                        elements: tree.elements, elementPaths: tree.paths,
                                                        elementTraits: tree.traits,
                                                        screenshotWidth: nil, screenshotHeight: nil,
                                                        agentDesktopAdmitted: agentDesktopAdmitted,
                                                        elementSummaries: tree.summaries,
                                                        activeDialogs: collectDialogs(application: application, window: nil, inTree: tree.dialogs)),
                               scopeRoot: scope.map { "\(scopePath == nil ? "gone" : "live"):\($0.identity)" })
        }
        let measuredBounds = axRect(window).flatMap { usableBounds($0) ? $0 : nil }
        let bounds = try AgentDesktopAdmissionPolicy.readBounds(measuredBounds, reduced: reduced)
        var windowID = inputWindowID(app: app, window: window)
        try requireWindowAllowed?(WindowSnapshot(app: app, window: window, bounds: bounds, windowID: windowID,
            elements: [:], elementPaths: [:], elementTraits: [:], screenshotWidth: nil, screenshotHeight: nil))
        willObserveWindow?(WindowSnapshot(app: app, window: window, bounds: bounds, windowID: windowID,
                                          elements: [:], elementPaths: [:], elementTraits: [:],
                                          screenshotWidth: nil, screenshotHeight: nil))
        let windowTitle = axString(window, kAXTitleAttribute) ?? ""
        let focused = elementAttribute(application, kAXFocusedUIElementAttribute)
        let scopePath = liveScopePath(scope?.root, window: window, application: application)
        let tree = accessibilityTree(window: window, bounds: reduced && measuredBounds == nil ? .infinite : bounds, application: application, focused: focused,
                                     expanded: expandedMenusPID == app.pid ? expandedMenus : [], scopePath: scopePath)
        var lines = ["App: \(quoted(app.name)) (\(app.id), pid \(app.pid), \(app.isFrontmost ? "foreground" : "background"))",
                     "Window: \(quoted(windowTitle))",
                     "Window bounds: x=\(bounds.minX), y=\(bounds.minY), width=\(bounds.width), height=\(bounds.height) points."]
        if scope != nil && scopePath == nil { lines.append("Scope element is gone; showing the whole window.") }
        lines.append(contentsOf: tree.lines)
        let presentation = windowID.flatMap(windowPresentation)
        // Visibility is not a capture capability test: Blender can retain a
        // full-size backing surface off-stage. Report the capture result below.
        let limits = "Background screenshots and window commands may be unavailable; Chromium web content may stop rendering"
        if let presentation, !presentation.onscreen {
            lines.append("This window is not on screen (hidden by Stage Manager or the app, or on another Space). \(limits). Keyboard input may not arrive; reading and exposed AX actions remain available. Use activate_app for steps that need more.")
        } else if let presentation, abs(presentation.size.width - bounds.width) > 1 || abs(presentation.size.height - bounds.height) > 1 {
            lines.append("Stage Manager shows this window only as a \(presentation.size.width) x \(presentation.size.height) point thumbnail. \(limits). Keyboard delivery depends on the app; reading and exposed AX actions remain available. Use activate_app for steps that need more.")
        } else if scopePath == nil, !tree.webContent, let url = app.application.bundleURL, isChromium(url) {
            lines.append("Web content unavailable: Chromium does not render pages in a fully covered window, so only browser controls are exposed. Use activate_app or keep the window visible, then read the state again.")
        }

        if let presentation, WindowSharingPolicy.isCaptureProtected(presentation.sharingState) {
            lines.append("Capture protection detected (SCREEN_CAPTURE_PROTECTED): this window sets NSWindowSharingNone (kCGWindowSharingState=0). Screenshots and OCR are blocked by the target app itself (not a missing OpenCU Screen Recording grant).")
        }
        var screenshot: [String: Any]?
        var ocrPayload: [String: Any]?
        var width: Int?
        var height: Int?
        var screenshotBounds: CGRect?
        if includeScreenshot || ocrOptions.requested {
            do {
                let captured = try await captureCGImage(
                    app: app,
                    window: window,
                    windowID: windowID,
                    bounds: bounds,
                    captureOptions: captureOptions,
                    waitForFreshHotFrame: true
                )
                windowID = captured.windowID
                if includeScreenshot {
                    let plan = captured.plan!
                    let finalImage = try ScreenshotEncoder.cropIfNeeded(captured.image, plan: plan)
                    let encoded = try ScreenshotEncoder.encode(finalImage, lossless: plan.lossless)
                    screenshot = ["data": encoded.data.base64EncodedString(), "mimeType": encoded.mimeType, "width": encoded.width, "height": encoded.height]
                    width = encoded.width
                    height = encoded.height
                    screenshotBounds = plan.screenshotBounds
                    if let region = plan.localRegionPoints {
                        lines.append("Screenshot: \(encoded.width) x \(encoded.height) pixels (region x=\(Int(region.minX.rounded())), y=\(Int(region.minY.rounded())), width=\(Int(region.width.rounded())), height=\(Int(region.height.rounded())) points). Coordinates start at the top-left of this cropped image; window shadows are excluded.")
                    } else {
                        lines.append("Screenshot: \(encoded.width) x \(encoded.height) pixels. Coordinates start at the top-left of this window image; window shadows are excluded.")
                    }
                }
                if ocrOptions.requested {
                    let ocrResult = try await recognizeCapturedWindow(
                        image: captured.image,
                        windowID: captured.windowID,
                        bounds: bounds,
                        region: captureOptions.region,
                        source: captured.source,
                        hotFrameSequence: captured.hotFrameSequence
                    )
                    let previousLines = ocrOptions.sinceSignature.flatMap { ocrHistoryBySignature[$0] }
                    let formatted = VisionOCR.formatPayload(
                        result: ocrResult,
                        sinceSignature: ocrOptions.sinceSignature,
                        previousLines: previousLines
                    )
                    var payload = formatted.json
                    payload["summaryText"] = formatted.summaryText
                    ocrPayload = payload
                }
            } catch let error as OpenCUError where Self.lastingCaptureFailures.contains(error.code) {
                // The text state remains valid; coordinate input stays unavailable without an image.
                lines.append("Screenshot unavailable (\(error.code)): \(error.message) Indexed elements above can still be used.")
            }
        }
        guard let currentWindow = axSelectedWindow(application), CFEqual(currentWindow, window),
              (reduced && measuredBounds == nil || axRect(window).map { sameBounds($0, bounds) } == true),
              (axString(window, kAXTitleAttribute) ?? "") == windowTitle else {
            throw OpenCUError("WINDOW_CHANGED", "The selected window changed while it was being observed. Read the application state again before interacting.")
        }
        let allDialogs = collectDialogs(application: application, window: window, inTree: tree.dialogs)
        let snapshot = WindowSnapshot(app: app, window: window, bounds: bounds, windowID: windowID,
                                      elements: tree.elements, elementPaths: tree.paths, elementTraits: tree.traits,
                                      screenshotWidth: width, screenshotHeight: height,
                                      screenshotBounds: screenshotBounds,
                                      windowIsOpaque: scopePath == nil ? nil : scope?.root?.windowIsOpaque,
                                      agentDesktopAdmitted: agentDesktopAdmitted,
                                      elementSummaries: tree.summaries,
                                      activeDialogs: allDialogs)
        if !app.isFrontmost, snapshot.isOpaque {
            if opaqueFocusLatched {
                if let record = opaqueFocusLatchRecord {
                    lines.append("Background pointer and keyboard input is disabled for this custom-drawn window for the rest of this session (OPAQUE_FOCUS_STOLE, triggered by \(record.triggeringAction)). \(record.guidance) Exposed AX actions remain available.")
                } else {
                    lines.append("Background pointer and keyboard input is disabled for this custom-drawn window for the rest of this session (OPAQUE_FOCUS_STOLE) because the application previously stole foreground focus. Exposed AX actions remain available.")
                }
            } else if agentDesktopAdmitted {
                lines.append("This custom-drawn window exposes only title-bar decorations and is admitted on the agent desktop. Background coordinate pointer, scroll, keyboard and paste input are enabled with enforced BackgroundFocus and active focus-steal protection (OPAQUE_FOCUS_STOLE latches the session if the app steals foreground). Use fresh screenshots or includeOCR to verify where input lands; exposed AX actions remain available.")
            } else {
                lines.append("Background pointer and keyboard input is unsupported for this custom-drawn window (BACKGROUND_INPUT_UNSUPPORTED). Only title-bar decorations are accessible, so the engine cannot verify where input lands. Use activate_app explicitly, then read the state before input. Exposed AX actions remain available.")
            }
        }
        return Observation(text: lines.joined(separator: "\n"), screenshot: screenshot, snapshot: snapshot,
                           scopeRoot: scope.map { "\(scopePath == nil ? "gone" : "live"):\($0.identity)" },
                           ocr: ocrPayload)
    }

    /// Validate the retained object and its live attachment. Keep the full path
    /// for input validation, even though the listing starts at the scope root.
    private func liveScopePath(_ root: MacScopeRoot?, window: AXUIElement?, application: AXUIElement) -> [AXUIElement]? {
        guard let root else { return nil }
        let element = root.identity.element
        AXUIElementSetMessagingTimeout(element, 0.5)
        var role: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .success,
              role != nil else { return nil }
        let roots = [window, elementAttribute(application, kAXMenuBarAttribute)].compactMap { $0 }
        if root.path.last.map({ CFEqual($0, element) }) == true,
           attachedPath(root.path, to: roots, equal: { CFEqual($0, $1) }, children: axChildren) {
            return root.path
        }
        // An app may reparent the same object. Follow that object, never a new
        // traversal index; only the currently observed window/menu bar qualifies.
        var path = [element]
        var seen: Set<AXIdentity> = [root.identity]
        let deadline = Date().addingTimeInterval(2)
        while let current = path.last, path.count <= maximumNesting + 1, Date() < deadline {
            if roots.contains(where: { CFEqual($0, current) }) {
                let forward = Array(path.reversed())
                return attachedPath(forward, to: roots, equal: { CFEqual($0, $1) }, children: axChildren) ? forward : nil
            }
            guard let parent = elementAttribute(current, kAXParentAttribute), seen.insert(AXIdentity(parent)).inserted else { break }
            AXUIElementSetMessagingTimeout(parent, 0.5)
            path.append(parent)
        }
        return nil
    }

    private func resolveURL(_ url: URL, running: [NSRunningApplication], launch: Bool) async throws -> TargetApp {
        guard Bundle(url: url)?.bundleIdentifier != "dev.opencu.engine" else {
            throw OpenCUError("INVALID_TARGET", "OpenCU's own interface is reserved for the person and cannot be targeted.")
        }
        let existing = running.filter { $0.bundleURL.map(canonicalURL) == url }
        if !existing.isEmpty { return try uniqueRunningApp(existing, query: url.path) }
        guard launch else { throw OpenCUError("APP_NOT_RUNNING", "\(url.lastPathComponent) is not running.") }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        configuration.allowsRunningApplicationSubstitution = false
        do {
            let application = try await workspace.openApplication(at: url, configuration: configuration)
            return TargetApp(application: application)
        } catch {
            throw OpenCUError("APP_LAUNCH_FAILED", "Could not open \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    private func uniqueRunningApp(_ applications: [NSRunningApplication], query: String) throws -> TargetApp {
        guard applications.count == 1 else {
            throw OpenCUError("AMBIGUOUS_APP", "Multiple running applications match \(quoted(query)). Use a full application path or close the extra instances. Matching process IDs: \(applications.map { String($0.processIdentifier) }.joined(separator: ", ")), or pass pid:<pid>.")
        }
        return TargetApp(application: applications[0])
    }

    private func ambiguousApplication(_ query: String, urls: [URL]) -> OpenCUError {
        OpenCUError("AMBIGUOUS_APP", "Multiple applications match \(quoted(query)). Specify a full path: \(urls.map(\.path).sorted().joined(separator: "; ")), or pass pid:<pid>.")
    }

    private func installedApplications() -> [URL] {
        let roots = [URL(fileURLWithPath: "/Applications"), URL(fileURLWithPath: "/System/Applications"),
                     URL(fileURLWithPath: "/System/Library/CoreServices"),
                     FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
        var applications: [URL] = []
        for root in roots {
            guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                                                  options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for case let url as URL in enumerator where url.pathExtension.lowercased() == "app" {
                enumerator.skipDescendants()
                if Bundle(url: url)?.executableURL != nil { applications.append(url) }
            }
        }
        return uniqueURLs(applications)
    }

    private func applicationMetadata(_ url: URL) -> (id: String, name: String) {
        let info = Bundle(url: url)?.infoDictionary ?? [:]
        return (info["CFBundleIdentifier"] as? String ?? url.path, AppNames.name(appURL: url, info: info))
    }

    private func canonicalURL(_ url: URL) -> URL { url.standardizedFileURL.resolvingSymlinksInPath() }
    private func uniqueURLs(_ urls: [URL]) -> [URL] { Array(Set(urls.map(canonicalURL))).sorted { $0.path < $1.path } }
    private func matches(_ value: String?, _ query: String) -> Bool { value?.caseInsensitiveCompare(query) == .orderedSame }

    private func observedWindow(_ application: AXUIElement) async throws -> AXUIElement? {
        for attempt in 0..<8 {
            if let window = axSelectedWindow(application) {
                if axValue(window, kAXMinimizedAttribute) as? Bool == true {
                    throw OpenCUError("WINDOW_MINIMIZED", "The selected application window is minimized. Restore the intended window and try again.")
                }
                return window
            }
            if attempt < 7 { try await Task.sleep(nanoseconds: 125_000_000) }
        }
        let windows = axWindows(application)
        if windows.count > 1 {
            throw OpenCUError("AMBIGUOUS_WINDOW", "The application has several windows but no focused or main Accessibility window. Select the intended window and read its state again.")
        }
        return nil
    }

    private func elementAttribute(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = axValue(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private struct AXNode {
        static let attributes = [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
                                 kAXIdentifierAttribute, "AXPlaceholderValue", kAXEnabledAttribute, kAXSelectedAttribute,
                                 kAXExpandedAttribute, kAXPositionAttribute, kAXSizeAttribute,
                                 kAXRoleDescriptionAttribute, kAXSubroleAttribute] as CFArray
        static let containers = TreeFilter.containers
        static let passiveActions = TreeFilter.passiveActions
        static let editable: Set<String> = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole]

        let role: String
        let subrole: String?
        let title, description, identifier, placeholder: String?
        /// A container's localized kind, such as a web landmark, video or dialog.
        let kind: String?
        let value: CFTypeRef?
        let enabled, selected, expanded: Bool?
        let frame: CGRect?
        let actions: [String]
        let attributesAvailable: Bool

        /// One IPC round trip for the attributes, one for the actions.
        init(_ element: AXUIElement) {
            var raw: CFArray?
            var values = [AnyObject?](repeating: nil, count: CFArrayGetCount(Self.attributes))
            if AXUIElementCopyMultipleAttributeValues(element, Self.attributes, AXCopyMultipleAttributeOptions(rawValue: 0), &raw) == .success,
               let array = raw as? [AnyObject], array.count == values.count {
                attributesAvailable = true
                values = array.map { value in
                    CFGetTypeID(value) == AXValueGetTypeID() && AXValueGetType(value as! AXValue) == .axError ? nil : value
                }
            } else { attributesAvailable = false }
            let text = { (index: Int) in (values[index] as? String).flatMap { $0.isEmpty ? nil : $0 } }
            role = values[0] as? String ?? "AXUnknown"
            subrole = text(12)
            title = text(1); description = text(2); identifier = text(4); placeholder = text(5)
            value = values[3]
            enabled = values[6] as? Bool; selected = values[7] as? Bool; expanded = values[8] as? Bool
            var point = CGPoint.zero, size = CGSize.zero
            if let position = values[9], let extent = values[10], CFGetTypeID(position) == AXValueGetTypeID(),
               CFGetTypeID(extent) == AXValueGetTypeID(), AXValueGetValue(position as! AXValue, .cgPoint, &point),
               AXValueGetValue(extent as! AXValue, .cgSize, &size) {
                frame = CGRect(origin: point, size: size)
            } else { frame = nil }
            // Web pages mark nearly every container; only a kind other than the
            // role's ordinary description, such as a form or dialog, is useful.
            // Info.plist lets AppKit describe roles in the user's language.
            let ordinary = NSAccessibility.Role(rawValue: role).description(with: nil)
            kind = Self.containers.contains(role) ? text(11).flatMap { $0 == ordinary ? nil : $0 } : nil
            var names: CFArray?
            actions = AXUIElementCopyActionNames(element, &names) == .success ? names as? [String] ?? [] : []
        }

        /// Text made only of private-use characters is an icon font glyph, not readable text.
        var valueText: String? {
            if let text = value as? String {
                let icon = text.unicodeScalars.allSatisfy { (0xE000...0xF8FF).contains($0.value) || $0.value >= 0xF0000 }
                return text.isEmpty || icon ? nil : text
            }
            return (value as? NSNumber).map { "\($0)" }
        }

        /// Unlabelled layout containers and text without readable text are omitted;
        /// their children take their place.
        var informative: Bool {
            guard Self.containers.contains(role) || role == kAXStaticTextRole else { return true }
            return kind != nil || title != nil || description != nil || identifier != nil || placeholder != nil
                || valueText != nil || actions.contains { !Self.passiveActions.contains($0) }
        }

        var anonymousContainer: Bool {
            TreeFilter.anonymousContainer(role: role, hasTitle: title != nil,
                hasDescription: description != nil, hasIdentifier: identifier != nil,
                hasPlaceholder: placeholder != nil,
                hasValue: value.map { ($0 as? String)?.isEmpty != true } ?? false,
                hasKind: kind != nil, actions: actions)
        }
    }

    private func accessibilityTree(window: AXUIElement?, bounds: CGRect, application: AXUIElement, focused: AXUIElement?,
                                   expanded: Set<AXIdentity>, scopePath: [AXUIElement]? = nil,
                                   includeMenuBar: Bool = true) -> (lines: [String], elements: [Int: AXUIElement], paths: [Int: [AXUIElement]], traits: [Int: ObservedElementTraits], summaries: [Int: ObservedElementSummary], dialogs: [DialogSummary], webContent: Bool) {
        var lines: [String] = []
        var elements: [Int: AXUIElement] = [:]
        var paths: [Int: [AXUIElement]] = [:]
        var traits: [Int: ObservedElementTraits] = [:]
        var summaries: [Int: ObservedElementSummary] = [:]
        var dialogs: [DialogSummary] = []
        var seenDialogs: Set<String> = []
        var indexes: [AXIdentity: Int] = [:]
        var webContent = false
        var inspected = Set<AXIdentity>()
        // Element, printed depth, nesting depth, menu bar membership, nearest
        // printed ancestor's label, full attachment path and web area membership.
        var pending: [(AXUIElement, Int, Int, Bool, String?, [AXUIElement], Bool)] = []
        if let scopePath, let root = scopePath.last {
            let inMenuBar = scopePath.first.map { axString($0, kAXRoleAttribute) == kAXMenuBarRole } ?? false
            webContent = scopePath.dropLast().contains { axString($0, kAXRoleAttribute) == "AXWebArea" }
            pending.append((root, 0, 0, inMenuBar, nil, scopePath, webContent))
        } else {
            if includeMenuBar, let menuBar = elementAttribute(application, kAXMenuBarAttribute) { pending.append((menuBar, 0, 0, true, nil, [menuBar], false)) }
            if let window { pending.append((window, 0, 0, false, nil, [window], false)) }
        }
        let focusedIdentity = focused.map(AXIdentity.init)
        let deadline = Date().addingTimeInterval(4)
        // One observation-local cache serves lookahead and the printed walk.
        // Child arrays are prefixes: a later, larger walk reads only the suffix.
        var nodeCache: [AXIdentity: AXNode] = [:]
        var childCounts: [AXIdentity: Int] = [:] // -1 records a failed count read.
        var childCache: [AXIdentity: [AXUIElement]] = [:]
        var closedChildLists = Set<AXIdentity>()
        func readNode(_ element: AXUIElement) -> AXNode? {
            let id = AXIdentity(element)
            if let cached = nodeCache[id] { return cached }
            guard nodeCache.count < maximumInspected, Date() < deadline else { return nil }
            AXUIElementSetMessagingTimeout(element, 0.5)
            let node = AXNode(element)
            nodeCache[id] = node
            return node
        }
        func readChildCount(_ element: AXUIElement) -> Int {
            let id = AXIdentity(element)
            if let cached = childCounts[id] { return cached }
            var count: CFIndex = 0
            if AXUIElementGetAttributeValueCount(element, kAXChildrenAttribute as CFString, &count) != .success { count = -1 }
            childCounts[id] = count
            return count
        }
        func readChildren(_ element: AXUIElement, _ count: Int) -> [AXUIElement] {
            let id = AXIdentity(element)
            var cached = childCache[id] ?? []
            if cached.count < count, !closedChildLists.contains(id) {
                var values: CFArray?
                let missing = count - cached.count
                if AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, cached.count, missing, &values) == .success,
                   let suffix = values as? [AXUIElement] {
                    cached.append(contentsOf: suffix)
                    if suffix.count < missing { closedChildLists.insert(id) }
                } else { closedChildLists.insert(id) }
                childCache[id] = cached
            }
            return Array(cached.prefix(count))
        }
        func filterNode(_ id: AXIdentity) -> TreeFilter.Node? {
            guard Date() < deadline, let node = readNode(id.element), node.attributesAvailable else { return nil }
            let count = readChildCount(id.element)
            return TreeFilter.Node(role: node.role, informative: node.informative,
                anonymousContainer: node.anonymousContainer, childCount: count < 0 ? nil : count)
        }
        var characters = 0
        var outside = 0
        var nestingLimited = false
        var childListLimited = false
        var stopReason: String?
        while let (element, depth, nesting, inMenuBar, label, path, inWebArea) = pending.popLast() {
            let identity = AXIdentity(element)
            guard inspected.insert(identity).inserted else { continue }
            if elements.count >= maximumElements { stopReason = "\(maximumElements) element limit"; break }
            if inspected.count > maximumInspected { stopReason = "\(maximumInspected) inspected element limit"; break }
            if Date() >= deadline { stopReason = "4 second traversal limit"; break }
            guard let node = readNode(element) else {
                stopReason = Date() >= deadline ? "4 second traversal limit" : "\(maximumInspected) inspected element limit"
                break
            }
            let isScopeRoot = scopePath != nil && nesting == 0
            // Content scrolled outside the window is skipped with its subtree.
            // Menu bar items lie outside every window and are always listed.
            if !inMenuBar, !isScopeRoot, let frame = node.frame, frame.width > 0, frame.height > 0, !frame.intersects(bounds) {
                outside += 1
                continue
            }
            // Do not probe native UI, labelled controls, leaves or the explicit
            // scope root. The old informative rule still owns ordinary layout.
            let collapse = !isScopeRoot && inWebArea && node.anonymousContainer
                && TreeFilter.collapseWebContainer(root: identity, inWebArea: inWebArea,
                    node: filterNode, children: { id, limit in readChildren(id.element, limit).map(AXIdentity.init) })
            var childDepth = depth
            var childLabel = label
            if ChangeWatcherPolicy.isDialog(role: node.role, subrole: node.subrole) {
                let dialogID = dialogIdentity(element, role: node.role, subrole: node.subrole, title: node.title, identifier: node.identifier)
                if seenDialogs.insert(dialogID).inserted {
                    dialogs.append(DialogSummary(
                        id: dialogID,
                        role: node.role,
                        subrole: node.subrole,
                        title: node.title,
                        identifier: node.identifier,
                        text: node.valueText ?? node.description
                    ))
                }
            }
            // A link or button's own text child repeats its label.
            let repeatsLabel = node.role == kAXStaticTextRole && label != nil && node.valueText == label
            if isScopeRoot || !collapse && ((node.informative && !repeatsLabel) || identity == focusedIdentity) {
                let index = elements.count + 1
                let line = String(repeating: "  ", count: depth) + "[\(index)] " + describe(element, node, focused: focusedIdentity)
                if characters + line.count > maximumTextCharacters { stopReason = "\(maximumTextCharacters) character limit"; break }
                elements[index] = element
                paths[index] = path
                traits[index] = ObservedElementTraits(role: node.role,
                    hasLabel: [node.title, node.description, node.identifier, node.placeholder, node.valueText, node.kind].contains { $0 != nil },
                    actions: node.actions.filter { !AXNode.passiveActions.contains($0) }.map(axActionLabel))
                summaries[index] = ObservedElementSummary(
                    index: index,
                    role: node.role,
                    subrole: node.subrole,
                    title: node.title,
                    description: node.description,
                    identifier: node.identifier,
                    value: node.valueText,
                    enabled: node.enabled ?? true,
                    lineText: line,
                    frame: node.frame
                )
                indexes[identity] = index
                lines.append(line)
                characters += line.count + 1
                childDepth += 1
                childLabel = node.title ?? node.description
            }
            if node.role == kAXMenuBarItemRole || node.role == kAXMenuItemRole,
               node.selected != true, node.expanded != true, !expanded.contains(identity) {
                continue // Read submenu contents after the caller opens them.
            }
            let childCount = readChildCount(element)
            guard childCount > 0 else { continue }
            if node.role == "AXWebArea" { webContent = true }
            if nesting >= maximumNesting {
                nestingLimited = true
            } else {
                let count = min(childCount, max(0, maximumInspected - inspected.count - pending.count))
                childListLimited = childListLimited || count < childCount
                if count > 0 {
                    let children = readChildren(element, count)
                    pending.append(contentsOf: children.reversed().map { ($0, childDepth, nesting + 1, inMenuBar, childLabel, path + [$0], inWebArea || node.role == "AXWebArea") })
                }
            }
        }
        if let stopReason { lines.append("Tree truncated: \(stopReason). Remaining descendants were not inspected.") }
        if nestingLimited { lines.append("Tree truncated: descendants nested deeper than \(maximumNesting) levels were not inspected.") }
        if childListLimited { lines.append("Tree truncated: child lists exceeded the remaining \(maximumInspected) inspected element budget.") }
        if outside > 0 { lines.append("\(outside) element groups outside the window bounds were omitted; scroll to bring them into view.") }
        // A focused element outside the traversed roots must not acquire an
        // index: AXFocusedUIElement alone does not prove window membership.
        if let focusedIdentity, let index = indexes[focusedIdentity] {
            lines.append("Focused element: [\(index)].")
        } else { lines.append("Focused element: unavailable within the observed window/menu bar.") }
        return (lines, elements, paths, traits, summaries, dialogs, webContent)
    }

    private func describe(_ element: AXUIElement, _ node: AXNode, focused: AXIdentity?) -> String {
        let englishRole = (node.role.hasPrefix("AX") ? String(node.role.dropFirst(2)) : node.role)
            .replacingOccurrences(of: "([a-z0-9])([A-Z])", with: "$1 $2", options: .regularExpression)
        var parts = [englishRole]
        if let kind = node.kind { parts.append("kind=\(quoted(kind, limit: 128))") }
        if let title = node.title { parts.append("title=\(quoted(title, limit: 512))") }
        if let description = node.description, description != node.title {
            parts.append("description=\(quoted(description, limit: 512))")
        }
        if let placeholder = node.placeholder, placeholder != node.title, placeholder != node.description {
            parts.append("placeholder=\(quoted(placeholder, limit: 512))")
        }
        if node.value is String, let text = node.valueText { parts.append("value=\(quoted(text, limit: 2048))") }
        else if let number = node.value as? NSNumber { parts.append("value=\(number)") }
        if let identifier = node.identifier { parts.append("ID=\(quoted(identifier, limit: 512))") }
        var settable = DarwinBoolean(false)
        if node.valueText != nil || AXNode.editable.contains(node.role),
           AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success, settable.boolValue {
            parts.append("settable")
        }
        if node.enabled == false { parts.append("disabled") }
        if let focused, AXIdentity(element) == focused { parts.append("focused") }
        // Context-menu and scroll-into-view actions are on nearly every element.
        let actions = node.actions.filter { !AXNode.passiveActions.contains($0) }.map(axActionLabel)
        if !actions.isEmpty { parts.append("Secondary Actions: \(actions.joined(separator: ", "))") }
        return parts.joined(separator: " ")
    }

    private func capture(app: TargetApp, window: AXUIElement, windowID: CGWindowID?, bounds: CGRect,
                         options: CaptureOptions = CaptureOptions()) async throws -> (image: [String: Any], windowID: CGWindowID, width: Int, height: Int, screenshotBounds: CGRect, localRegionPoints: CGRect?) {
        let captured = try await captureCGImage(app: app, window: window, windowID: windowID, bounds: bounds, captureOptions: options)
        let plan = captured.plan!
        let finalImage = try ScreenshotEncoder.cropIfNeeded(captured.image, plan: plan)
        let encoded = try ScreenshotEncoder.encode(finalImage, lossless: plan.lossless)
        return (["data": encoded.data.base64EncodedString(), "mimeType": encoded.mimeType, "width": encoded.width, "height": encoded.height],
                captured.windowID, encoded.width, encoded.height, plan.screenshotBounds, plan.localRegionPoints)
    }

    private func isWindowOccludedInWindowServer(windowID: CGWindowID, bounds: CGRect) -> Bool {
        guard let records = CGWindowListCopyWindowInfo(.optionOnScreenAboveWindow, windowID) as? [[String: Any]] else {
            return true
        }
        let above: [HotFrameGeometry.AboveWindowRecord] = records.compactMap { record in
            guard let id = (record[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let layer = (record[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  let dict = record[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: dict as CFDictionary) else { return nil }
            let alpha = (record[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            return HotFrameGeometry.AboveWindowRecord(id: id, layer: layer, alpha: alpha, frame: frame)
        }
        return HotFrameGeometry.isWindowOccluded(windowID: windowID, windowBounds: bounds, aboveWindows: above)
    }

    private func captureFromHotFrameIfEligible(
        window: AXUIElement,
        windowID: CGWindowID,
        bounds: CGRect,
        captureOptions: CaptureOptions?,
        downscaleTarget: CGSize?,
        waitForFreshHotFrame: Bool
    ) async throws -> (image: CGImage, windowID: CGWindowID, width: Int, height: Int, plan: ScreenshotGeometry.CapturePlan?, source: String, hotFrameSequence: UInt64)? {
        if captureOptions?.lossless == true { return nil }
        guard var hotFrame = hotFrameProvider?() else { return nil }
        if waitForFreshHotFrame && lastInputCompletedAt > 0 && hotFrame.capturedAt < lastInputCompletedAt {
            let sinceInput = ProcessInfo.processInfo.systemUptime - lastInputCompletedAt
            if sinceInput < 0.08 {
                let startSeq = hotFrame.sequence
                let deadline = lastInputCompletedAt + 0.075
                while ProcessInfo.processInfo.systemUptime < deadline {
                    try Task.checkCancellation()
                    try await Task.sleep(nanoseconds: 10_000_000)
                    guard let next = hotFrameProvider?() else { return nil }
                    hotFrame = next
                    if next.sequence != startSeq || next.capturedAt >= lastInputCompletedAt { break }
                }
            }
        }
        guard !isWindowOccludedInWindowServer(windowID: windowID, bounds: bounds),
              let cropped = HotFrameGeometry.cropWindow(from: hotFrame, windowBounds: bounds),
              let currentBounds = axRect(window), sameBounds(currentBounds, bounds) else {
            return nil
        }
        if downscaleTarget != nil {
            return (cropped.image, windowID, cropped.image.width, cropped.image.height, nil, "hot_frame", hotFrame.sequence)
        }
        let plan = try ScreenshotGeometry.plan(bounds: bounds, scale: hotFrame.scaleX, options: captureOptions ?? CaptureOptions())
        let image: CGImage
        if cropped.image.width == plan.captureWidth && cropped.image.height == plan.captureHeight {
            image = cropped.image
        } else if let resized = HotFrameGeometry.resize(cropped.image, width: plan.captureWidth, height: plan.captureHeight, quality: .medium) {
            image = resized
        } else {
            return nil
        }
        return (image, windowID, image.width, image.height, plan, "hot_frame", hotFrame.sequence)
    }

    private func captureCGImage(
        app: TargetApp,
        window: AXUIElement,
        windowID: CGWindowID?,
        bounds: CGRect,
        captureOptions: CaptureOptions? = nil,
        downscaleTarget: CGSize? = nil,
        waitForFreshHotFrame: Bool = false
    ) async throws -> (image: CGImage, windowID: CGWindowID, width: Int, height: Int, plan: ScreenshotGeometry.CapturePlan?, source: String, hotFrameSequence: UInt64?) {
        try requireCaptureAllowed?()
        try Task.checkCancellation()
        try EngineResponsibility.requireCapture()
        guard let windowID else {
            throw OpenCUError("WINDOW_ID_UNAVAILABLE", "The selected Accessibility window could not be linked to a WindowServer window. This macOS version may not support the required window identity lookup. Text-only observation remains available.")
        }
        let sharingState = windowPresentation(windowID)?.sharingState
        try WindowSharingPolicy.requireCapturable(sharingState: sharingState, appName: app.name)
        if let fast = try await captureFromHotFrameIfEligible(
            window: window,
            windowID: windowID,
            bounds: bounds,
            captureOptions: captureOptions,
            downscaleTarget: downscaleTarget,
            waitForFreshHotFrame: waitForFreshHotFrame
        ) {
            return (fast.image, fast.windowID, fast.width, fast.height, fast.plan, fast.source, fast.hotFrameSequence)
        }
        let content: SCShareableContent
        do { content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) }
        catch { throw OpenCUError("SCREENSHOT_UNAVAILABLE", "Could not enumerate capture windows: \(error.localizedDescription)") }
        let matches = content.windows.filter { $0.owningApplication?.processID == app.pid && $0.windowID == windowID }
        guard matches.count == 1 else {
            try WindowSharingPolicy.requireCapturable(sharingState: windowPresentation(windowID)?.sharingState, appName: app.name)
            let message = matches.isEmpty ? "The selected Accessibility window's exact window ID is not available for capture."
                : "Several capture entries share the selected Accessibility window's exact ID."
            throw OpenCUError("SCREENSHOT_WINDOW_UNAVAILABLE", message + " A hidden window or a Stage Manager thumbnail cannot be captured; use activate_app to show it. No other window was captured.")
        }
        let selected = matches[0]
        let filter = SCContentFilter(desktopIndependentWindow: selected)
        let scale = CGFloat(filter.pointPixelScale)
        guard scale.isFinite, scale > 0,
              abs(filter.contentRect.width - bounds.width) <= 1,
              abs(filter.contentRect.height - bounds.height) <= 1 else {
            throw OpenCUError("SCREENSHOT_THUMBNAIL", "Stage Manager shows this window as a \(filter.contentRect.width) x \(filter.contentRect.height) point thumbnail instead of its \(bounds.width) x \(bounds.height) point window, and macOS provides no full image of it. Use activate_app to show the window, then read it again.")
        }
        let configuration = SCStreamConfiguration()
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        configuration.ignoreGlobalClipSingleWindow = true
        let resolvedPlan: ScreenshotGeometry.CapturePlan?
        if let downscaleTarget {
            resolvedPlan = nil
            configuration.width = max(1, Int(downscaleTarget.width.rounded()))
            configuration.height = max(1, Int(downscaleTarget.height.rounded()))
            configuration.scalesToFit = true
            configuration.captureResolution = .nominal
            configuration.shouldBeOpaque = true
        } else {
            let plan = try ScreenshotGeometry.plan(bounds: bounds, scale: scale, options: captureOptions ?? CaptureOptions())
            resolvedPlan = plan
            configuration.width = plan.captureWidth
            configuration.height = plan.captureHeight
            configuration.scalesToFit = true
            configuration.preservesAspectRatio = plan.lossless
            configuration.captureResolution = plan.lossless ? .best : .nominal
            if !plan.lossless { configuration.shouldBeOpaque = true }
        }
        if #available(macOS 14.2, *) { configuration.includeChildWindows = false }
        let image: CGImage
        try EngineResponsibility.requireCapture() // Recheck after asynchronous enumeration.
        do { image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) }
        catch {
            try WindowSharingPolicy.requireCapturable(sharingState: windowPresentation(windowID)?.sharingState, appName: app.name)
            throw OpenCUError("SCREENSHOT_FAILED", "Could not capture the selected window: \(error.localizedDescription)")
        }
        try requireCaptureAllowed?()
        try Task.checkCancellation()
        guard image.width == configuration.width, image.height == configuration.height,
              let currentBounds = axRect(window), sameBounds(currentBounds, bounds) else {
            throw OpenCUError("SCREENSHOT_GEOMETRY_MISMATCH", "The window geometry changed during capture. Read its state again before using coordinates.")
        }
        return (image, selected.windowID, image.width, image.height, resolvedPlan, "screenshot", nil)
    }

    private func recordOCRHistory(_ result: OCRResult) {
        if ocrHistoryBySignature[result.signature] == nil {
            ocrHistoryOrder.append(result.signature)
            if ocrHistoryOrder.count > 16 {
                let evicted = ocrHistoryOrder.removeFirst()
                ocrHistoryBySignature.removeValue(forKey: evicted)
            }
        }
        ocrHistoryBySignature[result.signature] = result.lines
    }

    private func recognizeCapturedWindow(
        image: CGImage,
        windowID: CGWindowID,
        bounds: CGRect,
        region: ScreenshotRegion?,
        source: String,
        hotFrameSequence: UInt64?,
        locateSubstring: String? = nil
    ) async throws -> OCRResult {
        if locateSubstring == nil, let seq = hotFrameSequence,
           let cached = lastOCRFrameCache,
           cached.sequence == seq,
           cached.windowID == windowID,
           sameBounds(cached.bounds, bounds),
           cached.region == region {
            return cached.result
        }
        let result = try await VisionOCR.recognize(
            image: image,
            windowSize: bounds.size,
            region: region,
            source: source,
            locateSubstring: locateSubstring
        )
        if locateSubstring == nil {
            recordOCRHistory(result)
            if let seq = hotFrameSequence {
                lastOCRFrameCache = (seq, windowID, bounds, region, result)
            }
        }
        return result
    }

    /// Runs live Vision OCR against the currently observed window (using the 1x virtual-display
    /// hot frame when available and unoccluded, falling back to `SCScreenshotManager`).
    func recognizeWindowOCR(
        snapshot: WindowSnapshot,
        region: ScreenshotRegion? = nil,
        locateSubstring: String? = nil,
        waitForFreshHotFrame: Bool = true
    ) async throws -> (result: OCRResult, liveBounds: CGRect) {
        guard let window = snapshot.window else {
            throw OpenCUError("NO_ACCESSIBLE_WINDOW", "OCR requires an open window.")
        }
        let liveBounds = axRect(window).flatMap { usableBounds($0) ? $0 : nil } ?? snapshot.bounds
        let liveWindowID = inputWindowID(app: snapshot.app, window: window) ?? snapshot.windowID
        let captured = try await captureCGImage(
            app: snapshot.app,
            window: window,
            windowID: liveWindowID,
            bounds: liveBounds,
            captureOptions: CaptureOptions(lossless: false, region: nil),
            waitForFreshHotFrame: waitForFreshHotFrame
        )
        let result = try await recognizeCapturedWindow(
            image: captured.image,
            windowID: captured.windowID,
            bounds: liveBounds,
            region: region,
            source: captured.source,
            hotFrameSequence: captured.hotFrameSequence,
            locateSubstring: locateSubstring
        )
        return (result, liveBounds)
    }

    /// Captures a compact 160x120 luma frame for `FrameGate` visual checks, reusing the 1x hot
    /// frame buffer (with zero-cost sequence caching while static) and falling back seamlessly
    /// to per-window `SCScreenshotManager` when outside the virtual display or occluded.
    func sampleLumaFrame(
        snapshot: WindowSnapshot,
        roi: RegionROI,
        waitForFreshHotFrame: Bool = false
    ) async throws -> LumaFrame? {
        guard let window = snapshot.window else { return nil }
        let liveBounds = axRect(window).flatMap { usableBounds($0) ? $0 : nil } ?? snapshot.bounds
        let liveWindowID = inputWindowID(app: snapshot.app, window: window) ?? snapshot.windowID
        let downscaleSize: CGSize?
        switch roi {
        case .pixels:
            downscaleSize = nil
        case .fullWindow, .normalized:
            downscaleSize = CGSize(width: LumaFrame.defaultWidth, height: LumaFrame.defaultHeight)
        }
        do {
            let captured = try await captureCGImage(
                app: snapshot.app,
                window: window,
                windowID: liveWindowID,
                bounds: liveBounds,
                downscaleTarget: downscaleSize,
                waitForFreshHotFrame: waitForFreshHotFrame
            )
            if let seq = captured.hotFrameSequence,
               let cached = lastLumaCache,
               cached.sequence == seq,
               cached.windowID == captured.windowID,
               sameBounds(cached.bounds, liveBounds),
               cached.roi == roi {
                return cached.frame
            }
            guard let frame = FrameGate.downscaleToLuma(image: captured.image, roi: roi) else { return nil }
            if let seq = captured.hotFrameSequence {
                lastLumaCache = (seq, captured.windowID, liveBounds, roi, frame)
            }
            return frame
        } catch let error as OpenCUError where error.code == "SCREENSHOT_FAILED" || error.code == "SCREENSHOT_GEOMETRY_MISMATCH" {
            return nil
        }
    }

    // MARK: - Local Wait & Native Batch Probing

    func windowIdentityString(window: AXUIElement?, windowID: CGWindowID?) -> String {
        if let windowID, windowID != kCGNullWindowID {
            return "wid:\(windowID)"
        }
        if let window {
            return "ax:\(CFHash(window))"
        }
        return "windowless"
    }

    private func dialogIdentity(_ element: AXUIElement, role: String, subrole: String?, title: String?, identifier: String?) -> String {
        "dlg:\(CFHash(element)):\(role):\(subrole ?? ""):\(identifier ?? ""):\(title ?? "")"
    }

    private func collectDialogText(_ element: AXUIElement) -> String? {
        var snippets: [String] = []
        if let title = axString(element, kAXTitleAttribute), !title.isEmpty { snippets.append(title) }
        if let desc = axString(element, kAXDescriptionAttribute), !desc.isEmpty, desc != snippets.first { snippets.append(desc) }
        let children = Array(axChildren(element).prefix(16))
        for child in children {
            if let role = axString(child, kAXRoleAttribute), role == kAXStaticTextRole {
                if let val = axString(child, kAXValueAttribute), !val.isEmpty {
                    snippets.append(val)
                } else if let t = axString(child, kAXTitleAttribute), !t.isEmpty {
                    snippets.append(t)
                }
            }
        }
        return snippets.isEmpty ? nil : snippets.joined(separator: " ")
    }

    private func collectDialogs(application: AXUIElement, window: AXUIElement?, inTree: [DialogSummary]) -> [DialogSummary] {
        var result = inTree
        var seen = Set(inTree.map(\.id))
        var candidates: [AXUIElement] = axWindows(application)
        if let focusedWin = elementAttribute(application, kAXFocusedWindowAttribute) {
            candidates.append(focusedWin)
        }
        if let window, let sheets = axValue(window, "AXSheets") as? [AXUIElement] {
            candidates.append(contentsOf: sheets)
        }
        for candidate in candidates {
            let role = axString(candidate, kAXRoleAttribute) ?? ""
            let subrole = axString(candidate, kAXSubroleAttribute)
            guard ChangeWatcherPolicy.isDialog(role: role, subrole: subrole) else { continue }
            let title = axString(candidate, kAXTitleAttribute)
            let identifier = axString(candidate, kAXIdentifierAttribute)
            let id = dialogIdentity(candidate, role: role, subrole: subrole, title: title, identifier: identifier)
            guard seen.insert(id).inserted else { continue }
            result.append(DialogSummary(
                id: id,
                role: role,
                subrole: subrole,
                title: title,
                identifier: identifier,
                text: collectDialogText(candidate)
            ))
        }
        return result
    }

    /// Lightweight scoped probe used by `wait_for_change` and inline `until`.
    /// Never runs full PNG/base64 encoding; downscales to 160x120 luma only when requested.
    func probeWindowState(
        snapshot: WindowSnapshot,
        scope: ScopeSelection<MacScopeRoot>.Selection?,
        captureLuma: Bool,
        roi: RegionROI,
        nowMs: Double
    ) async throws -> WindowStateProbe {
        try requireAccessibility()
        let app = snapshot.app
        let expectedID = windowIdentityString(window: snapshot.window, windowID: snapshot.windowID)
        guard !app.application.isTerminated,
              let running = NSRunningApplication(processIdentifier: app.pid),
              !running.isTerminated,
              running.launchDate == app.application.launchDate else {
            return WindowStateProbe(sameWindow: false, windowIdentity: "terminated", timestampMs: nowMs)
        }
        let application = AXUIElementCreateApplication(app.pid)
        AXUIElementSetMessagingTimeout(application, 0.5)

        guard let expectedWindow = snapshot.window else {
            let hasWindow = axSelectedWindow(application) != nil || !axWindows(application).isEmpty
            return WindowStateProbe(sameWindow: !hasWindow, windowIdentity: expectedID, timestampMs: nowMs)
        }

        // Verify the observed window itself is still alive.
        var roleRef: CFTypeRef?
        let liveAlive = AXUIElementCopyAttributeValue(expectedWindow, kAXRoleAttribute as CFString, &roleRef) == .success && roleRef != nil
        let selected = axSelectedWindow(application)
        let sameSelected = selected.map { CFEqual($0, expectedWindow) } ?? false
        let liveWindowID = liveAlive ? inputWindowID(app: app, window: expectedWindow) : nil
        let currentIdentity = windowIdentityString(window: liveAlive ? expectedWindow : selected, windowID: liveWindowID)

        let measuredBounds = liveAlive ? (axRect(expectedWindow) ?? snapshot.bounds) : snapshot.bounds
        let focused = elementAttribute(application, kAXFocusedUIElementAttribute)
        let scopePath = liveScopePath(scope?.root, window: liveAlive ? expectedWindow : nil, application: application)
        let tree = liveAlive ? accessibilityTree(
            window: expectedWindow,
            bounds: usableBounds(measuredBounds) ? measuredBounds : snapshot.bounds,
            application: application,
            focused: focused,
            expanded: expandedMenusPID == app.pid ? expandedMenus : [],
            scopePath: scopePath,
            includeMenuBar: false
        ) : (lines: [], elements: [:], paths: [:], traits: [:], summaries: [:], dialogs: [], webContent: false)

        let allDialogs = collectDialogs(application: application, window: liveAlive ? expectedWindow : nil, inTree: tree.dialogs)
        let orderedSummaries = tree.summaries.keys.sorted().compactMap { tree.summaries[$0] }

        var lumaFrame: LumaFrame?
        if captureLuma && liveAlive && sameSelected {
            lumaFrame = try await sampleLumaFrame(snapshot: snapshot, roi: roi)
        }

        return WindowStateProbe(
            sameWindow: liveAlive && sameSelected && currentIdentity == expectedID,
            windowIdentity: currentIdentity,
            elements: orderedSummaries,
            dialogs: allDialogs,
            lumaFrame: lumaFrame,
            timestampMs: nowMs
        )
    }

    /// Synchronous live verification between in-Swift `run_actions` steps.
    /// Refreshes elements only when a step uses semantic target matching (`needElements == true`).
    func checkBatchWindowState(
        for snapshot: WindowSnapshot,
        needElements: Bool
    ) throws -> (check: BatchWindowCheck, refreshedSnapshot: WindowSnapshot?) {
        try requireAccessibility()
        let app = snapshot.app
        guard !app.application.isTerminated,
              let running = NSRunningApplication(processIdentifier: app.pid),
              !running.isTerminated,
              running.launchDate == app.application.launchDate else {
            throw OpenCUError("STALE_APPLICATION", "The observed application exited or was replaced; get a new app state")
        }
        let application = AXUIElementCreateApplication(app.pid)
        AXUIElementSetMessagingTimeout(application, 0.5)

        guard let window = snapshot.window else {
            let hasWindow = axSelectedWindow(application) != nil || !axWindows(application).isEmpty
            let dialogs = collectDialogs(application: application, window: nil, inTree: [])
            return (
                BatchWindowCheck(sameWindow: !hasWindow, windowIdentity: "windowless", elements: [], dialogs: dialogs),
                nil
            )
        }

        var roleRef: CFTypeRef?
        let liveAlive = AXUIElementCopyAttributeValue(window, kAXRoleAttribute as CFString, &roleRef) == .success && roleRef != nil
        let selected = axSelectedWindow(application)
        let sameSelected = selected.map { CFEqual($0, window) } ?? false
        let liveWindowID = liveAlive ? inputWindowID(app: app, window: window) : nil
        let expectedID = windowIdentityString(window: window, windowID: snapshot.windowID)
        let currentID = windowIdentityString(window: liveAlive ? window : selected, windowID: liveWindowID)
        let sameWindow = liveAlive && sameSelected && currentID == expectedID

        if !needElements {
            let dialogs = collectDialogs(application: application, window: liveAlive ? window : nil, inTree: [])
            return (
                BatchWindowCheck(sameWindow: sameWindow, windowIdentity: currentID, elements: [], dialogs: dialogs),
                nil
            )
        }

        guard sameWindow else {
            let dialogs = collectDialogs(application: application, window: liveAlive ? window : nil, inTree: [])
            return (
                BatchWindowCheck(sameWindow: false, windowIdentity: currentID, elements: [], dialogs: dialogs),
                nil
            )
        }

        let liveBounds = axRect(window).flatMap { usableBounds($0) ? $0 : nil } ?? snapshot.bounds
        let focused = elementAttribute(application, kAXFocusedUIElementAttribute)
        let tree = accessibilityTree(
            window: window,
            bounds: liveBounds,
            application: application,
            focused: focused,
            expanded: expandedMenusPID == app.pid ? expandedMenus : [],
            scopePath: nil,
            includeMenuBar: true
        )
        let allDialogs = collectDialogs(application: application, window: window, inTree: tree.dialogs)
        let orderedSummaries = tree.summaries.keys.sorted().compactMap { tree.summaries[$0] }
        let refreshed = WindowSnapshot(
            app: app,
            window: window,
            bounds: liveBounds,
            windowID: liveWindowID ?? snapshot.windowID,
            elements: tree.elements,
            elementPaths: tree.paths,
            elementTraits: tree.traits,
            screenshotWidth: nil,
            screenshotHeight: nil,
            screenshotBounds: nil,
            windowIsOpaque: snapshot.windowIsOpaque,
            agentDesktopAdmitted: snapshot.agentDesktopAdmitted,
            elementSummaries: tree.summaries,
            activeDialogs: allDialogs
        )
        return (
            BatchWindowCheck(sameWindow: true, windowIdentity: currentID, elements: orderedSummaries, dialogs: allDialogs),
            refreshed
        )
    }

    /// How WindowServer presents the window: its composited size differs from the
    /// Accessibility size for a Stage Manager thumbnail, a hidden window is not on
    /// screen, and `kCGWindowSharingState == 0` identifies `NSWindowSharingNone`.
    private func windowPresentation(_ windowID: CGWindowID) -> (size: CGSize, onscreen: Bool, sharingState: Int?)? {
        guard let records = CGWindowListCopyWindowInfo(.optionIncludingWindow, windowID) as? [[String: Any]],
              let record = records.first(where: { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == windowID }),
              let dictionary = record[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: dictionary as CFDictionary) else { return nil }
        let sharing = (record[kCGWindowSharingState as String] as? NSNumber)?.intValue
        return (rect.size, record[kCGWindowIsOnscreen as String] as? Bool ?? false, sharing)
    }

    // Stage Manager can translate or scale rendered windows independently of AX
    // bounds. This OS-exported SPI links the actual AX window to its WindowServer
    // ID without guessing by title or geometry. Its availability and result are
    // checked at runtime; it is an explicit macOS compatibility boundary.
    private func inputWindowID(app: TargetApp, window: AXUIElement) -> CGWindowID? {
        var owner: pid_t = 0
        guard AXUIElementGetPid(window, &owner) == .success, owner == app.pid else { return nil }
        let framework = "/System/Library/Frameworks/ApplicationServices.framework/Frameworks/HIServices.framework/HIServices"
        guard let handle = dlopen(framework, RTLD_LAZY | RTLD_LOCAL) else { return nil }
        defer { dlclose(handle) }
        guard let address = dlsym(handle, "_AXUIElementGetWindow") else { return nil }
        typealias GetWindow = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> Int32
        let getWindow = unsafeBitCast(address, to: GetWindow.self)
        var windowID: CGWindowID = 0
        guard getWindow(window, &windowID) == AXError.success.rawValue, windowID != kCGNullWindowID else { return nil }
        return windowID
    }

    private func usableBounds(_ bounds: CGRect) -> Bool {
        [bounds.origin.x, bounds.origin.y, bounds.width, bounds.height].allSatisfy(\.isFinite)
            && bounds.width > 0 && bounds.height > 0
    }

    private func sameBounds(_ first: CGRect, _ second: CGRect) -> Bool {
        usableBounds(first) && usableBounds(second)
            && abs(first.minX - second.minX) <= 1 && abs(first.minY - second.minY) <= 1
            && abs(first.width - second.width) <= 1 && abs(first.height - second.height) <= 1
    }

    private func quoted(_ text: String, limit: Int = 2048) -> String {
        let value = text.count > limit ? String(text.prefix(limit)) + "… [truncated]" : text
        return String(reflecting: value)
    }
}
