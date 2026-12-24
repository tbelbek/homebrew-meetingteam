import Foundation

/// After the summary, two cheap extras on the recording Mac's export:
/// the summary's English copy (Haiku) and a tidy of the cards (unimportant
/// ones hidden, same-topic ones merged). Each step marks the export so a rerun doesn't repeat it;
/// nothing is deleted (hidden/merged_into flags), so the tablet and the other Mac just filter.
enum PostMeeting {
    static func run(_ url: URL) {
        translate(url)
        tidyCards(url)
    }

    // MARK: translation

    /// The summary → summary_en (English; a no-op copy when already English), Haiku in the background (not a free
    /// translation endpoint: those rate-limit and send meeting notes to a third party).
    static func translate(_ url: URL) {
        guard Team.personal else { return }               // team: the summary stays in the meeting's language
        guard var d = MeetingExport.read(url), mine(d), let s = d.summary, !s.isEmpty, !translated(d.summary_en, of: s) else { return }
        let prompt = "Translate the meeting summary on stdin into English; if it is already English, output it unchanged. Keep the markdown exactly (headings, bold, bullets). Output only the result."
        // Haiku can refuse a long summary, and the refusal must not be saved as the translation: Sonnet retries.
        guard let en = ["haiku", "sonnet"].lazy.compactMap({ Summary.ask(s, prompt: prompt, model: $0, minLength: 20) })
                .first(where: { translated($0, of: s) }) else { Log.line("çeviri olmadı: \(d.id)"); return }
        // Re-read: a 👍 or a rename may have landed during the call; write only our field.
        guard var fresh = MeetingExport.read(url), fresh.summary == s else { return }
        fresh.summary_en = en
        d = fresh
        save(&d, url)
        Log.line("çeviri: \(d.id) özet EN")
    }

    /// A real translation is about as long as the source; a refusal or a cut-off answer is not.
    static func translated(_ en: String?, of tr: String) -> Bool {
        guard let en, en.count >= tr.count * 2 / 5 else { return false }
        return !["I can't", "I can’t", "I cannot", "I'm sorry", "I’m sorry", "Sorry"].contains { en.hasPrefix($0) }   // short summaries: a refusal can be 40 %
    }

    // MARK: cards

    /// One Sonnet call over the visible cards: which are noise, which say the same thing.
    /// Protected: 👍 cards and researched ones are never hidden (a merge keeps them as the target).
    static func tidyCards(_ url: URL) {
        guard var d = MeetingExport.read(url), mine(d), d.cards_tidied == nil else { return }
        let cards = d.items.filter { $0.kind == "card" && $0.hidden == nil && $0.merged_into == nil && $0.id != nil }
        guard cards.count >= 2 else { d.cards_tidied = true; save(&d, url); return }
        let list = cards.map { c in
            "\(c.id!) | \(c.type ?? "") | \(c.title ?? "") | \((c.body ?? "").prefix(300))"
                + (c.feedback == "up" ? " | 👍" : "") + (c.research != nil ? " | researched" : "")
        }.joined(separator: "\n")
        guard let raw = Summary.ask("ÖZET:\n\(d.summary ?? "")\n\nKARTLAR:\n\(list)", prompt: tidyPrompt, model: "sonnet", minLength: 2) else {
            Log.line("kart düzeni olmadı: \(d.id)"); return
        }
        guard let plan = parse(raw) else { Log.line("kart düzeni okunamadı: \(d.id)"); return }
        // Re-read after the call (a 👍/research meanwhile must protect its card, a rename must stay).
        guard let fresh = MeetingExport.read(url) else { return }
        d = fresh
        let live = d.items.filter { $0.kind == "card" && $0.id != nil }
        let protected = Set(live.filter { $0.feedback == "up" || $0.research != nil }.compactMap(\.id))
        let ids = Set(cards.compactMap(\.id))
        var hidden = 0, merged = 0
        for g in plan.merge {
            guard ids.contains(g.keep) else { continue }
            let others = g.into.filter { ids.contains($0) && $0 != g.keep && !protected.contains($0) }
            guard !others.isEmpty, let k = d.items.firstIndex(where: { $0.id == g.keep }) else { continue }
            if d.items[k].research == nil {
                if let t = g.title, !t.isEmpty { d.items[k].title = t }
                if let b = g.body, !b.isEmpty { d.items[k].body = b }
            }
            for o in others { if let i = d.items.firstIndex(where: { $0.id == o }) { d.items[i].merged_into = g.keep; merged += 1 } }
        }
        for id in plan.drop where ids.contains(id) && !protected.contains(id) {
            if let i = d.items.firstIndex(where: { $0.id == id }), d.items[i].merged_into == nil { d.items[i].hidden = "önemsiz"; hidden += 1 }
        }
        d.cards_tidied = true
        save(&d, url)
        Log.line("kart düzeni: \(d.id) → \(hidden) gizlendi, \(merged) birleşti (\(cards.count) karttan)")
    }

    static let tidyPrompt = """
    Below are a meeting summary and the cards produced during the meeting (each line: id | type | title | body | flag). \
    Two jobs: (1) unimportant cards: cards that carry nothing to research, do, or remember, or that repeat what the summary \
    already says → drop. Never drop ones flagged 👍 or "researched". \
    (2) cards that say the same thing → merge: pick one as keep (the flagged one if any), the others into; write a short combined \
    title and a 1-3 sentence body (English). If unsure, leave them alone. Return only JSON, no other text: \
    {"drop":["id"],"merge":[{"keep":"id","into":["id"],"title":"…","body":"…"}]}
    """

    struct Plan: Decodable {
        struct Group: Decodable { let keep: String; let into: [String]; let title: String?; let body: String? }
        let drop: [String]
        let merge: [Group]
    }
    static func parse(_ raw: String) -> Plan? {
        guard let a = raw.firstIndex(of: "{"), let b = raw.lastIndex(of: "}"), a < b else { return nil }
        return try? JSONDecoder().decode(Plan.self, from: Data(raw[a...b].utf8))
    }

    /// Last step (after the name from the summary): the export stops changing.
    static func markDone(_ url: URL, dir: URL? = nil) {
        if let dir, ["summary-pending", "cards-pending"].contains(where: { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) }) { return }
        guard var d = MeetingExport.read(url), mine(d), d.post_done != true else { return }
        d.post_done = true
        save(&d, url)
    }

    // MARK: helpers

    /// Only the Mac that recorded it edits an export (the other Mac's copy comes by git).
    private static func mine(_ d: MeetingExport.Doc) -> Bool { d.recorded_on == nil || d.recorded_on == Machine.short }

    private static func save(_ d: inout MeetingExport.Doc, _ url: URL) {
        d.updated_at = Control.iso(Date())
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try? enc.encode(d).write(to: url, options: .atomic)
    }
}
