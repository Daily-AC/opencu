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

    /// A single status in the upper right. Reserve the adjacent slot only when
    /// the action would land underneath it, never attach text to a moving cursor.
    func badge(size: CGSize, in picture: CGRect, below titleBar: CGFloat = 0) -> CGRect {
        var rect = CGRect(x: picture.maxX - size.width - 10, y: max(picture.minY, titleBar) + 10,
                          width: size.width, height: size.height)
        if let target, rect.insetBy(dx: -22, dy: -22).contains(Self.point(target, in: picture)) {
            rect.origin.x = max(picture.minX + 6, rect.minX - rect.width - 44)
        }
        return rect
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
