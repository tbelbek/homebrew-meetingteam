import AVFoundation
import Foundation

/// The tablet records a meeting on its own; the hub drops its AAC pieces into
/// `inbox/<id>/<seq>-<t0ms>.m4a` + `meta.json` and leaves `import <id>`.
/// This Mac turns it into a normal
/// "In person" meeting: room.wav → chunks → language → final pass (transcript, summary, ledger) → cards.
enum TabletImport {
    struct Meta: Decodable {
        let title: String?
        let language: String?
        let started_at: Stamp
        let ended_at: Stamp?
        let pieces: Int?
        let live: Bool?          // the hub's start: still recording, not ready to import
    }
    /// ISO 8601 or epoch ms, whichever the tablet sends.
    struct Stamp: Decodable {
        let date: Date
        init(from d: Decoder) throws {
            let c = try d.singleValueContainer()
            if let ms = try? c.decode(Double.self) { date = Date(timeIntervalSince1970: ms > 1e11 ? ms / 1000 : ms); return }
            let s = try c.decode(String.self)
            let f = ISO8601DateFormatter()
            if let x = f.date(from: s) { date = x; return }
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            guard let x = f.date(from: s) else { throw DecodingError.dataCorruptedError(in: c, debugDescription: "tarih: \(s)") }
            date = x
        }
    }

    static var inbox: URL { MeetingStore.root.deletingLastPathComponent().appendingPathComponent("inbox", isDirectory: true) }
    static let queue = DispatchQueue(label: "meetingd.import")
    private static var inFlight = Set<String>()          // guarded by queue

    /// Path traversal guard: only the contract's id shape reaches the file system.
    static func valid(_ id: String) -> Bool {
        id.range(of: #"^\d{4}-\d{2}-\d{2}-\d{6}-tablet$"#, options: .regularExpression) != nil
    }

    /// Inbox meetings waiting (a crash or a meeting on this Mac postponed them).
    static func pending() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: inbox.path)) ?? [])
            .filter { id in
                guard valid(id), let d = try? Data(contentsOf: inbox.appendingPathComponent("\(id)/meta.json")),
                      let m = try? JSONDecoder().decode(Meta.self, from: d) else { return false }
                return m.live != true                                  // still recording on the tablet
            }
            .sorted()
    }

    /// Background, one at a time. `done` (main) gets the meeting dir once chunks are saved; the
    /// final pass and cards follow on their own queues.
    static func run(_ id: String, done: @escaping (URL?) -> Void) {
        guard valid(id) else { Log.line("içe aktarma: geçersiz kimlik \(id)"); done(nil); return }
        queue.async {
            guard !inFlight.contains(id) else { return }
            inFlight.insert(id)
            defer { inFlight.remove(id) }
            let dir = prepare(id)
            DispatchQueue.main.async { done(dir) }
        }
    }

    /// Steps 1–5: room.wav, chunks, language, meeting.json, export; inbox → inbox/done.
    private static func prepare(_ id: String) -> URL? {
        let fm = FileManager.default
        let src = inbox.appendingPathComponent(id, isDirectory: true)
        let dir = MeetingStore.root.appendingPathComponent(id, isDirectory: true)
        // A live session (tablet-live) already made the dir: rebuild it from every piece, keeping what
        // the live part produced (lines, the brain's cards, the language). Anything else: done before.
        let prior = (try? Data(contentsOf: dir.appendingPathComponent("meeting.json"))).flatMap { try? JSONDecoder().decode(MeetingMeta.self, from: $0) }
        let wasLive = prior?.tablet_live == true
        if !wasLive, fm.fileExists(atPath: dir.appendingPathComponent("chunks.jsonl").path) {
            Log.line("içe aktarma: \(id) zaten var"); moveDone(src, id); return nil
        }
        guard let data = try? Data(contentsOf: src.appendingPathComponent("meta.json")),
              let meta = try? JSONDecoder().decode(Meta.self, from: data) else {
            Log.line("içe aktarma: \(id) meta.json okunamadı"); return nil
        }
        let pieces = Self.pieces(in: src)
        if let n = meta.pieces, pieces.count < n { Log.line("içe aktarma: \(id) \(pieces.count)/\(n) parça (eksikler sessizlik)") }
        guard !pieces.isEmpty else { Log.line("içe aktarma: \(id) parça yok"); return nil }

        // Each piece at its own t0 (never by summed lengths: AAC priming drifts); a later piece
        // overwrites an overlap; a gap stays silent.
        var audio: [Float] = []
        var bad = 0
        for p in pieces {
            guard let s = decode(p.url) else { bad += 1; continue }
            let at = p.t0 * 16
            if audio.count < at + s.count { audio += [Float](repeating: 0, count: at + s.count - audio.count) }
            audio.replaceSubrange(at ..< at + s.count, with: s)
        }
        if bad > 0 { Log.line("içe aktarma: \(id) \(bad) parça açılamadı, atlandı") }
        guard !audio.isEmpty else { Log.line("içe aktarma: \(id) ses yok"); return nil }

        do { try fm.createDirectory(at: dir, withIntermediateDirectories: true) } catch {
            Log.line("içe aktarma: klasör açılamadı \(error.localizedDescription)"); return nil
        }
        let start = meta.started_at.date
        guard abs(start.timeIntervalSinceNow) < 400 * 86400 else { Log.line("içe aktarma: \(id) başlangıç zamanı geçersiz"); moveDone(src, id); return nil }
        let end = meta.ended_at?.date ?? start.addingTimeInterval(Double(audio.count) / 16000)
        let title = (meta.title?.isEmpty == false ? meta.title! : "Yüz yüze toplantı (tablet)")
        // The tablet's pick, else what the live session settled on (a detected lock stays detected).
        let picked = !Team.personal ? nil : meta.language.flatMap { ["tr", "en"].contains($0) ? $0 : nil }
        // "recording" until the chunks exist: the catch-up pass must not finalize a half-built dir.
        var m = prior ?? MeetingMeta(id: id, started_at: Int64(start.timeIntervalSince1970 * 1000), app: "In person", status: "recording")
        m.status = "recording"
        m.window_title = title
        m.detected_by = ["tablet"]
        m.source = "tablet"
        if let o = UserDefaults.standard.string(forKey: "exportDir"), !o.isEmpty { m.export_dir = o }   // a test import stays a test
        MeetingStore.write(m, to: dir)

        guard let w = try? WavWriter(url: dir.appendingPathComponent("room.wav")) else { return nil }
        w.write(audio); w.close()
        let n = FinalTranscript.rechunk(dir: dir)
        Log.line("içe aktarma: \(id) \(pieces.count - bad) parça, \(Int(Double(audio.count) / 16000)) sn, \(n) konuşma parçası")
        realtimeCache(src: src, dir: dir)

        m.ended_at = Int64(end.timeIntervalSince1970 * 1000)
        m.mic_seconds = Double(audio.count) / 16000
        if let p = picked { m.language = p; m.language_manual = true }
        else if wasLive, prior?.language != nil { /* keep the live session's language and its manual flag */ }
        else if !Team.personal { m.language = Team.language; m.language_manual = true }
        else { m.language = vote(dir); m.language_manual = m.language == nil ? nil : false }
        m.status = "done"
        m.tablet_live = false
        MeetingStore.write(m, to: dir)
        let liveFile = dir.appendingPathComponent("live.jsonl")
        if !fm.fileExists(atPath: liveFile.path) { fm.createFile(atPath: liveFile.path, contents: nil) }   // last: catch-up keys on it
        let exportURL = MeetingExport.dir.appendingPathComponent("\(id).json")
        if var doc = MeetingExport.read(exportURL) {
            // The live export (with the brain's cards) stays; it is only finished here.
            doc.status = "done"
            doc.ended_at = ISO8601DateFormatter().string(from: end)
            doc.updated_at = Control.iso(Date())
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try? enc.encode(doc).write(to: exportURL, options: .atomic)
            if !doc.items.contains(where: { $0.kind == "card" }) { fm.createFile(atPath: dir.appendingPathComponent("cards-pending").path, contents: nil) }
        } else {
            fm.createFile(atPath: dir.appendingPathComponent("cards-pending").path, contents: nil)
            DispatchQueue.main.sync {
                let x = MeetingExport(id: id, title: title, app: "In person", event: nil, start: start)
                x.setSource("tablet")
                x.finish(endedAt: end)
            }
        }
        moveDone(src, id)
        return dir
    }

    /// Language for an "auto" recording: the first ~12 speech chunks in auto, voted like the live path.
    private static func vote(_ dir: URL) -> String? {
        let recs = ((try? String(contentsOf: dir.appendingPathComponent("chunks.jsonl"), encoding: .utf8)) ?? "")
            .split(separator: "\n").compactMap { try? JSONDecoder().decode(ChunkRecord.self, from: Data($0.utf8)) }
        var votes: [String: Int] = [:]
        for r in recs.prefix(12) {
            guard let t = LiveTranscriber.transcribe(dir.appendingPathComponent(r.file), lang: "auto", timeout: 60, mode: .live),
                  !LiveTranscriber.suspect(t), EchoFilter.words(t).count >= 4, let l = FinalTranscript.language(of: t) else { continue }
            votes[l, default: 0] += 1
            if let d = LiveTranscriber.decide(votes, prior: nil) { Log.line("içe aktarma: dil \(d) (oylar \(votes))"); return d }
        }
        Log.line("içe aktarma: dil belirsiz (oylar \(votes)), parça başına")
        return nil
    }

    /// `<seq>-<t0>.m4a` only (the hub writes `.<seq>.<hex>.tmp` and renames), by seq.
    static func pieces(in src: URL) -> [(seq: Int, t0: Int, url: URL)] {
        ((try? FileManager.default.contentsOfDirectory(atPath: src.path)) ?? []).compactMap { name -> (seq: Int, t0: Int, url: URL)? in
            guard !name.hasPrefix("."), name.hasSuffix(".m4a") else { return nil }
            let p = name.dropLast(4).split(separator: "-")
            guard p.count == 2, let s = Int(p[0]), let t = Int(p[1]), t >= 0, t <= 43_200_000 else { return nil }   // ≤ 12 h
            return (s, t, src.appendingPathComponent(name))
        }.sorted { $0.seq < $1.seq }
    }

    static func decode(_ url: URL) -> [Float]? {
        guard let f = try? AVAudioFile(forReading: url), f.length > 0,
              let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)),
              (try? f.read(into: b)) != nil else { return nil }       // a crashed piece has no moov atom
        let s = Resampler().convert(b)
        return s.isEmpty ? nil : s
    }

    /// The tablet's own ElevenLabs live text (inbox/<id>/rt.jsonl) → rt-tablet.jsonl, and → scribe.json (the
    /// final pass reuses it, no second payment) when it covers ≥ 85 % of the speech. A cache already there
    /// (this Mac streamed the whole meeting) stays. Segments without a speaker (the last 15–35 s) get "?".
    static func realtimeCache(src: URL, dir: URL) {
        let fm = FileManager.default, rt = src.appendingPathComponent("rt.jsonl")
        guard fm.fileExists(atPath: rt.path) else { return }
        try? fm.removeItem(at: dir.appendingPathComponent("rt-tablet.jsonl"))
        try? fm.copyItem(at: rt, to: dir.appendingPathComponent("rt-tablet.jsonl"))
        let cache = Scribe.cacheURL(dir, "room")
        guard !fm.fileExists(atPath: cache.path) else { return }
        let segs = Realtime.read(rt).sorted { $0.t0_ms < $1.t0_ms }
        let voiced = ((try? String(contentsOf: dir.appendingPathComponent("chunks.jsonl"), encoding: .utf8)) ?? "")
            .split(separator: "\n").compactMap { try? JSONDecoder().decode(ChunkRecord.self, from: Data($0.utf8)) }
            .filter { $0.channel == "room" }.map { ($0.t0_ms, $0.t1_ms) }
        let cov = coverage(voiced, segs.map { ($0.t0_ms, $0.t1_ms) })
        guard cov >= 0.85 else {
            Log.line(String(format: "tablet canlı metni konuşmanın %%%.0f'ini kapsıyor, son geçiş ayrıca çalışacak", cov * 100)); return
        }
        var words: [Scribe.Word] = []
        for s in segs {
            if !words.isEmpty { words.append(Scribe.Word(text: " ", start: nil, end: nil, type: "spacing", speaker_id: nil)) }
            words.append(Scribe.Word(text: s.text, start: Double(s.t0_ms) / 1000, end: Double(s.t1_ms) / 1000, type: "word", speaker_id: s.speaker ?? "?"))
        }
        if let d = try? JSONEncoder().encode(Scribe.Response(language_code: segs.first?.lang, words: words)) {
            try? d.write(to: cache, options: .atomic)
            Log.line(String(format: "tablet canlı metni son transkript olacak (%d satır, konuşmanın %%%.0f'i)", segs.count, cov * 100))
        }
    }

    /// Share of the voiced ms (chunks) overlapped by segments.
    static func coverage(_ voiced: [(Int, Int)], _ segs: [(Int, Int)]) -> Double {
        let total = voiced.reduce(0) { $0 + max(0, $1.1 - $1.0) }
        guard total > 0 else { return 0 }
        var hit = 0
        for (a, b) in voiced {
            var covered: [(Int, Int)] = []
            for (c, d) in segs where c < b && d > a { covered.append((max(a, c - 1500), min(b, d + 1500))) }   // ±1.5 s: chunk edges vs word times
            covered.sort { $0.0 < $1.0 }
            var end = a
            for (c, d) in covered { if d > end { hit += d - max(c, end); end = d } }
        }
        return Double(hit) / Double(total)
    }

    /// The tablet's raw audio in inbox/done is kept 30 days, then deleted.
    static func pruneDone(days: Double = 30) {
        let fm = FileManager.default, done = inbox.appendingPathComponent("done", isDirectory: true)
        for d in (try? fm.contentsOfDirectory(at: done, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] where valid(d.lastPathComponent) {
            guard let m = try? d.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  Date().timeIntervalSince(m) > days * 86400 else { continue }
            try? fm.removeItem(at: d)
            Log.line("tablet sesi silindi (\(Int(days)) gün): \(d.lastPathComponent)")
        }
    }

    private static func moveDone(_ src: URL, _ id: String) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: src.path) else { return }    // a second queued run: done/<id> is the archive, keep it
        let done = inbox.appendingPathComponent("done", isDirectory: true)
        try? fm.createDirectory(at: done, withIntermediateDirectories: true)
        let to = done.appendingPathComponent(id)
        try? fm.removeItem(at: to)
        try? fm.moveItem(at: src, to: to)
    }

    // MARK: cards after the fact

    /// The live helper wasn't there: cards from the final transcript, one Claude call (no tools).
    static func makeCards(dir: URL, exportDir: URL = MeetingExport.dir) {
        let marker = dir.appendingPathComponent("cards-pending")
        guard FileManager.default.fileExists(atPath: marker.path) else { return }
        let id = dir.lastPathComponent
        let url = exportDir.appendingPathComponent("\(id).json")
        guard var doc = MeetingExport.read(url) else { return }
        let lines = doc.items.filter { $0.kind != "card" && $0.kind != "screen" }
            .compactMap { i in i.text.map { "[\(i.t_ms)] \($0)" } }
        guard !lines.isEmpty else { try? FileManager.default.removeItem(at: marker); return }
        guard let raw = Summary.ask(lines.joined(separator: "\n"), prompt: cardPrompt, model: "sonnet") else {
            Log.line("kartlar: \(id) üretilemedi, sonra yeniden"); return
        }
        let cards = parseCards(raw, id: id, start: ISO8601DateFormatter().date(from: doc.started_at) ?? Date())
        guard let fresh = MeetingExport.read(url) else { return }    // re-read: a rename during the call stays
        doc = fresh
        doc.items = (doc.items.filter { $0.kind != "card" } + cards).sorted { $0.t_ms < $1.t_ms }
        doc.updated_at = Control.iso(Date())
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try? enc.encode(doc).write(to: url, options: .atomic)
        try? FileManager.default.removeItem(at: marker)
        Log.line("kartlar: \(id) → \(cards.count) kart")
        PostMeeting.tidyCards(url)
        PostMeeting.markDone(url, dir: dir)
    }

    static let cardPrompt = """
    Bir toplantının transkripti aşağıda; her satır "[t_ms] metin". Toplantıda canlı bir yardımcı olsaydı \
    kullanıcıya vereceği kartları şimdi üret: yalnız gerçekten işe yarayanlar, en çok 12. Türler: \
    çelişki (iki somut olgu birbirini tutmuyor; aşağıdaki kurala bak), risk, önemli (karar/sayı/tarih), işaret (dikkat edilecek kişi/konu), \
    aksiyon (kullanıcıya düşen iş), derin (sonra araştırılmaya değer). Kart dili Türkçe, kısa başlık, 1-3 cümle gövde. \
    t_ms ilgili satırın t_ms değeri olsun.
    \(Brain.claimRules)
    Yalnız JSON dizi döndür, başka metin yok: \
    [{"type":"risk","title":"…","body":"…","t_ms":12345}]
    """

    static func parseCards(_ raw: String, id: String, start: Date) -> [MeetingExport.Item] {
        struct C: Decodable { let type: String; let title: String; let body: String; let t_ms: Int? }
        guard let a = raw.firstIndex(of: "["), let b = raw.lastIndex(of: "]"), a < b,
              let cs = try? JSONDecoder().decode([C].self, from: Data(raw[a...b].utf8)) else { return [] }
        let types: Set = ["çelişki", "risk", "önemli", "işaret", "aksiyon", "derin"]
        let clock = DateFormatter(); clock.dateFormat = "HH:mm:ss"
        return cs.enumerated().filter { types.contains($0.element.type) }.prefix(12).map { n, c in
            let t = max(0, c.t_ms ?? 0)
            var i = MeetingExport.Item(kind: "card", t_ms: t, time: clock.string(from: start.addingTimeInterval(Double(t) / 1000)))
            i.type = c.type; i.title = c.title; i.body = c.body; i.id = "\(id)-k\(n)"
            return i
        }
    }
}
