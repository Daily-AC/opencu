import Foundation

/// Person-facing bundle strings only. Protocol text, codes and logs stay English.
struct PresenceStrings {
    let bundle: Bundle
    let language: String

    /// Follow the person's first preferred language. Unsupported languages use
    /// English, not a later Chinese preference or an implicit zh-Hant fallback.
    static func language(for preferences: [String]) -> String {
        let tag = (preferences.first ?? "en").replacingOccurrences(of: "_", with: "-").lowercased()
        let parts = tag.split(separator: "-").map(String.init)
        guard parts.first == "zh" else { return "en" }
        let subtags = parts.dropFirst().prefix { $0.count > 1 }
        if let script = subtags.first(where: { $0.count == 4 }) {
            return script == "hans" ? "zh-Hans" : "en"
        }
        return subtags.contains("cn") || subtags.contains("sg") ? "zh-Hans" : "en"
    }

    init(language: String? = nil, resources: Bundle = .main,
         preferredLanguages: [String] = Locale.preferredLanguages) {
        self.language = Self.language(for: language.map { [$0] } ?? preferredLanguages)
        if let path = resources.path(forResource: self.language, ofType: "lproj"), let localized = Bundle(path: path) {
            bundle = localized
        } else { bundle = resources }
    }
    func text(_ key: String) -> String { bundle.localizedString(forKey: key, value: key, table: "Presence") }
    func format(_ key: String, _ arguments: CVarArg...) -> String {
        String(format: text(key), arguments: arguments)
    }
}

/// A finite set of host status keys prevents raw engine error messages from being
/// displayed to the person without localization.
enum AgentDesktopStatusText: String, CaseIterable {
    case starting = "Starting…"
    case waiting = "Waiting for the next step"
    case watchOnly = "Watch only"
    case locked = "Paused while this Mac is locked"
    case confirmation = "Input paused for a macOS confirmation"
    case decision = "Your confirmation is needed"
    case reading = "Reading the window"
    case operating = "Agent is operating"
    case moving = "Moving the window"
    case thinking = "Thinking"
    case timedOut = "Wait timed out"
    case watching = "Waiting for a change"
    case delay = "Waiting on a timer"
    case stopping = "Stopping…"

    var active: Bool {
        switch self {
        case .reading, .operating, .moving, .watching, .delay, .thinking: return true
        default: return false
        }
    }
}

/// Native requests are serialized. Status/stop/cancel use a separate control
/// lane, so a health check must never replace a running wait or a human decision.
struct DesktopProgress {
    private var availability = AgentDesktopStatusText.starting
    private var operation: AgentDesktopStatusText?

    mutating func update(_ status: AgentDesktopStatusText) {
        guard availability != .stopping else { return }
        availability = status
        if status != .watchOnly { operation = nil }
    }

    mutating func work(_ status: AgentDesktopStatusText?) {
        guard availability == .watchOnly else { return }
        operation = status
    }

    // An interrupted hint never resumes behind a real tool or decision.
    mutating func thinking(_ active: Bool) -> Bool {
        let canStart = operation == nil || operation == .timedOut
        guard availability == .watchOnly, active ? canStart : operation == .thinking else { return false }
        operation = active ? .thinking : nil
        return true
    }

    func visible(awaitingDecision: Bool) -> AgentDesktopStatusText {
        guard availability == .watchOnly else { return availability }
        if awaitingDecision { return .decision }
        return operation ?? .waiting
    }
}
