import Foundation
import AVFoundation

/// `meetingd --simulate <meeting dir> [--brain] [--lang tr|en|auto]`
/// Replays a recorded meeting's mic.wav + system.wav through the live pipeline without any
/// audio device or speaker: Chunker → local STT (:5056) → EchoFilter → (optional) brain with
/// the same question/evaluation triggers → final transcript. Everything is written to a temp
/// dir; the real meeting dir, the vault and the tablet files are not touched.
enum Simulate {
    static func run(_ args: [String]) -> Never {
        guard let i = args.firstIndex(of: "--simulate"), i + 1 < args.count else { print("kullanım: --simulate <dir>"); exit(2) }
        let src = URL(fileURLWithPath: args[i + 1])
        let withBrain = args.contains("--brain")
        Log.toFile = false                                      // a replay must not write the real meetingd.log
        if let l = args.firstIndex(of: "--lang"), l + 1 < args.count { LiveTranscriber.override = args[l + 1] }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("meetingd-sim-\(getpid())")
        try? FileManager.default.createDirectory(at: out.appendingPathComponent("chunks"), withIntermediateDirectories: true)

        let meta = (try? Data(contentsOf: src.appendingPathComponent("meeting.json")))
            .flatMap { try? JSONDecoder().decode(MeetingMeta.self, from: $0) }
        var m = meta ?? MeetingMeta(id: "sim", started_at: Int64(Date().timeIntervalSince1970 * 1000), app: "Teams", status: "done")
        m.id = out.lastPathComponent; m.status = "done"
        if !Team.personal { m.language = LiveTranscriber.override ?? m.language ?? Team.language; m.language_manual = true }
        print("simülasyon: \(src.lastPathComponent) → \(out.path)  dil=\(Team.personal ? LiveTranscriber.language : m.language ?? "en") yardımcı=\(withBrain)")
        MeetingStore.write(m, to: out)

        // Screen frames (if the meeting had any) come along unchanged.
        for f in ["screen.jsonl", "frames", "minutes.md"] where FileManager.default.fileExists(atPath: src.appendingPathComponent(f).path) {
            try? FileManager.default.copyItem(at: src.appendingPathComponent(f), to: out.appendingPathComponent(f))
        }
        // 1. Chunk both channels (as the live AudioChannel would).
        var records: [ChunkRecord] = []
        for ch in ["mic", "system", "room"] {
            guard let s = samples(src.appendingPathComponent("\(ch).wav")) else { continue }
            var c = Chunker()
            var chunks = c.feed(s)
            if let f = c.flush() { chunks.append(f) }
            for k in chunks {
                let t0 = k.startSample / 16, t1 = (k.startSample + k.samples.count) / 16
                let f = "chunks/\(ch)-\(String(format: "%08d", t0)).wav"
                try? WavWriter.write(k.samples, to: out.appendingPathComponent(f))
                records.append(ChunkRecord(channel: ch, t0_ms: t0, t1_ms: t1, file: f))
            }
            print("  \(ch): \(String(format: "%.0f", Double(s.count) / 16000)) sn ses → \(chunks.count) parça")
        }
        records.sort { $0.t1_ms < $1.t1_ms }                    // live order: by when a chunk closes
        let cj = records.compactMap { try? String(decoding: JSONEncoder().encode($0), as: UTF8.self) }.joined(separator: "\n")
        try? (cj + "\n").write(to: out.appendingPathComponent("chunks.jsonl"), atomically: true, encoding: .utf8)

        // 2. Live STT + echo filter (+ brain), driven by the main run loop.
        let lt = LiveTranscriber(dir: out, lang: Team.personal ? nil : m.language)
        lt.onHealth = { w in print("  UYARI: \(w ?? "ses tanıma geri geldi")") }
        lt.skipStale = false
        lt.prompt = Glossary.prompt(attendees: m.calendar?.attendees ?? [], pack: nil, lang: m.language)   // as live sets it at START
        let echo = EchoFilter()
        echo.hold = .infinity     // replay: mic lines wait for a later system line or the final flush (as live, minus the clock)
        var lines: [LiveLine] = []
        var brain: Brain?, quick: Brain?
        var asked = 0, cards: [(Card, Date)] = [], lastEvalWords = 0
        var queue: [(why: String, two: Bool)] = []            // like the controller: one ask at a time
        var askStart: [String: Date] = [:], quickLat: [Double] = [], mainLat: [Double] = []
        let started = Date()
        if withBrain {
            let org = Org.classify(windowTitle: m.window_title, event: nil)
            var ctx = AppController.context(app: m.app, title: m.window_title, event: nil)
            // --prep <file>: a prep pack, embedded as the controller does for a calendar event.
            if let k = args.firstIndex(of: "--prep"), k + 1 < args.count,
               let pack = try? String(contentsOfFile: args[k + 1], encoding: .utf8) {
                ctx += "\nHAZIRLIK PAKETİ (toplantı öncesi toplandı; önce buna bak):\n\(pack.prefix(16000))"
            }
            let b = Brain(dir: out, org: org), q = Brain(dir: out, org: org, model: "haiku", quick: true)
            for (stage, br) in [("hızlı", q), ("ana", b)] {
                br.onCard = { c in
                    let upgrade = cards.contains { $0.0.id != nil && $0.0.id == c.id }
                    if !upgrade, cards.contains(where: { c.repeats($0.0) && Date().timeIntervalSince($0.1) < 180 }) {
                        print("  (tekrar kart atıldı: \(c.title))"); return
                    }
                    cards.append((c, Date()))
                    if let id = c.id, let t0 = askStart[id] {
                        let lat = Date().timeIntervalSince(t0)
                        if stage == "hızlı" { quickLat.append(lat) } else if c.unverified != true { mainLat.append(lat) }
                    }
                    print(String(format: "  [%5.1f s] %@ KART [%@]%@ %@ — %@", Date().timeIntervalSince(started), stage, c.type,
                                 c.unverified == true ? " (doğrulanmadı)" : "", c.title, String(c.body.prefix(140))))
                }
                br.start(context: ctx)
            }
            brain = b; quick = q
        }
        func deliver(_ l: LiveLine) {
            lines.append(l)
            print("  \(Speaker.prefix(l.channel).padding(toLength: 7, withPad: " ", startingAt: 0))\(Simulate.stamp(l.t0_ms))  \(l.text.prefix(110))")
            guard brain != nil, asked < 20 else { return }
            let words = lines.reduce(0) { $0 + $1.text.split(separator: " ").count }
            if QuestionDetector.isQuestion(l.text) {
                queue.append(("Otomatik: soru algılandı (\(l.channel == "mic" ? "kullanıcı sordu" : "karşı taraf sordu")): \"\(l.text)\"", true))
            } else if words - lastEvalWords >= 60 {
                lastEvalWords = words
                queue.append(("DEĞERLENDİRME (periyodik): son konuşulanları değerlendir.", false))
            }
        }
        // Pump the queue while the main brain is free (MCP warm-up first: ~20 s).
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
            guard let b = brain, !b.isBusy, !queue.isEmpty, Date().timeIntervalSince(started) > 22 else { return }
            let next = queue.removeFirst()
            asked += 1
            let recent = lines.suffix(8).map { Speaker.prefix($0.channel) + $0.text }.joined(separator: "\n")
            if next.two {
                let id = "q\(asked)"
                askStart[id] = Date()
                quick?.ask(transcript: recent, why: next.why, upgradeID: id)
                b.ask(transcript: recent, why: next.why, upgradeID: id)
            } else {
                b.ask(transcript: recent, why: next.why, status: "evaluating…")
            }
        }
        lt.onLine = { l in for x in echo.add(l) { deliver(x) } }
        for r in records { lt.enqueue(r) }

        var flushed = false
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { t in
            guard lt.processed >= records.count else { return }
            if !flushed { flushed = true; for x in echo.flush() { deliver(x) } }   // may start a brain call
            if let b = brain, b.isBusy || !queue.isEmpty || (quick?.isBusy ?? false) { return }   // let the last card arrive
            t.invalidate()
            let liveJSON = lines.compactMap { try? String(decoding: JSONEncoder().encode($0), as: UTF8.self) }.joined(separator: "\n")
            try? (liveJSON + "\n").write(to: out.appendingPathComponent("live.jsonl"), atomically: true, encoding: .utf8)
            let sttTime = Date().timeIntervalSince(started)
            brain?.stop(); quick?.stop()
            // 3. Final transcript into the temp dir.
            let f0 = Date()
            let tr = FinalTranscript.build(dir: out, exportDir: out.appendingPathComponent("export"),
                                           transcribe: { LiveTranscriber.transcribe($0, lang: $1, timeout: 60) },
                                           summarize: args.contains("--summary") ? Summary.claude : nil)
            // Eval metrics against expected.json (if the dir is a scripted fixture).
            if let d = try? Data(contentsOf: src.appendingPathComponent("expected.json")),
               let exp = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]], withBrain {
                var hit = 0
                for e in exp {
                    let types = Set((e["types"] as? [String]) ?? []), keys = (e["keywords"] as? [String]) ?? []
                    let ok = cards.contains { c, _ in
                        types.contains(c.type) && keys.contains { (c.title + " " + c.body).lowercased(with: Locale(identifier: "tr_TR")).contains($0) }
                    }
                    if ok { hit += 1 }
                    print("  beklenen: \(ok ? "✓" : "✗") \((e["line"] as? String ?? "").prefix(70))")
                }
                let interrupting = Set(cards.filter { Card.interruptingTypes.contains($0.0.type) && $0.0.unverified != true }.compactMap { $0.0.id ?? $0.0.title })
                func med(_ a: [Double]) -> String { a.isEmpty ? "-" : String(format: "%.1f s", a.sorted()[a.count / 2]) }
                print("ölçüler: isabet \(hit)/\(exp.count) · araya giren kart \(interrupting.count) · soru→hızlı kart \(med(quickLat)) · soru→kaynaklı kart \(med(mainLat)) · yardımcı çağrısı \(asked)")
            }
            print(String(format: "\nözet: %d parça → %d satır (eko atılan: %d), canlı geçiş %.0f sn, son transkript %.0f sn, yardımcı çağrısı %d, kart %d",
                         records.count, lines.count, echo.dropped, sttTime, Date().timeIntervalSince(f0), asked, cards.count))
            print("transkript: \(tr?.path ?? "yok")")
            exit(0)
        }
        RunLoop.main.run()
        exit(0)
    }

    static func stamp(_ ms: Int) -> String { String(format: "%02d:%02d", ms / 60000, ms / 1000 % 60) }

    static func samples(_ url: URL) -> [Float]? {
        guard let f = try? AVAudioFile(forReading: url), f.length > 0,
              let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)),
              (try? f.read(into: b)) != nil, let p = b.floatChannelData?[0] else { return nil }
        return Array(UnsafeBufferPointer(start: p, count: Int(b.frameLength)))
    }
}
