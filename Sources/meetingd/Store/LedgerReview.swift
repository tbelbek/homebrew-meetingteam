import Foundation

/// The Defter clean-up: every open entry of every meeting, one company at a time,
/// grouped by topic. Certain duplicates fold under the oldest (by "scan:<at>", undone as one batch);
/// likely ones and stale ones are proposals with checkboxes (Mac and tablet). Nothing is rewritten:
/// a merged topic is a tree of its meetings' own sentences, dates kept.
/// "Tara" button any time; the weekly run is one Mac's (`ledgerReviewWeekly`), Monday ≥ 07:00.
///   meetings/ledger-review-<machine>.json — the newest file is the proposals both UIs show;
///   rejected pairs from every Mac's file are never proposed again.
/// The model only finds duplicates by short number; ids, companies, kinds and keeps are decided in code.
enum LedgerReview {
    struct Proposal: Codable, Equatable { var keep: String; var ids: [String]; var why: String?; var topic: String? }
    struct Hide: Codable, Equatable { var id: String; var why: String }
    struct Doc: Codable {
        var at: String
        var machine: String
        var batch: String                 // merged_by of this review's automatic merges
        var auto: [Proposal]              // already applied (shown so they can be undone)
        var maybe: [Proposal]
        var hide: [Hide]
        var rejected: [[String]] = []     // sorted id pairs the user said "not the same"
    }

    static var fileName: String { "ledger-review-\(Machine.slug).json" }
    /// A kind as the model reads it: the stored Turkish key in personal, English in team.
    static func kindName(_ k: String) -> String {
        guard !Team.personal else { return k }
        return ["karar": "decision", "taahhüt": "commitment", "açık-soru": "open-question", "risk": "risk", "sayı": "figure"][k] ?? k
    }
    static var orgs: [String] { Team.personal ? ["acme", "globex", "unknown"] : [Team.firma] }
    /// The few sentences written by code (shown in the UI): team is English-only.
    static var mixedKinds: String { Team.personal ? "türleri farklı" : "different kinds" }
    static var staleWhy: String { Team.personal ? "30 günden eski, dokunulmamış" : "older than 30 days, untouched" }
    static var repeatsDoneWhy: String { Team.personal ? "kapanmış bir işin tekrarı" : "repeats something already closed" }
    static let staleDays = 30.0

    // MARK: files

    static func load(_ url: URL) -> Doc? { (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Doc.self, from: $0) } }

    private static func files(_ dir: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("ledger-review-") && $0.pathExtension == "json" }
    }

    /// The newest review of any Mac.
    static func latest(in dir: URL = MeetingExport.dir) -> Doc? { files(dir).compactMap(load).max { $0.at < $1.at } }

    static func rejected(in dir: URL = MeetingExport.dir) -> Set<String> {
        Set(files(dir).compactMap(load).flatMap(\.rejected).map { $0.sorted().joined(separator: "|") })
    }

    private static func save(_ d: Doc, in dir: URL) {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? enc.encode(d) { try? data.write(to: dir.appendingPathComponent(fileName), options: .atomic) }
    }

    /// Proposals still worth showing: every id open, unfolded, not a reason, the keep its own root,
    /// no pair rejected (a proposal applied or decided on the other Mac/tablet drops out by itself).
    static func pending(_ d: Doc, in dir: URL = MeetingExport.dir) -> (maybe: [Proposal], hide: [Hide]) {
        let all = Ledger.loadAll(in: dir)
        let by = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let rej = rejected(in: dir)
        func live(_ id: String) -> Bool { by[id].map { $0.status == "open" && !$0.folded && ($0.reason_for ?? "").isEmpty } ?? false }
        let maybe = d.maybe.filter { p in Set(([p.keep] + p.ids).compactMap { by[$0]?.meeting_id }).count != 1 }.compactMap { p -> Proposal? in
            let ids = p.ids.filter { $0 != p.keep && live($0) && !rej.contains([p.keep, $0].sorted().joined(separator: "|")) }
            return live(p.keep) && !ids.isEmpty ? Proposal(keep: p.keep, ids: ids, why: p.why, topic: p.topic) : nil
        }
        return (maybe, d.hide.filter { live($0.id) })
    }

    // MARK: run

    static var prompt: String { Team.personal ? promptTR : promptEN }
    static let promptEN = """
    Below are the OPEN ledger items (numbered) from the user's work meetings, and at the bottom recently \
    CLOSED items (numbered with D, for reference only). Your task: find items that say the same topic/job.
    - "same": certainly the same job/decision/question (repeated across meetings). If unsure, put it in "maybe".
    - "maybe": probably the same, needs a human to confirm; "why" is a short reason in English.
    - "repeats_done": an open item that repeats a closed D item (the work is already done).
    - "topic": a 2-5 word topic name for the group, in English.
    Use only the numbers, write no item text. Return JSON only:
    {"groups":[{"topic":"…","same":[[1,4]],"maybe":[{"ids":[2,7],"why":"…"}]}],"repeats_done":[{"id":3,"of":"D2","why":"…"}]}
    """
    static let promptTR = """
    Aşağıda bir şirketin toplantılarından çıkan AÇIK defter maddeleri var (numaralı), en altta da yakında \
    KAPANMIŞ maddeler (D ile numaralı, yalnız referans). Görevin: aynı konuyu/işi söyleyen maddeleri bul.
    - "same": kesinlikle aynı iş/karar/soru (farklı toplantılarda tekrar edilmiş). Emin değilsen "maybe"ye koy.
    - "maybe": muhtemelen aynı, insan onayı gerekir; "why" kısa Türkçe gerekçe.
    - "repeats_done": açık bir madde, kapanmış bir D maddesinin tekrarı (iş zaten bitmiş).
    - "topic": grubun 2-5 kelimelik konu adı (Türkçe).
    Yalnız numaraları kullan, metin yazma. Yalnız JSON döndür:
    {"groups":[{"topic":"…","same":[[1,4]],"maybe":[{"ids":[2,7],"why":"…"}]}],"repeats_done":[{"id":3,"of":"D2","why":"…"}]}
    """

    /// One review: per company, apply the certain merges, write the proposals. `ask` is the model call
    /// (Claude via the subscription; tests pass a fake).
    @discardableResult
    static func run(in dir: URL = MeetingExport.dir, now: Date = Date(),
                    ask: (String) -> String? = { Summary.ask($0, prompt: LedgerReview.prompt, model: "sonnet", minLength: 2) }) -> Doc {
        let at = Control.iso(now), batch = "scan:\(at)"
        let previous = load(dir.appendingPathComponent(fileName))
        var doc = Doc(at: at, machine: Machine.short, batch: batch, auto: [], maybe: [], hide: [], rejected: previous?.rejected ?? [])
        let rej = rejected(in: dir)
        let iso = ISO8601DateFormatter()
        for org in orgs {
            let all = Ledger.loadAll(in: dir)
            let open = all.filter { $0.org == org && $0.status == "open" && !$0.folded && ($0.reason_for ?? "").isEmpty }
                .sorted { ($0.at, $0.id) < ($1.at, $1.id) }
            // Stale, in code: an open question or a number untouched for 30 days.
            for e in open where ["açık-soru", "sayı"].contains(e.kind) {
                let last = iso.date(from: e.updated_at ?? e.at) ?? iso.date(from: e.at) ?? now
                if now.timeIntervalSince(last) > staleDays * 86400 { doc.hide.append(Hide(id: e.id, why: staleWhy)) }
            }
            guard open.count >= 2 else { continue }
            let done = all.filter { $0.org == org && $0.status == "done" && !$0.folded }.sorted { $0.at > $1.at }.prefix(60)
            var lines = open.enumerated().map { "\($0.offset + 1). [\(kindName($0.element.kind))] (\($0.element.at.prefix(10)), \($0.element.title))"
                + ($0.element.owner.map { " \($0)" } ?? "") + ": \($0.element.text)" }
            lines += done.enumerated().map { "D\($0.offset + 1). [\(kindName($0.element.kind))] (\($0.element.at.prefix(10))): \($0.element.text)" }
            guard let raw = ask(lines.joined(separator: "\n")), let r = parse(raw) else {
                Log.line("defter taraması: \(org) yanıtı okunamadı"); continue
            }
            let num = { (n: Int) -> Ledger.Entry? in n >= 1 && n <= open.count ? open[n - 1] : nil }
            for g in r.groups {
                for same in g.same {
                    let es = Array(Set(same.compactMap(num).map(\.id))).compactMap { id in open.first { $0.id == id } }
                    guard es.count >= 2 else { continue }
                    // The keep is the oldest (never the model's pick: two scans must agree); mixed kinds only ever ask.
                    let sorted = es.sorted { ($0.at, $0.id) < ($1.at, $1.id) }
                    let keep = sorted[0], rest = sorted.dropFirst().filter { !rej.contains([keep.id, $0.id].sorted().joined(separator: "|")) }
                    guard !rest.isEmpty else { continue }
                    let p = Proposal(keep: keep.id, ids: rest.map(\.id), why: nil, topic: g.topic)
                    if Set(es.map(\.meeting_id)).count == 1, let k = keepWithin(sorted) {   // one meeting's own repeats: no question
                        let r2 = sorted.filter { $0.id != k.id }.map(\.id)
                        if Ledger.merge(keep: k.id, ids: r2, text: nil, by: batch, in: dir, now: now) { doc.auto.append(Proposal(keep: k.id, ids: r2, why: nil, topic: g.topic)) }
                    } else if Set(es.map(\.kind)).count == 1 {
                        if Ledger.merge(keep: p.keep, ids: p.ids, text: nil, by: batch, in: dir, now: now) { doc.auto.append(p) }
                    } else { doc.maybe.append(Proposal(keep: p.keep, ids: p.ids, why: mixedKinds, topic: g.topic)) }
                }
                for m in g.maybe {
                    let es = Array(Set(m.ids.compactMap(num).map(\.id))).compactMap { id in open.first { $0.id == id } }.sorted { ($0.at, $0.id) < ($1.at, $1.id) }
                    guard es.count >= 2 else { continue }
                    if Set(es.map(\.meeting_id)).count == 1, let k = keepWithin(es) {   // one meeting: consolidate, don't ask
                        let r2 = es.filter { $0.id != k.id }.map(\.id)
                        if Ledger.merge(keep: k.id, ids: r2, text: nil, by: batch, in: dir, now: now) { doc.auto.append(Proposal(keep: k.id, ids: r2, why: m.why, topic: g.topic)) }
                        continue
                    }
                    let rest = es.dropFirst().filter { !rej.contains([es[0].id, $0.id].sorted().joined(separator: "|")) }
                    if !rest.isEmpty { doc.maybe.append(Proposal(keep: es[0].id, ids: rest.map(\.id), why: m.why, topic: g.topic)) }
                }
            }
            for d in r.repeats_done {
                if let e = num(d.id), e.kind != "karar", !doc.hide.contains(where: { $0.id == e.id }) {   // decisions are never hidden
                    doc.hide.append(Hide(id: e.id, why: repeatsDoneWhy + (d.why.map { ": \($0)" } ?? "")))
                }
            }
        }
        save(doc, in: dir)
        Log.line("defter taraması: \(doc.auto.count) grup birleşti, \(doc.maybe.count) öneri, \(doc.hide.count) gereksiz adayı")
        return doc
    }

    struct Reply: Decodable {
        struct Group: Decodable {
            struct Maybe: Decodable { var ids: [Int]; var why: String? }
            var topic: String?; var same: [[Int]] = []; var maybe: [Maybe] = []
            enum CodingKeys: CodingKey { case topic, same, maybe }
            init(from d: Decoder) throws {
                let c = try d.container(keyedBy: CodingKeys.self)
                topic = try c.decodeIfPresent(String.self, forKey: .topic)
                same = try c.decodeIfPresent([[Int]].self, forKey: .same) ?? []
                maybe = try c.decodeIfPresent([Maybe].self, forKey: .maybe) ?? []
            }
        }
        struct Done: Decodable { var id: Int; var why: String? }
        var groups: [Group] = []; var repeats_done: [Done] = []
        enum CodingKeys: CodingKey { case groups, repeats_done }
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            groups = try c.decodeIfPresent([Group].self, forKey: .groups) ?? []
            repeats_done = try c.decodeIfPresent([Done].self, forKey: .repeats_done) ?? []
        }
    }

    /// The model's JSON, also inside a ```json fence or prose.
    static func parse(_ raw: String) -> Reply? {
        guard let a = raw.firstIndex(of: "{"), let b = raw.lastIndex(of: "}") else { return nil }
        return try? JSONDecoder().decode(Reply.self, from: Data(raw[a...b].utf8))
    }

    static let queue = DispatchQueue(label: "meetingd.ledgerreview", qos: .utility)
    private static var running = false   // queue only

    /// In the background, one at a time (the "Tara" button, the tablet, the weekly run).
    static func runAsync(_ done: (() -> Void)? = nil) {
        queue.async {
            guard !running else { return }
            running = true; defer { running = false }
            run()
            // The Ağaç's deep scan rides the same weekly/"Tara" run: unlinked risks get a target or become loose.
            for firma in Team.firmas { Topics.deep(firma: firma, entries: Ledger.loadAll(), ask: Topics.deepAsk) }
            if let done { DispatchQueue.main.async(execute: done) }
        }
    }

    // MARK: after a meeting (narrow)

    static var meetingPrompt: String { Team.personal ? meetingPromptTR : meetingPromptEN }
    static var selfPrompt: String { Team.personal ? selfPromptTR : selfPromptEN }
    static let meetingPromptEN = """
    Below are the NEW ledger items from one meeting (numbered N) and the open items from the user's EARLIER \
    meetings (numbered E). For each new item, if an earlier item continues the same topic/job, link them.
    "sure": true only when certain (the same job/decision/question). If unsure, false and a short English "why".
    Use only the numbers. JSON only: {"links":[{"new":1,"old":5,"sure":true,"why":"…"}]}
    """
    static let selfPromptEN = """
    Below are the ledger items from ONE meeting (numbered). Group the items that say the same thing \
    (the same job, decision, question or risk, even in different words). Never merge different things.
    Use only the numbers. JSON only: {"same":[[1,4],[2,5,6]]}
    """
    static let meetingPromptTR = """
    Bir toplantıdan YENİ çıkan defter maddeleri (Y numaralı) ve aynı şirketin ÖNCEKİ toplantılarındaki açık \
    maddeler (Ö numaralı) aşağıda. Her yeni madde için, aynı konuyu/işi süren bir önceki madde varsa eşle.
    "sure": true yalnız kesinse (aynı iş/karar/soru). Emin değilsen false ve kısa Türkçe "why".
    Yalnız numaraları kullan. Yalnız JSON: {"links":[{"new":1,"old":5,"sure":true,"why":"…"}]}
    """

    static let selfPromptTR = """
    Aşağıda TEK bir toplantıdan çıkan defter maddeleri var (numaralı). Aynı şeyi söyleyen maddeleri grupla \
    (aynı iş, karar, soru ya da risk; farklı kelimelerle tekrar edilmiş olsa da). Farklı şeyleri asla birleştirme.
    Yalnız numaraları kullan. Yalnız JSON: {"same":[[1,4],[2,5,6]]}
    """
    struct SameOnly: Decodable { var same: [[Int]] }
    static let kindRank = ["karar": 0, "taahhüt": 1, "risk": 2, "açık-soru": 3, "sayı": 4]

    /// The keep of one meeting's duplicates: the weightiest kind, then the first written.
    static func keepWithin(_ es: [Ledger.Entry]) -> Ledger.Entry? {
        es.enumerated().min { (kindRank[$0.element.kind] ?? 9, $0.offset) < (kindRank[$1.element.kind] ?? 9, $1.offset) }?.element
    }

    struct Links: Decodable { struct L: Decodable { var new: Int; var old: Int; var sure: Bool?; var why: String? }; var links: [L] }

    /// After a meeting's final pass: only its new entries against the same company's
    /// earlier open ones. A sure match of the same kind joins the earlier topic's tree (merged_by
    /// "meeting:<id>", "Ayır" undoes it); anything else becomes a proposal in this Mac's review file.
    static func runMeeting(_ id: String, in dir: URL = MeetingExport.dir, now: Date = Date(),
                           selfAsk: (String) -> String? = { Summary.ask($0, prompt: LedgerReview.selfPrompt, model: "sonnet", minLength: 2) },
                           ask: (String) -> String? = { Summary.ask($0, prompt: LedgerReview.meetingPrompt, model: "sonnet", minLength: 2) }) {
        var all = Ledger.loadAll(in: dir)
        let root = { (e: Ledger.Entry) in e.status == "open" && !e.folded && (e.reason_for ?? "").isEmpty }
        var fresh = all.filter { $0.meeting_id == id && root($0) }
        guard !fresh.isEmpty else { return }
        // 1. The meeting's own repeats fold together first, no questions.
        var within = 0
        for org in Set(fresh.map(\.org)) {
            let es = fresh.filter { $0.org == org }
            guard es.count >= 2, let raw = selfAsk(es.enumerated().map { "\($0.offset + 1). [\(kindName($0.element.kind))] \($0.element.text)" }.joined(separator: "\n")),
                  let a = raw.firstIndex(of: "{"), let b = raw.lastIndex(of: "}"),
                  let r = try? JSONDecoder().decode(SameOnly.self, from: Data(raw[a...b].utf8)) else { continue }
            for g in r.same {
                let group = Array(Set(g.filter { $0 >= 1 && $0 <= es.count })).sorted().map { es[$0 - 1] }
                guard group.count >= 2, let keep = keepWithin(group) else { continue }
                let rest = group.filter { $0.id != keep.id }.map(\.id)
                if Ledger.merge(keep: keep.id, ids: rest, text: nil, by: "meeting:\(id)", in: dir, now: now) { within += rest.count }
            }
        }
        if within > 0 {
            Log.line("toplantı sonrası defter: \(id) kendi içinde \(within) tekrar birleşti")
            all = Ledger.loadAll(in: dir)
            fresh = all.filter { $0.meeting_id == id && root($0) }
        }
        let rej = rejected(in: dir)
        var auto: [Proposal] = [], maybe: [Proposal] = []
        for org in Set(fresh.map(\.org)) {
            let new = fresh.filter { $0.org == org }
            let old = Array(all.filter { $0.org == org && $0.meeting_id != id && root($0) }.sorted { $0.at > $1.at }.prefix(200))
            guard !old.isEmpty else { continue }
            let (yN, oN) = Team.personal ? ("Y", "Ö") : ("N", "E")
            let input = new.enumerated().map { "\(yN)\($0.offset + 1). [\(kindName($0.element.kind))] \($0.element.text)" }
                + old.enumerated().map { "\(oN)\($0.offset + 1). [\(kindName($0.element.kind))] (\($0.element.at.prefix(10)), \($0.element.title)) \($0.element.text)" }
            guard let raw = ask(input.joined(separator: "\n")), let a = raw.firstIndex(of: "{"), let b = raw.lastIndex(of: "}"),
                  let r = try? JSONDecoder().decode(Links.self, from: Data(raw[a...b].utf8)) else {
                Log.line("toplantı sonrası defter eşleştirme: \(id) \(org) yanıtı okunamadı"); continue
            }
            for l in r.links {
                guard l.new >= 1, l.new <= new.count, l.old >= 1, l.old <= old.count else { continue }   // the model's numbers only
                let n = new[l.new - 1], o = old[l.old - 1]
                guard !rej.contains([o.id, n.id].sorted().joined(separator: "|")) else { continue }
                let p = Proposal(keep: o.id, ids: [n.id], why: l.why, topic: nil)
                if l.sure == true, n.kind == o.kind, Ledger.merge(keep: o.id, ids: [n.id], text: nil, by: "meeting:\(id)", in: dir, now: now) { auto.append(p) }
                else if !maybe.contains(p) { maybe.append(p) }
            }
        }
        guard !auto.isEmpty || !maybe.isEmpty else { return }
        let url = dir.appendingPathComponent(fileName)
        var d = load(url) ?? Doc(at: "", machine: Machine.short, batch: "", auto: [], maybe: [], hide: [])
        d.maybe += maybe.filter { !d.maybe.contains($0) }
        save(d, in: dir)
        Log.line("toplantı sonrası defter eşleştirme: \(id) → \(auto.count) eski konuya eklendi, \(maybe.count) öneri")
    }

    /// Every Mac's open proposals together (the weekly review and every meeting's), still valid, and
    /// joined: proposals sharing an entry are one topic (a review can give far more pairs than topics),
    /// so each connected group is one checkbox under its oldest entry.
    static func allPending(in dir: URL = MeetingExport.dir) -> (maybe: [Proposal], hide: [Hide]) {
        var pairs: [Proposal] = [], hide: [Hide] = [], seenHide = Set<String>()
        for d in files(dir).compactMap(load) {
            let p = pending(d, in: dir)
            pairs += p.maybe
            for h in p.hide where seenHide.insert(h.id).inserted { hide.append(h) }
        }
        return (join(pairs, entries: Ledger.loadAll(in: dir)), hide)
    }

    /// Union of proposals that share an id; keep = the oldest of each group, why/topic from its parts.
    static func join(_ ps: [Proposal], entries: [Ledger.Entry]) -> [Proposal] {
        var parent: [String: String] = [:]
        func find(_ x: String) -> String { var x = x; while let p = parent[x], p != x { parent[x] = parent[p] ?? p; x = p }; return x }
        func union(_ a: String, _ b: String) { let (ra, rb) = (find(a), find(b)); if ra != rb { parent[ra] = rb } }
        for p in ps { parent[p.keep] = parent[p.keep] ?? p.keep; for i in p.ids { parent[i] = parent[i] ?? i; union(p.keep, i) } }
        let at = Dictionary(entries.map { ($0.id, $0.at) }, uniquingKeysWith: { a, _ in a })
        var groups: [String: [Proposal]] = [:]
        for p in ps { groups[find(p.keep), default: []].append(p) }
        return groups.values.map { g in
            let ids = Array(Set(g.flatMap { [$0.keep] + $0.ids })).sorted { (at[$0] ?? "", $0) < (at[$1] ?? "", $1) }
            let whys = g.compactMap(\.why).filter { $0 != "türleri farklı" && $0 != "different kinds" }
            return Proposal(keep: ids[0], ids: Array(ids.dropFirst()), why: whys.first ?? g.first?.why,
                            topic: g.compactMap(\.topic).first)
        }.sorted { ($0.topic ?? "~", at[$0.keep] ?? "") < ($1.topic ?? "~", at[$1.keep] ?? "") }
    }

    // MARK: decisions (Mac UI and tablet: ledger-review-apply)

    struct Apply: Decodable {
        struct Pair: Decodable { var keep: String; var ids: [String] }
        var merge: [Pair]?; var hide: [String]?; var reject: [Pair]?; var at: Double?
    }

    /// Checked merges fold under their keep (no rewrite), checked stale ones are dismissed, rejected pairs
    /// are remembered in this Mac's review file. Returns how many entries changed.
    @discardableResult
    static func apply(_ a: Apply, in dir: URL = MeetingExport.dir, now: Date = Date()) -> Int {
        var n = 0
        for m in a.merge ?? [] where Ledger.merge(keep: m.keep, ids: m.ids, text: nil, in: dir, now: now) { n += m.ids.count }
        for id in a.hide ?? [] where Ledger.setStatus(id: id, status: "dismissed", in: dir, now: now) { n += 1 }
        if let rj = a.reject, !rj.isEmpty {
            let url = dir.appendingPathComponent(fileName)
            // No review on this Mac yet: a file holding only rejections must never count as the newest review.
            var d = load(url) ?? Doc(at: "", machine: Machine.short, batch: "", auto: [], maybe: [], hide: [])
            for p in rj { for id in p.ids { d.rejected.append([p.keep, id].sorted()) } }
            save(d, in: dir)
            n += rj.count
        }
        return n
    }

    /// Weekly, on the Mac that owns it: Monday from 07:00, unless this Mac reviewed in the last 6 days.
    static func due(now: Date = Date(), dir: URL = MeetingExport.dir) -> Bool {
        let owner = UserDefaults.standard.object(forKey: "ledgerReviewWeekly") as? Bool ?? (!Team.personal || Machine.short == "air")   // team: every colleague's own Mac
        let c = Calendar.current.dateComponents([.weekday, .hour], from: now)
        guard owner, c.weekday == 2, (c.hour ?? 0) >= 7 else { return false }
        guard let last = load(dir.appendingPathComponent(fileName)).flatMap({ ISO8601DateFormatter().date(from: $0.at) }) else { return true }
        return now.timeIntervalSince(last) > 6 * 86400
    }
}
