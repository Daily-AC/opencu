import Foundation

/// One local preference shared by setup and independent launchd workers. Read the
/// exact user domain, never argument/global defaults or a caller-supplied suite.
struct WindowMovePreference {
    static let local = WindowMovePreference(domain: "dev.opencu.engine" as CFString)
    let domain: CFString
    private let key = "AlwaysAllowWindowMoves" as CFString

    private func synchronize() -> Bool {
        CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }

    var enabled: Bool {
        guard synchronize(),
              let value = CFPreferencesCopyValue(key, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost),
              CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
        return CFEqual(value, kCFBooleanTrue)
    }

    func setEnabled(_ enabled: Bool) -> Bool {
        CFPreferencesSetValue(key, enabled ? kCFBooleanTrue : kCFBooleanFalse,
                              domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        return synchronize() && self.enabled == enabled
    }
}
