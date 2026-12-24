import Foundation

/// Two recordings of one meeting (e.g. in person, then the call that followed) → one.
/// The keeper stays: its id, ref, Defter, cards and timeline (t_ms 0 = its start; an earlier part's lines get negative
/// t_ms). The folded meeting's recording dir STAYS (its audio and cached Scribe feed every rerun of the keeper's final
/// pass, never uploaded again); its own exported note and Defter rows go to the trash (30 days), its cards move
/// to the keeper. Undo by hand: clear `merged_into`/`parts` in the two meeting.json files, rerun both.
enum MeetingMerge {
    /// nil = merged (the keeper still needs its final pass: `FinalTranscript.run(dir:done:)`), else why not.
    static func merge(keep: String, from: String, root: URL = MeetingStore.root, exportDir: URL = MeetingExport.dir,
                      bin: URL = Deletion.trash, now: Date = Date()) -> String? {
        guard Deletion.valid(keep), Deletion.valid(from), keep != from else { return "invalid meeting id" }
        let fm = FileManager.default
        let kd = root.appendingPathComponent(keep, isDirectory: true), fd = root.appendingPathComponent(from, isDirectory: true)
        func meta(_ d: URL) -> MeetingMeta? {
            (try? Data(contentsOf: d.appendingPathComponent("meeting.json"))).flatMap { try? JSONDecoder().decode(MeetingMeta.self, from: $0) }
        }
        guard var km = meta(kd) else { return "\(keep): no recording on this Mac" }
        guard var pm = meta(fd) else { return "\(from): no recording on this Mac" }
        guard km.status != "recording", pm.status != "recording" else { return "still recording" }
        guard km.merged_into == nil, pm.merged_into == nil, (pm.parts ?? []).isEmpty else { return "already merged" }
        let off = Int(pm.started_at - km.started_at)
        let stamp = Control.iso(now).replacingOccurrences(of: ":", with: "")
        let dest = bin.appendingPathComponent("\(from)-merged-\(stamp)", isDirectory: true)
        try? fm.createDirectory(at: dest, withIntermediateDirectories: true)

        // 1. Its cards into the keeper's export (the final pass keeps cards it finds there); a card already there stays once.
        let kj = exportDir.appendingPathComponent("\(keep).json"), pj = exportDir.appendingPathComponent("\(from).json")
        if var kdoc = MeetingExport.read(kj), let pdoc = MeetingExport.read(pj) {
            let have = Set(kdoc.items.filter { $0.kind == "card" }.map { "\($0.type ?? "")|\($0.title ?? "")" })
            let moved = pdoc.items.filter { $0.kind == "card" && !have.contains("\($0.type ?? "")|\($0.title ?? "")") }.map { c -> MeetingExport.Item in var c = c; c.t_ms += off; return c }
            kdoc.items = (kdoc.items + moved).sorted { $0.t_ms < $1.t_ms }
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try? enc.encode(kdoc).write(to: kj, options: .atomic)
        }
        // 2. Its own Defter rows: the keeper's rerun writes them again from the joined transcript.
        if let gone = Deletion.removeLines(exportDir.appendingPathComponent(Ledger.fileName), meetingID: from) {
            try? gone.write(to: dest.appendingPathComponent("ledger.jsonl"), atomically: true, encoding: .utf8)
        }
        // 3. Its exported note and frames (the keeper's pass copies the frames under <keep>/<from>/frames).
        for (src, name) in [(pj, "vault/\(from).json"), (exportDir.appendingPathComponent("\(from).md"), "vault/\(from).md"),
                            (exportDir.appendingPathComponent(from, isDirectory: true), "vault/\(from)")] where fm.fileExists(atPath: src.path) {
            let to = dest.appendingPathComponent(name)
            try? fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.moveItem(at: src, to: to)
        }
        // 4. The link, both ways; the keeper's transcript.md goes so a catch-up also reruns it.
        pm.merged_into = keep
        km.parts = (km.parts ?? []) + [from]
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard (try? enc.encode(pm).write(to: fd.appendingPathComponent("meeting.json"), options: .atomic)) != nil,
              (try? enc.encode(km).write(to: kd.appendingPathComponent("meeting.json"), options: .atomic)) != nil else { return "could not write meeting.json" }
        try? fm.removeItem(at: kd.appendingPathComponent("transcript.md"))
        Log.line("toplantılar birleşti: \(from) → \(keep) (\(off / 1000) sn), eski not çöp klasöründe")
        return nil
    }
}
