import Foundation

/// Cross-meeting ledger: one append-only list of typed
/// entries — decisions, commitments (owner, due), open questions (asked by / of), risks,
/// numbers — extracted from each meeting's final summary. The brief before the next
/// meeting and the live brain read the open entries for the same company and people, so
/// contradictions with an earlier decision and owed answers surface.
///   meetings/ledger-<machine>.jsonl   (text only; qmd indexes it; the tablet reads ledger*.jsonl)
enum Ledger {
    struct Entry: Codable, Equatable {
        var id: String
        var meeting_id: String
        var at: String                 // meeting start, ISO
        var kind: String               // karar | taahhüt | açık-soru | risk | sayı
        var text: String
        var owner: String?             // taahhüt: who; açık-soru: asked of
        var due: String?               // taahhüt: when (as said)
        var asked_by: String?
        var org: String                // acme | globex | unknown
        var title: String              // meeting title
        var attendees: [String]
        var status: String             // open | done | dismissed ("listeden kaldır", reversible)
        var same_as: String? = nil     // folded under that entry (summary or a hand merge); "" = un-merged
        var orig_text: String? = nil   // a hand merge rewrote `text`; un-merge puts this back
        /// Set when the status is changed by hand or by a later meeting. Each Mac writes ONLY its own
        /// file, so closing the other Mac's entry writes a copy into this Mac's file; readers merge
        /// by id and the newest `updated_at` wins (no git conflict on the other Mac's file).
        var updated_at: String? = nil
        /// This entry is the reason ("gerekçe") of that decision (dragged onto it).
        /// On the child: two Macs adding reasons at once never overwrite each other. "" = removed.
        var reason_for: String? = nil
        /// Who folded it: "scan:<at>" for a weekly/"Tara" review (undone as one batch), nil = by hand.
        var merged_by: String? = nil
        /// Archived by hand (ISO when; "" = taken back): off the lists, never deleted, still found by search
        /// (decisions are archived, not closed). Not a status:
        /// an archived open commitment comes back open.
        var archived: String? = nil
        var isArchived: Bool { !(archived ?? "").isEmpty }

        /// Folded under another entry ("" means a merge was undone).
        var folded: Bool { !(same_as ?? "").isEmpty }
    }

    /// This Mac's file (both Macs append; one shared file would conflict in git). Reads merge all.
    static var fileName: String { "ledger-\(Machine.slug).jsonl" }
    static var url: URL { MeetingExport.dir.appendingPathComponent(fileName) }

    /// Every machine's ledger file in the dir (ledger*.jsonl, including a legacy ledger.jsonl).
    static func loadAll(in dir: URL = MeetingExport.dir) -> [Entry] {
        let all = merge(((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("ledger") && $0.pathExtension == "jsonl" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .flatMap { load(from: $0) })
        // Team: no company split, every entry is one company's (whatever Org.classify guessed at write time).
        return Team.personal ? all : all.map { var e = $0; e.org = Team.firma; return e }
    }

    /// One entry per id: the copy with the newest `updated_at` (nil = as first written), first-seen order.
    static func merge(_ all: [Entry]) -> [Entry] {
        var order: [String] = [], best: [String: Entry] = [:]
        for e in all {
            guard let b = best[e.id] else { order.append(e.id); best[e.id] = e; continue }
            if newer(e.updated_at, than: b.updated_at) { best[e.id] = e }
        }
        // A fold onto a missing entry or onto itself would hide it from every list (an LLM same_as,
        // a renumbered rerun): treat it as not folded, like the tablet does.
        for id in order {
            guard var e = best[id] else { continue }
            if let s = e.same_as, !s.isEmpty, s == e.id || best[s] == nil { e.same_as = nil }
            if let r = e.reason_for, !r.isEmpty, r == e.id || best[r] == nil { e.reason_for = nil }
            best[id] = e
        }
        // Two Macs (or a scan and the tablet) folding A under B and B under A would hide both: in a cycle,
        // the entry with the smallest id stands on its own.
        for id in order {
            var seen: [String] = [id], cur = id
            while let n = best[cur]?.same_as, !n.isEmpty, seen.count < 64 {
                if let i = seen.firstIndex(of: n) {
                    if let k = seen[i...].min() { best[k]?.same_as = nil }
                    break
                }
                seen.append(n); cur = n
            }
        }
        return order.compactMap { best[$0] }
    }

    /// The entry an id has been folded into (itself if not folded).
    static func root(_ id: String, in all: [Entry]) -> String {
        let by = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var cur = id, n = 0
        while let s = by[cur]?.same_as, !s.isEmpty, n < 64 { cur = s; n += 1 }
        return cur
    }

    /// updated_at as instants, not strings ("14:00+03:00" sorts after "13:00+01:00"); nil = oldest.
    static func newer(_ a: String?, than b: String?) -> Bool {
        guard let a else { return false }
        guard let b else { return true }
        let f = ISO8601DateFormatter()
        if let x = f.date(from: a), let y = f.date(from: b) { return x > y }
        return a > b
    }
    /// Every write of a ledger file (main thread clicks, the final pass, a background merge sentence).
    static let lock = NSLock()
    static let kinds: Set<String> = ["karar", "taahhüt", "açık-soru", "risk", "sayı"]

    static func load(from url: URL = Ledger.url) -> [Entry] {
        ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n")
            .compactMap { try? JSONDecoder().decode(Entry.self, from: Data($0.utf8)) }
    }

    /// Re-running a meeting's final pass replaces its entries instead of duplicating them.
    static func replace(meetingID: String, with entries: [Entry], at url: URL = Ledger.url) {
        lock.lock(); defer { lock.unlock() }
        // A file that exists but can't be read must not be rewritten with only this meeting.
        if FileManager.default.fileExists(atPath: url.path), (try? String(contentsOf: url, encoding: .utf8)) == nil {
            Log.line("defter okunamadı, yazılmadı"); return
        }
        let old = load(from: url)
        let kept = old.filter { $0.meeting_id != meetingID }, mine = old.filter { $0.meeting_id == meetingID }
        // What the user did to this meeting's entries (closed, removed, merged, a reason) survives the re-run: carried to the
        // new entry with the same text (same id first; ids are positional). Nothing is dropped:
        // a touched entry the re-run no longer says goes to defter-yetim-<mac>.jsonl.
        func touched(_ o: Entry) -> Bool { o.status != "open" || !(o.same_as ?? "").isEmpty || !(o.reason_for ?? "").isEmpty || o.orig_text != nil || o.archived != nil }
        var used = Set<String>()
        let carried = entries.map { n -> Entry in
            let key = Translations.norm(n.text)
            func same(_ o: Entry) -> Bool { !used.contains(o.id) && (Translations.norm(o.text) == key || Translations.norm(o.orig_text ?? "") == key) }
            guard let o = mine.first(where: { $0.id == n.id && same($0) }) ?? mine.first(where: same) else { return n }
            used.insert(o.id)
            guard touched(o) else { return n }
            var e = n
            e.status = o.status; e.same_as = o.same_as; e.reason_for = o.reason_for; e.merged_by = o.merged_by; e.updated_at = o.updated_at; e.archived = o.archived
            if o.orig_text != nil { e.text = o.text; e.orig_text = o.orig_text }
            return e
        }
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let lost = mine.filter { touched($0) && !used.contains($0.id) }
        if !lost.isEmpty {
            let orphans = url.deletingLastPathComponent().appendingPathComponent("defter-yetim-\(Machine.slug).jsonl")
            let add = Data(lost.compactMap { try? String(decoding: enc.encode($0), as: UTF8.self) }.map { $0 + "\n" }.joined().utf8)
            if let h = try? FileHandle(forWritingTo: orphans) { h.seekToEndOfFile(); h.write(add); try? h.close() } else { try? add.write(to: orphans) }
            Log.line("defter: \(meetingID) yeniden üretildi, eşleşmeyen \(lost.count) elle değişmiş madde defter-yetim'e yazıldı")
        }
        let lines = (kept + carried).compactMap { try? String(decoding: enc.encode($0), as: UTF8.self) }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? (lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")).write(to: url, atomically: true, encoding: .utf8)
    }

    /// The summary's ledger block: a JSON array after the line "---DEFTER---".
    static func parse(_ raw: String, meetingID: String, at: String, org: Org, title: String, attendees: [String]) -> [Entry] {
        guard let a = raw.firstIndex(of: "["), let b = raw.lastIndex(of: "]"), a < b,
              let arr = try? JSONSerialization.jsonObject(with: Data(raw[a...b].utf8)) as? [[String: Any]] else { return [] }
        return arr.enumerated().compactMap { i, o in
            guard let kind = (o["tür"] ?? o["kind"]) as? String, kinds.contains(kind),
                  let text = (o["metin"] ?? o["text"]) as? String, !text.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            // "belirsiz", "—", "yok" mean unknown: keep the field empty so "sahipsiz taahhüt" is findable.
            let unknown: Set<String> = ["", "belirsiz", "bilinmiyor", "yok", "-", "—", "n/a", "unknown", "?"]
            func str(_ k: String...) -> String? {
                k.lazy.compactMap { o[$0] as? String }.first.flatMap { unknown.contains($0.lowercased().trimmingCharacters(in: .whitespaces)) ? nil : $0 }
            }
            return Entry(id: "\(meetingID)#\(i)", meeting_id: meetingID, at: at, kind: kind, text: text,
                         // a voice label ("Speaker 2") means nothing across meetings: no owner
                         owner: str("sahip", "owner", "kime").flatMap { $0.range(of: #"^Speaker \d+$"#, options: .regularExpression) == nil ? $0 : nil },
                         due: str("tarih", "due"), asked_by: str("soran", "asked_by"),
                         org: org.rawValue, title: title, attendees: attendees, status: "open", same_as: str("same_as"))
        }
    }

    /// Open entries that matter for a meeting: same company (unknown matches anything),
    /// shared attendees or a shared distinctive title word, newest first.
    static func relevant(org: Org, title: String, attendees: [String], excluding meetingID: String? = nil,
                         limit: Int = 40, from url: URL? = nil, entries: [Entry]? = nil) -> [Entry] {
        let people = Set(attendees.map { $0.lowercased() })
        let stop: Set<String> = ["meeting", "with", "toplantı", "toplantısı", "sync", "weekly", "call", "the", "and", "ile", "ve"]
        let words = Set(EchoFilter.words(title).filter { $0.count > 3 && !stop.contains($0) })
        return (entries ?? url.map { load(from: $0) } ?? loadAll()).filter { e in
            guard e.status == "open", !e.folded, !e.isArchived, e.meeting_id != meetingID else { return false }
            guard !Team.personal || org == .unknown || e.org == "unknown" || e.org == org.rawValue else { return false }
            let sharedPeople = !people.isDisjoint(with: e.attendees.map { $0.lowercased() })
            let sharedWords = !words.isDisjoint(with: EchoFilter.words(e.title))
            return sharedPeople || sharedWords
        }.sorted { $0.at > $1.at }.prefix(limit).map { $0 }
    }

    /// Closed by a later meeting or by hand (tablet: "ledger <id>:done|open"). Writes ONLY this Mac's
    /// file: its own entry in place, another Mac's entry as an updated copy (merged by `loadAll`).
    /// Returns false when no file has the id.
    @discardableResult
    static func setStatus(id: String, done: Bool, in dir: URL = MeetingExport.dir, now: Date = Date()) -> Bool {
        setStatus(id: id, status: done ? "done" : "open", in: dir, now: now)
    }

    /// open | done | dismissed (tablet and Mac: "ledger <id>:<status>").
    @discardableResult
    static func setStatus(id: String, status: String, in dir: URL = MeetingExport.dir, now: Date = Date()) -> Bool {
        guard var e = loadAll(in: dir).first(where: { $0.id == id }) else { return false }
        e.status = status
        return write([e], in: dir, now: now)
    }

    static func setArchived(id: String, _ on: Bool, in dir: URL = MeetingExport.dir, now: Date = Date()) -> Bool {
        guard var e = loadAll(in: dir).first(where: { $0.id == id }) else { return false }
        e.archived = on ? Control.iso(now) : ""
        return write([e], in: dir, now: now)
    }

    /// A meeting's open entries closed at once (tablet "ledger-meeting <id>:done"); returns how many.
    /// Undo is per entry ("ledger <id>:open"): the tablet knows which ones it closed.
    @discardableResult
    static func closeMeeting(_ meeting: String, in dirs: [URL] = [MeetingExport.dir, MeetingExport.vaultDir], now: Date = Date()) -> Int {
        for dir in dirs {
            // decisions stay: they are never closed, only archived by hand
            let open = loadAll(in: dir).filter { $0.meeting_id == meeting && $0.status == "open" && $0.kind != "karar" }
            guard !open.isEmpty else { continue }
            _ = write(open.map { var e = $0; e.status = "done"; return e }, in: dir, now: now)
            return open.count
        }
        return 0
    }

    /// Hand merge (tablet/Mac, any number of entries): the others fold under `keep`; a new sentence
    /// replaces keep's text (old one kept in orig_text). The tablet app does the same.
    /// `by`: "scan:<at>" for a review's merges (one batch to undo). Merging into a folded entry merges into its root.
    @discardableResult
    static func merge(keep wanted: String, ids: [String], text: String?, by: String? = nil, in dir: URL = MeetingExport.dir, now: Date = Date()) -> Bool {
        let all = loadAll(in: dir)
        let keep = root(wanted, in: all)
        guard var k = all.first(where: { $0.id == keep }) else { return false }
        var changed: [Entry] = []
        for id in Set(ids) where id != keep {   // keep is a root: folding anything under it can't close a cycle
            guard var e = all.first(where: { $0.id == id }), e.org == k.org else { continue }   // never across companies
            e.same_as = keep; e.merged_by = by; changed.append(e)
        }
        // Anything already folded under a merged entry follows it to the new keep (never keep itself:
        // a keep folded under one of `ids` would fold under itself and vanish).
        let moved = Set(changed.map(\.id))
        for var e in all where moved.contains(e.same_as ?? "") && e.id != keep { e.same_as = keep; changed.append(e) }
        // The keep stands on its own, and stays open if anything merged into it is still open.
        var keepChanged = false
        if k.folded { k.same_as = ""; keepChanged = true }
        if k.status != "open", changed.contains(where: { $0.status == "open" }) { k.status = "open"; keepChanged = true }
        if let t = text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty, t != k.text {
            if k.orig_text == nil { k.orig_text = k.text }
            k.text = t
            keepChanged = true
        }
        if keepChanged { changed.append(k) }
        guard !changed.isEmpty else { return false }
        return write(changed, in: dir, now: now)
    }

    /// One child out of a tree ("Ayır" on a branch).
    @discardableResult
    static func split(ids: [String], in dir: URL = MeetingExport.dir, now: Date = Date()) -> Bool {
        let changed = loadAll(in: dir).filter { ids.contains($0.id) && $0.folded }.map { e -> Entry in var e = e; e.same_as = ""; e.merged_by = nil; return e }
        return changed.isEmpty ? false : write(changed, in: dir, now: now)
    }

    /// Undo one review's automatic merges (`merged_by == by`), hand merges stay.
    @discardableResult
    static func undoBatch(_ by: String, in dir: URL = MeetingExport.dir, now: Date = Date()) -> Int {
        let changed = loadAll(in: dir).filter { $0.merged_by == by && $0.folded }.map { e -> Entry in var e = e; e.same_as = ""; e.merged_by = nil; return e }
        return changed.isEmpty || !write(changed, in: dir, now: now) ? 0 : changed.count
    }

    /// `id` becomes a reason of decision `of` (nil/"": no longer a reason). Same company only.
    @discardableResult
    static func setReason(id: String, of: String?, in dir: URL = MeetingExport.dir, now: Date = Date()) -> Bool {
        let all = loadAll(in: dir)
        guard var e = all.first(where: { $0.id == id }) else { return false }
        if let of, !of.isEmpty {
            let target = root(of, in: all)
            guard target != id, let d = all.first(where: { $0.id == target }), d.org == e.org else { return false }
            e.reason_for = target
        } else { e.reason_for = "" }
        return write([e], in: dir, now: now)
    }

    /// A meeting's company, set by hand when it came out "unknown" (Defter Ağaç: the Firma question).
    @discardableResult
    static func setOrg(meeting: String, org: String, in dir: URL = MeetingExport.dir, now: Date = Date()) -> Bool {
        let changed = loadAll(in: dir).filter { $0.meeting_id == meeting && $0.org != org }.map { e -> Entry in var e = e; e.org = org; return e }
        return changed.isEmpty ? false : write(changed, in: dir, now: now)
    }

    /// Undo a hand merge: everything folded under `keep` comes back, keep's own sentence too.
    @discardableResult
    static func unmerge(keep: String, in dir: URL = MeetingExport.dir, now: Date = Date()) -> Bool {
        let all = loadAll(in: dir)
        var changed = all.filter { $0.same_as == keep }.map { e -> Entry in var e = e; e.same_as = ""; return e }
        if var k = all.first(where: { $0.id == keep }), let o = k.orig_text { k.text = o; k.orig_text = nil; changed.append(k) }
        guard !changed.isEmpty else { return false }
        return write(changed, in: dir, now: now)
    }

    /// Writes ONLY this Mac's file: its own entries in place, other Macs' as updated copies.
    private static func write(_ changed: [Entry], in dir: URL, now: Date) -> Bool {
        lock.lock(); defer { lock.unlock() }
        // A tablet command queued offline carries the time it was tapped (`now`): an entry changed
        // later than that (on this or the other Mac) is not rolled back.
        let current = Dictionary(loadAll(in: dir).map { ($0.id, $0.updated_at) }, uniquingKeysWith: { a, _ in a })
        let stamp = Control.iso(now)
        let changed = changed.filter { !newer(current[$0.id] ?? nil, than: stamp) }
        guard !changed.isEmpty else { Log.line("defter: daha yeni bir değişiklik var, eski komut atlandı"); return true }
        let own = dir.appendingPathComponent(fileName)
        if FileManager.default.fileExists(atPath: own.path), (try? String(contentsOf: own, encoding: .utf8)) == nil {
            Log.line("defter okunamadı, yazılmadı"); return false
        }
        var mine = load(from: own)
        for var e in changed {
            e.updated_at = Control.iso(now)
            if let i = mine.firstIndex(where: { $0.id == e.id }) { mine[i] = e } else { mine.append(e) }
        }
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let lines = mine.compactMap { try? String(decoding: enc.encode($0), as: UTF8.self) }
        try? (lines.joined(separator: "\n") + "\n").write(to: own, atomically: true, encoding: .utf8)
        return true
    }

    /// The summary's {"tür":"kapandı","id":…} items: earlier open entries this meeting closed.
    static func closedIDs(_ raw: String) -> [String] { later(raw).filter { $0.kind == "kapandı" }.map(\.id) }
    /// …and {"tür":"değişti"} (a decision changed or confirmed later), with the model's one-line "how".
    static func later(_ raw: String) -> [(id: String, kind: String, how: String)] {
        guard let a = raw.firstIndex(of: "["), let b = raw.lastIndex(of: "]"), a < b,
              let arr = try? JSONSerialization.jsonObject(with: Data(raw[a...b].utf8)) as? [[String: Any]] else { return [] }
        return arr.compactMap { o in
            guard let k = (o["tür"] ?? o["kind"]) as? String, ["kapandı", "değişti"].contains(k), let id = o["id"] as? String else { return nil }
            return (id, k, ((o["metin"] ?? o["text"]) as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    /// For prompts: one line per entry (with its id, so a later summary can close it).
    static func lines(_ entries: [Entry]) -> String {
        entries.map { e in
            let tr = Team.personal   // team prompts are English
            var s = "- [\(e.id)] [\(LedgerReview.kindName(e.kind))] \(e.text)"
            if let o = e.owner { s += " · \(e.kind == "açık-soru" ? (tr ? "kime" : "asked of") : (tr ? "sahip" : "owner")): \(o)" }
            if let d = e.due { s += " · \(tr ? "tarih" : "due"): \(d)" }
            if let a = e.asked_by { s += " · \(tr ? "soran" : "asked by"): \(a)" }
            return s + " (\(e.at.prefix(10)), \(e.title))"
        }.joined(separator: "\n")
    }
}
