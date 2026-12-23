import AppKit

/// Owns only the minimal menu-bar Stop status item and permission setup window.
/// Never draws overlay windows, runs 60 Hz timers, sends events, or activates targets.
@MainActor
final class PresenceController: NSObject, NSMenuDelegate, NSApplicationDelegate {
    private(set) var state = PresenceState()
    let setup = PermissionSetup()
    var desktopVisible = false {
        didSet {
            if desktopVisible {
                called(target: nil, name: PresenceStrings().text("agent desktop"))
                finishedCall()
            } else {
                if !trackingMenu { statusItem?.menu = makeMenu() }
                scheduleIdleDismiss()
            }
        }
    }
    var onStop: (() -> Void)?
    var onShowDesktop: (() -> Void)?
    var onPersonInteraction: (() -> Void)?

    private var statusItem: NSStatusItem?
    private var dismissTimer: Timer?
    private var targetName = ""
    private var prompted = false
    private var trackingMenu = false
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    override init() {
        super.init()
        NSApp.delegate = self
        setup.willShow = { [weak self] in self?.onPersonInteraction?() }
    }

    func beginCall(query: String) {
        let resolvedPID = AppTarget.processID(query).map(String.init)
        called(target: resolvedPID, name: targetName.isEmpty ? query : targetName)
    }

    func called(target: String?, name: String) {
        guard state.connected else { return }
        state.call(target: target ?? state.target ?? name, now: now)
        targetName = name
        dismissTimer?.invalidate()
        dismissTimer = nil
        if statusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            item.button?.image = Self.statusGlyph(size: NSSize(width: 18, height: 18))
            item.button?.setAccessibilityLabel("OpenCU")
            statusItem = item
        }
        if !trackingMenu { statusItem?.menu = makeMenu() }
    }

    func finishedCall() {
        state.finished(now: now)
        scheduleIdleDismiss()
    }

    nonisolated static func mark(origin: CGPoint, side: CGFloat) -> NSBezierPath {
        let vertices = [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0.357), CGPoint(x: 0.411, y: 0.411), CGPoint(x: 0.357, y: 1)]
        let path = NSBezierPath()
        for (index, vertex) in vertices.enumerated() {
            let point = CGPoint(x: origin.x + vertex.x * side, y: origin.y + vertex.y * side)
            if index == 0 { path.move(to: point) } else { path.line(to: point) }
        }
        path.close()
        path.lineJoinStyle = .round
        return path
    }

    static func statusGlyph(size: NSSize) -> NSImage {
        let image = NSImage(size: size, flipped: true) { rect in
            let side = min(rect.width, rect.height) * 0.74
            let origin = CGPoint(x: rect.midX - side * 0.46, y: rect.midY - side * 0.46)
            let path = mark(origin: origin, side: side)
            path.lineWidth = 1
            NSColor.black.setFill()
            NSColor.black.setStroke()
            path.fill()
            path.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }

    static func menu(strings: PresenceStrings, name: String, stopped: Bool, target: AnyObject? = nil,
                     stop: Selector? = nil, permissions: Selector? = nil, showDesktop: Selector? = nil) -> NSMenu {
        let menu = NSMenu()
        let status = stopped ? strings.text("OpenCU is stopped") : String(format: strings.text("OpenCU is using %@"), name)
        let heading = NSMenuItem(title: status, action: nil, keyEquivalent: "")
        heading.isEnabled = false
        menu.addItem(heading)
        if let showDesktop, !stopped {
            let show = NSMenuItem(title: strings.text("Show agent desktop"), action: showDesktop, keyEquivalent: "")
            show.target = target
            menu.addItem(show)
        }
        let stopItem = NSMenuItem(title: strings.text("Stop"), action: stop, keyEquivalent: "")
        stopItem.target = target
        stopItem.isEnabled = !stopped
        menu.addItem(stopItem)
        menu.addItem(.separator())
        let settings = NSMenuItem(title: strings.text("Permissions…"), action: permissions, keyEquivalent: "")
        settings.target = target
        menu.addItem(settings)
        menu.autoenablesItems = false
        return menu
    }

    private func makeMenu() -> NSMenu {
        let menu = Self.menu(strings: PresenceStrings(), name: targetName, stopped: state.stopped,
                             target: self, stop: #selector(stop), permissions: #selector(permissions),
                             showDesktop: desktopVisible ? #selector(showDesktop) : nil)
        menu.delegate = self
        return menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        trackingMenu = true
        dismissTimer?.invalidate()
        dismissTimer = nil
        onPersonInteraction?()
    }

    func menuDidClose(_ menu: NSMenu) {
        trackingMenu = false
        scheduleIdleDismiss()
    }

    @objc func stop() {
        state.stop()
        onPersonInteraction?()
        onStop?()
        // Update the existing menu after tracking ends, without reopening it.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.statusItem?.menu = self.makeMenu()
        }
    }

    @objc private func permissions() { setup.show(activate: true) }
    @objc private func showDesktop() { onShowDesktop?() }
    func applicationDidBecomeActive(_ notification: Notification) { if desktopVisible { onShowDesktop?() } }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if desktopVisible { onShowDesktop?() }
        return false
    }

    func permissionFailure(_ error: OpenCUError) -> OpenCUError {
        guard state.connected else { return error }
        guard ["ACCESSIBILITY_PERMISSION_REQUIRED", "SCREEN_RECORDING_PERMISSION_REQUIRED"].contains(error.code) else { return error }
        if !prompted { prompted = true; setup.show(activate: false) }
        return OpenCUError(error.code, error.message + (setup.isOpen
            ? " A setup window is open on the Mac. The person must allow access there; wait for them before trying again."
            : " The setup window was closed. Ask the person to open OpenCU Permissions or run opencu setup; do not retry on your own."))
    }

    private func scheduleIdleDismiss() {
        dismissTimer?.invalidate()
        dismissTimer = nil
        guard statusItem != nil, !desktopVisible, !trackingMenu else { return }
        guard let delay = state.menuDismissDelay(at: now) else { return }
        if delay <= 0 {
            removeStatusItemIfIdle()
            return
        }
        let timer = Timer(timeInterval: delay + 0.05, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.removeStatusItemIfIdle() }
        }
        RunLoop.main.add(timer, forMode: .common)
        dismissTimer = timer
    }

    private func removeStatusItemIfIdle() {
        dismissTimer?.invalidate()
        dismissTimer = nil
        guard !desktopVisible, !trackingMenu, !state.menuVisible(at: now), let item = statusItem else {
            scheduleIdleDismiss()
            return
        }
        NSStatusBar.system.removeStatusItem(item)
        statusItem = nil
    }

    func disconnect() {
        state.disconnect()
        dismissTimer?.invalidate()
        dismissTimer = nil
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
        setup.close()
    }
}
