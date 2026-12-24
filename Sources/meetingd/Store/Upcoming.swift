import Foundation

/// The next 7 days of meetings, for the tablet ("Yaklaşan") and for agents.
///   vault/meetings/upcoming.json + upcoming.md (human note)   — rewritten when the list
///   changes and at least once a day; local to each Mac (gitignored: every Mac writes its own)
/// {"updated_at", "events": [{"key","title","calendar","start","end","app","attendees",
///   "location","org","prep","prep_file","skip","work"}]}
/// `key` is Prep.key (one occurrence); "skip <key>" / "unskip <key>" via the control channel.
enum Upcoming {
    struct Event: Codable, Equatable {
        let key: String, title: String, calendar: String, start: String, end: String
        let app: String?, attendees: [String], location: String?, org: String
        let prep: Bool, prep_file: String?, skip: Bool
        let work: Bool            // Prep.worthPrep: gets prep + the starting prompt; the rest is calendar noise
        let join_url: String?     // call link (Meet with ?authuser=<calendar account>); the tablet opens it
        var note: String? = nil   // the user's own note on it (PrepNotes)
    }
    /// "Günün hazırlığı": the day's overall prep (prep/gunluk-<date>.md).
    struct Daily: Codable, Equatable { let date: String; let file: String; let updated_at: String }
    struct Doc: Codable, Equatable { var updated_at: String; var events: [Event]; var daily: Daily? = nil }

    /// Today's daily prep if written (else the newest of the last 2 days), path relative to the meetings dir.
    static func daily(now: Date = Date()) -> Daily? {
        let dir = Prep.vaultDir, fm = FileManager.default
        for back in 0...2 {
            let d = String(Control.iso(now.addingTimeInterval(Double(-back) * 86400)).prefix(10))
            let u = dir.appendingPathComponent("gunluk-\(d).md")
            guard let m = (try? fm.attributesOfItem(atPath: u.path))?[.modificationDate] as? Date else { continue }
            return Daily(date: d, file: "prep/gunluk-\(d).md", updated_at: Control.iso(m))
        }
        return nil
    }
    private static var lastDaily: Daily?

    static var url: URL { MeetingExport.dir.appendingPathComponent("upcoming.json") }
    private static var last: [Event] = []
    private static var lastDay = ""

    static func events(_ cal: [CalEvent], skip: Set<String>) -> [Event] {
        let notes = PrepNotes.load()
        return cal.map { e in
            let k = Prep.key(e)
            let packName = Prep.packName(for: e)
            let hasPrep = packName != nil
            return Event(key: k, title: e.title, calendar: e.calendar, start: Control.iso(e.start), end: Control.iso(e.end),
                         app: e.appHint, attendees: e.attendees, location: e.location,
                         org: Org.classify(windowTitle: nil, event: e).rawValue,
                         prep: hasPrep, prep_file: packName.map { "prep/\($0)" }, skip: Prep.skipped(e, skip), work: Prep.worthPrep(e),
                         join_url: e.joinURL.map { $0.host == "meet.google.com" ? Join.target($0, calendar: e.calendar).absoluteString : $0.absoluteString },
                         note: notes[k])
        }
    }

    /// Vault/tablet note: by day; work meetings first with prep/skip, the rest below.
    static func markdown(_ ev: [Event], _ cal: [CalEvent]) -> String {
        let day = DateFormatter(); day.locale = Locale(identifier: "tr_TR"); day.dateFormat = "d MMMM EEEE"
        let hm = DateFormatter(); hm.dateFormat = "HH:mm"
        var md = "---\ntype: meeting-upcoming\nsource: meetingd\nupdated: \(Control.iso(Date()))\nmachine: \(Machine.slug)\n---\n"
            + "# Yaklaşan toplantılar\n\nmeetingd yazar: takvim değişince ve her gün. **İŞ** = hazırlık 3–15 dk önce + \"başlıyor\" bildirimi; "
            + "diğerleri (kahvaltı, hatırlatma, kişisel) sadece liste.\n"
        var current = ""
        for (e, c) in zip(ev, cal) {
            let d = day.string(from: c.start)
            if d != current { current = d; md += "\n## \(d)\n\n" }
            var line = "- \(hm.string(from: c.start))–\(hm.string(from: c.end)) "
            line += e.work ? "**\(e.title)** · İŞ (\(e.org))" : "\(e.title)"
            if let j = e.join_url { line += " · [katıl](\(j))" }
            if e.prep, let f = e.prep_file { line += " · [hazırlık](\(f))" }
            if e.skip { line += " · KAYDEDİLMEYECEK" }
            md += line + "\n"
        }
        return md
    }

    /// Writes only when the list changed (the vault is a git repo; no churn every minute).
    static func write(_ cal: [CalEvent], skip: Set<String>, to url: URL = Upcoming.url) {
        let ev = events(cal, skip: skip)
        let day = String(Control.iso(Date()).prefix(10))
        let dl = daily()
        guard ev != last || day != lastDay || dl != lastDaily || !FileManager.default.fileExists(atPath: url.path) else { return }
        last = ev; lastDay = day; lastDaily = dl
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? markdown(ev, cal).write(to: url.deletingPathExtension().appendingPathExtension("md"), atomically: true, encoding: .utf8)
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? enc.encode(Doc(updated_at: Control.iso(Date()), events: ev, daily: dl)) { try? d.write(to: url, options: .atomic) }
    }
}
