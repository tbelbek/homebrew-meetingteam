import CryptoKit
import Foundation

/// English copies of what the user shows people who don't speak Turkish. A cache keyed by the text itself, not a field on each record, so it survives the card
/// redesign and a rename/merge just misses and is translated on the next sweep.
///   `meetings/translations-<machine>.jsonl`: {"h","tr","en","m","ts"} — each Mac writes its own,
///   readers (Mac, tablet via the hub) merge all, newest `ts` wins.
/// Rule for new visible text (cards of the redesign too): add it to `texts(in:)`, nothing else.
enum Translations {
    struct Rec: Codable { let h: String; let tr: String; let en: String; let m: String; let ts: String }

    static var fileName: String { "translations-\(Machine.slug).jsonl" }
    static let lock = NSLock()
    private static var running = false
    private static let queue = DispatchQueue(label: "meetingd.translations", qos: .utility)   // never holds up a final pass
    /// What the UI shows: refreshed by the History window's reload (cheap: one file per Mac).
    private static var current: [String: String] = [:]
    static func refresh(in dir: URL = MeetingExport.dir) { let m = load(in: dir); lock.lock(); current = m; lock.unlock() }
    static func en(_ text: String) -> String? { lock.lock(); defer { lock.unlock() }; return current[key(text)] }

    /// Trim, collapse whitespace, NFC; never case-folded (Turkish İ/ı, and the output keeps its case).
    static func norm(_ s: String) -> String {
        s.precomposedStringWithCanonicalMapping.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    static func key(_ s: String) -> String {
        SHA256.hash(data: Data(norm(s).utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    static func load(in dir: URL = MeetingExport.dir) -> [String: String] {
        var best: [String: Rec] = [:]
        let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("translations-") && $0.pathExtension == "jsonl" }
        for f in files {
            for line in ((try? String(contentsOf: f, encoding: .utf8)) ?? "").split(separator: "\n") {
                guard let r = try? JSONDecoder().decode(Rec.self, from: Data(line.utf8)) else { continue }
                if let b = best[r.h], b.ts >= r.ts { continue }
                best[r.h] = r
            }
        }
        return best.mapValues(\.en)
    }

    static func append(_ recs: [Rec], in dir: URL) {
        guard !recs.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        let url = dir.appendingPathComponent(fileName)
        let lines = recs.compactMap { try? String(decoding: JSONEncoder().encode($0), as: UTF8.self) }.joined(separator: "\n") + "\n"
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(lines.utf8)); try? h.close() }
        else { try? lines.write(to: url, atomically: true, encoding: .utf8) }
    }

    /// Every text a person reads, grouped so the model sees its neighbours (a short topic name alone
    /// translates badly): one group per meeting (its Defter entries and cards), then the tree's names.
    static func texts(in dir: URL = MeetingExport.dir) -> [[String]] {
        // Only what this Mac made (its own Defter file, meetings it recorded, its own tree file): the two Macs
        // would otherwise both translate everything at start.
        let own = Set(Ledger.load(from: dir.appendingPathComponent(Ledger.fileName)).map(\.meeting_id))
        var groups: [String: [String]] = [:]
        for e in Ledger.loadAll(in: dir) where e.status != "dismissed" && own.contains(e.meeting_id) { groups[e.meeting_id, default: []].append(e.text) }
        for u in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        where u.pathExtension == "json" && u.lastPathComponent.hasPrefix("20") {
            guard let d = MeetingExport.read(u), own.contains(d.id) || d.recorded_on == Machine.short else { continue }
            for i in d.items where i.kind == "card" && i.hidden == nil && i.merged_into == nil {
                groups[d.id, default: []] += [i.title, i.body].compactMap { $0 }
            }
        }
        for n in LedgerNotes.load(in: dir) where n.m == Machine.slug { groups[n.meeting, default: []].append(n.text) }   // notes this Mac wrote
        let tree = Topics.load(from: dir.appendingPathComponent(Topics.fileName))
            .filter { ["project", "party", "topic"].contains($0.t) && $0.deleted != true }.compactMap(\.name)
        let cr = Clouds.load(from: dir.appendingPathComponent(Clouds.fileName))
        // Split into typed parts: as one `+` chain Swift 6.3 gave up type-checking it.
        let names: [String] = cr.filter { ["cloud", "branch", "rename"].contains($0.t) }.compactMap(\.title)   // bulut and başlık names (also by hand)
        let links: [String] = cr.filter { $0.t == "cloud_link" }.compactMap(\.why)                                // why two clouds conflict
        let gists: [String] = cr.compactMap(\.gist)                                                                // başlık context sentences
        let briefs: [String] = cr.compactMap(\.brief).flatMap { b -> [String] in                                   // E: why, options, settled, blockers
            let options: [String] = b.secenekler.flatMap { o -> [String] in [o.ad] + [o.neden].compactMap { $0 } }
            let blockers: [String] = b.engeller.flatMap { e -> [String] in [e.ne] + [e.etki, e.sor].compactMap { $0 } }
            return [b.neden] + b.bilinen + options + blockers
        }.filter { !$0.isEmpty }
        let clouds: [String] = names + links + gists + briefs
        return groups.keys.sorted().map { groups[$0]! } + [tree, clouds].filter { !$0.isEmpty }
    }

    static let prompt = """
    Translate each Turkish text into natural, concise English for colleagues who don't speak Turkish. \
    Input is JSON {"<key>": "<text>"}. Output ONLY JSON with exactly the same keys: {"<key>": "<English>"}. \
    Keep people's names, company and product names, ticket ids, code, numbers, amounts, dates and units exactly as written. \
    If a text is already English, return it unchanged. No notes, no extra keys.
    """

    /// The digits of a translation must be the source's (a model that "fixes" 120 → 100 is worse than none).
    static func sameNumbers(_ a: String, _ b: String) -> Bool {
        func nums(_ s: String) -> [String] { s.split { !$0.isNumber }.map(String.init).sorted() }
        return nums(a) == nums(b)
    }

    /// Translate what is missing, in batches; idempotent (after a meeting, at start, on "translate").
    /// Returns how many were added.
    @discardableResult
    static func sweep(in dir: URL = MeetingExport.dir, now: Date = Date(), batch: Int = 40,
                      ask: (String) -> String? = { Summary.ask($0, prompt: prompt, model: "haiku", minLength: 2) }) -> Int {
        var have = load(in: dir), added = 0
        for g in texts(in: dir) {
            var todo: [String: String] = [:]
            for t in g where !norm(t).isEmpty { let k = key(t); if have[k] == nil { todo[k] = norm(t) } }
            let keys = todo.keys.sorted()
            for start in stride(from: 0, to: keys.count, by: batch) {
                let part = Dictionary(uniqueKeysWithValues: keys[start..<min(start + batch, keys.count)].map { ($0, todo[$0]!) })
                guard let input = try? JSONSerialization.data(withJSONObject: part, options: [.sortedKeys]),
                      let out = Topics.json(ask(String(decoding: input, as: UTF8.self)), [String: String].self),
                      Set(out.keys) == Set(part.keys) else { Log.line("çeviri: bir parti okunamadı (\(part.count) metin)"); continue }
                let recs = part.compactMap { k, tr -> Rec? in
                    guard let en = out[k]?.trimmingCharacters(in: .whitespacesAndNewlines), !en.isEmpty, sameNumbers(tr, en) else { return nil }
                    return Rec(h: k, tr: tr, en: en, m: "haiku", ts: Control.iso(now))
                }
                append(recs, in: dir)
                recs.forEach { have[$0.h] = $0.en }
                added += recs.count
            }
        }
        return added
    }

    /// One sweep at a time, off the main thread.
    static func sweepAsync(_ done: (() -> Void)? = nil) {
        guard Team.personal else { done?(); return }      // team: one language, no English copies
        lock.lock(); if running { lock.unlock(); return }; running = true; lock.unlock()
        queue.async {
            let n = sweep()
            refresh()
            lock.lock(); running = false; lock.unlock()
            if n > 0 { Log.line("çeviri: \(n) metin EN") }
            DispatchQueue.main.async { done?() }
        }
    }
}
