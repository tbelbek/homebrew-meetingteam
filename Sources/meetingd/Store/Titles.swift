import Foundation

/// Meetings renamed in "Geçmiş toplantılar". Like the ledger, each Mac writes only
/// its own `titles-<machine>.jsonl` (the export belongs to the Mac that recorded it: editing the other
/// Mac's git-synced copy would conflict); readers merge by meeting_id, newest updated_at wins.
/// The recording Mac's own export (.json title, .md heading) is updated too, so qmd and the tablet
/// see the new name without reading this file.
enum Titles {
    struct Entry: Codable {
        let meeting_id: String
        let title: String
        let updated_at: String
    }

    static var fileName: String { "titles-\(Machine.slug).jsonl" }

    /// meeting_id → title, all Macs' files merged.
    static func load(in dir: URL = MeetingExport.dir) -> [String: String] {
        let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("titles-") && $0.pathExtension == "jsonl" }
        var best: [String: Entry] = [:]
        for f in files {
            let lines = ((try? String(contentsOf: f, encoding: .utf8)) ?? "").split(separator: "\n")
            for l in lines {
                guard let e = try? JSONDecoder().decode(Entry.self, from: Data(l.utf8)) else { continue }
                if let old = best[e.meeting_id], !Ledger.newer(e.updated_at, than: old.updated_at) { continue }
                best[e.meeting_id] = e
            }
        }
        return best.mapValues(\.title)
    }

    @discardableResult
    static func set(_ id: String, _ title: String, in dir: URL = MeetingExport.dir, now: Date = Date()) -> Bool {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, let line = try? JSONEncoder().encode(Entry(meeting_id: id, title: t, updated_at: Control.iso(now))) else { return false }
        let own = dir.appendingPathComponent(fileName)
        if !FileManager.default.fileExists(atPath: own.path) { FileManager.default.createFile(atPath: own.path, contents: nil) }
        guard let h = try? FileHandle(forWritingTo: own) else { return false }
        h.seekToEndOfFile(); h.write(line + Data("\n".utf8)); try? h.close()
        renameOwnExport(id, t, in: dir)
        Log.line("toplantı adı: \(id) → \"\(t)\"")
        return true
    }

    /// "Yüz yüze toplantı" (menu/tablet default) says nothing: name it from the summary.
    /// Only unnamed, calendar-less meetings the user hasn't renamed.
    static func nameFromSummary(_ id: String, in dir: URL = MeetingExport.dir) {
        let url = dir.appendingPathComponent("\(id).json")
        guard let d = MeetingExport.read(url), d.calendar == nil, generic(d.title),
              let s = d.summary, !s.isEmpty, load(in: dir)[id] == nil,
              let raw = Summary.ask(String(s.prefix(4000)), prompt: namePrompt, model: "haiku", minLength: 3) else { return }
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "\"'*#.: "))
        guard !t.isEmpty, t.count <= 70, !t.contains("\n") else { Log.line("toplantı adı üretilemedi: \(id)"); return }
        guard load(in: dir)[id] == nil else { return }      // the user renamed it during the call: that name wins
        set(id, t, in: dir)
    }

    static var inPerson: String { Team.personal ? "Yüz yüze toplantı" : "In-person meeting" }

    /// Defaults that say nothing: the menu's in-person meeting, the tablet's "Tablet kaydı 01.01.2026 10:00".
    static func generic(_ t: String) -> Bool {
        t.isEmpty || t.hasPrefix(inPerson) || t.hasPrefix("Yüz yüze toplantı") || t.hasPrefix("Tablet kaydı")
    }

    static let namePrompt = """
    Aşağıda bir toplantının özeti var. Bu toplantıya 3-7 kelimelik, takvimde görünecek gibi kısa ve somut bir ad ver \
    (konu + varsa karşı taraf; örnek: "Northwind teklifi ve faturalar", "Contoso giriş sayfası planı"). \
    Özetin dilinde yaz. Yalnız adı yaz; tırnak, açıklama, nokta yok.
    """

    /// This Mac's recording: the export's title fields and the .md title/heading.
    private static func renameOwnExport(_ id: String, _ t: String, in dir: URL) {
        let json = dir.appendingPathComponent("\(id).json")
        guard var d = MeetingExport.read(json), d.recorded_on == nil || d.recorded_on == Machine.short else { return }
        d.title = t
        d.updated_at = Control.iso(Date())
        if let c = d.calendar { d.calendar = .init(title: t, calendar: c.calendar, attendees: c.attendees) }
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try? enc.encode(d).write(to: json, options: .atomic)
        let md = dir.appendingPathComponent("\(id).md")
        guard var s = try? String(contentsOf: md, encoding: .utf8) else { return }
        var out: [String] = [], headingDone = false, fences = 0
        for line in s.components(separatedBy: "\n") {
            if line == "---" { fences += 1 }
            if fences == 1, line.hasPrefix("title: ") {   // front matter only
                out.append("title: \"\(t.replacingOccurrences(of: "\"", with: "'"))\""); continue
            }
            if !headingDone, line.hasPrefix("# "), let dash = line.range(of: " — ", options: .backwards) {
                out.append("# " + t + line[dash.lowerBound...]); headingDone = true; continue
            }
            out.append(line)
        }
        s = out.joined(separator: "\n")
        try? s.write(to: md, atomically: true, encoding: .utf8)
    }
}
