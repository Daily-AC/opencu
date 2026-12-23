import Foundation
import CoreGraphics

/// The complete vocabulary that may leave input delivery for the preview. There
/// is deliberately no field for a key, value, title, clipboard or AX description.
enum DesktopAction: String, CaseIterable {
    case click = "Click", scroll = "Scroll", drag = "Drag", key = "Key press"
    case type = "Typing", paste = "Paste", set = "Set", select = "Select text", secondary = "Perform"
}

struct DesktopFeedback {
    let action: DesktopAction
    let start: CGPoint?
    let target: CGPoint?
    let began: TimeInterval
    let travel: TimeInterval
    static let pulseDuration = 0.32
    static let lifetime = 1.25

    init(_ action: DesktopAction, point: CGPoint?, display: CGRect, previous: DesktopFeedback?,
         now: TimeInterval, reduceMotion: Bool) {
        self.action = action
        began = now
        // Both Quartz and our flipped view have a top-left origin. Store fractions
        // of the owned display, independent of capture resolution and Retina scale.
        guard let point, display.width > 0, display.height > 0, display.contains(point),
              [.click, .scroll, .drag].contains(action) else {
            start = nil; target = nil; travel = 0
            return
        }
        let end = CGPoint(x: (point.x - display.minX) / display.width, y: (point.y - display.minY) / display.height)
        target = end
        // Drag samples already follow the real posted path. Never fly in from a
        // made-up origin, or infer a location for a coordinate-free AX action.
        if !reduceMotion, action != .drag, let previous, now - previous.began < 10,
           let from = previous.position(at: now), from != end {
            start = from
            travel = min(0.24, 0.08 + 0.21 * hypot(end.x - from.x, end.y - from.y))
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
        let t = (now - began - travel) / Self.pulseDuration
        return (0..<1).contains(t) ? t : nil
    }

    static func picture(size: CGSize, in bounds: CGRect) -> CGRect {
        guard size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        let w = size.width * scale, h = size.height * scale
        return CGRect(x: bounds.midX - w / 2, y: bounds.midY - h / 2, width: w, height: h)
    }
}
