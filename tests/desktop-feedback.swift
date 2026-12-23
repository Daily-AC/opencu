import Foundation

/// Separate processes exercise cfprefsd with a disposable domain, never OpenCU's.
@main
struct DesktopFeedbackChecks {
    static func main() throws {
        let args = CommandLine.arguments
        if args.count == 3, let id = UUID(uuidString: args[1]) {
            let preference = domain(id)
            switch args[2] {
            case "enable": precondition(preference.setEnabled(true))
            case "restart": precondition(preference.enabled)
            case "disable": precondition(preference.setEnabled(false))
            default: preconditionFailure()
            }
            return
        }
        let id = UUID(), preference = domain(id)
        func store(_ value: CFPropertyList?) {
            CFPreferencesSetValue("AlwaysAllowWindowMoves" as CFString, value, preference.domain,
                                  kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            precondition(CFPreferencesSynchronize(preference.domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost))
        }
        defer { store(nil) }
        func child(_ command: String) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: args[0])
            process.arguments = [id.uuidString, command]
            try process.run()
            process.waitUntilExit()
            precondition(process.terminationStatus == 0)
        }
        precondition(!preference.enabled)
        try child("enable")
        precondition(preference.enabled)
        try child("restart")
        try child("disable")
        precondition(!preference.enabled, "An existing reader must see a revocation without restarting")
        for bad in ["true" as NSString, NSNumber(value: 1), ["enabled": true] as NSDictionary] as [CFPropertyList] {
            store(bad)
            precondition(!preference.enabled, "Only an actual preference boolean is an opt-in")
        }
        store(nil)
        precondition(!preference.enabled)

        let display = CGRect(x: -1728, y: 1117, width: 1728, height: 1080)
        let a = CGPoint(x: -1512, y: 1387), b = CGPoint(x: -216, y: 1927)
        let left = DesktopFeedback(.click, point: a, display: display, previous: nil, now: 1, reduceMotion: false)
        precondition(left.travel == 0 && left.target == CGPoint(x: 0.125, y: 0.25))
        let right = DesktopFeedback(.click, point: b, display: display, previous: left, now: 2, reduceMotion: false)
        precondition(right.travel > 0 && right.travel <= 0.25)
        let halfway = right.position(at: 2 + right.travel / 2)!
        precondition(abs(halfway.x - 0.5) < 0.0001 && abs(halfway.y - 0.5) < 0.0001)
        precondition(right.pulse(at: 2) != nil && right.pulse(at: 2.26) == nil)
        precondition(right.position(at: 2.5) == CGPoint(x: 0.875, y: 0.75))
        let drag = DesktopFeedback(.drag, point: a, display: display, previous: right, now: 3, reduceMotion: false)
        precondition(drag.travel == 0 && drag.target == left.target && drag.pulse(at: 3) == nil)
        let scroll = DesktopFeedback(.scroll, point: b, display: display, previous: drag, now: 4, reduceMotion: true)
        precondition(scroll.travel == 0 && scroll.pulse(at: 4) == nil)
        for action in DesktopAction.allCases {
            let category = DesktopFeedback(action, point: nil, display: display, previous: right, now: 4, reduceMotion: false)
            precondition(category.target == nil && category.pulse(at: 4) == nil)
        }
        let invalid = DesktopFeedback(.click, point: .zero, display: display, previous: right, now: 5, reduceMotion: false)
        precondition(invalid.target == nil && invalid.pulse(at: 5) == nil)
        let square = CGRect(x: 0, y: 0, width: 400, height: 400)
        let wide = CGRect(x: 0, y: 0, width: 800, height: 250)
        for pixels in [CGSize(width: 800, height: 500), CGSize(width: 1600, height: 1000)] {
            precondition(DesktopFeedback.picture(size: pixels, in: square) == CGRect(x: 0, y: 75, width: 400, height: 250))
            precondition(DesktopFeedback.picture(size: pixels, in: wide) == CGRect(x: 200, y: 0, width: 400, height: 250))
        }
        let down = DesktopFeedback(.press, point: b, display: display, previous: left, now: 1.3, reduceMotion: false)
        precondition(down.position(at: 1.3) == left.target && down.position(at: 1.4) != left.target)
        precondition(down.scale(at: 1.4) < 1 && down.pulse(at: 1.4) == nil)
        precondition(down.nextUpdate(at: 5) == nil && down.opacity(at: 5) == 1, "A long hold is still and does not pulse")
        let up = DesktopFeedback(.click, point: b, display: display, previous: down, now: 1.34, reduceMotion: false)
        precondition(up.position(at: 1.34) == down.position(at: 1.34), "Release never restarts or jumps the cursor")
        precondition(up.pulse(at: 1.35) != nil && up.position(at: 1.35) != up.target, "A quick tap marks its destination while travelling")
        precondition(up.scale(at: 1.5) == 1)
        let interrupted = DesktopFeedback(.press, point: a, display: display, previous: up, now: 1.39, reduceMotion: false)
        precondition(interrupted.start == up.position(at: 1.39) && interrupted.pulse(at: 1.39) == nil)
        precondition((0.01...0.99).contains(up.opacity(at: 2.51)) && up.opacity(at: 2.6) == 0 && up.nextUpdate(at: 2.6) == nil)
        let fresh = DesktopFeedback(.press, point: a, display: display, previous: up, now: 3, reduceMotion: false)
        precondition(fresh.start == fresh.target, "No ghost flight after disappearing")
        let reduced = DesktopFeedback(.press, point: b, display: display, previous: left, now: 1.3, reduceMotion: true)
        precondition(reduced.start == reduced.target && reduced.scale(at: 1.35) == 1 && reduced.nextUpdate(at: 1.35) == nil)
        let top = DesktopFeedback(.click, point: CGPoint(x: -14, y: 1131), display: display,
                                  previous: nil, now: 1, reduceMotion: false)
        for bounds in [square, wide] {
            let image = DesktopFeedback.picture(size: display.size, in: bounds)
            var layout = DesktopBadgePlacement()
            let badge = layout.frame(size: CGSize(width: 72, height: 24), in: image, below: 32,
                                     feedback: top, at: 1)!
            precondition(image.contains(badge) && badge.minY >= 32)
            precondition(badge.maxX < DesktopFeedback.point(top.target!, in: image).x)
            for x in [image.minX + 1, image.maxX - 1] {
                for y in [image.minY + 1, image.maxY - 1] {
                    let tip = CGPoint(x: x, y: y)
                    let transform = DesktopFeedback.markTransform(tip: tip, side: 17, in: image)
                    precondition(transform.transform(.zero as CGPoint) == tip)
                    precondition(image.contains(transform.transform(CGPoint(x: 17, y: 17))), "Wings never point out of a corner")
                }
            }
        }
        checkBadgePlacement()
        print("Desktop preference, revocation, contact/release, interruption, fade, badge tracking, edge and resize checks passed")
    }

    static func checkBadgePlacement() {
        let display = CGRect(x: -1400, y: 900, width: 1600, height: 1000)
        let image = CGRect(x: 40, y: 12, width: 400, height: 250)
        let size = CGSize(width: 36, height: 19)
        var layout = DesktopBadgePlacement()
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: display.minX + x * 4, y: display.minY + y * 4)
        }
        func distance(_ rect: CGRect, _ p: CGPoint) -> CGFloat {
            hypot(max(0, p.x - rect.maxX, rect.minX - p.x), max(0, p.y - rect.maxY, rect.minY - p.y))
        }
        func badge(_ event: DesktopFeedback, _ time: Double) -> CGRect {
            let rect = layout.frame(size: size, in: image, below: 32, feedback: event, at: time)!
            precondition(image.contains(rect) && rect.minY >= 32)
            if let pos = event.position(at: time), let target = event.target {
                let gap = distance(rect, DesktopFeedback.point(pos, in: image))
                precondition((16...21).contains(gap), "Label must accompany the drawn tip, including mid-flight")
                precondition(distance(rect, DesktopFeedback.point(target, in: image)) >= 16, "Keep the actual click ring clear")
            }
            return rect
        }
        let start = DesktopFeedback(.click, point: point(70, 70), display: display, previous: nil, now: 1, reduceMotion: false)
        let rect = badge(start, 1)
        precondition(rect.minX > 110 && rect.minY > 82, "Default to the lower right")
        let tap = DesktopFeedback(.click, point: point(396, 246), display: display, previous: start, now: 1.1, reduceMotion: false)
        for i in 0...20 { _ = badge(tap, 1.1 + Double(i) * 0.01) }
        let corner = badge(tap, 1.4)
        precondition(corner.maxX < 436 && corner.maxY < 258)
        let reverse = DesktopFeedback(.press, point: point(20, 42), display: display, previous: tap, now: 1.18, reduceMotion: false)
        for i in 0...20 { _ = badge(reverse, 1.18 + Double(i) * 0.01) }
        for (i, x) in [352, 348, 351, 345, 352, 326].enumerated() {
            let drag = DesktopFeedback(.drag, point: point(CGFloat(x), 125), display: display, previous: nil,
                                       now: Double(i + 2), reduceMotion: false)
            let rect = badge(drag, Double(i + 2))
            precondition((rect.maxX < CGFloat(x + 40)) == (i < 5), "Do not alternate sides at an edge")
            precondition(rect.midY == image.minY + 125, "Center the drag label between the heading and scale")
        }
        // Move both ways through the top constraint. There must be no vertical
        // flip, even with the clean-view title bar covering part of the image.
        for (i, y) in [64, 49, 43, 37, 25, 21, 37, 43, 49, 64].enumerated() {
            let t = Double(i + 12)
            let drag = DesktopFeedback(.drag, point: point(i < 5 ? 3 : 397, CGFloat(y)), display: display,
                                       previous: nil, now: t, reduceMotion: false)
            let rect = badge(drag, t)
            let tip = DesktopFeedback.point(drag.target!, in: image)
            precondition(rect.minY == max(36, tip.y - size.height / 2))
            let clearance = max(rect.minX - tip.x, tip.x - rect.maxX)
            precondition(abs(clearance - hypot(11, 13)) < 0.001, "Preserve lateral clearance even when clamped")
        }
        let typing = DesktopFeedback(.type, point: point(70, 70), display: display, previous: tap, now: 9, reduceMotion: false)
        let key = badge(typing, 9)
        precondition(typing.target == nil && key.maxX > image.maxX - 12 && key.minY <= 44)
        precondition(layout.frame(size: size, in: CGRect(x: 0, y: 0, width: 20, height: 10),
                                  below: 0, feedback: tap, at: 1.2) == nil)
    }

    static func domain(_ id: UUID) -> WindowMovePreference {
        WindowMovePreference(domain: "dev.opencu.test.\(id.uuidString)" as CFString)
    }
}
