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
        precondition(right.pulse(at: 2) == nil && right.pulse(at: 2.26) != nil && right.pulse(at: 3) == nil)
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
        print("Desktop preference, cross-process revocation, motion, pulse and resize checks passed")
    }

    static func domain(_ id: UUID) -> WindowMovePreference {
        WindowMovePreference(domain: "dev.opencu.test.\(id.uuidString)" as CFString)
    }
}
