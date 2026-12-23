import AppKit

/// Local UI only. Changing this never answers the current window's pending card.
@MainActor
final class WindowMoveControl: NSStackView {
    private let checkbox: NSButton
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let strings: PresenceStrings
    private var lastRead: TimeInterval = 0
    var preferredWidth: CGFloat = 0 {
        didSet { detail.preferredMaxLayoutWidth = preferredWidth }
    }

    init(strings: PresenceStrings) {
        self.strings = strings
        checkbox = NSButton(checkboxWithTitle: strings.text("Always allow moves to the agent display"), target: nil, action: nil)
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 3
        checkbox.target = self
        checkbox.action = #selector(toggle)
        checkbox.font = .systemFont(ofSize: 13)
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        detail.maximumNumberOfLines = 0
        addArrangedSubview(checkbox)
        addArrangedSubview(detail)
        detail.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor).isActive = true
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        refresh(force: true)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func refresh(force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastRead >= 1 else { return }
        lastRead = now
        checkbox.state = WindowMovePreference.local.enabled ? .on : .off
        if force {
            detail.stringValue = strings.text("For future moves by all agents, across apps and sessions on this Mac.")
        }
    }

    @objc private func toggle() {
        let enabled = checkbox.state == .on
        // Only an interaction in this OpenCU window can turn the preference on.
        if enabled {
            guard let event = NSApp.currentEvent, event.window === window,
                  [.leftMouseDown, .leftMouseUp, .keyDown, .keyUp].contains(event.type) else {
                refresh(force: true)
                return
            }
        }
        let saved = WindowMovePreference.local.setEnabled(enabled)
        refresh(force: true)
        if !saved { detail.stringValue = strings.text("Could not save this preference. Check the setting before continuing.") }
    }
}
