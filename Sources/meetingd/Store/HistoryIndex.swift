import Foundation

/// The "Geçmiş toplantılar" window's data (keyword search only, Mac only).
/// No new files: the vault's `<id>.json` exports (both Macs' when the folder is synced, `recorded_on`) and
/// `ledger*.jsonl`. Loaded into memory when the window opens; a few hundred meetings are instant.
struct HistoryMeeting: Identifiable {
    let doc: MeetingExport.Doc
    let start: Date
    let end: Date?
    let org: Org
    let slides: Int
    let openItems: Int
    let attendees: [String]
    let hay: String                 // folded text of everything searchable
    var renamed: String? = nil      // Titles: set by the user in this window

    var id: String { doc.id }
    var minutes: Int? { end.map { max(1, Int(($0.timeIntervalSince(start) / 60).rounded())) } }
    var title: String { renamed ?? MeetingExport.cleanTitle(doc.calendar?.title ?? doc.title) }
}

enum HistoryIndex {
    static let tr = Locale(identifier: "tr_TR")

    /// Case- and diacritic-insensitive: "toplanti" finds "Toplantı", "sirket" finds "şirket".
    static func fold(_ s: String) -> String { s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: tr) }
    static func words(_ q: String) -> [String] { fold(q).split(whereSeparator: \.isWhitespace).map(String.init) }

    static func load(dir: URL = MeetingExport.dir) -> (meetings: [HistoryMeeting], ledger: [Ledger.Entry]) {
        let ledger = Ledger.loadAll(in: dir)
        let titles = Titles.load(in: dir)
        let open = Dictionary(grouping: ledger.filter { $0.status == "open" && !$0.folded }, by: \.meeting_id).mapValues(\.count)
        let iso = ISO8601DateFormatter()
        let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" && $0.lastPathComponent.hasPrefix("20") }
        let meetings: [HistoryMeeting] = files.compactMap { u in
            guard let d = MeetingExport.read(u), d.status != "live" || d.ended_at != nil,
                  let start = iso.date(from: d.started_at) else { return nil }
            let ev = d.calendar.map { CalEvent(id: "", title: $0.title, calendar: $0.calendar, start: start, end: start,
                                               appHint: nil, attendees: $0.attendees) }
            let entries = ledger.filter { $0.meeting_id == d.id }
            var parts = [titles[d.id] ?? "", d.title, d.calendar?.title ?? "", d.app, d.summary ?? ""] + (d.calendar?.attendees ?? []) + (d.links ?? [])
            parts += d.items.flatMap { [$0.text, $0.title, $0.body].compactMap { $0 } }
            parts += entries.map(\.text)
            return HistoryMeeting(doc: d, start: start, end: d.ended_at.flatMap(iso.date(from:)),
                                  org: Org.classify(windowTitle: d.title, event: ev),
                                  slides: Slides.count(d.items.filter { $0.kind == "screen" }.compactMap(\.text)),
                                  openItems: open[d.id] ?? 0, attendees: d.calendar?.attendees ?? [],
                                  hay: fold(parts.joined(separator: "\n")), renamed: titles[d.id])
        }
        return (meetings.sorted { $0.start > $1.start }, ledger)
    }

    /// Every word of the query appears somewhere in the meeting (AND, like the tablet).
    static func matches(_ m: HistoryMeeting, _ words: [String]) -> Bool { words.allSatisfy { m.hay.contains($0) } }

    /// Items (transcript lines, cards, slides) containing any query word: the "where it was said" list.
    static func hits(_ d: MeetingExport.Doc, _ words: [String]) -> [MeetingExport.Item] {
        guard !words.isEmpty else { return [] }
        return d.items.filter { i in
            let t = fold([i.text, i.title, i.body].compactMap { $0 }.joined(separator: " "))
            return words.contains { t.contains($0) }
        }
    }
}

/// Distinct slides, not frames: a frame with text (≥ 5 words) whose words mostly match an earlier
/// one is the same slide (counting frames overstated the slides).
enum Slides {
    static func count(_ texts: [String]) -> Int {
        var seen: [Set<String>] = []
        for t in texts {
            let w = Set(EchoFilter.words(t).filter { $0.count > 2 })
            guard w.count >= 5 else { continue }
            if !seen.contains(where: { Double($0.intersection(w).count) / Double(max(1, $0.union(w).count)) >= 0.5 }) { seen.append(w) }
        }
        return seen.count
    }
}
