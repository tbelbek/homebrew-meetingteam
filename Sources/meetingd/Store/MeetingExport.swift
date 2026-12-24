import Foundation

/// What the Mac panel shows, as one JSON file per meeting, for the tablet (the tablet app):
/// ~/Documents/MeetingTeam/meetings/<meeting-id>.json
/// Text only (no audio).
/// Rewritten atomically at most every 2 s while live, and once at the end.
///
/// Schema 1 (keep in sync with the tablet app):
/// {
///   "schema": 1, "id": "2026-01-15-100000-teams", "title": "…", "app": "Teams",
///   "calendar": {"title","calendar","attendees":[…]} | null,
///   "started_at": "2026-01-15T10:00:00+01:00", "ended_at": "…" | null,
///   "status": "live" | "done", "updated_at": "…",
///   "items": [
///     {"kind":"me"|"them", "t_ms":12345, "time":"10:00:12", "text":"…"},
///     {"kind":"card", "t_ms":…, "time":"…", "type":"yanıt|sana-soruldu|çelişki|risk|önemli|işaret|aksiyon|derin",
///      "title":"…", "body":"…", "sources":["…"]}
///   ]
/// }
final class MeetingExport {
    struct Item: Codable {
        let kind: String
        var t_ms: Int
        let time: String
        var text: String?
        var type: String?
        var title: String?
        var body: String?
        var sources: [String]?
        /// kind "screen": image path relative to the meetings dir ("<id>/frames/0003.jpg").
        var image: String?
        /// kind "card": stable id (feedback via the control channel: "feedback <id>:up|down"),
        /// quick-answer flag, and whether it interrupts (bubble/notification) or only logs.
        var id: String? = nil
        var unverified: Bool? = nil
        var interrupt: Bool? = nil
        var feedback: String? = nil       // "up" | "down"
        var research: String? = nil       // "Claude ile araştır" session title (Remote Control), once opened
        var hidden: String? = nil         // "önemsiz": the post-meeting tidy hid it (kept, not deleted)
        var speaker: String? = nil        // transcript line, voice-based: "You" / "Speaker N" (Diarize)
        var merged_into: String? = nil    // folded into that card by the post-meeting tidy
    }
    struct CalendarInfo: Codable { let title: String; let calendar: String; let attendees: [String] }
    struct Doc: Codable {
        var schema = 1
        var id: String
        var title: String
        var app: String
        var calendar: CalendarInfo?
        var started_at: String
        var ended_at: String?
        var status: String
        var updated_at: String
        var items: [Item]
        /// "live" while lines are the live draft, "final" after the post-meeting pass.
        var transcript: String? = "live"
        /// After the meeting: detailed Turkish summary (markdown).
        var summary: String?
        /// "air" | "pro" (else the machine slug): the Mac that recorded it. Only that Mac edits it later;
        /// the tablet sends its commands there (a git-synced copy on the other Mac
        /// can have a newer updated_at and draw the commands away).
        var recorded_on: String? = nil
        /// 1:1 meeting: the other person's first name for the "them" lines (else nil → "Them").
        var them_name: String? = nil
        /// After the meeting: URLs said or shown on screen (tablet: a "Linkler" list).
        var links: [String]? = nil
        /// Files attached by hand, in `<id>/attachments/` next to the note (MeetingAttach).
        var attachments: [String]? = nil
        /// Notes written by hand on the meeting (MeetingAttach), oldest first.
        var notes: [HandNote]? = nil
        struct HandNote: Codable, Equatable { let id: String; let text: String; let at: String }
        /// tr | en once picked/detected (tablet/hub read the vault copy, not meeting.json).
        var language: String? = nil
        var language_manual: Bool? = nil
        /// "tablet": recorded by the tablet on its own, imported by this Mac.
        var source: String? = nil
        var summary_en: String? = nil     // English copy of the (Turkish) summary (Haiku)
        var cards_tidied: Bool? = nil     // the post-meeting card tidy ran
        var post_done: Bool? = nil        // every after-meeting step finished: readers may stop waiting
    }

    /// Tests (`defaults write com.eliq.meetingteam exportDir /tmp/...`): exports, ledger, prep and
    /// upcoming go there instead of the vault (test meetings must not reach the real ledger).
    /// The vault's meetings dir, regardless of a test override.
    static var vaultDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/MeetingTeam/meetings", isDirectory: true)
    }

    /// A card by id in any recent meeting export (tablet 👍 / research on a finished meeting).
    static func find(cardID: String) -> (url: URL, doc: Doc, item: Item)? {
        let fm = FileManager.default
        let files = Set([dir, vaultDir]).flatMap { d in
            ((try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
                .filter { $0.pathExtension == "json" && $0.lastPathComponent.hasPrefix("20") }
        }
        let recent = files.sorted {
            ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
                > ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }.prefix(80)
        for u in recent {
            guard let d = read(u), let i = d.items.first(where: { $0.id == cardID }) else { continue }
            return (u, d, i)
        }
        return nil
    }

    /// Read-modify-write one card of a finished meeting's export.
    static func update(_ url: URL, cardID: String, _ change: (inout Item) -> Void) {
        guard var d = read(url), let i = d.items.firstIndex(where: { $0.id == cardID }) else { return }
        // The other Mac's git-synced copy: not ours to edit (it would conflict at the next sync).
        if let on = d.recorded_on, on != Machine.short { Log.line("export \(d.id) \(on)'da kaydedildi, buradan değiştirilmez"); return }
        change(&d.items[i])
        d.updated_at = iso.string(from: Date())
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try? enc.encode(d).write(to: url, options: .atomic)
    }

    static var dir: URL {
        if let o = UserDefaults.standard.string(forKey: "exportDir"), !o.isEmpty { return URL(fileURLWithPath: o, isDirectory: true) }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents/MeetingTeam/meetings", isDirectory: true)
    }

    private var doc: Doc
    private let start: Date
    private let url: URL
    private var dirty = false
    private var timer: Timer?
    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; f.timeZone = .current; return f
    }()
    private static let clock: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()

    /// "Meeting with X | globex.com | x@y.com" → "Meeting with X" (window titles carry tenant + e-mail).
    static func cleanTitle(_ t: String) -> String {
        // Browsers append 🔊/🔇 to a tab playing audio ("Meet - qrs-tuvw-xyz 🔊").
        let t = t.replacingOccurrences(of: #"\s*[🔊🔇🔈🔉]\s*"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        let first = t.components(separatedBy: " | ").first?.trimmingCharacters(in: .whitespaces) ?? t
        return first.isEmpty ? t : first
    }

    init(id: String, title: String, app: String, event: CalEvent?, start: Date, root: URL = MeetingExport.dir) {
        self.start = start
        let title = Self.cleanTitle(title)
        url = root.appendingPathComponent("\(id).json")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        doc = Doc(id: id, title: title, app: app,
                  calendar: event.map { CalendarInfo(title: $0.title, calendar: $0.calendar, attendees: $0.attendees) },
                  started_at: Self.iso.string(from: start), ended_at: nil, status: "live",
                  updated_at: Self.iso.string(from: Date()), items: [])
        doc.them_name = event.flatMap { Speaker.otherName($0.attendees) }
        doc.recorded_on = Machine.short
        write()
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.flushIfDirty() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func setSource(_ s: String) { doc.source = s; write() }

    func line(_ l: LiveLine) {
        insert(Item(kind: Speaker.exportKind(l.channel), t_ms: l.t0_ms, time: time(l.t0_ms), text: l.text))
    }

    func card(_ c: Card, at when: Date = Date()) {
        let t = Int(when.timeIntervalSince(start) * 1000)
        // Two-stage answers: a card with a known id is upgraded in place, not duplicated.
        if let id = c.id, let i = doc.items.firstIndex(where: { $0.id == id }) {
            doc.items[i].type = c.type; doc.items[i].title = c.title; doc.items[i].body = c.body
            doc.items[i].sources = c.sources ?? []; doc.items[i].unverified = c.unverified
            dirty = true
            return
        }
        insert(Item(kind: "card", t_ms: t, time: time(t), type: c.type, title: c.title, body: c.body, sources: c.sources ?? [],
                    id: c.id, unverified: c.unverified, interrupt: c.interrupt))
    }

    /// Live: each kept frame of shared content (image + OCR) shows in the tablet's flow as it
    /// happens (the final pass rebuilds these from screen.jsonl). Image copied next to the export.
    func screen(_ s: ScreenSnap, meetingDir: URL) {
        let to = url.deletingLastPathComponent().appendingPathComponent(doc.id).appendingPathComponent(s.file)
        try? FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: to)
        try? FileManager.default.copyItem(at: meetingDir.appendingPathComponent(s.file), to: to)
        insert(Item(kind: "screen", t_ms: s.t_ms, time: time(s.t_ms), text: String(s.text.prefix(600)), image: "\(doc.id)/\(s.file)"))
    }

    func feedback(cardID: String, up: Bool) {
        guard let i = doc.items.firstIndex(where: { $0.id == cardID }) else { return }
        doc.items[i].feedback = up ? "up" : "down"
        dirty = true
    }

    func research(cardID: String, session: String) {
        guard let i = doc.items.firstIndex(where: { $0.id == cardID }) else { return }
        doc.items[i].research = session
        dirty = true
    }

    func finish(endedAt: Date? = nil) {
        timer?.invalidate()
        doc.status = "done"
        doc.ended_at = Self.iso.string(from: endedAt ?? Date())
        write()
    }

    /// "Bu kaydı at": a discarded meeting must not show up on the tablet.
    func discard() {
        timer?.invalidate()
        try? FileManager.default.removeItem(at: url)
        // Shared-screen frames were copied next to it while live; a discarded meeting leaves nothing.
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent().appendingPathComponent(doc.id, isDirectory: true))
    }

    private func insert(_ i: Item) {
        let idx = doc.items.lastIndex { $0.t_ms <= i.t_ms }.map { $0 + 1 } ?? 0
        doc.items.insert(i, at: idx)
        dirty = true
    }

    private func time(_ ms: Int) -> String { Self.clock.string(from: start.addingTimeInterval(Double(ms) / 1000)) }

    /// Live heartbeat: rewritten at least every 30 s even when nobody speaks, so the tablet/hub
    /// can tell a quiet meeting from a stopped one by updated_at.
    private var lastWrite = Date()
    private func flushIfDirty() { if dirty || (doc.status == "live" && Date().timeIntervalSince(lastWrite) >= 30) { write() } }

    private func write() {
        dirty = false
        lastWrite = Date()
        doc.updated_at = Self.iso.string(from: Date())
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        do { try enc.encode(doc).write(to: url, options: .atomic) }
        catch { Log.line("export yazılamadı: \(error.localizedDescription)") }
    }

    /// This export's folder (fixed when the meeting started; a test override may change meanwhile).
    var folder: URL { url.deletingLastPathComponent() }

    /// The decoded doc (tests).
    static func read(_ url: URL) -> Doc? { (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Doc.self, from: $0) } }
}
