import AppKit

/// Local-only feedback for an in-flight desktop operation. The transparent
/// center and the pointer's separate view keep the target and its label legible.
@MainActor
final class AgentDesktopBorder: NSView {
    private var timer: Timer?
    private var began: TimeInterval = 0
    private var reduced = false
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func pause() {
        timer?.invalidate()
        timer = nil
    }

    func show(_ active: Bool) {
        guard active, window?.isMiniaturized == false else {
            pause()
            if !isHidden { isHidden = true }
            return
        }
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !isHidden && reduced == still && (still || timer != nil) { return }
        pause()
        reduced = still
        if isHidden { began = now }
        isHidden = false
        needsDisplay = true
        guard !still else { return }
        let timer = Timer(timeInterval: 1 / 24.0, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, self.window != nil else { timer.invalidate(); return }
                self.needsDisplay = true
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !isHidden, let size = (superview as? NSImageView)?.image?.size,
              let ctx = NSGraphicsContext.current?.cgContext else { return }
        let picture = DesktopFeedback.picture(size: size, in: bounds)
        guard !picture.isEmpty else { return }
        let depth = min(36, min(picture.width, picture.height) * 0.10)
        guard depth >= 2 else { return }
        let blue = NSColor.systemBlue
        let colors = [blue.cgColor, blue.withAlphaComponent(0).cgColor] as CFArray
        guard let wash = CGGradient(colorsSpace: nil, colors: colors, locations: nil) else { return }
        let elapsed = now - began
        let phase = reduced ? 0 : elapsed * (2 * Double.pi / 4.8)
        // A short read should not flash a full-strength border.
        let strength = reduced ? 1 : min(1, elapsed / 0.14)
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.clip(to: picture)
        ctx.translateBy(x: picture.minX, y: picture.minY)
        for side in 0..<4 {
            let length = side.isMultiple(of: 2) ? picture.width : picture.height
            let angle = phase - Double(side) * .pi / 2
            ctx.saveGState()
            ctx.clip(to: CGRect(x: 0, y: 0, width: length, height: depth))
            ctx.setAlpha(reduced ? 0.26 : strength * (0.26 + 0.10 * cos(angle)))
            ctx.drawLinearGradient(wash, start: .zero, end: CGPoint(x: 0, y: depth), options: [])
            if !reduced {
                ctx.saveGState()
                ctx.translateBy(x: length * (0.5 + 0.42 * sin(angle)), y: 0)
                ctx.scaleBy(x: length * 0.53, y: depth)
                ctx.setAlpha(strength * 0.40)
                ctx.drawRadialGradient(wash, startCenter: .zero, startRadius: 0,
                                       endCenter: .zero, endRadius: 1, options: [])
                ctx.restoreGState()
            }
            ctx.setFillColor(NSColor.white.cgColor)
            for row in 0..<3 {
                let y = 3 + CGFloat(row) * 5
                ctx.setAlpha(strength * (0.58 - 0.16 * CGFloat(row)) * (reduced ? 0.65 : 0.82 + 0.18 * sin(angle)))
                for x in stride(from: depth / 2, to: length - depth / 2, by: 5) {
                    ctx.addEllipse(in: CGRect(x: x, y: y, width: 1, height: 1))
                }
                ctx.fillPath()
            }
            ctx.restoreGState()
            ctx.translateBy(x: length, y: 0)
            ctx.rotate(by: .pi / 2)
        }
    }
}
