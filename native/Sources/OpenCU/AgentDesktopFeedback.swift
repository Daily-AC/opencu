import Foundation
import CoreGraphics

/// The complete vocabulary that may leave input delivery for the preview. There
/// is deliberately no field for a key, value, title, clipboard or AX description.
enum DesktopAction: String, CaseIterable {
    case press, click = "Click", scroll = "Scroll", drag = "Drag", key = "Key press"
    case type = "Typing", paste = "Paste", set = "Set", select = "Select text", secondary = "Perform"

    // Keep one label through the down/up pair, including short taps.
    var label: String { self == .press ? Self.click.rawValue : rawValue }
}

struct DesktopFeedback {
    let action: DesktopAction
    let start: CGPoint?
    let target: CGPoint?
    let began: TimeInterval
    let updated: TimeInterval
    let travel: TimeInterval
    let reduceMotion: Bool
    static let pulseDuration = 0.24
    static let lifetime = 1.25
    static let fade = 0.16

    init(_ action: DesktopAction, point: CGPoint?, display: CGRect, previous: DesktopFeedback?,
         now: TimeInterval, reduceMotion: Bool) {
        self.action = action
        self.reduceMotion = reduceMotion
        updated = now
        // Both Quartz and our flipped view have a top-left origin. Store fractions
        // of the owned display, independent of capture resolution and Retina scale.
        guard let point, display.width > 0, display.height > 0, display.contains(point),
              [.press, .click, .scroll, .drag].contains(action) else {
            began = now; start = nil; target = nil; travel = 0
            return
        }
        let end = CGPoint(x: (point.x - display.minX) / display.width, y: (point.y - display.minY) / display.height)
        target = end
        // A quick release must not restart the flight or move the click mark to
        // an interpolated position. Drags already follow actual posted samples.
        if !reduceMotion, action == .click, let previous, previous.action == .press, previous.target == end {
            began = previous.began; start = previous.start; travel = previous.travel
            return
        }
        began = now
        if !reduceMotion, action != .drag, let previous, previous.opacity(at: now) > 0,
           let from = previous.position(at: now), from != end {
            start = from
            travel = min(0.18, 0.065 + 0.15 * hypot(end.x - from.x, end.y - from.y))
        } else {
            start = end; travel = 0
        }
    }

    func position(at now: TimeInterval) -> CGPoint? {
        guard let start, let target, travel > 0 else { return target }
        let t = min(1, max(0, (now - began) / travel))
        let f = t * t * (3 - 2 * t)
        return CGPoint(x: start.x + (target.x - start.x) * f, y: start.y + (target.y - start.y) * f)
    }

    func pulse(at now: TimeInterval) -> Double? {
        guard action == .click, target != nil else { return nil }
        let t = (now - updated) / Self.pulseDuration
        return (0..<1).contains(t) ? t : nil
    }

    func opacity(at now: TimeInterval) -> CGFloat {
        if action == .press { return 1 }
        return min(1, max(0, (updated + Self.lifetime - now) / Self.fade))
    }

    func scale(at now: TimeInterval) -> CGFloat {
        guard !reduceMotion else { return 1 }
        if action == .press { return 1 - 0.16 * min(1, max(0, (now - began) / 0.06)) }
        if action == .click && began < updated {
            let depth = 0.16 * min(1, (updated - began) / 0.06)
            return 1 - depth * max(0, 1 - (now - updated) / 0.11)
        }
        return 1
    }

    /// Do not run a frame timer while holding still, waiting for mouse-up or idle.
    func nextUpdate(at now: TimeInterval) -> TimeInterval? {
        let frame = 1.0 / 60
        if now < began + travel || pulse(at: now) != nil { return frame }
        if action == .press { return !reduceMotion && now < began + 0.06 ? frame : nil }
        let remaining = updated + Self.lifetime - now
        if remaining <= 0 { return nil }
        return remaining > Self.fade ? remaining - Self.fade : frame
    }

    static func point(_ fraction: CGPoint, in picture: CGRect) -> CGPoint {
        CGPoint(x: picture.minX + picture.width * fraction.x, y: picture.minY + picture.height * fraction.y)
    }

    /// Point the wings inward at edges. The tip is always the exact screen point.
    static func markTransform(tip: CGPoint, side: CGFloat, in picture: CGRect) -> AffineTransform {
        AffineTransform(m11: tip.x + side + 2 > picture.maxX ? -1 : 1, m12: 0,
                        m21: 0, m22: tip.y + side + 2 > picture.maxY ? -1 : 1,
                        tX: tip.x, tY: tip.y)
    }

    static func picture(size: CGSize, in bounds: CGRect) -> CGRect {
        guard size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        let w = size.width * scale, h = size.height * scale
        return CGRect(x: bounds.midX - w / 2, y: bounds.midY - h / 2, width: w, height: h)
    }
}

/// Position one category label in preview points. Keep a chosen side through a
/// flight (including release), and use extra clearance to switch back near edges.
struct DesktopBadgePlacement {
    private var left = false
    private var above = false
    private var flight: TimeInterval?

    mutating func frame(size: CGSize, in picture: CGRect, below titleBar: CGFloat,
                        feedback: DesktopFeedback, at time: TimeInterval) -> CGRect? {
        let top = max(picture.minY, titleBar)
        let safe = CGRect(x: picture.minX, y: top, width: picture.width,
                          height: max(0, picture.maxY - top)).insetBy(dx: 4, dy: 4)
        guard safe.width >= size.width, safe.height >= size.height else { return nil }
        guard let position = feedback.position(at: time), let destination = feedback.target else {
            self = DesktopBadgePlacement()
            return CGRect(x: safe.maxX - size.width, y: safe.minY, width: size.width, height: size.height)
        }
        let tip = DesktopFeedback.point(position, in: picture)
        let landing = DesktopFeedback.point(destination, in: picture)
        let sameFlight = flight == feedback.began
        flight = feedback.began
        // Center drag feedback on the pointer row. Aligning its bottom with the
        // tip clips headings on compact previews. Keep the same lateral gap.
        let dragging = feedback.action == .drag
        let dx: CGFloat = dragging ? hypot(11, 13) : 11
        let dy: CGFloat = dragging ? -size.height / 2 : 13
        func reverse(_ flipped: Bool, _ forward: CGFloat, _ backward: CGFloat, _ space: CGFloat) -> Bool {
            if backward < space { return false }
            return forward < space || (flipped && (sameFlight || forward < space + 12))
        }
        let l = reverse(left, safe.maxX - tip.x, tip.x - safe.minX, size.width + dx)
        let a = dragging || reverse(above, safe.maxY - tip.y, tip.y - safe.minY, size.height + dy)
        for (onLeft, onTop) in [(l, a), (!l, a), (l, !a), (!l, !a)] {
            let x = tip.x + (onLeft ? -size.width - dx : dx)
            let y = tip.y + (onTop ? -size.height - dy : dy)
            let rect = CGRect(x: min(safe.maxX - size.width, max(safe.minX, x)),
                              y: min(safe.maxY - size.height, max(safe.minY, y)),
                              width: size.width, height: size.height)
            // An early release paints its ring at the real endpoint while the
            // displayed tip is still catching up. Keep both locations clear.
            func clears(_ p: CGPoint) -> Bool {
                let xGap = max(0, rect.minX - p.x, p.x - rect.maxX)
                let yGap = max(0, rect.minY - p.y, p.y - rect.maxY)
                return hypot(xGap, yGap) >= 16
            }
            guard clears(tip), clears(landing) else { continue }
            left = onLeft; above = onTop
            return rect
        }
        // No safe space in an unusually tiny crop: prefer the exact pointer.
        return nil
    }
}
