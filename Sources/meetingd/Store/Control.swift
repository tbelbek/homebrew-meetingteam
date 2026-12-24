import Foundation

/// Remote control from the tablet (via the tablet hub on the same Mac), file based so
/// meetingd needs no server: the hub drops `{"cmd": …, "arg": …}` JSON files into
///   ~/Library/Application Support/meetingteam/control/   (any name ending .json)
/// meetingd applies them in name order within a second and deletes them; it keeps
///   ~/Library/Application Support/meetingteam/status.json
/// current (rewritten on change, at least every 10 s).
///
/// Commands: start-inperson [title] · end · discard · ask (look at the last 60 s) ·
/// language tr|en|auto · build-page <meeting id> · speaker-name {"id","names":{"Speaker 3":"You"}}
enum Control {
    /// `from` (optional): who sent it ("tablet", "test", "mac"); logged and echoed in last_command so the
    /// tablet only toasts its own commands' results.
    struct Command: Codable { let cmd: String; let arg: String?; var from: String? = nil }

    struct Status: Codable, Equatable {
        var state: String                 // idle | candidate | recording
        var app: String?
        var title: String?
        var meeting_id: String?
        var started_at: String?
        var ending_in: Int?               // seconds until it ends on its own
        var in_person: Bool
        var language: String
        var warning: String?
        var last_meeting_id: String?
        var last_command: Result?
        /// What the assistant is doing right now, as on the Mac panel: "bakıyorum: Jira…",
        /// "evaluating…", "✓ yeni bir şey yok", or nil.
        var brain_status: String? = nil
        var paused: Bool = false
        /// The tablet meeting this Mac transcribes live (contract with the tablet app); nil = none / dropped to batch.
        var tablet_live: String? = nil
        /// The user picked a language but the speech sounds like this one (tr|en); nil = no doubt.
        var language_hint: String? = nil
        /// The next work meeting in 12 h (Prep.worthPrep); "skip <key>" / "unskip <key>".
        var next_meeting: Next? = nil
        var commands: [String] = ["start-inperson", "end", "discard", "ask", "language", "build-page", "feedback", "bookmark", "pause", "resume", "skip", "unskip", "research", "ledger", "ledger-merge", "ledger-unmerge", "import", "tablet-live", "prep-note", "prep", "speaker-name", "rebuild", "recards", "delete", "ledger-review", "ledger-review-apply", "ledger-review-undo", "ledger-split", "ledger-reason", "tree", "ledger-meeting", "translate", "ledger-note", "clouds-build", "cloud-merge", "cloud-engel", "cloud-move", "cloud-branch", "cloud-rename", "attach", "attach-note", "attach-remove"]
    }
    struct Next: Codable, Equatable { let key: String; let title: String; let start: String; let prep: Bool; let skip: Bool }
    struct Result: Codable, Equatable { let cmd: String; let ok: Bool; let message: String; let at: String; var from: String? = nil }

    static var base: URL { MeetingStore.root.deletingLastPathComponent() }
    static var inbox: URL { base.appendingPathComponent("control", isDirectory: true) }
    static var statusURL: URL { base.appendingPathComponent("status.json") }

    /// Commands waiting in the inbox, oldest name first; each file is removed as it's read
    /// (a malformed one too — logged, never retried forever).
    static func take(from dir: URL = Control.inbox) -> [Command] {
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let files = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        var out: [Command] = []
        for f in files {
            defer { try? fm.removeItem(at: f) }
            guard let d = try? Data(contentsOf: f), let c = try? JSONDecoder().decode(Command.self, from: d) else {
                Log.line("kontrol: okunamayan komut atlandı \(f.lastPathComponent)"); continue
            }
            out.append(c)
        }
        return out
    }

    /// A meeting id from outside must name a dir under meetings/, nothing else.
    static func meetingDir(_ id: String?, root: URL = MeetingStore.root) -> URL? {
        guard let id, id.range(of: #"^[A-Za-z0-9._-]{1,80}$"#, options: .regularExpression) != nil, !id.contains("..") else { return nil }
        let d = root.appendingPathComponent(id, isDirectory: true)
        return FileManager.default.fileExists(atPath: d.appendingPathComponent("meeting.json").path) ? d : nil
    }

    private static var lastWritten: (Status, Date)?

    static func write(_ s: Status, to url: URL = Control.statusURL) {
        if let (prev, at) = lastWritten, prev == s, Date().timeIntervalSince(at) < 10 { return }
        lastWritten = (s, Date())
        struct Out: Encodable { let status: Status; let updated_at: String }
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let d = try? enc.encode(Out(status: s, updated_at: iso(Date()))) { try? d.write(to: url, options: .atomic) }
    }

    static func iso(_ d: Date) -> String {
        let f = ISO8601DateFormatter(); f.timeZone = .current; return f.string(from: d)
    }
}
