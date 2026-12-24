import Foundation

/// A note on a Defter entry: a partial answer that keeps it open, or the reason it was closed.
/// Its own append-only file, not a field on the entry: a rebuild rewrites the meeting's entries (`Ledger.replace`)
/// and the two Macs' entry copies are newest-wins, so either would drop notes.
///   `meetings/notes-<machine>.jsonl` (not "ledger-*": that glob is the entries')
/// Entry ids are positional (`<meeting>#<n>`) and a rebuild can renumber them, so a note also keeps the entry's text
/// and only shows under an entry that still says that.
enum LedgerNotes {
    struct Rec: Codable, Equatable {
        let id: String, entry: String, meeting: String, entry_text: String, text: String
        var ek: String? = nil          // the source it came from (the "ek" store, later)
        var close: Bool? = nil         // sent with the close: the closing reason
        let ts: String, m: String
    }
    static var fileName: String { "notes-\(Machine.slug).jsonl" }
    private static let lock = NSLock()
    private static var current: [String: [Rec]] = [:]   // by entry id, for the UI; refreshed with the History window

    static func load(in dir: URL = MeetingExport.dir) -> [Rec] {
        let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("notes-") && $0.pathExtension == "jsonl" }
        var seen = Set<String>()
        return files.flatMap { f in ((try? String(contentsOf: f, encoding: .utf8)) ?? "").split(separator: "\n")
            .compactMap { try? JSONDecoder().decode(Rec.self, from: Data($0.utf8)) } }
            .filter { seen.insert($0.id).inserted }
    }
    static func refresh(in dir: URL = MeetingExport.dir) {
        let m = Dictionary(grouping: load(in: dir), by: \.entry); lock.lock(); current = m; lock.unlock()
    }
    /// The notes still about this entry (its text, or the text before a hand merge), newest first.
    /// shortcut: a note whose entry was renumbered/reworded by a rebuild is kept in the file but not shown; surface orphans when it happens.
    static func of(_ e: Ledger.Entry) -> [Rec] {
        lock.lock(); let ns = current[e.id] ?? []; lock.unlock()
        let texts = Set([e.text, e.orig_text].compactMap { $0 }.map(Translations.norm))
        return ns.filter { texts.contains(Translations.norm($0.entry_text)) }.sorted { $0.ts > $1.ts }
    }
    /// "Kapanış gerekçesi" only while the entry is still closed by that close (reopened later = just a note).
    static func isClosingReason(_ n: Rec, of e: Ledger.Entry) -> Bool {
        n.close == true && e.status == "done" && n.ts >= (e.updated_at ?? "")
    }

    /// nil = written (or already there: the tablet's offline queue may resend); otherwise why not.
    @discardableResult
    static func add(_ e: Ledger.Entry, text raw: String, ek: String? = nil, close: Bool = false,
                    in dir: URL = MeetingExport.dir, now: Date = Date()) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 300, !text.contains("\n") else { return Team.personal ? "not: 1-300 karakter, tek satır" : "note: 1-300 characters, one line" }
        let ts = Control.iso(now)
        let id = "n_" + Translations.key("\(e.id)\u{1F}\(text)\u{1F}\(ts)")
        guard !load(in: dir).contains(where: { $0.id == id }) else { return nil }
        let r = Rec(id: id, entry: e.id, meeting: e.meeting_id, entry_text: e.text, text: text, ek: ek, close: close ? true : nil, ts: ts, m: Machine.slug)
        guard let d = try? JSONEncoder().encode(r) else { return Team.personal ? "not yazılamadı" : "couldn't write the note" }
        let url = dir.appendingPathComponent(fileName), line = d + Data("\n".utf8)
        lock.lock(); defer { lock.unlock() }
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(line); try? h.close() }
        else if (try? line.write(to: url, options: .atomic)) == nil { return Team.personal ? "not yazılamadı" : "couldn't write the note" }
        return nil
    }
}
