import Foundation

/// A short, speakable handle for a meeting (paste or say it in a chat / AI voice session,
/// e.g. "T0115-1000"). Derived from the id (`yyyy-MM-dd-HHmmss-app`), no new state:
/// T + MMDD + "-" + HHMM. Not unique on its own (a tablet and a Mac recording the same room, other years):
/// `resolve` lists every match, newest first, and never picks one silently.
enum MeetingRef {
    static func ref(_ id: String) -> String? {
        let p = id.split(separator: "-")
        guard p.count >= 4, p[1].count == 2, p[2].count == 2, p[3].count >= 4, p[3].allSatisfy(\.isNumber) else { return nil }
        return "T\(p[1])\(p[2])-\(p[3].prefix(4))"
    }

    /// "T0115-1000", "t 0115 1000" after speech-to-text digits, or a full id → meeting ids.
    static func resolve(_ input: String, dirs: [URL] = [MeetingExport.vaultDir, MeetingStore.root]) -> [String] {
        let s = input.trimmingCharacters(in: .whitespaces)
        var ids = Set<String>()
        for d in dirs {
            for n in (try? FileManager.default.contentsOfDirectory(atPath: d.path)) ?? [] where n.hasPrefix("20") {
                let id = n.hasSuffix(".json") || n.hasSuffix(".md") ? String(n[..<n.lastIndex(of: ".")!]) : n
                guard !id.contains(".") else { continue }   // conflict copies etc.
                if id == s { ids.insert(id); continue }
                let digits = s.filter(\.isNumber)
                if digits.count == 8, ref(id).map({ $0.filter(\.isNumber) == digits }) == true { ids.insert(id) }
            }
        }
        return ids.sorted(by: >)
    }

    /// What an AI session needs from a ref: where everything is, the Defter entries by kind, the cards.
    static func digest(_ input: String) -> String {
        let ids = resolve(input)
        guard !ids.isEmpty else { return "\(input): toplantı bulunamadı (T + AAGG-SSDD, örn. T0115-1000, ya da tam id)" }
        let vault = MeetingExport.vaultDir, ledger = Ledger.loadAll(in: vault)
        var out: [String] = []
        if ids.count > 1 { out.append("\(ids.count) toplantı bu kısaltmaya uyuyor (en yenisi önce); doğrusunu tam id ile seç.\n") }
        for id in ids {
            let json = vault.appendingPathComponent("\(id).json"), md = vault.appendingPathComponent("\(id).md")
            let doc = MeetingExport.read(json)
            out.append("## \(ref(id) ?? id) · \(doc?.title ?? "?") · \(id)")
            if let d = doc { out.append("tarih: \(d.started_at)  uygulama: \(d.app)  kaydeden Mac: \(d.recorded_on ?? "bilinmiyor")") }
            out.append("transkript + özet: \(md.path)" + (FileManager.default.fileExists(atPath: md.path) ? "" : " (yok)"))
            out.append("veri (özet, summary_en, kartlar): \(json.path)" + (doc == nil ? " (yok)" : ""))
            let local = MeetingStore.root.appendingPathComponent(id)
            out.append(FileManager.default.fileExists(atPath: local.path) ? "ses/ekran (bu Mac): \(local.path)" : "ses/ekran: bu Mac'te değil (kaydeden Mac'te)")
            let es = ledger.filter { $0.meeting_id == id && !$0.folded }
            out.append("defter (\(es.count) madde; vault ledger-*.jsonl, meeting_id=\(id)):")
            for kind in ["taahhüt", "açık-soru", "karar", "risk", "sayı"] {
                for e in es where e.kind == kind {
                    out.append("  [\(kind)\(e.status == "open" ? "" : " · \(e.status)")] \(e.text)" + (e.owner.map { " — \($0)" } ?? "") + (e.due.map { " (son: \($0))" } ?? ""))
                }
            }
            let cards = doc?.items.filter { $0.kind == "card" && $0.hidden == nil && $0.merged_into == nil } ?? []
            if !cards.isEmpty {
                out.append("kartlar (\(cards.count)):")
                for c in cards { out.append("  [\(c.type ?? "kart")] \(c.title ?? "")" + ((c.body ?? "").isEmpty ? "" : " — \(c.body!)")) }
            }
            out.append("")
        }
        return out.joined(separator: "\n")
    }
}
