import Foundation

@main
struct PresenceLocalizationChecks {
    static func main() throws {
        var checks = 0
        func expect(_ value: Bool, _ reason: String) {
            precondition(value, reason)
            checks += 1
        }
        let resourceURL = URL(fileURLWithPath: CommandLine.arguments[1])
        let resources = Bundle(path: resourceURL.path)!
        func table(_ language: String) throws -> [String: String] {
            let data = try Data(contentsOf: resourceURL.appendingPathComponent("\(language).lproj/Presence.strings"))
            return try PropertyListSerialization.propertyList(from: data, format: nil) as! [String: String]
        }
        let english = try table("en"), chinese = try table("zh-Hans")
        expect(Set(english.keys) == Set(chinese.keys), "Every person-facing key must exist in both languages")
        expect(english.count >= 50, "The complete presence/setup/badge/desktop table is tested")
        let placeholder = try NSRegularExpression(pattern: "%@")
        for key in english.keys.sorted() {
            let en = english[key]!, zh = chinese[key]!
            expect(!en.isEmpty && !zh.isEmpty, "Missing translation: \(key)")
            let count: (String) -> Int = { placeholder.numberOfMatches(in: $0, range: NSRange($0.startIndex..., in: $0)) }
            expect(count(en) == count(zh), "Format arguments differ between languages: \(key)")
            for language in ["en", "zh-Hans"] {
                let strings = PresenceStrings(resources: resources, preferredLanguages: [language])
                expect(strings.text(key) == (language == "en" ? en : zh), "Actual bundle lookup failed for \(language): \(key)")
            }
        }
        let simplified = ["zh-Hans", "zh-Hans-CN", "zh-Hans-SG", "zh-CN", "zh-SG", "zh_CN", "ZH-hAnS", "zh-Hans-TW", "zh-CN-u-nu-hanidec"]
        for tag in simplified {
            let strings = PresenceStrings(resources: resources, preferredLanguages: [tag, "en"])
            expect(strings.language == "zh-Hans", "Expected Simplified Chinese for \(tag)")
            expect(strings.text("Stop") == "停止", "Stop must use chosen language for \(tag)")
            expect(strings.text("OpenCU agent desktop") == "OpenCU agent 桌面", "Host title must be localized for \(tag)")
        }
        for preferences in [[String](), ["en"], ["en-US", "zh-Hans"], ["fr", "zh-CN"], ["ja"], ["zh"], ["zh-TW"], ["zh-HK"], ["zh-Hant"], ["zh-Hant-CN"], ["zh-Latn-CN"], ["zh-u-rg-cnzzzz"]] {
            let strings = PresenceStrings(resources: resources, preferredLanguages: preferences)
            expect(strings.language == "en", "Only an explicitly preferred Simplified Chinese tag selects zh-Hans: \(preferences)")
            expect(strings.text("Stop") == "Stop", "English fallback must not accidentally choose Simplified Chinese")
        }
        let zh = PresenceStrings(resources: resources, preferredLanguages: ["zh-CN"])
        let en = PresenceStrings(resources: resources, preferredLanguages: ["en"])
        for (key, translation) in [("Move once", "挪过来一次"), ("Allow once", "允许一次"), ("Keep here", "留在原处"),
                                   ("agent desktop", "agent 桌面"), ("OpenCU Agent Display", "OpenCU agent 显示器"),
                                   ("Untitled window", "无标题窗口")] {
            expect(zh.text(key) == translation, "Owner-readable label: \(key)")
        }
        for action in DesktopAction.allCases {
            expect(english[action.label] != nil && chinese[action.label] != nil, "Every preview action has both translations")
            expect(!zh.text(action.label).contains("%") && !en.text(action.label).contains("%"), "Preview labels take no private arguments")
        }
        for status in AgentDesktopStatusText.allCases {
            expect(english[status.rawValue] != nil && chinese[status.rawValue] != nil, "Every host status/pause has both translations")
            expect(zh.text(status.rawValue) != en.text(status.rawValue), "Host status must not remain English")
            expect(!zh.text(status.rawValue).contains("%") && !en.text(status.rawValue).contains("%"),
                   "Status cannot interpolate input, window titles or host text")
        }
        var progress = DesktopProgress()
        func shows(_ status: AgentDesktopStatusText, decision: Bool = false) -> Bool {
            progress.visible(awaitingDecision: decision) == status
        }
        expect(shows(.starting) && !AgentDesktopStatusText.starting.active, "No activity before startup")
        progress.update(.watchOnly)
        expect(shows(.waiting) && !AgentDesktopStatusText.waiting.active, "An idle connection is not work")
        for work in [AgentDesktopStatusText.reading, .moving, .operating, .watching, .delay] {
            progress.work(work)
            progress.update(.watchOnly)
            expect(shows(work) && work.active, "A periodic desktop health check cannot erase the current operation")
            expect(shows(.decision, decision: true) && !AgentDesktopStatusText.decision.active,
                   "A pending human decision takes precedence over the caller")
            progress.work(nil)
            expect(shows(.waiting), "End, timeout or cancellation must return to neutral, never task success")
        }
        progress.work(.timedOut)
        expect(shows(.timedOut) && !AgentDesktopStatusText.timedOut.active, "A timeout is not work")
        expect(progress.thinking(true) && shows(.thinking), "The next block can interrupt a timeout notice")
        progress.update(.watchOnly)
        expect(shows(.thinking) && shows(.decision, decision: true), "A decision takes precedence")
        progress.work(.operating)
        expect(!progress.thinking(true) && !progress.thinking(false) && shows(.operating), "A tool owns its status")
        progress.work(nil)
        expect(shows(.waiting), "No stale thinking after input")
        for pause in [AgentDesktopStatusText.locked, .confirmation] {
            _ = progress.thinking(true)
            progress.update(pause)
            expect(!progress.thinking(true) && shows(pause), "Host events cannot override a pause")
            progress.update(.watchOnly)
            expect(shows(.waiting), "Unpause does not restore a thinking hint")
            progress.work(.watching)
            progress.update(pause)
            progress.work(.operating)
            expect(shows(pause) && !pause.active, "A late step cannot revive work during a pause")
            progress.update(.watchOnly)
            expect(shows(.waiting), "Unpausing must not resume a stale wait")
        }
        progress.work(.delay)
        progress.update(.stopping)
        progress.work(.reading)
        progress.update(.watchOnly)
        expect(shows(.stopping, decision: true) && !AgentDesktopStatusText.stopping.active,
               "Stop or EOF wins over late work, consent and monitor callbacks")
        let move = "Move ‘%@’ from %@ to the agent desktop? It will return when this desktop closes. The app stays open."
        let allow = "Allow this window for the agent? ‘%@’ from %@ is already on the agent display. OpenCU will not move or restore it."
        expect(zh.format(move, "草稿 100% %@", "测试应用") == "把「草稿 100% %@」（测试应用）挪到 agent 桌面？结束时会挪回原处，应用会继续开着。", "Consent preserves names, percent signs and promised return")
        expect(zh.format(allow, "草稿", "测试应用") == "允许 agent 操作「草稿」（测试应用）吗？它已在 agent 显示器上，OpenCU 不会挪动或还原它。", "Already-present window uses permission wording, not a move promise")
        expect(en.format(move, "Draft", "Fixture").contains("Move ‘Draft’ from Fixture"), "English format arguments stay in order")
        expect(zh.format("OpenCU is using %@", zh.text("agent desktop")) == "OpenCU 正在使用 agent 桌面", "Menu heading localizes the desktop target as well as its sentence")
        expect(zh.text("OpenCU is stopped") == "OpenCU 已停止", "Menu stopped state is localized")
        print("\(checks) presence/desktop localization checks passed (\(english.count) bilingual keys); no GUI, capture or input")
    }
}
