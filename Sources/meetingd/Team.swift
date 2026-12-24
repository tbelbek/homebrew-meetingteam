import Foundation

/// Team edition switches. Both default OFF, so a teammate gets: detection, recording, local transcript,
/// summary. `personal` re-enables the full pipeline (Defter/ledger, trees, clouds, prep packs, research
/// sessions, pages, extra MCP tools): `defaults write com.eliq.meetingteam personalFeatures -bool true`.
enum Team {
    static var personal: Bool { UserDefaults.standard.bool(forKey: "personalFeatures") }
    /// "en" | "tr", picked in the menu: a new recording and its transcript run only in this language.
    static var language: String { UserDefaults.standard.string(forKey: "meetingLanguage") == "tr" ? "tr" : "en" }
    /// A recorded meeting keeps its own language, whatever the menu says now. None saved = from before the
    /// setting, when every meeting was English. (Personal edition: picked or detected per meeting, may be nil.)
    static func language(of m: MeetingMeta?) -> String? { personal ? m?.language : m?.language ?? "en" }
    static func languageName(_ l: String) -> String { l == "tr" ? "Turkish" : "English" }
    /// Live assistant cards (`claude -p` reads the transcript while the meeting runs). Menu toggle.
    static var cardsOn: Bool { UserDefaults.standard.bool(forKey: "liveCards") }

    /// Background Claude work in team (ledger review, prep, topics, clouds) on the colleague's own account.
    /// Menu toggle, registered ON at launch (`registerDefaults`). Personal edition: always on, as before.
    static var backgroundOn: Bool { personal || UserDefaults.standard.bool(forKey: "claudeBackground") }
    static func registerDefaults() { UserDefaults.standard.register(defaults: ["claudeBackground": true]) }

    /// Team has no company split: every ledger entry, topic tree and cloud sits under this one company.
    static let firma = "work"
    static var firmas: [String] { personal ? ["acme", "globex"] : [firma] }

    private static let logLock = NSLock()
    private static var said = Set<String>()
    private static func once(_ key: String, _ line: String) {
        logLock.lock(); let first = said.insert(key).inserted; logLock.unlock()
        if first { Log.line(line) }
    }
    /// May a background Claude job run now? Off (toggle) or no claude CLI → false, with one log line per launch.
    static func background(_ job: String) -> Bool {
        guard backgroundOn else { once("off", "arka plan Claude işleri kapalı (menü): \(job) atlandı"); return false }
        guard FileManager.default.isExecutableFile(atPath: Brain.claude.path) else {
            once("noclaude", "claude bulunamadı (\(Brain.claude.path)): arka plan işleri atlanıyor (\(job))"); return false
        }
        return true
    }
}
