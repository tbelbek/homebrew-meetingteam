import Foundation

/// Granola notes imported into the meetings folder (`*-granola.json`) → meetingd's own format: the Opus summary written from Granola's
/// notes, ledger entries from its decisions/commitments, the English copy. Granola's own notes
/// stay below the summary. This Mac takes ownership (recorded_on) so the usual post steps run.
/// `meetingd --reformat-granola` (dev flag, one meeting at a time).
enum GranolaReformat {
    static let marker = "\n\n## Granola notları\n\n"

    static func run(dir: URL = MeetingExport.dir) {
        let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasSuffix("-granola.json") }.sorted { $0.path < $1.path }
        for url in files {
            guard var d = MeetingExport.read(url), let notes = d.summary else { continue }
            if notes.contains(marker) { PostMeeting.translate(url); continue }   // done; an interrupted run may lack the English copy
            let start = ISO8601DateFormatter().date(from: d.started_at) ?? Date()
            let day = DateFormatter(); day.locale = Locale(identifier: "tr_TR"); day.dateFormat = "d MMMM yyyy EEEE HH:mm"
            let attendees = d.calendar?.attendees ?? []
            let org = Org.classify(windowTitle: d.title, event: d.calendar.map {
                CalEvent(id: "", title: $0.title, calendar: $0.calendar, start: start, end: start, appHint: nil, attendees: $0.attendees) })
            var input = "TOPLANTI: \(d.title) — \(day.string(from: start)) (Granola)\n"
            if !attendees.isEmpty { input += "KATILIMCILAR: \(attendees.joined(separator: ", "))\n" }
            input += "\nTRANSKRİPT YOK. Aşağıdakiler Granola'nın bu toplantı için yazdığı notlar; özeti ve defteri bunlardan çıkar, "
                + "notlarda olmayan bir şey ekleme:\n\n" + notes
            let open = Ledger.relevant(org: org, title: d.title, attendees: attendees, excluding: d.id, limit: 25, entries: Ledger.loadAll(in: dir))
            if !open.isEmpty { input += "\n\nÖNCEKİ TOPLANTILARDAN AÇIK MADDELER (bu toplantıda kapandıysa özette söyle):\n" + Ledger.lines(open) }
            guard let raw = Summary.claude(String(input.prefix(180_000))) else { Log.line("granola biçimi olmadı: \(d.id)"); continue }
            let (sum, ledger) = Summary.split(raw)
            var n = 0
            if let ledger {
                let entries = Ledger.parse(ledger, meetingID: d.id, at: d.started_at, org: org, title: d.title, attendees: attendees)
                Ledger.replace(meetingID: d.id, with: entries, at: dir.appendingPathComponent(Ledger.fileName))
                n = entries.count
            }
            d.summary = sum + marker + notes
            d.summary_en = nil
            d.recorded_on = Machine.short
            d.updated_at = Control.iso(Date())
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try? enc.encode(d).write(to: url, options: .atomic)
            rewriteMD(dir.appendingPathComponent("\(d.id).md"), summary: d.summary ?? "")
            PostMeeting.translate(url)
            Log.line("granola biçimi: \(d.id) → özet + \(n) defter maddesi")
            print("\(d.id): \(n) madde")
        }
    }

    /// The .md's "## Summary" section → the new summary (front matter and heading unchanged).
    private static func rewriteMD(_ url: URL, summary: String) {
        guard let s = try? String(contentsOf: url, encoding: .utf8), let r = s.range(of: "## Summary") else { return }
        try? (String(s[..<r.lowerBound]) + "## Summary\n\n" + summary + "\n").write(to: url, atomically: true, encoding: .utf8)
    }
}
