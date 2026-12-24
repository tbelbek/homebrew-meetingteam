import Foundation

/// The user's own note on an upcoming meeting,
/// written from the tablet with `prep-note <key> <text>`. Like the titles and the ledger, each Mac
/// writes only its own `prep-notes-<machine>.jsonl`; readers merge by key, newest wins; "" deletes.
/// Used by the live brain (remind, turn its questions into cards) and the final summary (an
/// unasked question becomes an open ledger item).
enum PrepNotes {
    struct Entry: Codable { let key: String; let text: String; let updated_at: String }

    static var fileName: String { "prep-notes-\(Machine.slug).jsonl" }

    static func load(in dir: URL = MeetingExport.dir) -> [String: String] {
        let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("prep-notes-") && $0.pathExtension == "jsonl" }
        var best: [String: Entry] = [:]
        for f in files {
            for l in ((try? String(contentsOf: f, encoding: .utf8)) ?? "").split(separator: "\n") {
                guard let e = try? JSONDecoder().decode(Entry.self, from: Data(l.utf8)) else { continue }
                if let old = best[e.key], !Ledger.newer(e.updated_at, than: old.updated_at) { continue }
                best[e.key] = e
            }
        }
        return best.compactMapValues { $0.text.isEmpty ? nil : $0.text }
    }

    @discardableResult
    static func set(_ key: String, _ text: String, in dir: URL = MeetingExport.dir, now: Date = Date()) -> Bool {
        guard !key.isEmpty, !key.contains("/"),
              let line = try? JSONEncoder().encode(Entry(key: key, text: String(text.prefix(4000)), updated_at: Control.iso(now))) else { return false }
        Ledger.lock.lock(); defer { Ledger.lock.unlock() }
        let own = dir.appendingPathComponent(fileName)
        if !FileManager.default.fileExists(atPath: own.path) { FileManager.default.createFile(atPath: own.path, contents: nil) }
        guard let h = try? FileHandle(forWritingTo: own) else { return false }
        h.seekToEndOfFile(); h.write(line + Data("\n".utf8)); try? h.close()
        Log.line("hazırlık notu: \(key) (\(text.count) karakter)")
        return true
    }
}
