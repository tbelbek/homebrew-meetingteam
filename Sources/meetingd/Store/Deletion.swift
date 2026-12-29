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

    private static let pendingLock = NSLock()
    private static var pending: [(id: String, run: () -> () -> Void)] = []   // run moves the files, its result reports
    static func isPending(_ id: String) -> Bool { pendingLock.lock(); defer { pendingLock.unlock() }; return pending.contains { $0.id == id } }

    /// Never waits: a final pass holds the queue for many minutes, and a `queue.sync` here froze the app.
    /// The running pass does it at its next safe point (`drain`), an idle queue at once. `done` on the main queue.
    static func request(_ id: String, vault: Bool? = nil, root: URL = MeetingStore.root, exportDir: URL = MeetingExport.dir,
                        bin: URL = Deletion.trash, done: ((String?) -> Void)? = nil) {
        let real = root == MeetingStore.root
        if real {                       // survives a quit: `resume` asks again at launch
            Log.line("silme istendi: \(id)")
            var w = waiting; w[id] = vault == true; UserDefaults.standard.set(w, forKey: waitingKey)
        }
        pendingLock.lock()
        pending.append((id, {
            let error = delete(id, vault: vault, root: root, exportDir: exportDir, bin: bin)
            return {
                DispatchQueue.main.async {
                    if real { var w = waiting; w[id] = nil; UserDefaults.standard.set(w, forKey: waitingKey) }
                    done?(error)
                }
            }
        }))
        pendingLock.unlock()
        FinalTranscript.queue.async { drain() }
    }
    private static let waitingKey = "pendingDeletes"      // id → "move the vault files too"; written on the main queue only
    private static var waiting: [String: Bool] { UserDefaults.standard.dictionary(forKey: waitingKey) as? [String: Bool] ?? [:] }
    /// At launch, before the catch-up starts a pass for a meeting that should be gone.
    static func resume() { for (id, vault) in waiting where valid(id) { request(id, vault: vault ? true : nil) } }

    /// Only where the final pass writes nothing. An id stays pending until its files are moved.
    static func drain() {
        while true {
            pendingLock.lock(); let next = pending.first; pendingLock.unlock()
            guard let next else { return }
            let report = next.run()
            pendingLock.lock(); pending.removeFirst(); pendingLock.unlock()
            report()                    // after it left the list: a failed one must show up again in the window
        }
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
        // What was made from it later, this Mac's rows only: orphaned Ledger lines and notes on Ledger entries.
        let ids = Set([id] + parts.filter(valid)), refs = ids.compactMap(MeetingRef.ref) + ids
        let derived: [(String, String?)] = [
            ("defter-yetim-\(Machine.slug).jsonl", Ledger.lock.withLock { strip(exportDir.appendingPathComponent("defter-yetim-\(Machine.slug).jsonl")) { ids.contains($0["meeting_id"] as? String ?? "") } }),
            (LedgerNotes.fileName, LedgerNotes.lock.withLock { strip(exportDir.appendingPathComponent(LedgerNotes.fileName)) { o in
                ids.contains(o["meeting"] as? String ?? "")                     // on its own entries; or written by its final pass on an older one
                    || (ids.contains(o["ek"] as? String ?? "") && refs.contains { (o["text"] as? String ?? "").hasPrefix($0 + " · ") })
            } }),
        ]
        for (name, removed) in derived {
            guard let removed else { continue }
            try? fm.createDirectory(at: dest, withIntermediateDirectories: true)
            try? removed.write(to: dest.appendingPathComponent(name), atomically: true, encoding: .utf8)
            moved.append("\(name) \(removed.split(separator: "\n").count) satır")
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
            move(exportDir.appendingPathComponent(id, isDirectory: true), "vault/\(id)")   // frames (also those of a pass stopped halfway), attachments
            move(json, "vault/\(id).json")
            move(exportDir.appendingPathComponent("\(id).md"), "vault/\(id).md")
            for i in images { move(exportDir.appendingPathComponent(i), "vault/\(i)") }
        }
        if !moved.isEmpty { Log.line("toplantı silindi (30 gün çöp klasöründe): \(id) → \(moved.joined(separator: ", "))") }
        if fm.fileExists(atPath: root.appendingPathComponent(id).path) || ((vault ?? (owner == me)) && fm.fileExists(atPath: json.path)) {
            return "the files could not be moved to the trash folder"
        }
        return nil
    }

    /// Rewrites `url` without the meeting's lines; returns the removed lines (nil: none, or unreadable).
    static func removeLines(_ url: URL, meetingID: String) -> String? {
        Ledger.lock.withLock { strip(url) { $0["meeting_id"] as? String == meetingID } }
    }
    /// The caller holds the file's own lock.
    static func strip(_ url: URL, where match: ([String: Any]) -> Bool) -> String? {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        var keep: [Substring] = [], gone: [Substring] = []
        for l in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            let o = (try? JSONSerialization.jsonObject(with: Data(l.utf8))) as? [String: Any]
            if let o, match(o) { gone.append(l) } else { keep.append(l) }
        }
        guard !gone.isEmpty else { return nil }
        guard (try? (keep.joined(separator: "\n") + (keep.isEmpty ? "" : "\n")).write(to: url, atomically: true, encoding: .utf8)) != nil else { return nil }
        return gone.joined(separator: "\n") + "\n"
    }

    /// Drops `same_as` pointing at the deleted meeting's entries (ids carry the meeting id); returns how many.
    static func unfold(_ url: URL, meetingID: String) -> Int {
        Ledger.lock.lock(); defer { Ledger.lock.unlock() }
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
