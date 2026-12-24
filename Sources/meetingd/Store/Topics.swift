import Foundation

/// Defter "Ağaç": Firma › Proje › İlgili taraf › Konu › entries, with typed edges
/// between entries (blocks, supports; reasons stay `reason_for`).
///   meetings/topics-<machine>.jsonl — each Mac writes only its own file; readers merge all.
/// Resolve per id: a user write beats a model write whatever the time; between equals the newest wins.
/// So a hand correction survives every later scan, on every machine, with no extra bookkeeping.
/// An entry can sit under two topics (two parties). Nothing is ever
/// dropped: an entry with no placement is "Yerleştirilmemiş", one with no edge is "Boştaki maddeler".
enum Topics {
    struct Rec: Codable, Equatable {
        var id: String
        var t: String                  // project | party | topic | member | edge | firma | flag
        var by: String                 // user | llm
        var ts: String
        var firma: String? = nil       // project, party, firma (the meeting's company)
        var name: String? = nil        // project, party, topic
        var aliases: [String]? = nil   // party/project: names merged into it
        var state: String? = nil       // project/party: proposed|active · member: in|out · edge: proposed|confirmed|rejected
        var deleted: Bool? = nil
        var merged_into: String? = nil
        var project: String? = nil     // topic
        var party: String? = nil       // topic; a proposed party: the existing one it may be
        var entry: String? = nil       // member, flag
        var topic: String? = nil       // member
        var from: String? = nil        // edge
        var to: String? = nil          // edge
        var type: String? = nil        // edge: blocks | supports
        var meeting: String? = nil     // firma
        var why: String? = nil         // edge, flag
        var flag: String? = nil        // flag: not-risk (the deep scan: no real blocker → a loose entry)
        var archived: Bool? = nil      // project/topic: "olay geçti" — hidden from the tree and from placement, kept
    }

    static var fileName: String { "topics-\(Machine.slug).jsonl" }
    static let unplaced = "__unplaced"   // the UI's "Yerleştirilmemiş" pseudo-topic
    static let lock = NSLock()

    /// Wins over `b`: user over llm, then the newer stamp.
    static func wins(_ a: Rec, over b: Rec) -> Bool {
        if a.by != b.by { return a.by == "user" }
        return Ledger.newer(a.ts, than: b.ts)
    }

    static func load(from url: URL) -> [Rec] {
        ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n")
            .compactMap { try? JSONDecoder().decode(Rec.self, from: Data($0.utf8)) }
    }

    static func loadAll(in dir: URL = MeetingExport.dir) -> [String: Rec] {
        var best: [String: Rec] = [:]
        let files = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("topics-") && $0.pathExtension == "jsonl" }
        for r in files.flatMap(load) where best[r.id].map({ wins(r, over: $0) }) ?? true { best[r.id] = r }
        return best
    }

    /// Writes ONLY this Mac's file. A model write never replaces what a user wrote (on any machine).
    @discardableResult
    static func write(_ recs: [Rec], in dir: URL = MeetingExport.dir) -> Int {
        lock.lock(); defer { lock.unlock() }
        let all = loadAll(in: dir)
        let fresh = recs.filter { r in all[r.id].map { wins(r, over: $0) } ?? true }
        guard !fresh.isEmpty else { return 0 }
        let own = dir.appendingPathComponent(fileName)
        if FileManager.default.fileExists(atPath: own.path), (try? String(contentsOf: own, encoding: .utf8)) == nil {
            Log.line("ağaç okunamadı, yazılmadı"); return 0
        }
        var mine = load(from: own)
        for r in fresh { if let i = mine.firstIndex(where: { $0.id == r.id }) { mine[i] = r } else { mine.append(r) } }
        let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let lines = mine.compactMap { try? String(decoding: enc.encode($0), as: UTF8.self) }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? (lines.joined(separator: "\n") + "\n").write(to: own, atomically: true, encoding: .utf8)
        return fresh.count
    }

    // MARK: names

    /// "Northwind Group AB" → "northwind": lowercase, no diacritics, no company suffixes. Equal norms = same node.
    static func norm(_ s: String) -> String {
        let suffixes: Set<String> = ["ab", "inc", "ltd", "llc", "gmbh", "as", "a.s.", "aş", "a.ş.", "group", "grup", "corp", "co", "company", "sa", "bv", "oy", "plc"]
        let words = s.lowercased(with: Locale(identifier: "tr_TR")).folding(options: .diacriticInsensitive, locale: Locale(identifier: "tr_TR"))
            .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        let kept = words.count > 1 ? words.filter { !suffixes.contains($0) } : words
        return (kept.isEmpty ? words : kept).joined(separator: "-")
    }
    static func slug(_ s: String) -> String { String(norm(s).prefix(40)) }

    // MARK: the resolved tree

    /// One snapshot of everything, for the UI and the scans.
    struct Tree {
        let recs: [String: Rec]
        init(_ recs: [String: Rec]) { self.recs = recs }

        /// A live node: follows merges, nil if deleted.
        func node(_ id: String?) -> Rec? {
            var cur = id, n = 0
            while let c = cur, let r = recs[c], n < 16 {
                if let m = r.merged_into, !m.isEmpty { cur = m; n += 1; continue }
                return r.deleted == true ? nil : r
            }
            return nil
        }
        func live(_ t: String, firma: String) -> [Rec] {
            recs.values.filter { $0.t == t && $0.firma == firma && $0.deleted != true && ($0.merged_into ?? "").isEmpty }
                .sorted { ($0.name ?? "").localizedCompare($1.name ?? "") == .orderedAscending }
        }
        func projects(_ firma: String) -> [Rec] { live("project", firma: firma) }
        func parties(_ firma: String) -> [Rec] { live("party", firma: firma) }
        /// Topics with their (resolved, live) project and party.
        func topics(_ firma: String) -> [(topic: Rec, project: Rec, party: Rec)] {
            recs.values.compactMap { t -> (Rec, Rec, Rec)? in
                guard t.t == "topic", t.deleted != true, (t.merged_into ?? "").isEmpty,
                      let p = node(t.project), let y = node(t.party), p.firma == firma, y.firma == firma else { return nil }
                return (t, p, y)
            }.sorted { ($0.0.name ?? "") < ($1.0.name ?? "") }
        }
        /// Root entry ids placed in a topic (merged topics count as the one they merged into).
        func entries(in topic: String) -> [String] {
            recs.values.filter { $0.t == "member" && $0.state != "out" && node($0.topic)?.id == topic }.compactMap(\.entry)
        }
        func topics(of entry: String) -> [String] {
            Array(Set(recs.values.filter { $0.t == "member" && $0.entry == entry && $0.state != "out" }.compactMap { node($0.topic)?.id }))
        }
        /// "out" written by hand: the scans never put it back there.
        func keptOut(_ entry: String, _ topic: String) -> Bool {
            recs[memberID(entry, topic)].map { $0.state == "out" && $0.by == "user" } ?? false
        }
        func edges(touching ids: Set<String>) -> [Rec] {
            recs.values.filter { $0.t == "edge" && $0.state != "rejected" && (ids.contains($0.from ?? "") || ids.contains($0.to ?? "")) }
        }
        func firma(of meeting: String) -> String? { recs[firmaID(meeting)]?.firma }
        /// Archived itself or through its project.
        func archived(_ x: (topic: Rec, project: Rec, party: Rec)) -> Bool { x.topic.archived == true || x.project.archived == true }
        func flag(_ entry: String) -> Rec? { recs["x_\(entry)"].flatMap { $0.flag == nil ? nil : $0 } }
    }

    static func memberID(_ entry: String, _ topic: String) -> String { "m_\(entry)_\(topic)" }
    static func firmaID(_ meeting: String) -> String { "f_\(meeting)" }
    static func edgeID(_ from: String, _ type: String, _ to: String) -> String { "e_\(from)_\(type)_\(to)" }

    /// Which kinds an edge may join (a number "supports" everything otherwise).
    static func edgeAllowed(_ type: String, from: String, to: String) -> Bool {
        switch type {
        case "supports": return from == "sayı" && to != "sayı"
        case "blocks": return ["risk", "açık-soru"].contains(from) && ["karar", "taahhüt", "açık-soru"].contains(to)
        default: return false
        }
    }

    // MARK: hand edits (Mac + tablet "tree" command)

    static func user(_ r: Rec, now: Date = Date()) -> Rec { var r = r; r.by = "user"; r.ts = Control.iso(now); return r }

    /// The company of a meeting whose entries came out "unknown" (never guessed by the model).
    /// The entries are rewritten too, so the brain, the review and the tablet see it without this file.
    static func setFirma(meeting: String, org: String, in dir: URL = MeetingExport.dir, now: Date = Date()) {
        write([Rec(id: firmaID(meeting), t: "firma", by: "user", ts: Control.iso(now), firma: org, meeting: meeting)], in: dir)
        // "other" (a personal meeting): asked once, never placed, the entries stay as they are.
        if org != "other" { Ledger.setOrg(meeting: meeting, org: org, in: dir, now: now) }
    }

    /// Meetings that still need a company, newest first: (meeting id, title, open entry count).
    static func needsFirma(entries: [Ledger.Entry], tree: Tree) -> [(id: String, title: String, count: Int)] {
        let open = entries.filter { $0.org == "unknown" && $0.status == "open" && tree.firma(of: $0.meeting_id) == nil }
        return Dictionary(grouping: open, by: \.meeting_id).map { (id: $0.key, title: $0.value[0].title, count: $0.value.count) }
            .sorted { $0.id > $1.id }
    }

    static func place(_ entry: String, in topic: String, by: String = "user", in dir: URL = MeetingExport.dir, now: Date = Date()) {
        write([Rec(id: memberID(entry, topic), t: "member", by: by, ts: Control.iso(now), state: "in", entry: entry, topic: topic)], in: dir)
    }
    static func remove(_ entry: String, from topic: String, in dir: URL = MeetingExport.dir, now: Date = Date()) {
        write([Rec(id: memberID(entry, topic), t: "member", by: "user", ts: Control.iso(now), state: "out", entry: entry, topic: topic)], in: dir)
    }
    static func move(_ entry: String, from: String?, to: String, in dir: URL = MeetingExport.dir, now: Date = Date()) {
        if let from, from != to { remove(entry, from: from, in: dir, now: now) }
        place(entry, in: to, in: dir, now: now)
    }
    static func setEdge(_ id: String, state: String, in dir: URL = MeetingExport.dir, now: Date = Date()) {
        guard var r = loadAll(in: dir)[id], r.t == "edge" else { return }
        r.state = state
        write([user(r, now: now)], in: dir)
    }
    /// A hand edge (drag onto a rail). Kinds are checked like the model's.
    @discardableResult
    static func addEdge(from: Ledger.Entry, to: Ledger.Entry, type: String, in dir: URL = MeetingExport.dir, now: Date = Date()) -> Bool {
        guard from.id != to.id, from.org == to.org, edgeAllowed(type, from: from.kind, to: to.kind) else { return false }
        write([Rec(id: edgeID(from.id, type, to.id), t: "edge", by: "user", ts: Control.iso(now), state: "confirmed", from: from.id, to: to.id, type: type)], in: dir)
        return true
    }
    /// Rename, approve (state active) or delete a project/party/topic; merge a party into another.
    static func edit(_ id: String, name: String? = nil, state: String? = nil, delete: Bool = false, mergeInto: String? = nil,
                     archive: Bool? = nil, in dir: URL = MeetingExport.dir, now: Date = Date()) {
        let all = loadAll(in: dir)
        guard var r = all[id] else { return }
        if let archive { r.archived = archive ? true : nil }
        if let name, !name.trimmingCharacters(in: .whitespaces).isEmpty { r.name = name.trimmingCharacters(in: .whitespaces) }
        if let state { r.state = state }
        if delete { r.deleted = true }
        var out = [r]
        if let m = mergeInto, m != id, var target = all[m] {
            r.merged_into = m; out = [r]
            target.aliases = Array(Set((target.aliases ?? []) + [r.name ?? ""] + (r.aliases ?? []))).filter { !$0.isEmpty }.sorted()
            out.append(user(target, now: now))
        }
        write(out.map { user($0, now: now) }, in: dir)
    }

    // MARK: placement (after every meeting, and the first build)

    static var placePrompt: String { Team.personal ? placePromptTR : placePromptEN }
    static var edgePrompt: String { Team.personal ? edgePromptTR : edgePromptEN }
    static var deepPrompt: String { Team.personal ? deepPromptTR : deepPromptEN }
    static let placePromptEN = """
    The user's work knowledge tree: Project › Related party › Topic. Below are the existing projects (P), parties (T), \
    topics (K, with sample sentences) and at the bottom the new ledger items (numbered). For each new item say which topic it belongs to.
    - If a K fits, give its code ("K3").
    - Otherwise propose a new topic: {"project":"P1" or {"new":"project name"}, "party":"T2" or {"new":"party name"}, "topic":"2-5 word topic name"}.
    - Project: a specific piece of work, program or customer project. A department, team or product-family name is not a \
    project; for the team's own internal work open a project like "Team and process".
    - Related party: the organisation the topic concerns (customer, supplier, third party). If it is the user's own \
    company's work, the party is "Our company".
    - If an item concerns two parties, give two placements (at most 2). If it fits nowhere, an empty list.
    - Don't open a new project/party when an existing one fits; a different spelling of the same thing is not new.
    Write in English. No item text, only codes and short names. JSON only:
    {"place":[{"n":1,"to":["K3"]},{"n":2,"to":[{"project":"P1","party":{"new":"Acme"},"topic":"Invoices and export"}]}]}
    """
    static let edgePromptEN = """
    Below are the open ledger items of one topic (numbered; those marked N are new). Find the links between items, \
    only those with at least one new end:
    - "blocks": a risk or open question blocks or holds up a decision, a commitment or another open question.
    - "supports": a figure backs up an item.
    Don't write a link you are not sure of; at most 2 links per new item. Use only the numbers. JSON only:
    {"edges":[{"from":2,"to":5,"type":"blocks","why":"short, in English"}]}
    """
    static let deepPromptEN = """
    Below are the open ledger items of one topic (numbered). The risk and open-question items marked A are linked to nothing. \
    Decide for each A:
    - If it blocks or holds up an item in the list: {"n":<A number>,"blocks":<target number>,"why":"short, in English"}
    - If it is not a real risk/blocker (threatens nothing now, e.g. a note about a decision to be made later): {"n":…,"loose":true,"why":"short, in English"}
    - If it is still a real risk but there is nothing to link it to, write nothing.
    JSON only: {"items":[…]}
    """
    static let placePromptTR = """
    Bir şirketin bilgi ağacı: Proje › İlgili taraf › Konu. Aşağıda mevcut projeler (P), taraflar (T), konular (K, \
    örnek cümleleriyle) ve en altta yeni defter maddeleri (numaralı) var. Her yeni madde için ait olduğu konuyu söyle.
    - Uyan bir K varsa onun numarasını ver ("K3").
    - Yoksa yeni konu öner: {"project":"P1" ya da {"new":"proje adı"}, "party":"T2" ya da {"new":"taraf adı"}, "topic":"2-5 kelimelik konu adı"}.
    - Proje: belirli bir iş, program ya da müşteri projesi ("Northwind Portal", "Fatura modülü", "Arama sayfası yenilemesi"). \
    Bölüm, ekip ya da ürün ailesi adı ("Destek ekibi", "Mobil ekip") proje değildir; ekip içi işler için "Ekip ve süreç" gibi bir proje aç.
    - İlgili taraf: konunun ilgilendirdiği kurum (müşteri, tedarikçi, 3. parti: Northwind, Contoso, Microsoft…). Şirketin kendi işiyse \
    taraf adı ilk satırdaki şirket adıdır, "iç" ya da "şirket" yazma.
    - Madde iki tarafı da ilgilendiriyorsa iki yerleşim ver (en fazla 2). Hiçbir yere oturmuyorsa boş liste.
    - Mevcut proje/taraf varken yenisini açma; aynı şeyin farklı yazımı yeni değildir.
    Metin yazma, yalnız numara ve kısa adlar. Yalnız JSON:
    {"place":[{"n":1,"to":["K3"]},{"n":2,"to":[{"project":"P1","party":{"new":"Northwind"},"topic":"Faturalar ve dışa aktarma"}]}]}
    """

    struct PlaceReply: Decodable {
        struct Ref: Decodable {
            var code: String?; var new: String?
            init(from d: Decoder) throws {
                if let s = try? d.singleValueContainer().decode(String.self) { code = s; return }
                struct N: Decodable { var new: String }
                new = try N(from: d).new
            }
        }
        struct Target: Decodable {
            var code: String?; var project: Ref?; var party: Ref?; var topic: String?
            enum K: String, CodingKey { case project, party, topic }
            init(from d: Decoder) throws {
                if let s = try? d.singleValueContainer().decode(String.self) { code = s; return }
                let c = try d.container(keyedBy: K.self)
                project = try? c.decode(Ref.self, forKey: .project); party = try? c.decode(Ref.self, forKey: .party)
                topic = try? c.decode(String.self, forKey: .topic)
            }
        }
        struct P: Decodable { var n: Int; var to: [Target] }
        var place: [P]
    }

    static func json<T: Decodable>(_ raw: String?, _: T.Type) -> T? {
        guard let raw, let a = raw.firstIndex(of: "{"), let b = raw.lastIndex(of: "}"), a < b else { return nil }
        return try? JSONDecoder().decode(T.self, from: Data(raw[a...b].utf8))
    }

    /// Places `fresh` root entries of one company. Existing topic → placed; a new topic under an existing
    /// project and party → created; a new party → created, or proposed when it looks like an existing one;
    /// a new project → proposed (shown greyed with Ekle/Hayır, its entries visible there meanwhile).
    /// Returns the topics touched (for the edge pass).
    @discardableResult
    static func place(_ fresh: [Ledger.Entry], firma: String, all entries: [Ledger.Entry], in dir: URL = MeetingExport.dir, now: Date = Date(),
                      markNew: Bool = true, ask: (String) -> String?) -> Set<String> {
        guard !fresh.isEmpty, firma != "unknown" else { return [] }
        let tree = Tree(loadAll(in: dir))
        let byID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        // shortcut: a model reply naming an archived project by name lands in it again (same id); rare for "olay geçti" work.
        let projects = tree.projects(firma).filter { $0.archived != true }, parties = tree.parties(firma)
        let topics = tree.topics(firma).filter { !tree.archived($0) }
        var lines = [Team.personal ? "Şirket: \(firma == "globex" ? "Globex" : firma == "acme" ? "Acme" : firma)" : "Company: the user's company"]
        lines += projects.enumerated().map { "P\($0.offset + 1). \($0.element.name ?? "")" + ($0.element.state == "proposed" ? (Team.personal ? " (öneri)" : " (proposed)") : "") }
        lines += parties.enumerated().map { "T\($0.offset + 1). \($0.element.name ?? "")" }
        lines += topics.enumerated().map { i, x in
            let samples = tree.entries(in: x.topic.id).compactMap { byID[$0]?.text }.prefix(2).map { "\"\($0.prefix(110))\"" }.joined(separator: "; ")
            return "K\(i + 1). \(x.project.name ?? "") › \(x.party.name ?? "") › \(x.topic.name ?? "")" + (samples.isEmpty ? "" : " — \(samples)")
        }
        lines += fresh.enumerated().map { "\($0.offset + 1). [\(LedgerReview.kindName($0.element.kind))] (\($0.element.title)) \($0.element.text)" }
        guard let r = json(ask(lines.joined(separator: "\n")), PlaceReply.self) else {
            Log.line("ağaç yerleştirme: \(firma) yanıtı okunamadı"); return []
        }
        func num(_ code: String?, _ prefix: Character, _ n: Int) -> Int? {
            guard let c = code, c.first == prefix, let i = Int(c.dropFirst()), i >= 1, i <= n else { return nil }
            return i - 1
        }
        // The model sometimes writes a bare name ("project":"Globex") where a code goes: take it as a new name,
        // unless it looks like a code (P9 out of range is a mistake, not a project called "P9").
        func plain(_ ref: PlaceReply.Ref?, _ prefix: Character) -> String? {
            if let n = ref?.new { return n }
            guard let c = ref?.code, !(c.first == prefix && Int(c.dropFirst()) != nil) else { return nil }
            return c
        }
        var out: [Rec] = [], touched = Set<String>()
        var made: [String: Rec] = [:]   // created in this pass, by id
        let stamp = Control.iso(now)
        func project(_ ref: PlaceReply.Ref?) -> String? {
            if let i = num(ref?.code, "P", projects.count) { return projects[i].id }
            guard let name = plain(ref, "P")?.trimmingCharacters(in: .whitespaces), !name.isEmpty else { return nil }
            if let same = (projects + made.values.filter { $0.t == "project" }).first(where: { norm($0.name ?? "") == norm(name) || ($0.aliases ?? []).contains { norm($0) == norm(name) } }) { return same.id }
            let id = "p_\(firma)_\(slug(name))"
            if tree.recs[id] == nil, made[id] == nil { made[id] = Rec(id: id, t: "project", by: "llm", ts: stamp, firma: firma, name: name, state: "proposed") }
            return tree.node(id)?.id ?? (made[id] != nil ? id : nil)
        }
        func party(_ ref: PlaceReply.Ref?) -> String? {
            if let i = num(ref?.code, "T", parties.count) { return parties[i].id }
            guard let name = plain(ref, "T")?.trimmingCharacters(in: .whitespaces), !name.isEmpty else { return nil }
            let known = parties + made.values.filter { $0.t == "party" }
            if let same = known.first(where: { norm($0.name ?? "") == norm(name) || ($0.aliases ?? []).contains { norm($0) == norm(name) } }) { return same.id }
            let id = "y_\(firma)_\(slug(name))"
            if tree.recs[id] == nil, made[id] == nil {
                // "Northwind Group" vs "Northwind": one name inside the other → ask, don't silently split or join.
                let near = known.first { let a = norm($0.name ?? ""), b = norm(name); return a.count >= 3 && b.count >= 3 && (a.hasPrefix(b) || b.hasPrefix(a)) }
                made[id] = Rec(id: id, t: "party", by: "llm", ts: stamp, firma: firma, name: name, state: near == nil ? "active" : "proposed", party: near?.id)
            }
            return tree.node(id)?.id ?? (made[id] != nil ? id : nil)
        }
        for p in r.place {
            guard p.n >= 1, p.n <= fresh.count else { continue }   // the model's numbers only
            let e = fresh[p.n - 1]
            for target in p.to.prefix(2) {
                var topicID: String?
                if let i = num(target.code, "K", topics.count) { topicID = topics[i].topic.id }
                else if let name = target.topic?.trimmingCharacters(in: .whitespaces), !name.isEmpty,
                        let pid = project(target.project), let yid = party(target.party) {
                    let existing = topics.first { $0.project.id == pid && $0.party.id == yid && norm($0.topic.name ?? "") == norm(name) }
                    let id = existing?.topic.id ?? "t_\(pid.dropFirst(2))_\(yid.split(separator: "_").last ?? "")_\(slug(name))"
                    if tree.recs[id] == nil, made[id] == nil {
                        made[id] = Rec(id: id, t: "topic", by: "llm", ts: stamp, name: name, state: markNew ? "new" : nil, project: pid, party: yid)   // "YENİ": after a meeting, not the first build
                    }
                    topicID = tree.node(id)?.id ?? (made[id] != nil ? id : nil)
                }
                guard let tid = topicID, !tree.keptOut(e.id, tid) else { continue }
                out.append(Rec(id: memberID(e.id, tid), t: "member", by: "llm", ts: stamp, state: "in", entry: e.id, topic: tid))
                touched.insert(tid)
            }
        }
        let asked = r.place.reduce(0) { $0 + min($1.to.count, 2) }
        if asked > out.count { Log.line("ağaç yerleştirme: \(firma) \(asked - out.count)/\(asked) yerleşim kullanılamadı") }
        write(Array(made.values) + out, in: dir)
        return touched
    }

    // MARK: edges (only within a topic, only touching new entries, at most two per new entry)

    static let edgePromptTR = """
    Bir konunun açık defter maddeleri aşağıda (numaralı; Y ile işaretliler yeni). Maddeler arasındaki bağları bul, \
    yalnız en az bir ucu yeni olanları:
    - "blocks": bir risk ya da açık soru, bir kararı, taahhüdü ya da başka bir açık soruyu engelliyor veya bekletiyor.
    - "supports": bir sayı, bir maddeye dayanak.
    Emin olmadığın bağı yazma; her yeni madde için en fazla 2 bağ. Yalnız numaraları kullan. Yalnız JSON:
    {"edges":[{"from":2,"to":5,"type":"blocks","why":"kısa Türkçe"}]}
    """
    struct EdgeReply: Decodable { struct E: Decodable { var from: Int; var to: Int; var type: String; var why: String? }; var edges: [E] }

    static func link(topics: Set<String>, fresh: Set<String>, entries: [Ledger.Entry], in dir: URL = MeetingExport.dir, now: Date = Date(),
                     parallel: Int = 1, ask: @escaping (String) -> String?) {
        let byID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        // Topics are independent (edges never cross one): the first build runs a few at once.
        let q = OperationQueue(); q.maxConcurrentOperationCount = max(1, parallel)
        for tid in topics.sorted() { q.addOperation {
            let tree = Tree(loadAll(in: dir))
            let es = tree.entries(in: tid).compactMap { byID[$0] }.filter { $0.status == "open" }.sorted { ($0.at, $0.id) < ($1.at, $1.id) }
            guard es.count >= 2, es.contains(where: { fresh.contains($0.id) }) else { return }
            let input = es.enumerated().map { "\($0.offset + 1)\(fresh.contains($0.element.id) ? (Team.personal ? "Y" : "N") : ""). [\(LedgerReview.kindName($0.element.kind))] \($0.element.text)" }
            guard let r = json(ask(input.joined(separator: "\n")), EdgeReply.self) else { Log.line("ağaç bağları: \(tid) yanıtı okunamadı"); return }
            var perNew: [String: Int] = [:], out: [Rec] = []
            for x in r.edges {
                guard x.from >= 1, x.from <= es.count, x.to >= 1, x.to <= es.count, x.from != x.to else { continue }
                let a = es[x.from - 1], b = es[x.to - 1]
                guard fresh.contains(a.id) || fresh.contains(b.id), edgeAllowed(x.type, from: a.kind, to: b.kind) else { continue }
                let id = edgeID(a.id, x.type, b.id)
                guard tree.recs[id] == nil else { continue }   // proposed, confirmed or rejected already: leave it
                let n = fresh.contains(a.id) ? a.id : b.id
                guard perNew[n, default: 0] < 2 else { continue }
                perNew[n, default: 0] += 1
                out.append(Rec(id: id, t: "edge", by: "llm", ts: Control.iso(now), state: "proposed", from: a.id, to: b.id, type: x.type, why: x.why))
            }
            write(out, in: dir)
        } }
        q.waitUntilAllOperationsAreFinished()
    }

    // MARK: deep scan (an unlinked risk may turn out to be no risk → a loose entry, never lost)

    static let deepPromptTR = """
    Bir konunun açık defter maddeleri aşağıda (numaralı). A ile işaretli risk ve açık soru maddeleri hiçbir maddeye bağlı değil. \
    Her A için karar ver:
    - Listeden bir maddeyi engelliyor ya da bekletiyorsa: {"n":<A numarası>,"blocks":<hedef numarası>,"why":"kısa"}
    - Gerçek bir risk/engel değilse (şu an hiçbir şeyi tehdit etmiyor, örneğin ileride alınacak bir karara dair bir not): {"n":…,"loose":true,"why":"kısa Türkçe"}
    - Hâlâ gerçek bir risk ama bağlanacak madde yoksa hiçbir şey yazma.
    Yalnız JSON: {"items":[…]}
    """
    struct DeepReply: Decodable { struct I: Decodable { var n: Int; var blocks: Int?; var loose: Bool?; var why: String? }; var items: [I] }

    static func deep(firma: String, entries: [Ledger.Entry], in dir: URL = MeetingExport.dir, now: Date = Date(), ask: (String) -> String?) {
        let byID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let tree = Tree(loadAll(in: dir))
        var out: [Rec] = []
        for x in tree.topics(firma) {
            let es = tree.entries(in: x.topic.id).compactMap { byID[$0] }.filter { $0.status == "open" }.sorted { ($0.at, $0.id) < ($1.at, $1.id) }
            let linked = Set(tree.edges(touching: Set(es.map(\.id))).flatMap { [$0.from ?? "", $0.to ?? ""] })
            let lone = Set(es.filter { ["risk", "açık-soru"].contains($0.kind) && !linked.contains($0.id) && tree.flag($0.id) == nil }.map(\.id))
            guard !lone.isEmpty else { continue }
            let input = es.enumerated().map { "\($0.offset + 1)\(lone.contains($0.element.id) ? "A" : ""). [\(LedgerReview.kindName($0.element.kind))] \($0.element.text)" }
            guard let r = json(ask(input.joined(separator: "\n")), DeepReply.self) else { continue }
            for i in r.items {
                guard i.n >= 1, i.n <= es.count, lone.contains(es[i.n - 1].id) else { continue }
                let a = es[i.n - 1]
                if let t = i.blocks, t >= 1, t <= es.count, t != i.n, edgeAllowed("blocks", from: a.kind, to: es[t - 1].kind) {
                    let id = edgeID(a.id, "blocks", es[t - 1].id)
                    if tree.recs[id] == nil { out.append(Rec(id: id, t: "edge", by: "llm", ts: Control.iso(now), state: "proposed", from: a.id, to: es[t - 1].id, type: "blocks", why: i.why)) }
                } else if i.loose == true {
                    out.append(Rec(id: "x_\(a.id)", t: "flag", by: "llm", ts: Control.iso(now), entry: a.id, why: i.why, flag: "not-risk"))
                }
            }
        }
        out = Array(Dictionary(out.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }).values)   // an entry in two topics: one record
        write(out, in: dir)
        Log.line("ağaç derin tarama: \(firma) → \(out.filter { $0.t == "edge" }.count) bağ önerisi, \(out.filter { $0.t == "flag" }.count) boşta")
    }

    // MARK: runs

    static func roots(_ all: [Ledger.Entry]) -> [Ledger.Entry] { all.filter { $0.status == "open" && !$0.folded && ($0.reason_for ?? "").isEmpty } }

    static func placeAsk(_ s: String) -> String? { Summary.ask(s, prompt: placePrompt, model: "sonnet", minLength: 2) }
    static func edgeAsk(_ s: String) -> String? { Summary.ask(s, prompt: edgePrompt, model: "sonnet", minLength: 2) }
    static func deepAsk(_ s: String) -> String? { Summary.ask(s, prompt: deepPrompt, model: "sonnet", minLength: 2) }

    /// After a meeting's final pass (after the Defter consolidation): its unplaced roots, per company.
    /// An "unknown" meeting waits for the user's Acme/Globex answer (the Firma gate).
    @discardableResult
    static func runMeeting(_ id: String, in dir: URL = MeetingExport.dir, now: Date = Date(), linkNow: Bool = true,
                           place placeAsk: (String) -> String? = Topics.placeAsk, link edgeAsk: @escaping (String) -> String? = Topics.edgeAsk)
                           -> (topics: Set<String>, entries: Set<String>) {
        let all = Ledger.loadAll(in: dir), tree = Tree(loadAll(in: dir))
        let fresh = roots(all).filter { $0.meeting_id == id && tree.topics(of: $0.id).isEmpty }
        var touchedAll = Set<String>()
        for firma in Set(fresh.map(\.org)) where firma != "unknown" {
            let es = fresh.filter { $0.org == firma }
            let touched = place(es, firma: firma, all: all, in: dir, now: now, markNew: linkNow, ask: placeAsk)
            if linkNow { link(topics: touched, fresh: Set(es.map(\.id)), entries: all, in: dir, now: now, ask: edgeAsk) }
            touchedAll.formUnion(touched)
            Log.line("ağaç: \(id) \(firma) → \(es.count) madde, \(touched.count) konu")
        }
        return (touchedAll, Set(fresh.filter { $0.org != "unknown" }.map(\.id)))
    }

    /// The first build, and "Ağacı güncelle": every unplaced root, meeting by meeting (oldest first, so
    /// later meetings see the topics earlier ones made), then the deep scan.
    static func build(in dir: URL = MeetingExport.dir, now: Date = Date()) {
        let all = Ledger.loadAll(in: dir), tree = Tree(loadAll(in: dir))
        let todo = roots(all).filter { $0.org != "unknown" && tree.topics(of: $0.id).isEmpty }
        var topics = Set<String>(), fresh = Set<String>()
        for m in Set(todo.map(\.meeting_id)).sorted() {   // placement in order (later meetings see earlier topics)…
            let r = runMeeting(m, in: dir, now: now, linkNow: false); topics.formUnion(r.topics); fresh.formUnion(r.entries)
        }
        link(topics: topics, fresh: fresh, entries: Ledger.loadAll(in: dir), in: dir, now: now, parallel: 4, ask: edgeAsk)   // …edges once per topic
        for firma in Team.firmas { deep(firma: firma, entries: Ledger.loadAll(in: dir), in: dir, now: now, ask: deepAsk) }
        Log.line("ağaç kuruldu: \(Set(todo.map(\.meeting_id)).count) toplantı")
    }

    static let queue = DispatchQueue(label: "meetingd.topics", qos: .utility)
    private static let runLock = NSLock()
    private static var running = false   // under `runLock`; read by the UI without waiting on the queue
    static var isRunning: Bool { runLock.lock(); defer { runLock.unlock() }; return running }
    static func buildAsync(_ done: (() -> Void)? = nil) {
        runLock.lock(); if running { runLock.unlock(); return }; running = true; runLock.unlock()
        queue.async {
            build()
            runLock.lock(); running = false; runLock.unlock()
            if let done { DispatchQueue.main.async(execute: done) }
        }
    }
    /// One meeting, in the background (the Firma answer; after the final pass).
    static func runMeetingAsync(_ id: String, in dir: URL = MeetingExport.dir, _ done: (() -> Void)? = nil) {
        queue.async {
            runMeeting(id, in: dir)
            if Clouds.exists(in: dir) { Clouds.afterMeeting(id, in: dir) }   // live K (+ M, başlık), only once the backfill made the clouds
            else if !Team.personal { Clouds.build(in: dir) }   // team has no tablet "build clouds": the first meeting after the tree backfills them
            if let done { DispatchQueue.main.async(execute: done) }
        }
    }
}
