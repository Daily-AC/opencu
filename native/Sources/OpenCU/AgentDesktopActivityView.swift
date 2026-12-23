import AppKit

/// A transparent child of the preview image. Never part of an SCStream frame or
/// an observed window. Draw only during a transition or for new drag samples.
@MainActor
final class AgentDesktopActivityView: NSView {
    private let strings = PresenceStrings()
    private var feedback: DesktopFeedback?
    private var placement = DesktopBadgePlacement()
    private var timer: Timer?
    var titleBarInset: CGFloat = 0 {
        didSet { if oldValue != titleBarInset { needsDisplay = true } }
    }
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ action: DesktopAction, point: CGPoint?, display: CGRect) {
        if feedback?.opacity(at: now) == 0 { placement = DesktopBadgePlacement() }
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
        placement = DesktopBadgePlacement()
        needsDisplay = true
    }

    private func update() {
        timer?.invalidate(); timer = nil
        needsDisplay = true
        guard let delay = feedback?.nextUpdate(at: now) else { return }
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    override func draw(_ dirtyRect: NSRect) {
        let time = now
        guard let feedback, feedback.opacity(at: time) > 0,
              let size = (superview as? NSImageView)?.image?.size else { return }
        let picture = DesktopFeedback.picture(size: size, in: bounds)
        guard !picture.isEmpty else { return }
        picture.clip()
        let context = NSGraphicsContext.current?.cgContext
        let alpha = feedback.opacity(at: time)
        if alpha < 1 {
            context?.setAlpha(alpha)
            context?.beginTransparencyLayer(auxiliaryInfo: nil)
        }
        defer { if alpha < 1 { context?.endTransparencyLayer() } }

        let text = NSAttributedString(string: strings.text(feedback.action.label), attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.white,
        ])
        let labelSize = CGSize(width: text.size().width + 14, height: text.size().height + 5)
        if let badge = placement.frame(size: labelSize, in: picture, below: bounds.minY + titleBarInset,
                                       feedback: feedback, at: time) {
            NSColor(white: 0.12, alpha: 0.93).setFill()
            NSBezierPath(roundedRect: badge, xRadius: badge.height / 2, yRadius: badge.height / 2).fill()
            text.draw(at: CGPoint(x: badge.minX + 7, y: badge.minY + 2.5))
        }

        guard let p = feedback.position(at: time) else { return }
        let tip = DesktopFeedback.point(p, in: picture)
        if let t = feedback.pulse(at: time), let target = feedback.target {
            let landing = DesktopFeedback.point(target, in: picture)
            let radius = feedback.reduceMotion ? 8 : 5 + 8 * t
            let ring = NSBezierPath(ovalIn: CGRect(x: landing.x - radius, y: landing.y - radius,
                                                   width: radius * 2, height: radius * 2))
            NSColor.white.withAlphaComponent(1 - t).setStroke()
            ring.lineWidth = 3; ring.stroke()
            NSColor.systemBlue.withAlphaComponent(1 - t).setStroke()
            ring.lineWidth = 1.5; ring.stroke()
        }
        let side: CGFloat = 12
        let mark = PresenceController.mark(origin: .zero, side: side * feedback.scale(at: time))
        mark.transform(using: DesktopFeedback.markTransform(tip: tip, side: side, in: picture))
        let halo = NSShadow()
        halo.shadowColor = NSColor.white.withAlphaComponent(0.28)
        halo.shadowOffset = .zero
        halo.shadowBlurRadius = 4
        halo.set()
        NSColor.white.setStroke()
        mark.lineWidth = 2; mark.stroke()
        NSColor(white: 0.09, alpha: 1).setFill(); mark.fill()
    }
}
