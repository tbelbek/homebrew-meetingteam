import Foundation

/// Deleting a meeting (tablet `delete <id>` via the hub, and the History window's trash button).
/// Audio, transcript,
/// summary, cards, the vault's <id>.json/.md and that meeting's Defter entries go; everything waits 30 days
/// in meetingd's own trash (Application Support/meetingteam/trash/<id>-<stamp>/), then is deleted for good.
/// The tablet sends the command to both Macs: each Mac moves its own copies (its recording dir, its own
/// ledger-/titles-<machine>.jsonl lines — every Mac writes only its own files, so git never conflicts);
/// the shared vault files are moved by one Mac only: the one that recorded the meeting (`recorded_on`,
/// else the Air). The History button acts on one Mac, so it moves the vault files itself (`vault: true`).
enum Deletion {
    static var trash: URL { Diarize.root.appendingPathComponent("trash", isDirectory: true) }
    static let keepDays = 30.0

    static func valid(_ id: String) -> Bool {
        id.range(of: #"^[\w.-]{1,100}$"#, options: .regularExpression) != nil && !id.contains("..") && id != "."
    }

    /// nil = done (also for an unknown or already deleted id); else the message for the tablet.
    @discardableResult
    static func delete(_ id: String, vault: Bool? = nil, root: URL = MeetingStore.root, exportDir: URL = MeetingExport.dir,
                       bin: URL = Deletion.trash, me: String = Machine.short, now: Date = Date()) -> String? {
        guard valid(id) else { return "geçersiz toplantı kimliği" }
        let fm = FileManager.default
        let stamp = Control.iso(now).replacingOccurrences(of: ":", with: "")
        let dest = bin.appendingPathComponent("\(id)-\(stamp)", isDirectory: true)
        var moved: [String] = []
        func move(_ src: URL, _ name: String) {
            guard fm.fileExists(atPath: src.path) else { return }
            let to = dest.appendingPathComponent(name)
            try? fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? fm.moveItem(at: src, to: to)) != nil { moved.append(name) } else { Log.line("silme: \(src.lastPathComponent) taşınamadı") }
        }
        // 1. This Mac's recording (audio, transcript, cards, live lines), and the recordings merged into it (MeetingMerge).
        let parts = (try? Data(contentsOf: root.appendingPathComponent(id).appendingPathComponent("meeting.json")))
            .flatMap { try? JSONDecoder().decode(MeetingMeta.self, from: $0) }?.parts ?? []
        move(root.appendingPathComponent(id, isDirectory: true), "recording")
        for p in parts where valid(p) { move(root.appendingPathComponent(p, isDirectory: true), "recording-\(p)") }
        // 2. This Mac's own Defter and title lines for the meeting (kept in the bin for 30 days).
        for (file, key) in [(Ledger.fileName, "ledger.jsonl"), (Titles.fileName, "titles.jsonl")] {
            let url = exportDir.appendingPathComponent(file)
            if let removed = removeLines(url, meetingID: id) {
                try? fm.createDirectory(at: dest, withIntermediateDirectories: true)
                try? removed.write(to: dest.appendingPathComponent(key), atomically: true, encoding: .utf8)
                moved.append(key)
            }
        }
        // Entries folded under this meeting's (same_as) would stay hidden under nothing: unfold them.
        let unfolded = unfold(exportDir.appendingPathComponent(Ledger.fileName), meetingID: id)
        if unfolded > 0 { moved.append("\(unfolded) katlı madde açıldı") }
        // 3. The shared vault files: one Mac only.
        let json = exportDir.appendingPathComponent("\(id).json")
        let doc = MeetingExport.read(json)
        // recorded_on even when the export doesn't decode fully (an older or hand-edited file).
        let raw = (try? Data(contentsOf: json)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let owner = doc?.recorded_on ?? (raw?["recorded_on"] as? String) ?? "air"
        if vault ?? (owner == me) {
            let images = (doc?.items ?? []).compactMap(\.image).filter { !$0.contains("..") && !$0.hasPrefix("/") }
            move(json, "vault/\(id).json")
            move(exportDir.appendingPathComponent("\(id).md"), "vault/\(id).md")
            for i in images { move(exportDir.appendingPathComponent(i), "vault/\(i)") }
            move(exportDir.appendingPathComponent("\(id)/\(MeetingAttach.folder)", isDirectory: true), "vault/\(id)/\(MeetingAttach.folder)")
        }
        if !moved.isEmpty { Log.line("toplantı silindi (30 gün çöp klasöründe): \(id) → \(moved.joined(separator: ", "))") }
        return nil
    }

    /// Rewrites `url` without the meeting's lines; returns the removed lines (nil: none, or unreadable).
    static func removeLines(_ url: URL, meetingID: String) -> String? {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        var keep: [Substring] = [], gone: [Substring] = []
        for l in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            let o = (try? JSONSerialization.jsonObject(with: Data(l.utf8))) as? [String: Any]
            if (o?["meeting_id"] as? String) == meetingID { gone.append(l) } else { keep.append(l) }
        }
        guard !gone.isEmpty else { return nil }
        guard (try? (keep.joined(separator: "\n") + (keep.isEmpty ? "" : "\n")).write(to: url, atomically: true, encoding: .utf8)) != nil else { return nil }
        return gone.joined(separator: "\n") + "\n"
    }

    /// Drops `same_as` pointing at the deleted meeting's entries (ids carry the meeting id); returns how many.
    static func unfold(_ url: URL, meetingID: String) -> Int {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return 0 }
        var n = 0
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: true).map { l -> String in
            guard var o = (try? JSONSerialization.jsonObject(with: Data(l.utf8))) as? [String: Any],
                  let s = o["same_as"] as? String, s.contains(meetingID),
                  let d = try? JSONSerialization.data(withJSONObject: { o["same_as"] = nil; return o }(), options: [.sortedKeys, .withoutEscapingSlashes])
            else { return String(l) }
            n += 1
            return String(decoding: d, as: UTF8.self)
        }
        guard n > 0 else { return 0 }
        try? (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        return n
    }

    /// Bins older than 30 days are deleted for good (launch and every catch-up).
    static func purge(bin: URL = Deletion.trash, now: Date = Date()) {
        let fm = FileManager.default
        for d in (try? fm.contentsOfDirectory(at: bin, includingPropertiesForKeys: [.creationDateKey])) ?? [] {
            guard let c = (try? d.resourceValues(forKeys: [.creationDateKey]))?.creationDate,
                  now.timeIntervalSince(c) > keepDays * 86400 else { continue }
            try? fm.removeItem(at: d)
            Log.line("çöp: \(d.lastPathComponent) 30 gün doldu, kalıcı silindi")
        }
    }
}
