import Foundation

/// Defter "Bulut":
/// ONE thing followed across meetings — a decision topic, a risk, a number, a job, a question. Every placed card
/// sits in exactly one cloud with a relation (rel) to what the cloud said before. The model only files cards (K);
/// the current state and the title are computed here, never written by the model.
///   `meetings/clouds-<machine>.jsonl` — each Mac writes only its own file; readers merge all.
///   (Not in the topics file: that one is rewritten by the tree's scans. The tablet app reads this format too.)
/// Resolve per (t, id): user over llm, then the newest ts (as Topics).
/// The cloud has no project field: its project is where its cards are placed now.
/// Entry ids are positional and a rebuild may renumber them, so an in_cloud also keeps `h` (the card text's key);
/// on read a mismatch is looked up by text in the same meeting, else the card is just not in a cloud (K asks again).
/// M: merge proposals the owner accepts/rejects (`cloud_merge`), conflicts between clouds (`cloud_link`).
/// Başlık ("Proje › Başlık › Bulut"): the tree's first level as `branch`
/// records here (the old live tree is left as it is), a cloud's başlık as `in_branch`; built once per project, then frozen.
/// Not yet: E (why/blockers), in_cloud.target, başlık context sentence, alt başlık proposal.
enum Clouds {
    struct Rec: Codable, Equatable {
        var t: String                  // cloud | in_cloud | built (a Mac finished the backfill: live K may run)
        var id: String                 // cloud: c_<hex> · in_cloud: the entry id
        var by: String                 // user | llm
        var v: String                  // which step/prompt wrote it ("K@1")
        var ts: String
        var m: String? = nil           // writing Mac
        var org: String? = nil         // cloud
        var title: String? = nil       // cloud: the topic's NAME, not a claim
        var cloud: String? = nil       // in_cloud
        var rel: String? = nil         // in_cloud: girdi | karar | teyit | değiştirir | çelişir | cevaplar | günceller | ilerleme
        var h: String? = nil           // in_cloud: Translations.key(card text) at filing time · m_seen: key of the cloud set M last saw
        var into: String? = nil        // cloud_merge: the cloud that keeps its id
        var from: [String]? = nil      // cloud_merge: shown under `into` once accepted
        var status: String? = nil      // cloud_merge: proposed | accepted | rejected (every pair in it then stays apart)
        var a: String? = nil           // cloud_link (kind conflicts): the two clouds
        var b: String? = nil
        var kind: String? = nil
        var why: String? = nil
        var project: String? = nil     // branch: the tree project it belongs to
        var branches: [String]? = nil  // in_branch (id = cloud id): its başlık, at most 2
        var brief: Brief? = nil        // cloud_brief (id = cloud id, h = its inputs): E
        var gist: String? = nil        // branch_gist (id = başlık id, h = its inputs): the context sentence
    }
    /// E's write-up of a cloud: why it stands where it does, options, what is settled,
    /// and the blockers. Card refs are entry ids. Engel ids are stable: E is shown the previous ones and keeps them.
    struct Brief: Codable, Equatable {
        struct Opt: Codable, Equatable { var ad: String; var durum: String; var neden: String?; var kanit: [String] }
        struct Engel: Codable, Equatable {
            var id: String; var tur: String; var ne: String
            var etki: String? = nil, kim: String? = nil, kim_kaynak: String? = nil, sor: String? = nil
            var kanit: [String] = []
        }
        var kod: String                // var | yok (no code concern: no blockers shown)
        var neden: String
        var neden_kanit: [String] = []
        var secenekler: [Opt] = []
        var bilinen: [String] = []
        var engeller: [Engel] = []
    }
    /// Team edition is English-only: the same sentence in both languages (personal keeps the Turkish one).
    static func L(_ tr: String, _ en: String) -> String { Team.personal ? tr : en }
    /// Stored relations stay the Turkish keys (both editions read the same records); team shows and asks in English.
    static let relEN = ["girdi": "input", "karar": "decision", "teyit": "confirms", "değiştirir": "changes",
                        "çelişir": "contradicts", "cevaplar": "answers", "günceller": "updates", "ilerleme": "progress"]
    static func relName(_ r: String) -> String { Team.personal ? r : relEN[r] ?? r }
    /// Team prompts ask for English JSON keys and values; the reply is renamed to the stored (Turkish) schema before decoding.
    static let keyTR = ["cloud": "bulut", "new": "yeni", "title": "baslik", "merge": "birlestir", "conflicts": "celiski", "why": "neden",
                        "code_related": "kod_ilgisi", "why_evidence": "neden_kanit", "options": "secenekler", "name": "ad", "status": "durum",
                        "evidence": "kanit", "settled": "bilinen", "unclear": "belirsiz", "type": "tur", "what": "ne", "impact": "etki",
                        "who": "kim", "who_source": "kim_kaynak", "ask": "sor", "branches": "dallar", "clouds": "bulutlar", "branch": "dal"]
    static let valueTR: [String: [String: String]] = [
        "rel": Dictionary(uniqueKeysWithValues: relEN.map { ($1, $0) }),
        "kod_ilgisi": ["yes": "var", "no": "yok"],
        "durum": ["chosen": "seçildi", "rejected": "reddedildi", "open": "açık"],
        "kim_kaynak": ["card": "kart", "guess": "tahmin"]]
    static func decode<T: Decodable>(_ raw: String?, _ t: T.Type) -> T? { Team.personal ? Topics.json(raw, t) : decodeEN(raw, t) }
    /// An English reply (team prompts) decoded into the stored schema.
    static func decodeEN<T: Decodable>(_ raw: String?, _ t: T.Type) -> T? {
        guard let raw, let a = raw.firstIndex(of: "{"), let b = raw.lastIndex(of: "}"), a < b,
              let obj = try? JSONSerialization.jsonObject(with: Data(raw[a...b].utf8)) else { return nil }
        func tr(_ x: Any) -> Any {
            if let d = x as? [String: Any] {
                var out: [String: Any] = [:]
                for (k, v) in d {
                    let k2 = keyTR[k] ?? k
                    if let sv = v as? String, let m = valueTR[k2]?[sv.lowercased()] { out[k2] = m } else { out[k2] = tr(v) }
                }
                return out
            }
            if let arr = x as? [Any] { return arr.map(tr) }
            return x
        }
        guard let data = try? JSONSerialization.data(withJSONObject: tr(obj)) else { return nil }
        return try? JSONDecoder().decode(t, from: data)
    }
    static let engelStates: Set<String> = ["asked", "answered", "not_blocking"]   // engel_state.status; none = open
    static let rels: Set<String> = ["girdi", "karar", "teyit", "değiştirir", "çelişir", "cevaplar", "günceller", "ilerleme"]
    static var fileName: String { "clouds-\(Machine.slug).jsonl" }
    static let lock = NSLock()

    static func wins(_ a: Rec, over b: Rec) -> Bool {
        if a.by != b.by { return a.by == "user" }
        return Ledger.newer(a.ts, than: b.ts)
    }
    static func files(in dir: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("clouds-") && $0.pathExtension == "jsonl" }
    }
    /// Live K runs only once a backfill FINISHED (not merely started: a half-built set synced to the other Mac
    /// would make it open clouds the backfill is about to make).
    static func exists(in dir: URL = MeetingExport.dir) -> Bool { loadAll(in: dir).values.contains { $0.t == "built" } }
    static func load(from url: URL) -> [Rec] {
        ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n")
            .compactMap { try? JSONDecoder().decode(Rec.self, from: Data($0.utf8)) }
    }
    static func loadAll(in dir: URL = MeetingExport.dir) -> [String: Rec] {
        var best: [String: Rec] = [:]
        for r in files(in: dir).flatMap(load) {
            let k = r.t + "|" + r.id
            if best[k].map({ wins(r, over: $0) }) ?? true { best[k] = r }
        }
        return best
    }
    /// Writes ONLY this Mac's file; a model write never replaces a user's.
    @discardableResult
    static func write(_ recs: [Rec], in dir: URL = MeetingExport.dir) -> Int {
        lock.lock(); defer { lock.unlock() }
        let all = loadAll(in: dir)
        let fresh = recs.filter { r in all[r.t + "|" + r.id].map { wins(r, over: $0) } ?? true }
        guard !fresh.isEmpty else { return 0 }
        let own = dir.appendingPathComponent(fileName)
        if FileManager.default.fileExists(atPath: own.path), (try? String(contentsOf: own, encoding: .utf8)) == nil {
            Log.line("bulut dosyası okunamadı, yazılmadı"); return 0
        }
        var mine = load(from: own)
        for r in fresh {
            if let i = mine.firstIndex(where: { $0.t == r.t && $0.id == r.id }) { mine[i] = r } else { mine.append(r) }
        }
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let lines = mine.compactMap { try? String(decoding: enc.encode($0), as: UTF8.self) }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? (lines.joined(separator: "\n") + "\n").write(to: own, atomically: true, encoding: .utf8)
        return fresh.count
    }

    static func hashes(_ e: Ledger.Entry) -> Set<String> { Set([e.text, e.orig_text].compactMap { $0 }.map(Translations.key)) }
    static func seq(_ id: String) -> Int { Int(id.split(separator: "#").last ?? "") ?? 0 }
    static func meeting(of id: String) -> String { id.split(separator: "#").first.map(String.init) ?? id }

    // MARK: the resolved view

    struct Member { let entry: Ledger.Entry; let rel: String }
    struct Snapshot {
        let clouds: [String: Rec]                        // cloud id → cloud rec
        let of: [String: (cloud: String, rel: String)]   // entry id → its cloud (after the text check)
        let members: [String: [Member]]                  // cloud id → members, oldest first
        let orphans: Int                                 // in_clouds whose card is gone/reworded (K asks again)
        var root: [String: String] = [:]                 // a merged-away cloud → the cloud it shows under
        var branches: [String: Rec] = [:]                // başlık id → rec
        var branchOf: [String: [String]] = [:]           // live cloud → its başlık (1, at most 2)
        var merges: [Rec] = []                           // pending proposals among live clouds, none joining an apart pair
        var links: [Rec] = []                            // conflicts between two live clouds (a, b already their roots)
        var joined: [Rec] = []                           // accepted merges into a live cloud ("Ayır" = Geri al)
        func cloud(of e: Ledger.Entry) -> Rec? { of[e.id].flatMap { clouds[$0.cloud] } }
        func joined(into c: String) -> [Rec] { joined.filter { $0.into == c } }
        var briefs: [String: Brief] = [:]                // live cloud → E's write-up
        var engelState: [String: String] = [:]           // engel id → asked | answered | not_blocking (none = open)
        var gists: [String: String] = [:]                // başlık id → context sentence
        /// Blockers still in the way: the cloud concerns code and the owner has not marked them answered / not one.
        func openEngels(_ c: String) -> [Brief.Engel] {
            guard let b = briefs[c], b.kod == "var" else { return [] }
            return b.engeller.filter { !["answered", "not_blocking"].contains(engelState[$0.id] ?? "") }
        }
        func merges(of c: String) -> [Rec] { merges.filter { $0.into == c || ($0.from ?? []).contains(c) } }
        func links(of c: String) -> [Rec] { links.filter { $0.a == c || $0.b == c } }
    }

    // MARK: merges (M) — proposals only; the owner's word applies them

    static func pairKey(_ x: String, _ y: String) -> String { x < y ? x + "|" + y : y + "|" + x }
    static func pairs(_ ids: [String]) -> [String] {
        ids.indices.flatMap { i in ids.indices.filter { $0 > i }.map { pairKey(ids[i], ids[$0]) } }
    }
    static func group(_ m: Rec) -> [String] { (m.into.map { [$0] } ?? []) + (m.from ?? []) }
    /// Accepted merges: every from-cloud → the cloud it now shows under (chains followed). Oldest decision first and
    /// the first claim on a cloud wins, a link that would close a loop is skipped: the same answer on every launch,
    /// and no cloud ever ends up under itself (its cards would vanish).
    static func roots(_ recs: [Rec]) -> [String: String] {
        var up: [String: String] = [:]
        func top(_ c: String) -> String { var c = c, seen: Set<String> = [c]; while let n = up[c], seen.insert(n).inserted { c = n }; return c }
        for r in recs.filter({ $0.t == "cloud_merge" && $0.status == "accepted" }).sorted(by: { ($0.ts, $0.id) < ($1.ts, $1.id) }) {
            guard let into = r.into else { continue }
            for f in r.from ?? [] where f != into && up[f] == nil && top(into) != f { up[f] = into }
        }
        var out: [String: String] = [:]
        for f in up.keys { out[f] = top(f) }
        return out
    }
    /// Başlık: the first skeleton a project got (oldest ts, then Mac) — two Macs crossing the threshold at once never
    /// give a project two sets.
    static func skeletons(_ recs: [Rec]) -> [String: Rec] {
        let bs = recs.filter { $0.t == "branch" && $0.project != nil }
        let first = Dictionary(grouping: bs, by: { $0.project! }).mapValues { g in g.map { ($0.ts, $0.m ?? "") }.min { $0 < $1 }! }
        return Dictionary(bs.filter { b in first[b.project!].map { $0 == (b.ts, b.m ?? "") } ?? false }.map { ($0.id, $0) },
                          uniquingKeysWith: { a, _ in a })
    }
    /// "Ayrı kalsın" (and a split merge): every pair inside a rejected proposal is never proposed again.
    static func apart(_ recs: [Rec]) -> Set<String> {
        Set(recs.filter { $0.t == "cloud_merge" && $0.status == "rejected" }.flatMap { pairs(group($0)) })
    }

    static func snapshot(entries all: [Ledger.Entry], in dir: URL = MeetingExport.dir) -> Snapshot {
        let recs = Array(loadAll(in: dir).values)
        let root = roots(recs)
        let names = Dictionary(recs.filter { $0.t == "rename" }.compactMap { r in r.title.map { (r.id, $0) } }, uniquingKeysWith: { a, _ in a })
        // a hand rename overlays the title; the cloud/başlık record itself stays as written (its ts picks the skeleton)
        let clouds = Dictionary(recs.filter { $0.t == "cloud" }.map { r -> (String, Rec) in var r = r; r.title = names[r.id] ?? r.title; return (r.id, r) },
                                uniquingKeysWith: { a, _ in a })
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let byMeeting = Dictionary(grouping: all, by: \.meeting_id)
        var of: [String: (cloud: String, rel: String)] = [:], orphans = 0
        // A user's move beats the model's filing of the same entry already (same key); stable order for the text fallback.
        for r in recs.filter({ $0.t == "in_cloud" }).sorted(by: { ($0.by == "user" ? 0 : 1, $0.id) < ($1.by == "user" ? 0 : 1, $1.id) }) {
            guard let c = r.cloud, clouds[c] != nil else { continue }
            var target: Ledger.Entry? = byID[r.id]
            if let h = r.h, let e = target, !hashes(e).contains(h) { target = nil }
            if target == nil, let h = r.h {
                target = byMeeting[meeting(of: r.id)]?.first { of[$0.id] == nil && hashes($0).contains(h) }
            }
            guard let e = target, of[e.id] == nil else { orphans += 1; continue }
            of[e.id] = (root[c] ?? c, rels.contains(r.rel ?? "") ? r.rel! : "girdi")
        }
        var members: [String: [Member]] = [:]
        for (id, x) in of { if let e = byID[id] { members[x.cloud, default: []].append(Member(entry: e, rel: x.rel)) } }
        for k in members.keys { members[k]!.sort { ($0.entry.at, seq($0.entry.id)) < ($1.entry.at, seq($1.entry.id)) } }
        let live = { (c: String) in clouds[c] != nil && root[c] == nil && members[c] != nil }
        let ap = apart(recs)
        let merges = recs.filter { m in
            guard m.t == "cloud_merge", m.status == "proposed" else { return false }
            let ids = group(m)
            return ids.count >= 2 && ids.allSatisfy(live) && pairs(ids).allSatisfy { !ap.contains($0) }
        }.sorted { $0.id < $1.id }
        var seenLink = Set<String>()
        let links = recs.filter { $0.t == "cloud_link" && $0.kind == "conflicts" && $0.status != "rejected" }.sorted { $0.id < $1.id }
            .compactMap { l -> Rec? in
                guard let a0 = l.a, let b0 = l.b else { return nil }
                let a = root[a0] ?? a0, b = root[b0] ?? b0   // a merge may have joined the two: then it is no conflict between clouds
                guard a != b, live(a), live(b), seenLink.insert(pairKey(a, b)).inserted else { return nil }
                var x = l; x.a = a; x.b = b; return x
            }
        let branches = skeletons(recs).mapValues { r -> Rec in var r = r; r.title = names[r.id] ?? r.title; return r }
        let briefs = Dictionary(recs.filter { $0.t == "cloud_brief" && live($0.id) }.compactMap { r in r.brief.map { (r.id, $0) } }, uniquingKeysWith: { a, _ in a })
        let engelState = Dictionary(recs.filter { $0.t == "engel_state" && engelStates.contains($0.status ?? "") }.map { ($0.id, $0.status!) },
                                    uniquingKeysWith: { a, _ in a })
        let gists = Dictionary(recs.filter { $0.t == "branch_gist" && branches[$0.id] != nil }.compactMap { r in r.gist.map { (r.id, $0) } },
                               uniquingKeysWith: { a, _ in a })
        let joined = recs.filter { $0.t == "cloud_merge" && $0.status == "accepted" && $0.into.map { live($0) } == true }.sorted { $0.id < $1.id }
        var branchOf: [String: [String]] = [:]
        for r in recs where r.t == "in_branch" && live(r.id) {
            let bs = (r.branches ?? []).filter { branches[$0] != nil }
            if !bs.isEmpty { branchOf[r.id] = Array(bs.prefix(2)) }
        }
        return Snapshot(clouds: clouds, of: of, members: members, orphans: orphans, root: root, branches: branches,
                        branchOf: branchOf, merges: merges, links: links, joined: joined, briefs: briefs, engelState: engelState, gists: gists)
    }

    // MARK: state (code, not the model)

    struct State {
        var items: [Member] = []
        var cur: Ledger.Entry? = nil
        var curDay: [Ledger.Entry] = []
        var conflict: [Ledger.Entry] = []
        var nums: [Ledger.Entry] = []
        var openQ: [Ledger.Entry] = [], openRisk: [Ledger.Entry] = [], openTask: [Ledger.Entry] = []
    }
    static func day(_ e: Ledger.Entry) -> String { String(e.at.prefix(10)) }
    static func ddmm(_ e: Ledger.Entry) -> String { let d = day(e); return d.count == 10 ? "\(d.suffix(2)).\(d.dropFirst(5).prefix(2))" : d }

    static func state(_ members: [Member]) -> State {
        var s = State()
        s.items = members.filter { $0.entry.status != "dismissed" }
        for x in s.items {
            // A decision card that "answers" the cloud's question is a decision too.
            if x.rel == "karar" || x.rel == "değiştirir" || (x.entry.kind == "karar" && (x.rel == "cevaplar" || (x.rel == "teyit" && s.cur == nil))) {
                s.cur = x.entry; s.conflict = []
            }
            else if x.rel == "çelişir" { s.conflict.append(x.entry) }
        }
        func later(_ e: Ledger.Entry, _ rs: Set<String>) -> Bool { s.items.contains { $0.entry.at > e.at && rs.contains($0.rel) } }
        let kind = { (k: String) in s.items.map(\.entry).filter { $0.kind == k } }
        if let c = s.cur {
            s.curDay = s.items.filter { day($0.entry) == day(c) && ($0.rel == "karar" || $0.rel == "değiştirir" || ($0.entry.kind == "karar" && $0.rel != "çelişir")) }.map(\.entry)
            if s.curDay.isEmpty { s.curDay = [c] }
        }
        let nums = kind("sayı")
        if let last = nums.last { s.nums = nums.filter { day($0) == day(last) } }
        s.openQ = kind("açık-soru").filter { $0.status == "open" && !later($0, ["karar", "değiştirir", "cevaplar"]) }
        s.openRisk = kind("risk").filter { $0.status == "open" && !later($0, ["cevaplar"]) }
        s.openTask = kind("taahhüt").filter { $0.status == "open" }
        return s
    }
    /// What a later card made moot, for the cloud page (shown faded):
    /// entry id → label. Same rules as state(): an earlier decision is replaced, a question answered, a risk met, a number superseded.
    static func moot(_ s: State) -> [String: String] {
        var out: [String: String] = [:]
        let decisive = { (x: Member) in x.rel == "karar" || x.rel == "değiştirir" || (x.entry.kind == "karar" && x.rel != "çelişir") }
        let current = Set(s.curDay.map(\.id))
        for x in s.items {
            let next = { (rs: Set<String>) in s.items.first { $0.entry.at > x.entry.at && rs.contains($0.rel) } }
            if decisive(x), !current.contains(x.entry.id), let c = s.cur, x.entry.at <= c.at {
                out[x.entry.id] = L("geçersiz", "replaced") + (s.items.first { $0.entry.at > x.entry.at && decisive($0) }.map { L(" · yerine \(ddmm($0.entry)) kararı", " · by the \(ddmm($0.entry)) decision") } ?? "")
            } else if x.entry.kind == "açık-soru", let a = next(["karar", "değiştirir", "cevaplar"]) {
                out[x.entry.id] = L("cevaplandı", "answered") + " · \(ddmm(a.entry))"
            } else if x.entry.kind == "risk", let a = next(["cevaplar"]) {
                out[x.entry.id] = L("karşılandı", "addressed") + " · \(ddmm(a.entry))"
            } else if x.entry.kind == "sayı", !s.nums.isEmpty, !s.nums.contains(where: { $0.id == x.entry.id }) {
                out[x.entry.id] = L("eski sayı", "old figure")
            }
        }
        return out
    }
    static func short(_ s: String, _ n: Int = 90) -> String { s.count <= n ? s : String(s.prefix(n - 1)) + "…" }

    /// "Son karar (02.12): … · ⚠ çelişki: 1 sonraki kart (02.12) · 2 açık risk"
    static func statusLine(_ s: State) -> String {
        var out: [String] = []
        if let c = s.cur { out.append(L("Son karar\(s.curDay.count > 1 ? "lar" : "")", "Latest decision\(s.curDay.count > 1 ? "s" : "")") + " (\(ddmm(c))): " + s.curDay.map { short($0.text, 200) }.joined(separator: " | ")) }
        if !s.conflict.isEmpty { out.append(L("⚠ çelişki: \(s.conflict.count) sonraki kart", "⚠ conflict: \(s.conflict.count) later card\(s.conflict.count > 1 ? "s" : "")") + " (\(s.conflict.map(ddmm).joined(separator: ", ")))") }
        if let n = s.nums.first { out.append(L("Son konuşulan sayı\(s.nums.count > 1 ? "lar" : "")", "Latest figure\(s.nums.count > 1 ? "s" : "")") + " (\(ddmm(n))): " + s.nums.map { short($0.text, 200) }.joined(separator: " | ")) }
        if !s.openQ.isEmpty { out.append("\(s.openQ.count) " + L("açık soru", "open question\(s.openQ.count > 1 ? "s" : "")")) }
        if !s.openRisk.isEmpty { out.append("\(s.openRisk.count) " + L("açık risk", "open risk\(s.openRisk.count > 1 ? "s" : "")")) }
        if !s.openTask.isEmpty { out.append("\(s.openTask.count) " + L("açık taahhüt", "open commitment\(s.openTask.count > 1 ? "s" : "")")) }
        return out.isEmpty ? L("Bilgi (karar/açık iş yok)", "Information (no decision or open work)") : out.joined(separator: " · ")
    }
    /// Topic name + its latest decision. The model never writes this part.
    static func title(_ name: String, _ s: State) -> String {
        guard let c = s.curDay.first ?? s.cur else { return "\(name) · " + L("Karar bekleniyor", "Decision pending") }
        return "\(name) · " + L("Son karar", "Latest decision") + " (\(ddmm(c))): \(short(c.text, 120))" + (s.curDay.count > 1 ? " +\(s.curDay.count - 1)" : "") + (s.conflict.isEmpty ? "" : " ⚠")
    }

    // MARK: K — file one meeting's cards

    /// The project a card is placed under now (a folded card follows its root). nil = not placed: no cloud yet.
    static func project(of e: Ledger.Entry, all: [Ledger.Entry], tree: Topics.Tree) -> String? {
        let root = Ledger.root(e.id, in: all)
        return tree.topics(of: root).compactMap { tree.node(tree.node($0)?.project)?.id }.sorted().first
    }
    /// A cloud's project: where most of its cards are placed now.
    static func project(of ms: [Member], all: [Ledger.Entry], tree: Topics.Tree) -> String? {
        let ps = ms.compactMap { project(of: $0.entry, all: all, tree: tree) }
        return Dictionary(grouping: ps, by: { $0 }).max { ($0.value.count, $1.key) < ($1.value.count, $0.key) }?.key
    }
    /// Every live cloud's project in one pass: project(of:) rebuilds its maps per card, fine for one cloud, not for the
    /// Bulutlar list on every reload. Same answer as project(of: members) (self-test checks it).
    static func projectMap(_ snap: Snapshot, all: [Ledger.Entry], tree: Topics.Tree) -> [String: String] {
        let by = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        func root(_ id: String) -> String { var cur = id, n = 0; while let s = by[cur]?.same_as, !s.isEmpty, n < 64 { cur = s; n += 1 }; return cur }
        var topicsOf: [String: Set<String>] = [:]
        for r in tree.recs.values where r.t == "member" && r.state != "out" {
            if let e = r.entry, let t = tree.node(r.topic)?.id { topicsOf[e, default: []].insert(t) }
        }
        var out: [String: String] = [:]
        for (c, ms) in snap.members where snap.root[c] == nil {
            let ps = ms.compactMap { m in (topicsOf[root(m.entry.id)] ?? []).compactMap { tree.node(tree.node($0)?.project)?.id }.sorted().first }
            if let p = Dictionary(grouping: ps, by: { $0 }).max(by: { ($0.value.count, $1.key) < ($1.value.count, $0.key) })?.key { out[c] = p }
        }
        return out
    }
    /// The project's live clouds, oldest first.
    static func clouds(of p: String, _ snap: Snapshot, all: [Ledger.Entry], tree: Topics.Tree) -> [String] {
        snap.members.filter { c, ms in snap.root[c] == nil && project(of: ms, all: all, tree: tree) == p }.keys
            .sorted { (snap.members[$0]?.first?.entry.at ?? "", $0) < (snap.members[$1]?.first?.entry.at ?? "", $1) }
    }
    static var kinds: [String: String] { Team.personal ? ["karar": "KARAR", "taahhüt": "TAAHHÜT", "risk": "RİSK", "açık-soru": "SORU", "sayı": "SAYI"]
        : ["karar": "DECISION", "taahhüt": "COMMITMENT", "risk": "RISK", "açık-soru": "QUESTION", "sayı": "FIGURE"] }

    struct KAnswer: Decodable {
        struct Card: Decodable { let n: Int?; let bulut: String?; let rel: String? }
        struct New: Decodable { let k: String?; let baslik: String? }
        let cards: [Card]?; let yeni: [New]?
    }

    /// Files `meeting`'s acme/globex cards that are placed in the tree and not in a cloud yet; one call per project.
    /// Returns how many cards were filed.
    @discardableResult
    static func runMeeting(_ meeting: String, in dir: URL = MeetingExport.dir, now: Date = Date(),
                           ask: (String) -> String? = Clouds.kAsk) -> Int {
        let all = Ledger.loadAll(in: dir), tree = Topics.Tree(Topics.loadAll(in: dir))
        let snap = snapshot(entries: all, in: dir)
        let fresh = all.filter { $0.meeting_id == meeting && Team.firmas.contains($0.org) && snap.of[$0.id] == nil }
        var byProject: [String: [Ledger.Entry]] = [:]
        for e in fresh { if let p = project(of: e, all: all, tree: tree) { byProject[p, default: []].append(e) } }
        var filed = 0
        for p in byProject.keys.sorted() {
            let new = byProject[p]!.sorted { seq($0.id) < seq($1.id) }
            // The project's clouds now (a merged-away one is not offered: its cards show under the cloud it joined).
            let mine = clouds(of: p, snap, all: all, tree: tree)
            let label = Dictionary(uniqueKeysWithValues: mine.enumerated().map { ("B\($0.offset + 1)", $0.element) })
            let lines = mine.enumerated().compactMap { i, c -> String? in
                guard let ms = snap.members[c], let last = ms.last, let rec = snap.clouds[c] else { return nil }
                let s = state(ms)
                return "B\(i + 1) | \(rec.title ?? "?") | \(ms.count) " + L("kart, son", "cards, latest") + " \(day(last.entry)): \(String(last.entry.text.prefix(110)))"
                    + (s.cur.map { " | " + L("geçerli karar", "current decision") + " (\(day($0))): \(String($0.text.prefix(110)))" } ?? "")
            }
            let pname = tree.node(p)?.name ?? p
            let kn = kinds
            let inp = L("PROJE", "PROJECT") + ": \(pname)\n\n" + L("MEVCUT BULUTLAR", "EXISTING CLOUDS") + ":\n" + (lines.isEmpty ? L("(yok)", "(none)") : lines.joined(separator: "\n"))
                + "\n\n" + L("YENİ KARTLAR (toplantı", "NEW CARDS (meeting") + " \(meeting), \(day(new[0]))):\n"
                + new.enumerated().map { k, e in "#\(k) [\(kn[e.kind] ?? e.kind.uppercased())] \(e.text)" + ((e.owner ?? "").isEmpty ? "" : " (" + L("sahibi", "owner") + ": \(e.owner!))") }.joined(separator: "\n")
            guard let r = decode(ask(inp), KAnswer.self) else { Log.line("bulut: \(meeting) \(pname) cevap yok"); continue }
            let names = Dictionary((r.yeni ?? []).compactMap { y in y.k.map { ($0, y.baslik ?? "") } }, uniquingKeysWith: { a, _ in a })
            let got = Dictionary((r.cards ?? []).compactMap { c in c.n.map { ($0, c) } }, uniquingKeysWith: { a, _ in a })
            let ts = Control.iso(now), org = new[0].org
            var made: [String: String] = [:], out: [Rec] = []
            for (k, e) in new.enumerated() {
                // Unanswered (a cut-off reply): not filed, the next run asks again — never a lone cloud by default.
                guard let c = got[k], let b = c.bulut, !b.isEmpty else { continue }
                let rel = rels.contains(c.rel ?? "") ? c.rel! : "girdi"
                var cid = label[b]
                if cid == nil {   // a new cloud the model proposed (named in "yeni", or not: then the card's text names it)
                    let key = b
                    if made[key] == nil {
                        let id = "c_" + Translations.key("\(e.id)\u{1F}\(ts)")
                        let nm = (names[key] ?? "").trimmingCharacters(in: .whitespaces)
                        made[key] = id
                        out.append(Rec(t: "cloud", id: id, by: "llm", v: "K@1", ts: ts, m: Machine.slug, org: org,
                                       title: nm.isEmpty ? short(e.text, 60) : short(nm, 80)))
                    }
                    cid = made[key]
                }
                out.append(Rec(t: "in_cloud", id: e.id, by: "llm", v: "K@1", ts: ts, m: Machine.slug, cloud: cid, rel: rel, h: Translations.key(e.text)))
                filed += 1
            }
            write(out, in: dir)
            Log.line("bulut: \(meeting) \(pname) → \(new.count) kart, \(made.count) yeni bulut")
        }
        return filed
    }

    /// The backfill and "Bulutları güncelle": every placed card not in a cloud, meeting by meeting, oldest first
    /// (later meetings see the clouds earlier ones made). K only.
    @discardableResult
    static func build(in dir: URL = MeetingExport.dir, now: Date = Date(), limit: Int? = nil, ask: (String) -> String? = Clouds.kAsk,
                      mAsk: (String) -> String? = Clouds.mAsk, sAsk: (String) -> String? = Clouds.sAsk,
                      eAsk: (String) -> String? = Clouds.eAsk, gAsk: (String) -> String? = Clouds.gAsk) -> Int {
        let all = Ledger.loadAll(in: dir), snap = snapshot(entries: all, in: dir)
        let todo = Set(all.filter { Team.firmas.contains($0.org) && snap.of[$0.id] == nil }.map(\.meeting_id)).sorted()
        let run = limit.map { Array(todo.prefix($0)) } ?? todo
        let n = run.reduce(0) { $0 + runMeeting($1, in: dir, now: now, ask: ask) }
        if limit == nil {   // the whole set walked once: from now on each meeting's K runs after its final pass
            write([Rec(t: "built", id: Machine.slug, by: "llm", v: "K@1", ts: Control.iso(now), m: Machine.slug)], in: dir)
            let all = Ledger.loadAll(in: dir), tree = Topics.Tree(Topics.loadAll(in: dir)), s = snapshot(entries: all, in: dir)
            let ps = Set(s.members.compactMap { c, ms in s.root[c] == nil ? project(of: ms, all: all, tree: tree) : nil })
            refine(ps.sorted(), in: dir, now: now, mAsk: mAsk, sAsk: sAsk, eAsk: eAsk, gAsk: gAsk)
        }
        Log.line("bulutlar: \(run.count) toplantı, \(n) kart")
        return n
    }

    /// After a meeting's final pass: K, then for each project the meeting's cards went into, M (skipped when its clouds
    /// and their decisions are as M last saw them) and the başlık of any cloud without one (no call when there is none).
    static func afterMeeting(_ meeting: String, in dir: URL = MeetingExport.dir) {
        runMeeting(meeting, in: dir)
        let all = Ledger.loadAll(in: dir), tree = Topics.Tree(Topics.loadAll(in: dir)), s = snapshot(entries: all, in: dir)
        let ps = Set(s.members.compactMap { c, ms in
            s.root[c] == nil && ms.contains { $0.entry.meeting_id == meeting } ? project(of: ms, all: all, tree: tree) : nil
        })
        refine(ps.sorted(), in: dir)
    }
    static func refine(_ ps: [String], in dir: URL = MeetingExport.dir, now: Date = Date(),
                       mAsk: (String) -> String? = Clouds.mAsk, sAsk: (String) -> String? = Clouds.sAsk,
                       eAsk: (String) -> String? = Clouds.eAsk, gAsk: (String) -> String? = Clouds.gAsk) {
        for p in ps {
            runMerge(p, in: dir, now: now, ask: mAsk)
            runBranches(p, in: dir, now: now, ask: sAsk)
            runBriefs(p, in: dir, now: now, ask: eAsk)
            runGists(p, in: dir, now: now, ask: gAsk)
        }
    }

    /// Lines M and S get: "B3 | title | 4 kart | geçerli karar (day): … | son (day): …".
    static func lines(_ cs: [String], _ snap: Snapshot) -> [String] {
        cs.enumerated().map { i, c in
            let ms = snap.members[c] ?? [], s = state(ms)
            return "B\(i + 1) | \(snap.clouds[c]?.title ?? "?") | \(ms.count) " + L("kart", "cards")
                + (s.cur.map { " | " + L("geçerli karar", "current decision") + " (\(day($0))): \(String($0.text.prefix(160)))" } ?? "")
                + (ms.last.map { " | " + L("son", "latest") + " (\(day($0.entry))): \(String($0.entry.text.prefix(110)))" } ?? "")
        }
    }
    static func label(_ b: String, _ cs: [String]) -> String? {
        Int(b.trimmingCharacters(in: .whitespaces).dropFirst()).flatMap { $0 >= 1 && $0 <= cs.count ? cs[$0 - 1] : nil }
    }

    struct MAnswer: Decodable {
        struct C: Decodable { let a: String?; let b: String?; let neden: String? }
        let birlestir: [[String]]?; let celiski: [C]?
    }
    /// M for one project: merge proposals (never applied here) and conflicts between clouds. Skipped when the
    /// project's cloud set is the one M last saw (m_seen), so "Bulutları güncelle" doesn't pay for it again.
    @discardableResult
    static func runMerge(_ p: String, in dir: URL = MeetingExport.dir, now: Date = Date(), ask: (String) -> String? = Clouds.mAsk) -> Int {
        let all = Ledger.loadAll(in: dir), tree = Topics.Tree(Topics.loadAll(in: dir)), snap = snapshot(entries: all, in: dir)
        let cs = clouds(of: p, snap, all: all, tree: tree)
        // the clouds and each one's current decision: a new decision in an old cloud is worth a conflict check too
        let seen = Translations.key(cs.sorted().map { $0 + ":" + (state(snap.members[$0] ?? []).cur?.id ?? "") }.joined(separator: "\u{1F}"))
        let known = loadAll(in: dir)
        guard cs.count >= 2, known["m_seen|" + p]?.h != seen else { return 0 }
        let out = mergeRecs(cs, snap, known: known, project: tree.node(p)?.name ?? p, now: now, ask: ask)
        guard let out else { Log.line("bulut M: \(p) cevap yok"); return 0 }
        write(out + [Rec(t: "m_seen", id: p, by: "llm", v: "M@1", ts: Control.iso(now), m: Machine.slug, h: seen)], in: dir)
        Log.line("bulut M: \(tree.node(p)?.name ?? p) → \(out.filter { $0.t == "cloud_merge" }.count) öneri, \(out.filter { $0.t == "cloud_link" }.count) çelişki")
        return out.count
    }
    /// The pure half of M (selftest): nil = no usable answer.
    static func mergeRecs(_ cs: [String], _ snap: Snapshot, known: [String: Rec], project: String, now: Date,
                          ask: (String) -> String?) -> [Rec]? {
        let ap = apart(Array(known.values))
        let no = cs.indices.flatMap { i in cs.indices.filter { $0 > i && ap.contains(pairKey(cs[i], cs[$0])) }.map { "B\(i + 1)–B\($0 + 1)" } }
        let inp = L("PROJE", "PROJECT") + ": \(project)\n\n" + lines(cs, snap).joined(separator: "\n")
            + (no.isEmpty ? "" : "\n\n" + L("AYRI KALSIN (sahibi reddetti, birleştirme önerme)", "KEEP APART (the user rejected these, don't propose merging them)") + ": " + no.joined(separator: ", "))
        guard let r = decode(ask(inp), MAnswer.self) else { return nil }
        let ts = Control.iso(now)
        var out: [Rec] = []
        for g in r.birlestir ?? [] {
            var ids: [String] = []
            for b in g { if let c = label(b, cs), !ids.contains(c) { ids.append(c) } }
            guard ids.count >= 2, pairs(ids).allSatisfy({ !ap.contains($0) }) else { continue }
            // the biggest keeps its id (the older on a tie: cs is oldest first)
            let into = ids.max { a, b in
                let na = snap.members[a]?.count ?? 0, nb = snap.members[b]?.count ?? 0
                return na != nb ? na < nb : cs.firstIndex(of: a)! > cs.firstIndex(of: b)!
            }!
            let id = "m_" + Translations.key(ids.sorted().joined(separator: "\u{1F}"))
            guard known["cloud_merge|" + id] == nil, !out.contains(where: { $0.id == id }) else { continue }   // proposed once
            out.append(Rec(t: "cloud_merge", id: id, by: "llm", v: "M@1", ts: ts, m: Machine.slug,
                           into: into, from: ids.filter { $0 != into }.sorted(), status: "proposed"))
        }
        for c in r.celiski ?? [] {
            guard let a = c.a.flatMap({ label($0, cs) }), let b = c.b.flatMap({ label($0, cs) }), a != b else { continue }
            let id = "l_" + Translations.key(pairKey(a, b))
            guard known["cloud_link|" + id] == nil, !out.contains(where: { $0.id == id }) else { continue }
            out.append(Rec(t: "cloud_link", id: id, by: "llm", v: "M@1", ts: ts, m: Machine.slug,
                           a: min(a, b), b: max(a, b), kind: "conflicts", why: c.neden.map { short($0, 300) }))
        }
        return out
    }

    /// The owner's word on a proposal: accepted shows the from-clouds' cards under `into`, rejected keeps (or splits)
    /// them apart for good, proposed = Geri al. A new record over the old one, never an overwrite of the history.
    @discardableResult
    static func decide(_ id: String, status: String, in dir: URL = MeetingExport.dir, now: Date = Date()) -> Bool {
        guard ["accepted", "rejected", "proposed"].contains(status), var r = loadAll(in: dir)["cloud_merge|" + id] else { return false }
        // Only a proposal the screens show can be accepted (a stale one may join a cloud already merged elsewhere).
        if status == "accepted", !snapshot(entries: Ledger.loadAll(in: dir), in: dir).merges.contains(where: { $0.id == id }) { return false }
        let old = r.by == "user" ? r.ts : nil
        guard let ts = after(old, now) else { Log.line("bulut: daha yeni bir karar var, eski komut atlandı"); return true }
        r.by = "user"; r.status = status; r.m = Machine.slug; r.ts = ts
        return write([r], in: dir) == 1
    }

    /// `now`, or a second past the owner's previous word: a quick Geri al lands in the same second, and the
    /// newer-ts rule would drop it.
    /// nil: the owner's previous word is clearly later than `now` — a replayed command (the other Mac, the tablet's
    /// offline queue) must not undo it. shortcut: "clearly" = over 10 s, since quick Geri al chains push the stored ts
    /// a few seconds ahead of the clock; a replay that late within 10 s still lands.
    static func after(_ old: String?, _ now: Date) -> String? {
        let ts = Control.iso(now)
        guard let old, !Ledger.newer(ts, than: old), let d = ISO8601DateFormatter().date(from: old) else { return ts }
        if d.timeIntervalSince(now) > 10 { return nil }
        return Control.iso(d.addingTimeInterval(1))
    }

    // MARK: başlık — the tree's first level, clouds under it (Proje › Başlık › Bulut)

    static let branchMin = 12, branchMax = 8   // below the minimum a project would get many başlık of 1–3 clouds each
    struct SAnswer: Decodable {
        struct D: Decodable { let k: String?; let ad: String? }
        struct B: Decodable { let b: String?; let dal: [String]? }
        let dallar: [D]?; let bulutlar: [B]?
    }
    /// A project with no başlık yet gets its skeleton once it has `min` clouds; the skeleton is then frozen and
    /// only the clouds without a başlık in this project are placed (a new cloud, one whose cards moved here).
    @discardableResult
    static func runBranches(_ p: String, in dir: URL = MeetingExport.dir, now: Date = Date(), min: Int = branchMin,
                            ask: (String) -> String? = Clouds.sAsk) -> Int {
        let all = Ledger.loadAll(in: dir), tree = Topics.Tree(Topics.loadAll(in: dir)), snap = snapshot(entries: all, in: dir)
        let cs = clouds(of: p, snap, all: all, tree: tree)
        guard let out = branchRecs(p, cs, snap, project: tree.node(p)?.name ?? p, org: snap.clouds[cs.first ?? ""]?.org,
                                   now: now, min: min, ask: ask) else { return 0 }
        write(out, in: dir)
        Log.line("bulut başlık: \(tree.node(p)?.name ?? p) → \(out.filter { $0.t == "branch" }.count) yeni başlık, \(out.filter { $0.t == "in_branch" }.count) bulut")
        return out.count
    }
    /// The pure half (selftest): nil = nothing to ask or no usable answer.
    static func branchRecs(_ p: String, _ cs: [String], _ snap: Snapshot, project: String, org: String?, now: Date,
                           min: Int = branchMin, ask: (String) -> String?) -> [Rec]? {
        let mine = snap.branches.values.filter { $0.project == p }.sorted { ($0.ts, $0.id) < ($1.ts, $1.id) }
        guard !mine.isEmpty || cs.count >= min else { return nil }
        let ids = Set(mine.map(\.id))
        let todo = cs.filter { !(snap.branchOf[$0] ?? []).contains(where: ids.contains) }
        guard !todo.isEmpty else { return nil }
        let dl = mine.enumerated().map { i, d in
            "D\(i + 1) | \(d.title ?? "?") | " + L("ör. ", "e.g. ") + cs.filter { (snap.branchOf[$0] ?? []).contains(d.id) }.prefix(3).compactMap { snap.clouds[$0]?.title }.joined(separator: "; ")
        }
        let cap = Swift.min(branchMax, Swift.max(3, cs.count / 5))   // ~5 clouds a başlık: a small project gets 3
        let inp = L("PROJE", "PROJECT") + ": \(project)\n\n" + (mine.isEmpty ? L("MEVCUT DALLAR: (yok, önce iskeleti kur; EN FAZLA \(cap) dal)", "EXISTING BRANCHES: (none, build the skeleton first; AT MOST \(cap) branches)")
                                                       : L("MEVCUT DALLAR (dondurulmuş, yeni dal AÇMA)", "EXISTING BRANCHES (frozen, do NOT open a new branch)") + ":\n" + dl.joined(separator: "\n"))
            + "\n\n" + L("BULUTLAR", "CLOUDS") + ":\n" + lines(todo, snap).joined(separator: "\n")
        guard let r = decode(ask(inp), SAnswer.self) else { return nil }
        let ts = Control.iso(now)
        var made: [String: String] = [:], out: [Rec] = []
        if mine.isEmpty {   // the skeleton: once, at most branchMax, in the model's order
            for d in r.dallar ?? [] {
                guard made.count < cap, let k = d.k, made[k] == nil, let nm = d.ad?.trimmingCharacters(in: .whitespaces), !nm.isEmpty else { continue }
                let id = "b_" + Translations.key("\(p)\u{1F}\(nm)\u{1F}\(ts)")
                made[k] = id
                out.append(Rec(t: "branch", id: id, by: "llm", v: "S@1", ts: ts, m: Machine.slug, org: org, title: short(nm, 60), project: p))
            }
        }
        for x in r.bulutlar ?? [] {
            guard let c = x.b.flatMap({ label($0, todo) }) else { continue }
            var bs: [String] = []
            for k in x.dal ?? [] {
                let id = made[k] ?? (k.hasPrefix("D") ? Int(k.dropFirst()).flatMap { $0 >= 1 && $0 <= mine.count ? mine[$0 - 1].id : nil } : nil)
                if let id, !bs.contains(id), bs.count < 2 { bs.append(id) }
            }
            // Unanswered or no fitting başlık: left out, asked again next time (shown straight under the project meanwhile).
            if !bs.isEmpty { out.append(Rec(t: "in_branch", id: c, by: "llm", v: "S@1", ts: ts, m: Machine.slug, branches: bs)) }
        }
        return out
    }

    private static let runLock = NSLock()
    private static var running = false
    static var isRunning: Bool { runLock.lock(); defer { runLock.unlock() }; return running }
    /// On the tree's queue: never at the same time as a tree scan or a live K on this Mac.
    static func buildAsync(_ done: (() -> Void)? = nil) {
        runLock.lock(); if running { runLock.unlock(); return }; running = true; runLock.unlock()
        Topics.queue.async {
            build()
            runLock.lock(); running = false; runLock.unlock()
            if let done { DispatchQueue.main.async(execute: done) }
        }
    }

    // MARK: E — a cloud's write-up and its blockers

    struct EAnswer: Decodable {
        struct O: Decodable { let ad: String?; let durum: String?; let neden: String?; let kanit: [Int]? }
        struct B: Decodable {
            let id: String?; let tur: String?; let ne: String?; let etki: String?; let kim: String?
            let kim_kaynak: String?; let sor: String?; let kanit: [Int]?
        }
        let kod_ilgisi: String?; let neden: String?; let neden_kanit: [Int]?; let secenekler: [O]?; let bilinen: [String]?; let belirsiz: [B]?
    }
    /// What E saw: the cards (and how they stand). A new card, a moved one, a closed one → written again; nothing new → nothing.
    static let eVersion = "E@2"   // @2: conditional/future and non-decision kinds out of "bilinen"; kim_kaynak checked
    static func inputs(_ ms: [Member]) -> String {
        Translations.key(eVersion + "\u{1F}" + ms.filter { $0.entry.status != "dismissed" }.map { "\($0.entry.id)|\($0.rel)|\($0.entry.status)|\(Translations.key($0.entry.text))" }.joined(separator: "\u{1F}"))
    }
    /// E for the project's clouds with ≥2 cards whose cards changed since their write-up.
    @discardableResult
    static func runBriefs(_ p: String, in dir: URL = MeetingExport.dir, now: Date = Date(), ask: (String) -> String? = Clouds.eAsk) -> Int {
        let all = Ledger.loadAll(in: dir), tree = Topics.Tree(Topics.loadAll(in: dir)), snap = snapshot(entries: all, in: dir)
        let known = loadAll(in: dir)
        var n = 0
        for c in clouds(of: p, snap, all: all, tree: tree) {
            let ms = snap.members[c] ?? []
            guard ms.filter({ $0.entry.status != "dismissed" }).count >= 2, known["cloud_brief|" + c]?.h != inputs(ms) else { continue }
            guard let r = briefRec(c, snap, known: known, now: now, ask: ask) else { Log.line("bulut E: \(c) cevap yok"); continue }
            write([r], in: dir); n += 1
        }
        if n > 0 { Log.line("bulut E: \(tree.node(p)?.name ?? p) → \(n) bulut yazıldı") }
        return n
    }
    /// The pure half (selftest). The previous blockers go in with their ids and the owner's marks — of this cloud and of
    /// the clouds merged into it — so a blocker that goes on keeps its id (and its mark), and a "not one" is not raised again.
    static func briefRec(_ c: String, _ snap: Snapshot, known: [String: Rec], now: Date, ask: (String) -> String?) -> Rec? {
        let ms = (snap.members[c] ?? []).filter { $0.entry.status != "dismissed" }   // a card the owner took off the list is not evidence
        guard ms.count >= 2 else { return nil }
        let mine = [c] + snap.root.filter { $0.value == c }.keys.sorted()
        let prev = mine.flatMap { known["cloud_brief|" + $0]?.brief?.engeller ?? [] }
        let label = Team.personal ? ["asked": "soruldu", "answered": "cevaplandı", "not_blocking": "engel değil"]
            : ["asked": "asked", "answered": "answered", "not_blocking": "not a blocker"]
        let kn = kinds
        let people = Set(ms.flatMap { $0.entry.attendees }).sorted()
        let cards = ms.enumerated().map { k, m -> String in
            let e = m.entry
            return "#\(k) \(day(e)) [\(kn[e.kind] ?? e.kind.uppercased())] (\(relName(m.rel)))" + (e.status != "open" && e.kind != "karar" ? L(" [kapandı]", " [closed]") : "")
                + " \(e.text)" + ((e.owner ?? "").isEmpty ? "" : " (" + L("sahibi", "owner") + ": \(e.owner!))")
        }
        let inp = L("BULUT", "CLOUD") + ": \(snap.clouds[c]?.title ?? "?")\n" + L("KATILIMCILAR", "PARTICIPANTS") + ": \(people.joined(separator: ", "))\n\n" + cards.joined(separator: "\n")
            + (prev.isEmpty ? "" : "\n\n" + L("ÖNCEKİ ENGELLER", "PREVIOUS BLOCKERS") + ":\n" + prev.map { b in
                "\(b.id) | \(b.tur) | \(b.ne)" + (known["engel_state|" + b.id]?.status.flatMap { label[$0] }.map { " | " + L("sahibi", "the user") + ": \($0)" } ?? "")
            }.joined(separator: "\n"))
        guard let r = decode(ask(inp), EAnswer.self), let neden = r.neden else { return nil }
        let ids = { (ks: [Int]?) in (ks ?? []).compactMap { $0 >= 0 && $0 < ms.count ? ms[$0].entry.id : nil } }
        let ts = Control.iso(now)
        var used = Set<String>()
        let engeller = (r.belirsiz ?? []).prefix(5).compactMap { b -> Brief.Engel? in
            guard let ne = b.ne?.trimmingCharacters(in: .whitespaces), !ne.isEmpty else { return nil }
            let tur = b.tur ?? L("soru", "question"), kanit = ids(b.kanit)
            // the id E kept; else a previous one of the same kind on the same cards (wording drifts, card ids don't)
            var id = b.id.flatMap { i in prev.contains { $0.id == i } ? i : nil }
            if id == nil { id = prev.first { p in p.tur == tur && !used.contains(p.id) && !Set(p.kanit).isDisjoint(with: kanit) }?.id }
            let eid = id ?? "e_" + Translations.key("\(c)\u{1F}\(ne)\u{1F}\(ts)")
            guard used.insert(eid).inserted else { return nil }
            // "from the cards" only if the person is in a cited card (its text or owner); else it is E's guess
            let named = { (k: String) in ms.contains { kanit.contains($0.entry.id) && ($0.entry.text + " " + ($0.entry.owner ?? "")).localizedCaseInsensitiveContains(k) } }
            let src = b.kim_kaynak == "kart" && !(b.kim.map { !$0.isEmpty && named($0) } ?? false) ? ((b.kim ?? "").isEmpty ? "" : "tahmin") : b.kim_kaynak
            return Brief.Engel(id: eid, tur: tur, ne: short(ne, 300), etki: b.etki, kim: b.kim, kim_kaynak: src, sor: b.sor, kanit: kanit)
        }
        let brief = Brief(kod: r.kod_ilgisi == "yok" ? "yok" : "var", neden: neden, neden_kanit: ids(r.neden_kanit),
                          secenekler: (r.secenekler ?? []).compactMap { o in o.ad.map { Brief.Opt(ad: $0, durum: o.durum ?? "açık", neden: o.neden, kanit: ids(o.kanit)) } },
                          bilinen: Array((r.bilinen ?? []).prefix(5)), engeller: engeller)
        return Rec(t: "cloud_brief", id: c, by: "llm", v: eVersion, ts: ts, m: Machine.slug, h: inputs(ms), brief: brief)
    }
    /// The owner's mark on a blocker: asked | answered | not_blocking, or open (Geri al).
    @discardableResult
    static func markEngel(_ id: String, _ state: String, in dir: URL = MeetingExport.dir, now: Date = Date()) -> Bool {
        guard engelStates.contains(state) || state == "open", id.hasPrefix("e_") else { return false }
        let old = loadAll(in: dir)["engel_state|" + id]?.ts
        guard let ts = after(old, now) else { Log.line("bulut: daha yeni bir işaret var, eski komut atlandı"); return true }
        return write([Rec(t: "engel_state", id: id, by: "user", v: "", ts: ts, m: Machine.slug, status: state)], in: dir) == 1
    }

    // MARK: başlık context sentence (the status beside it is code)

    struct GAnswer: Decodable { let gist: String? }
    /// What the sentence rests on: the clouds, their names and their current decisions — not the status lines
    /// (dates and counts change every meeting; the sentence would be rewritten every time).
    static func gistInputs(_ cs: [String], _ snap: Snapshot) -> String {
        Translations.key(cs.sorted().map { "\($0)|\(snap.clouds[$0]?.title ?? "")|\(state(snap.members[$0] ?? []).cur?.id ?? "")" }.joined(separator: "\u{1F}"))
    }
    @discardableResult
    static func runGists(_ p: String, in dir: URL = MeetingExport.dir, now: Date = Date(), ask: (String) -> String? = Clouds.gAsk) -> Int {
        let all = Ledger.loadAll(in: dir), tree = Topics.Tree(Topics.loadAll(in: dir)), snap = snapshot(entries: all, in: dir)
        let known = loadAll(in: dir), cs = clouds(of: p, snap, all: all, tree: tree)
        var out: [Rec] = []
        for b in snap.branches.values.filter({ $0.project == p }).sorted(by: { $0.id < $1.id }) {
            if let r = gistRec(b.id, cs.filter { (snap.branchOf[$0] ?? []).contains(b.id) }, snap, known: known, now: now, ask: ask) { out.append(r) }
        }
        write(out, in: dir)
        if !out.isEmpty { Log.line("bulut başlık cümlesi: \(tree.node(p)?.name ?? p) → \(out.count)") }
        return out.count
    }
    static func gistRec(_ b: String, _ cs: [String], _ snap: Snapshot, known: [String: Rec], now: Date, ask: (String) -> String?) -> Rec? {
        let h = gistInputs(cs, snap)
        guard !cs.isEmpty, known["branch_gist|" + b]?.h != h, known["branch_gist|" + b]?.by != "user" else { return nil }
        let inp = L("BAŞLIK", "BRANCH") + ": \(snap.branches[b]?.title ?? "?")\n\n" + L("BULUTLAR", "CLOUDS") + ":\n"
            + cs.map { "- \(snap.clouds[$0]?.title ?? "?") | \(statusLine(state(snap.members[$0] ?? [])))" }.joined(separator: "\n")
        guard let g = decode(ask(inp), GAnswer.self)?.gist?.trimmingCharacters(in: .whitespacesAndNewlines), !g.isEmpty else { return nil }
        return Rec(t: "branch_gist", id: b, by: "llm", v: "G@1", ts: Control.iso(now), m: Machine.slug, h: h, gist: short(g, 220))
    }

    // MARK: by hand (tablet, Mac): a user record always beats the model's

    /// A card into another cloud, or into a new one named `newTitle`. Returns the cloud id, nil = not done.
    @discardableResult
    static func moveCard(_ card: String, to cloud: String?, newTitle: String? = nil, in dir: URL = MeetingExport.dir, now: Date = Date()) -> String? {
        guard let e = Ledger.loadAll(in: dir).first(where: { $0.id == card }) else { return nil }
        let known = loadAll(in: dir), ts = Control.iso(now)
        var out: [Rec] = [], target = cloud
        if let t = newTitle?.trimmingCharacters(in: .whitespaces), !t.isEmpty, cloud == nil {
            let id = "c_" + Translations.key("\(card)\u{1F}\(t)\u{1F}\(ts)")
            out.append(Rec(t: "cloud", id: id, by: "user", v: "", ts: ts, m: Machine.slug, org: e.org, title: short(t, 80)))
            target = id
        }
        guard let target, target.hasPrefix("c_"), out.isEmpty ? known["cloud|" + target] != nil : true else { return nil }
        out.append(Rec(t: "in_cloud", id: card, by: "user", v: "", ts: ts, m: Machine.slug, cloud: target,
                       rel: known["in_cloud|" + card]?.rel ?? "girdi", h: Translations.key(e.text)))
        return write(out, in: dir) == out.count ? target : nil
    }
    /// A cloud's başlık by hand (1 or 2; empty = straight under the project until S places it again).
    @discardableResult
    static func setBranches(_ cloud: String, _ bs: [String], in dir: URL = MeetingExport.dir, now: Date = Date()) -> Bool {
        let known = loadAll(in: dir)
        guard known["cloud|" + cloud] != nil, bs.count <= 2, bs.allSatisfy({ known["branch|" + $0] != nil }) else { return false }
        return write([Rec(t: "in_branch", id: cloud, by: "user", v: "", ts: Control.iso(now), m: Machine.slug, branches: bs)], in: dir) == 1
    }
    /// A cloud's or a başlık's name by hand (a `rename` record over it, so the skeleton's own ts stays).
    @discardableResult
    static func rename(_ id: String, _ title: String, in dir: URL = MeetingExport.dir, now: Date = Date()) -> Bool {
        let t = title.trimmingCharacters(in: .whitespaces), known = loadAll(in: dir)
        guard !t.isEmpty, !t.contains("\n"), known["cloud|" + id] != nil || known["branch|" + id] != nil else { return false }
        return write([Rec(t: "rename", id: id, by: "user", v: "", ts: Control.iso(now), m: Machine.slug, title: short(t, 80))], in: dir) == 1
    }

    static func eAsk(_ s: String) -> String? { Summary.ask(s, prompt: ePrompt, model: "sonnet", minLength: 2) }
    static func gAsk(_ s: String) -> String? { Summary.ask(s, prompt: gPrompt, model: "sonnet", minLength: 2) }
    static func kAsk(_ s: String) -> String? { Summary.ask(s, prompt: kPrompt, model: "sonnet", minLength: 2) }
    static func mAsk(_ s: String) -> String? { Summary.ask(s, prompt: mPrompt, model: "sonnet", minLength: 2) }
    static func sAsk(_ s: String) -> String? { Summary.ask(s, prompt: sPrompt, model: "sonnet", minLength: 2) }

    /// M, with the owner's "ayrı kalsın" pairs.
    static var mPrompt: String { Team.personal ? mPromptTR : mPromptEN }
    static let mPromptTR = """
    Bir projenin "bulut" listesini alıyorsun. Her bulut toplantılar boyunca izi sürülen tek bir konudur. Her satırda başlık, kart sayısı, varsa geçerli karar ve son kart var.

    İki şey bul, sadece satırlarda yazana dayanarak:
    1. "birlestir": aslında AYNI konu olan bulut grupları (aynı soru, aynı karar konusu, aynı risk, aynı sayı). Sadece aynı geniş alanda olmak yetmez. Bir bulut, başka bir bulutun seçenekleri arasındaki kararın bir parçasıysa (ör. bir bulut "A mı B mi", öteki "sadece A uygundur" diyorsa) aynı konudur.
    2. "celiski": birleşmesi gerekmeyen ama geçerli kararları birbiriyle çelişen bulut çiftleri. Her biri için tek cümle "neden".

    "AYRI KALSIN" satırındaki çiftleri sahibi ayrı tuttu: onları birleştirme önerme.
    Emin olmadığını yazma. Boş liste geçerli bir cevaptır.

    Sadece JSON döndür:
    {"birlestir":[["B3","B9"]],"celiski":[{"a":"B2","b":"B7","neden":"..."}]}
    """

    /// E, with the previous blockers (stable ids, the owner's marks).
    static var ePrompt: String { Team.personal ? ePromptTR : ePromptEN }
    static let ePromptTR = """
    Bir "bulut"un (toplantılar boyunca izi sürülen tek bir konu) kartlarını tarih sırasıyla alıyorsun. Kartlar tür ve ilişki etiketi taşır. Taahhüt, soru ve risklerde [kapandı] işareti kapatıldığını gösterir; kararlar hiç kapatılmaz, o yüzden kararın durumu yazılmaz. Ekip bu konuda KOD YAZACAK. Amaç: geliştiricinin önündeki engeli kaldırmak.

    Önce "kod_ilgisi" belirle: "var" (konu bir yazılımın davranışını, verisini, entegrasyonunu, altyapısını ya da takvimini etkiliyor) ya da "yok" (yemek, toplantı ayarlama, salt organizasyon). "yok" ise "bilinen" ve "belirsiz" boş kalabilir.

    Sonra yaz, SADECE kartlarda yazanı kullanarak (dışarıdan bilgi, kartlarda geçmeyen seçenek ya da yorum YOK):
    - "neden": 1-3 cümle. Bugünkü duruma nasıl gelindi: hangi soru, hangi seçenekler, kim neyi söyledi, hangi tarihte ne değişti. Tarihleri gün.ay olarak yaz (ör. 30.11).
    - "neden_kanit": neden paragrafının dayandığı kart numaraları.
    - "secenekler": bulutta seçenekler arasında seçim konuşulduysa, kartlarda geçen her seçenek: {"ad": kısa ad, "durum": "seçildi" | "reddedildi" | "açık", "neden": seçilme ya da reddedilme gerekçesi, kartlarda yoksa "", "kanit": [numaralar]}. Seçim konuşulmadıysa boş liste. Sonradan çelişen bir kartla sarsılan seçim "açık"tır.
    - "bilinen": kod için KESİNLEŞMİŞ olanlar, en fazla 5 kısa madde. Şunlar bilinen DEĞİLDİR, "belirsiz"e gider:
      - koşullu kararlar ("teyide bağlı", "… doğrulanırsa", "kesinleşmesi … bağlı");
      - sonradan çelişen ya da değiştiren bir kartla sarsılmış kararlar;
      - içeriği belirsiz kararlar ("uygun olan seçenek" ama hangisi yazmıyor);
      - açık taahhütler (henüz yapılmamış iş);
      - "hedef", "tercih", "beklenti" gibi kesinleşmemiş sayılar;
      - geleceğe dönük ya da şartlı cümleler ("yapılacak", "… olursa", "ancak … ise"): bunlar "secenekler"e ya da "belirsiz"e gider;
      - türü (köşeli parantezdeki etiket) TAAHHÜT, SORU ya da RİSK olan kartlar, ilişki etiketi "karar" olsa bile.
    - "belirsiz": kodu yazmayı engelleyen ya da yanlış yazdırabilecek açık noktalar, en fazla 5, en önemlisi önce. Kodlamayı yönlendirmeyen kartlardan (iş ya da gelir hedefi, ekip planı, toplantı ayarı) engel üretme; bir olguyu soruya çevirme. Her açık soru, açık risk, koşullu karar ve çelişkiyi tek tek değerlendir; koda etkisi olanı atlama. Her biri için:
      - "tur": "soru" (cevaplanmamış soru), "varsayım" (doğrulanmadan dayanılan şey), "çelişki" (kartlar birbirini tutmuyor) ya da "bağımlılık" (başka bir tarafın yapması gereken iş).
      - "ne": belirsiz olan şey, tek cümle.
      - "etki": bu belirsizlik kodda neyi değiştirir, tek cümle; kartlarda geçmeyen teknik ayrıntı (protokol, alan, araç adı) ekleme.
      - "kim": netleştirebilecek kişi, kartta yazdığı gibi. Kişi "kanit"e yazdığın kartlarda sahibi ya da sözü söyleyen olarak geçiyorsa onu yaz ve "kim_kaynak":"kart". Geçmiyorsa KATILIMCILAR listesinden en olası kişiyi yaz ve "kim_kaynak":"tahmin". Hiç aday yoksa "kim":"" ve "kim_kaynak":"".
      - "sor": o kişiye sorulacak tek, kapalı uçlu soru (evet/hayır ya da kartlarda geçen seçenekler arasından); kartlarda geçmeyen bir varsayımı soruya gömme. Aynı belirsizliği iki engel olarak yazma.
      - "kanit": dayanak kart numaraları.

    ÖNCEKİ ENGELLER verildiyse: aynı belirsizlik hâlâ sürüyorsa onun "id"sini aynen yaz; yeni bir engelde "id" yazma. Sahibinin "engel değil" dediği engeli tekrar yazma. "cevaplandı" denmiş bir engeli ancak kartlar onu hâlâ açık gösteriyorsa yaz.

    Sadece JSON döndür:
    {"kod_ilgisi":"var","neden":"...","neden_kanit":[0,4],"secenekler":[{"ad":"...","durum":"açık","neden":"...","kanit":[2]}],"bilinen":["..."],"belirsiz":[{"id":"e_… ya da yok","tur":"soru","ne":"...","etki":"...","kim":"...","kim_kaynak":"kart","sor":"...","kanit":[3,5]}]}
    """

    /// G@1: the model writes only the context sentence; the status is code.
    static var gPrompt: String { Team.personal ? gPromptTR : gPromptEN }
    static let gPromptTR = """
    Bir proje başlığı (ağacın birinci seviyesi) için BAĞLAM CÜMLESİ yaz: başlığın BUGÜNKÜ durumu, ≤22 kelime, Türkçe. Ad tekrarı değil: neye karar verildi, ne bekleniyor, ne riskli, ne açık.
    Girdi: başlığın bulutları; her satırda bulutun adı ve kodla kurulmuş durum satırı (son karar, çelişki, açık soru/risk/taahhüt sayıları).
    Kurallar:
    - Sadece satırlarda yazanı kullan; genel bilgi ya da tahmin ekleme. Sayıyı niteleyicisiyle birlikte yaz.
    - Tarih yazma (tarih ayrıca gösterilir).
    - Karar verilmiş konuyu açık soru gibi yazma; koşullu ya da belirsiz ifadeyi kesin yazma.
    - En önemli 2–3 noktayı seç: önce bekleyen kararlar ve açık riskler, sonra en yeni kararlar; bulutları tek tek sıralama.
    ÇIKTI: SADECE JSON: {"gist":"…"}
    """

    /// S@1: first-level branches over clouds.
    static var sPrompt: String { Team.personal ? sPromptTR : sPromptEN }
    static let sPromptTR = """
    Bir projenin "bulut"larını birinci seviye başlıklara (dallara) yerleştiriyorsun. Her bulut toplantılar boyunca izi sürülen tek bir konudur; her satırda başlığı, kart sayısı, varsa geçerli karar ve son kart var.

    Kurallar:
    - MEVCUT DALLAR verildiyse yeni dal AÇMA; her bulutu bunlardan birine koy (D1, D2…). Hiçbiri gerçekten uymuyorsa o bulutu yazma.
    - Dal yoksa önce iskeleti kur: 3 ile "EN FAZLA" yazan sayı arasında dal ("YENİ1", "YENİ2"… anahtarıyla). Her dal birkaç bulut alacak genişlikte olsun; tek bulutluk dar dal açma.
    - Dallar konuya ya da iş akışına göre olsun (ör. "Çözüm yolu ve mimari", "Lansman takvimi", "Sözleşme ve imza"); toplantıya, tarihe, kart türüne (karar/risk) göre DEĞİL.
    - Karşı taraf (müşteri, ortak şirket) dal değildir.
    - Dal adı Türkçe, 2–5 kelime, teknik terimler orijinal. Ad bir iddia değil, alanın adıdır.
    - Her bulut bir dala girer. Bir bulut gerçekten iki dalı da ilgilendiriyorsa en fazla iki dal yaz.
    - Sadece satırlarda yazanı kullan. Dışarıdan bilgi ekleme.

    Sadece JSON döndür:
    {"dallar":[{"k":"YENİ1","ad":"..."}],"bulutlar":[{"b":"B1","dal":["YENİ1"]},{"b":"B2","dal":["D2"]}]}
    """

    /// K@1: files a meeting's cards into clouds.
    static var kPrompt: String { Team.personal ? kPromptTR : kPromptEN }
    static let kPromptTR = """
    Toplantı defterinden "bulut"lar kuruyorsun. Bir bulut, toplantılar boyunca izi sürülen TEK BİR ŞEYDİR: belirli bir karar konusu (ör. "arama sayfası: hazır servis mi kendi dizinimiz mi"), belirli bir risk, belirli bir sayı/ölçü (ör. "aylık fatura sayısı tahmini"), belirli bir iş ya da belirli bir soru. "teknik konular", "planlama" gibi genel temalar bulut DEĞİLDİR.

    Girdi: projenin MEVCUT BULUTLARI (önceki toplantılardan) ve tek bir toplantının YENİ KARTLARI. Her yeni kartı ya mevcut bir buluta ya da yeni bir buluta koy. Her kart tam olarak bir buluta girer.

    Kurallar:
    - Kart, mevcut bir bulutun anlattığı şeyle AYNI şey hakkındaysa (aynı soru, aynı karar konusu, aynı risk, aynı sayı) o buluta koy. Sadece aynı geniş alanda olmak yetmez.
    - Aynı toplantıdan aynı şey hakkındaki kartlar aynı buluta girer.
    - Seçenekler arasında seçim yapılan bir bulut varsa (ör. "A yolu mu B yolu mu"), seçeneklerden birinin uygunluğu, seçilmesi ya da reddi hakkındaki kart, ayrı bir alt konu gibi görünse de o buluta girer. Seçeneğin uygulama ayrıntıları (ör. gereken ekranlar, API erişimi) ise ayrı bulut olabilir.
    - Yeni bulut açmadan önce mevcut bulutların başlıklarını ve geçerli kararlarını tek tek kontrol et.
    - Yeni bulut gerekiyorsa "YENİ1", "YENİ2"… anahtarı ver ve "yeni" listesinde başlığını yaz. Başlık iddia değil, konunun adıdır (ör. "arama sayfası altyapısı (hazır servis / kendi dizin)"). Başlık Türkçe, en fazla 8 kelime.
    - "rel" kartın bulutun önceki durumuna göre ilişkisidir, şunlardan biri:
      - "girdi": soru, risk, sayı ya da bilgi; bulutun kararını değiştirmeden besler. Bulutun ilk kartı karar değilse "girdi".
      - "karar": bulutta ilk kez bir karar veriliyor. Bulutta zaten geçerli bir karar varsa "karar" KULLANMA; "teyit", "değiştirir" ya da "çelişir" seç.
      - "teyit": daha önceki kararı aynen ya da özüyle tekrarlıyor.
      - "değiştirir": daha önceki kararın yerine açıkça yeni bir karar konuyor.
      - "çelişir": daha önceki kararla çelişiyor ama yerine geçtiği açık değil (ör. farklı kişiler farklı şey söylüyor, "uygun" diyor ama "seçildi" demiyor).
      - "cevaplar": buluttaki açık bir soruyu cevaplıyor ya da bir riski gideriyor.
      - "günceller": buluttaki bir sayının yeni değeri.
      - "ilerleme": buluttaki bir işin ilerlemesi ya da tamamlanması.
    - Sadece kartlarda yazanı kullan. Dışarıdan bilgi ekleme.

    Sadece JSON döndür:
    {"cards":[{"n":3,"bulut":"B12","rel":"teyit"},{"n":4,"bulut":"YENİ1","rel":"girdi"}],"yeni":[{"k":"YENİ1","baslik":"..."}]}
    """

    // MARK: team edition prompts (English only; replies are renamed to the stored schema by `decode`)

    static let mPromptEN = """
    You get a project's list of "clouds". Each cloud is ONE thing followed across meetings. Each line has the title, the card count, the current decision if any, and the latest card.

    Find two things, based only on what the lines say:
    1. "merge": groups of clouds that are really the SAME thing (the same question, the same decision topic, the same risk, the same figure). Being in the same broad area is not enough. If one cloud is part of the choice between another cloud's options (e.g. one says "A or B", the other "only A works"), they are the same thing.
    2. "conflicts": pairs of clouds that need not merge but whose current decisions contradict each other. One sentence "why" for each, in English.

    The pairs on the "KEEP APART" line were kept apart by the user: never propose merging them.
    Don't write what you are not sure of. An empty list is a valid answer.

    Return JSON only:
    {"merge":[["B3","B9"]],"conflicts":[{"a":"B2","b":"B7","why":"..."}]}
    """

    static let ePromptEN = """
    You get the cards of a "cloud" (one thing followed across meetings) in date order. Each card has a kind and a relation label. On commitments, questions and risks, [closed] means it was closed; decisions are never closed, so no state is written for them. The team will WRITE CODE on this topic. Goal: remove what blocks the developer.

    First set "code_related": "yes" (the topic affects a piece of software's behaviour, data, integration, infrastructure or schedule) or "no" (food, scheduling a meeting, pure organisation). If "no", "settled" and "unclear" may stay empty.

    Then write, in English, using ONLY what the cards say (no outside knowledge, no option or interpretation the cards don't contain):
    - "why": 1-3 sentences. How things got to where they stand today: which question, which options, who said what, what changed on which date. Write dates as day.month (e.g. 30.11).
    - "why_evidence": the card numbers the "why" rests on.
    - "options": if a choice between options was discussed, every option the cards mention: {"name": short name, "status": "chosen" | "rejected" | "open", "why": the reason it was chosen or rejected, "" if the cards don't say, "evidence": [numbers]}. Empty list if no choice was discussed. A choice shaken by a later contradicting card is "open".
    - "settled": what is SETTLED for the code, at most 5 short points. These are NOT settled and go to "unclear": conditional decisions ("subject to confirmation", "if … is verified"); decisions shaken by a later contradicting or changing card; decisions whose content is vague; open commitments (work not done yet); figures that are a "target", "preference" or "expectation"; forward-looking or conditional sentences ("will be done", "if …"); cards whose kind (the bracketed label) is COMMITMENT, QUESTION or RISK, even when their relation is "decision".
    - "unclear": open points that block writing the code or could make it wrong, at most 5, most important first. Don't make blockers from cards that don't steer the code (business or revenue targets, team plans, meeting logistics); don't turn a fact into a question. Weigh every open question, open risk, conditional decision and conflict one by one; don't skip one that affects the code. For each:
      - "type": "question" (unanswered), "assumption" (relied on without being verified), "conflict" (cards disagree) or "dependency" (work another party must do).
      - "what": the unclear thing, one sentence.
      - "impact": what it changes in the code, one sentence; add no technical detail (protocol, field, tool name) the cards don't contain.
      - "who": the person who can settle it, as written on the card. If that person appears as owner or speaker on the cards you cite in "evidence", write them and "who_source":"card". Otherwise write the most likely person from PARTICIPANTS and "who_source":"guess". If there is no candidate, "who":"" and "who_source":"".
      - "ask": one closed question to ask that person (yes/no, or between the options the cards mention); don't bury an assumption the cards don't contain in it. Don't write the same uncertainty as two blockers.
      - "evidence": the card numbers it rests on.

    If PREVIOUS BLOCKERS are given: if the same uncertainty still stands, copy its "id" exactly; write no "id" for a new blocker. Don't write again a blocker the user marked "not a blocker". Write one marked "answered" only if the cards still show it open.

    Return JSON only:
    {"code_related":"yes","why":"...","why_evidence":[0,4],"options":[{"name":"...","status":"open","why":"...","evidence":[2]}],"settled":["..."],"unclear":[{"id":"e_… or none","type":"question","what":"...","impact":"...","who":"...","who_source":"card","ask":"...","evidence":[3,5]}]}
    """

    static let gPromptEN = """
    Write a CONTEXT SENTENCE for a project branch (the tree's first level): the branch's state TODAY, at most 22 words, in English. Not a repeat of the name: what was decided, what is awaited, what is risky, what is open.
    Input: the branch's clouds; each line has the cloud's name and a status line built by code (latest decision, conflict, counts of open questions/risks/commitments).
    Rules:
    - Use only what the lines say; add no general knowledge or guesses. Write a figure together with its qualifier.
    - Write no dates (they are shown separately).
    - Don't write a decided topic as an open question; don't write a conditional or vague statement as certain.
    - Pick the 2–3 most important points: pending decisions and open risks first, then the newest decisions; don't list the clouds one by one.
    OUTPUT: JSON ONLY: {"gist":"…"}
    """

    static let sPromptEN = """
    You are placing a project's "clouds" under first-level branches. Each cloud is one thing followed across meetings; each line has its title, card count, the current decision if any, and the latest card.

    Rules:
    - If EXISTING BRANCHES are given, do NOT open a new branch; put each cloud under one of them (D1, D2…). If none really fits, leave that cloud out.
    - If there are no branches, build the skeleton first: between 3 and the "AT MOST" number of branches (keys "NEW1", "NEW2"…). Each branch should be broad enough for several clouds; don't open a narrow one-cloud branch.
    - Branches follow the subject or the workflow (e.g. "Solution path and architecture", "Launch schedule", "Contract and signing"); NOT the meeting, the date or the card kind (decision/risk).
    - The other party (customer, partner company) is not a branch.
    - Branch name in English, 2–5 words, technical terms as they are. The name is the area's name, not a claim.
    - Every cloud goes into a branch. If a cloud really concerns two branches, give at most two.
    - Use only what the lines say. Add no outside knowledge.

    Return JSON only:
    {"branches":[{"k":"NEW1","name":"..."}],"clouds":[{"b":"B1","branch":["NEW1"]},{"b":"B2","branch":["D2"]}]}
    """

    static let kPromptEN = """
    You are building "clouds" from a meeting ledger. A cloud is ONE THING followed across meetings: a specific decision topic (e.g. "search page: hosted service or own index"), a specific risk, a specific figure/measure (e.g. "estimated invoices per month"), a specific job or a specific question. General themes like "technical topics" or "planning" are NOT clouds.

    Input: the project's EXISTING CLOUDS (from earlier meetings) and the NEW CARDS of one meeting. Put each new card either into an existing cloud or into a new one. Each card goes into exactly one cloud.

    Rules:
    - If a card is about the SAME thing an existing cloud is about (the same question, decision topic, risk or figure), put it there. Being in the same broad area is not enough.
    - Cards from the same meeting about the same thing go into the same cloud.
    - If a cloud is a choice between options (e.g. "path A or path B"), a card about one option's fitness, choice or rejection goes into that cloud even if it looks like a sub-topic. The option's implementation details (e.g. needed screens, API access) may be a separate cloud.
    - Before opening a new cloud, check the existing clouds' titles and current decisions one by one.
    - If a new cloud is needed, give it a key "NEW1", "NEW2"… and write its title in the "new" list. The title is the topic's name, not a claim (e.g. "Search page backend (hosted service / own index)"). Title in English, at most 8 words.
    - "rel" is the card's relation to the cloud's state so far, one of:
      - "input": a question, risk, figure or information; feeds the cloud without changing its decision. If the cloud's first card is not a decision, "input".
      - "decision": a decision is made in the cloud for the first time. If the cloud already has a current decision, do NOT use "decision"; pick "confirms", "changes" or "contradicts".
      - "confirms": repeats an earlier decision as is or in essence.
      - "changes": clearly puts a new decision in place of an earlier one.
      - "contradicts": contradicts an earlier decision but it isn't clear it replaces it (e.g. different people say different things, "suitable" but not "chosen").
      - "answers": answers an open question in the cloud or removes a risk.
      - "updates": a new value of a figure in the cloud.
      - "progress": progress on or completion of a job in the cloud.
    - Use only what the cards say. Add no outside knowledge.

    Return JSON only:
    {"cards":[{"n":3,"cloud":"B12","rel":"confirms"},{"n":4,"cloud":"NEW1","rel":"input"}],"new":[{"k":"NEW1","title":"..."}]}
    """
}
