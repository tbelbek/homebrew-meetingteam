import Foundation

/// Who spoke when, after the meeting. The
/// bundled `meetingd-diarize` helper (FluidAudio: pyannote segmentation + WeSpeaker, CoreML, local)
/// runs as a subprocess: a crash or its ~0.9 GB stays out of meetingd.
/// Room recordings (in person, tablet) are diarized whole; in calls only system.wav (mic is "You"),
/// and never a 1:1 call (the other side's real name beats "Speaker 1/2").
enum Diarize {
    struct Segment: Codable { let t0_ms: Int; let t1_ms: Int; let speaker: String }
    struct Result: Codable { let segments: [Segment]; let speakers: [String: [Double]] }
    /// What a meeting dir keeps (segments + display labels; never embeddings — the dir may sync).
    struct Cache: Codable { let source: String; let turns: [Segment]; let labels: [String: String] }

    static var root: URL { MeetingStore.root.deletingLastPathComponent() }
    static var modelsDir: URL { root.appendingPathComponent("models", isDirectory: true) }

    /// The helper next to meetingd in the .app (dev builds: the diarize package's build dir).
    static var helper: URL? {
        let fm = FileManager.default
        if let b = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("meetingd-diarize"),
           fm.isExecutableFile(atPath: b.path) { return b }
        #if DEBUG      // never in a shipped build: it would carry (and run from) the build machine's path
        let dev = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("diarize/.build/release/meetingd-diarize")
        return fm.isExecutableFile(atPath: dev.path) ? dev : nil
        #else
        return nil
        #endif
    }

    /// Blocking, background QoS, ≤ 15 min. nil on any failure (logged): the transcript then has no speakers.
    static func run(_ wav: URL, timeout: TimeInterval = 900) -> Result? {
        guard let data = helper([wav.path, modelsDir.path], timeout: timeout) else { return nil }
        guard let r = try? JSONDecoder().decode(Result.self, from: data) else { Log.line("konuşmacı ayırma: çıktı okunamadı"); return nil }
        return r
    }

    /// One unit-length voice print per span (helper --embed; ~4 s for 700 spans). Under ~1.5 s a print is
    /// noise, so callers pass turns of ≥ 3 s.
    static func embed(_ wav: URL, _ spans: [Segment]) -> [[Double]]? {
        guard !spans.isEmpty else { return [] }
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("meetingd-spans-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: f) }
        guard let d = try? JSONSerialization.data(withJSONObject: spans.map { [Double($0.t0_ms) / 1000, Double($0.t1_ms) / 1000] }),
              (try? d.write(to: f)) != nil,
              let out = helper(["--embed", wav.path, modelsDir.path, f.path], timeout: 300),
              let v = try? JSONDecoder().decode([[Double]].self, from: out), v.count == spans.count else { return nil }
        return v.map(Voices.normalize)
    }

    private static func helper(_ args: [String], timeout: TimeInterval) -> Data? {
        guard let h = helper else { Log.line("konuşmacı ayırma: yardımcı yok"); return nil }
        try? FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = h
        p.arguments = args
        p.qualityOfService = .background                 // a back-to-back meeting's live STT comes first
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err
        do { try p.run() } catch { Log.line("konuşmacı ayırma başlatılamadı: \(error.localizedDescription)"); return nil }
        var data = Data()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { data = out.fileHandleForReading.readDataToEndOfFile(); done.signal() }
        switch FinalTranscript.wait(done, timeout: timeout) {
        case .done: break
        case .deleted: p.terminate(); return nil
        case .timedOut: p.terminate(); Log.line("konuşmacı ayırma: süre doldu"); return nil
        }
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            let msg = String(decoding: err.fileHandleForReading.availableData, as: UTF8.self).prefix(200)
            Log.line("konuşmacı ayırma olmadı (\(p.terminationStatus)): \(msg)"); return nil
        }
        return data
    }

    /// Turns long enough for a trustworthy voice print.
    static func long(_ turns: [Segment]) -> [Int] { turns.indices.filter { turns[$0].t1_ms - turns[$0].t0_ms >= 3000 } }

    /// Unit mean of each speaker's long-turn prints, weighted by length; with the seconds behind it.
    static func centroids(_ turns: [Segment], _ idx: [Int], _ embs: [[Double]]) -> [String: (vec: [Double], secs: Double)] {
        var acc: [String: ([Double], Double)] = [:]
        for (k, i) in idx.enumerated() {
            let t = turns[i], w = Double(t.t1_ms - t.t0_ms) / 1000
            let old = acc[t.speaker] ?? ([Double](repeating: 0, count: embs[k].count), 0)
            acc[t.speaker] = (zip(old.0, embs[k]).map { $0 + $1 * w }, old.1 + w)
        }
        return acc.mapValues { (Voices.normalize($0.0), $0.1) }
    }

    /// The clusterer sometimes files a turn under the wrong voice (a short remark in someone else's
    /// cluster). A long turn moves when another cluster's voice beats its own by ≥ 0.10.
    static func refine(_ turns: [Segment], idx: [Int], embs: [[Double]]) -> [Segment] {
        let c = centroids(turns, idx, embs)
        var out = turns, moved = 0
        for (k, i) in idx.enumerated() {
            guard let own = c[turns[i].speaker] else { continue }
            let mine = cosine(embs[k], own.vec)
            if let best = c.filter({ $0.key != turns[i].speaker }).max(by: { cosine(embs[k], $0.value.vec) < cosine(embs[k], $1.value.vec) }),
               cosine(embs[k], best.value.vec) - mine >= 0.10 {
                out[i] = Segment(t0_ms: turns[i].t0_ms, t1_ms: turns[i].t1_ms, speaker: best.key); moved += 1
            }
        }
        if moved > 0 { Log.line("konuşmacı ayırma: \(moved) sıra sesine göre başka konuşmacıya taşındı") }
        return moved > 0 ? Self.turns(out) : turns
    }

    /// Same-speaker segments closer than 0.5 s become one turn.
    static func turns(_ segs: [Segment]) -> [Segment] {
        var out: [Segment] = []
        for s in segs.sorted(by: { $0.t0_ms < $1.t0_ms }) {
            if let l = out.last, l.speaker == s.speaker, s.t0_ms - l.t1_ms < 500 {
                out[out.count - 1] = Segment(t0_ms: l.t0_ms, t1_ms: max(l.t1_ms, s.t1_ms), speaker: s.speaker)
            } else { out.append(s) }
        }
        return out
    }

    /// Display names: a voice the user named before ("You", "Dana") when it matches clearly, else
    /// "Speaker 1…N" in order of first appearance. Matching is one-to-one, best pairs first.
    static func labels(turns: [Segment], centroids: [String: (vec: [Double], secs: Double)], source: String,
                       library: [String: [Double]]? = nil) -> [String: String] {
        let lib = library ?? Voices.centroids(source: source)
        var out: [String: String] = [:]
        var pairs: [(sp: String, name: String, score: Double)] = []
        for (sp, c) in centroids where c.secs >= 10 {
            let scored = lib.map { ($0.key, cosine(c.vec, $0.value)) }.sorted { $0.1 > $1.1 }
            guard let best = scored.first else { continue }
            let second = scored.dropFirst().first?.1 ?? 0
            Log.line("ses eşleşme: \(sp) → \(best.0) \(String(format: "%.2f", best.1)) (ikinci \(String(format: "%.2f", second)))")
            if best.1 >= 0.60, best.1 - second >= 0.15 { pairs.append((sp, best.0, best.1)) }
        }
        for p in pairs.sorted(by: { $0.score > $1.score }) where out[p.sp] == nil && !out.values.contains(p.name) { out[p.sp] = p.name }
        var n = 0
        for t in turns where out[t.speaker] == nil { n += 1; out[t.speaker] = "Speaker \(n)" }
        return out
    }

    /// Each word goes to the turn holding its midpoint (else the nearest one); consecutive words of one
    /// speaker form a line. Short interjections keep their own speaker (cutting the audio at turns and
    /// folding < 1.5 s pieces gave short replies to the wrong person).
    static func attribute(_ words: [(String, Double, Double)], chunkT0: Int, turns: [Segment]) -> [(speaker: String, t0: Int, t1: Int, text: String)] {
        // 1) each word to the turn at its midpoint (else the nearest turn)
        var who: [String?] = words.map { (_, a, b) in
            let mid = chunkT0 + Int((a + b) * 500)
            return (turns.first { $0.t0_ms <= mid && mid < $0.t1_ms }
                    ?? turns.min { min(abs($0.t0_ms - mid), abs($0.t1_ms - mid)) < min(abs($1.t0_ms - mid), abs($1.t1_ms - mid)) })?.speaker
        }
        // 2) turn edges are ~0.3–1 s off the words: a change
        //    inside a phrase moves to the nearest sentence/comma end or pause within 1.5 s.
        func clean(_ i: Int) -> Bool {          // a boundary before word i is natural
            i <= 0 || i >= words.count || words[i - 1].0.last.map { ".?!,;:…".contains($0) } == true
                || words[i].1 - words[i - 1].2 >= 0.3
        }
        var i = 1
        while i < words.count {
            if who[i] != who[i - 1], let next = who[i], let prev = who[i - 1], !clean(i) {
                let t = words[i].1
                let cands = (max(1, i - 12)...min(words.count - 1, i + 12)).filter { $0 != i && clean($0) && abs(words[$0].1 - t) <= 1.5 }
                if let j = cands.min(by: { abs(words[$0].1 - t) < abs(words[$1].1 - t) }) {
                    if j < i { for k in j..<i { who[k] = next } } else { for k in i..<j { who[k] = prev } }
                    i = max(i, j)
                }
            }
            i += 1
        }
        // 3) consecutive words of one speaker form a line
        var out: [(speaker: String, t0: Int, t1: Int, text: String)] = []
        for (n, (w, a, b)) in words.enumerated() {
            guard let sp = who[n] else { continue }
            let t0 = chunkT0 + Int(a * 1000), t1 = chunkT0 + Int(b * 1000)
            if let l = out.last, l.speaker == sp { out[out.count - 1] = (sp, l.t0, t1, l.text + w) }
            else { out.append((sp, t0, t1, w)) }
        }
        return out.map { ($0.speaker, $0.t0, $0.t1, $0.text.trimmingCharacters(in: .whitespaces)) }.filter { !$0.text.isEmpty }
    }

    /// A chunk [t0, t1] cut at speaker turns; pieces under 1.5 s join their neighbour.
    static func pieces(t0: Int, t1: Int, turns: [Segment]) -> [Segment] {
        var p: [Segment] = turns.compactMap { t in
            let a = max(t0, t.t0_ms), b = min(t1, t.t1_ms)
            return b > a ? Segment(t0_ms: a, t1_ms: b, speaker: t.speaker) : nil
        }
        guard !p.isEmpty else { return [] }
        // Fill gaps so the pieces cover the chunk (silence goes with the piece before it).
        p[0] = Segment(t0_ms: t0, t1_ms: p[0].t1_ms, speaker: p[0].speaker)
        for i in 1..<p.count { p[i] = Segment(t0_ms: p[i - 1].t1_ms, t1_ms: p[i].t1_ms, speaker: p[i].speaker) }
        p[p.count - 1] = Segment(t0_ms: p[p.count - 1].t0_ms, t1_ms: t1, speaker: p[p.count - 1].speaker)
        var merged: [Segment] = []
        for s in p {
            if let l = merged.last, l.speaker == s.speaker || s.t1_ms - s.t0_ms < 1500 {
                merged[merged.count - 1] = Segment(t0_ms: l.t0_ms, t1_ms: s.t1_ms, speaker: l.speaker)
            } else if let l = merged.last, l.t1_ms - l.t0_ms < 1500 {
                merged[merged.count - 1] = Segment(t0_ms: l.t0_ms, t1_ms: s.t1_ms, speaker: s.speaker)
            } else { merged.append(s) }
        }
        return merged
    }

    static func cosine(_ a: [Double], _ b: [Double]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var d = 0.0, x = 0.0, y = 0.0
        for i in a.indices { d += a[i] * b[i]; x += a[i] * a[i]; y += b[i] * b[i] }
        return x > 0 && y > 0 ? d / (x.squareRoot() * y.squareRoot()) : 0
    }

    /// The user names voices in a finished meeting ({"Speaker 3": "You"}): the labels change, and a
    /// voice with ≥ 20 s of long turns joins the library. The caller re-runs the final pass (transcript,
    /// summary, ledger owners all come from the labels). nil = done, else why not.
    static func name(dir: URL, _ names: [String: String]) -> String? {
        let cacheURL = dir.appendingPathComponent("diarization.json")
        guard let c = (try? Data(contentsOf: cacheURL)).flatMap({ try? JSONDecoder().decode(Cache.self, from: $0) }) else { return "bu toplantıda konuşmacı ayrımı yok" }
        var labels = c.labels
        for (old, new) in names {
            let n = new.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !n.isEmpty, n.count <= 40, !n.contains("\n") else { return "geçersiz ad: \(new)" }
            let ids = labels.filter { $0.value == old }.map(\.key)
            guard !ids.isEmpty else { return "konuşmacı yok: \(old)" }
            for id in ids { labels[id] = n }
        }
        let wav = dir.appendingPathComponent("\(c.source).wav")
        let changed = Set(c.labels.keys.filter { c.labels[$0] != labels[$0] })
        if FileManager.default.fileExists(atPath: wav.path) {
            let idx = long(c.turns).filter { changed.contains(c.turns[$0].speaker) }
            if let embs = embed(wav, idx.map { c.turns[$0] }) {
                for (sp, v) in centroids(c.turns, idx, embs) {
                    guard let n = labels[sp] else { continue }
                    if v.secs >= 20 {
                        Voices.set(.init(name: n, meeting: dir.lastPathComponent, speaker: sp, source: c.source, vec: v.vec, secs: v.secs))
                        Log.line("ses kütüphanesi: \(n) öğrenildi (\(Int(v.secs)) sn)")
                    } else { Log.line("ses kütüphanesi: \(n) için ses az (\(Int(v.secs)) sn), yalnız ad değişti") }
                }
            }
        } else { Log.line("ses kütüphanesi: \(wav.lastPathComponent) yok, yalnız ad değişti") }
        guard let d = try? JSONEncoder().encode(Cache(source: c.source, turns: c.turns, labels: labels)),
              (try? d.write(to: cacheURL, options: .atomic)) != nil else { return "yazılamadı" }
        return nil
    }

    /// Voices the user named. Biometric, other people's too: per Mac,
    /// Application Support only (0600) — never the vault or a sync. Only the user's naming adds a sample,
    /// never an automatic match (no drift). One sample per (meeting, cluster): renaming replaces it.
    enum Voices {
        struct Sample: Codable { let name: String; let meeting: String; let speaker: String; let source: String; let vec: [Double]; let secs: Double }
        static var url: URL { root.appendingPathComponent("voice/library.json") }
        static func load() -> [Sample] { (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([Sample].self, from: $0) } ?? [] }

        static func save(_ s: [Sample]) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let d = try? JSONEncoder().encode(s) { try? d.write(to: url, options: .atomic) }
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }

        static func set(_ s: Sample) {
            save(load().filter { !($0.meeting == s.meeting && $0.speaker == s.speaker) } + [s])
        }

        /// name → unit voice, from samples of the same channel only.
        /// shortcut: room and call audio never match each other (0.60 was measured on room.wav); pool them once calls are measured.
        static func centroids(source: String, samples: [Sample]? = nil) -> [String: [Double]] {
            var acc: [String: [Double]] = [:]
            for s in samples ?? load() where s.source == source {
                let old = acc[s.name] ?? [Double](repeating: 0, count: s.vec.count)
                acc[s.name] = zip(old, s.vec).map { $0 + $1 * s.secs }
            }
            return acc.mapValues(normalize)
        }

        static func normalize(_ v: [Double]) -> [Double] {
            let n = v.reduce(0) { $0 + $1 * $1 }.squareRoot()
            return n > 0 ? v.map { $0 / n } : v
        }
    }
}
