import AppKit

/// A transparent child of the preview image. Never part of an SCStream frame or
/// an observed window. Draw only during a short transition, with one expiry timer.
@MainActor
final class AgentDesktopActivityView: NSView {
    private let strings = PresenceStrings()
    private var feedback: DesktopFeedback?
    private var timer: Timer?
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ action: DesktopAction, point: CGPoint?, display: CGRect) {
        feedback = DesktopFeedback(action, point: point, display: display, previous: feedback,
                                   now: now, reduceMotion: action == .drag || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        if action == .drag, timer != nil {
            // Drag delivery already paces redraws. Reuse the pending wake-up.
            needsDisplay = true
        } else { update() }
    }

    func clear() {
        timer?.invalidate(); timer = nil
        feedback = nil
        needsDisplay = true
    }

    private func update() {
        timer?.invalidate(); timer = nil
        needsDisplay = true
        guard let feedback else { return }
        let elapsed = now - feedback.began
        let remaining = DesktopFeedback.lifetime - elapsed
        guard remaining > 0 else { return }
        let animating = elapsed < feedback.travel || feedback.pulse(at: now) != nil
        let timer = Timer(timeInterval: animating ? 1.0 / 30 : remaining, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    override func draw(_ dirtyRect: NSRect) {
        let time = now
        guard let feedback, time - feedback.began < DesktopFeedback.lifetime,
              let size = (superview as? NSImageView)?.image?.size else { return }
        let picture = DesktopFeedback.picture(size: size, in: bounds)
        guard !picture.isEmpty else { return }
        picture.clip()
        let text = NSAttributedString(string: strings.text(feedback.action.rawValue), attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.white,
        ])
        let label = CGRect(x: picture.midX - text.size().width / 2, y: picture.maxY - 31,
                           width: text.size().width, height: text.size().height)
        NSColor.black.withAlphaComponent(0.76).setFill()
        NSBezierPath(roundedRect: label.insetBy(dx: -11, dy: -5), xRadius: 12, yRadius: 12).fill()
        text.draw(at: label.origin)

        guard let p = feedback.position(at: time) else { return }
        let tip = CGPoint(x: picture.minX + picture.width * p.x, y: picture.minY + picture.height * p.y)
        if let t = feedback.pulse(at: time) {
            let radius = 6 + 13 * t
            let ring = NSBezierPath(ovalIn: CGRect(x: tip.x - radius, y: tip.y - radius, width: radius * 2, height: radius * 2))
            NSColor.white.withAlphaComponent(1 - t).setStroke()
            ring.lineWidth = 4; ring.stroke()
            NSColor.systemBlue.withAlphaComponent(1 - t).setStroke()
            ring.lineWidth = 2; ring.stroke()
        }
        let mark = PresenceController.mark(origin: tip, side: 20)
        NSColor.white.setStroke()
        mark.lineWidth = 3; mark.stroke()
        NSColor(white: 0.09, alpha: 1).setFill(); mark.fill()
    }
}
