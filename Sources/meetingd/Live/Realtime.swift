import Foundation

/// ElevenLabs scribe_v3_live over a WebSocket (measured: ~2 s after a sentence ends,
/// Turkish ~5 % from batch Scribe vs local Whisper's 21 %, ~18 credits per minute SENT). One stream per
/// channel; committed words go to `rt.jsonl` (live lines) and, when the stream heard the whole meeting,
/// into the Scribe cache the final pass already reads (Scribe.cacheURL) — so a meeting is paid once.
/// Local Whisper keeps running underneath as the fallback (the caller shows it while `healthy` is false).
///
/// Silence costs the same as speech (measured: 60 s speech + 60 s zeros = 35 credits), so only speech is
/// sent: a gate opens on voice (0.4 s pre-roll), stays open 1.6 s after it (the server's VAD commits the
/// sentence), then closes; a 0.2 s keepalive every ~8 s holds the session (the server closes after 15 s
/// without a message). Word times come back on the uploaded timeline and are mapped back through spans.
/// Speaker ids restart with every session: they're prefixed "s<n>:" (names come from voice prints later).
final class Realtime {
    struct Segment: Codable, Equatable {
        let t0_ms: Int; let t1_ms: Int; let text: String; let speaker: String?; let lang: String?
        var channel: String? = nil
    }

    var onSegment: ((Segment) -> Void)?          // main thread
    var onHealth: ((Bool) -> Void)?              // main thread: true once a session started, false when it dropped
    /// Mic of an online call: true where the chunk is the call's own sound coming back through the
    /// speakers (EchoGate). Those chunks aren't sent.
    var suppress: (([Float], Int) -> Bool)?      // realtime queue
    private(set) var healthy = false             // queue

    private let queue = DispatchQueue(label: "meetingd.realtime")
    private let lang: String?
    private let diarize: Bool
    private let gate: Float
    private let out: URL?
    private let terms: [String]                  // ElevenLabs keyterms (Glossary.keyterms)
    private var task: URLSessionWebSocketTask?
    private var session = 0
    private var sent = 0                         // samples sent in this session (its own timeline)
    private var spans: [Scribe.Span] = []        // this session's timeline → meeting timeline
    private var next: Int?                       // meeting sample index of the next fed sample
    private var buf: [Float] = []
    private var bufAt = 0                        // meeting index of buf[0]
    private var pre: [(Int, [Float])] = []       // pre-roll while the gate is closed
    private var open = false
    private var hangUntil = 0
    private var floor: Float = 0.002             // slow noise floor
    private var stopped = false, dead = false
    private var attempt = 0
    private var lastSend = Date()
    private var keepalive: DispatchSourceTimer?
    private var emitted: [String] = []           // recent committed texts (dedupe diarized vs with_timestamps)
    private var words: [Scribe.Word] = []        // every committed word on the meeting timeline (→ the final pass)
    private var lostVoiced = 0                   // voiced samples that went unheard (no connection): > 10 s → batch
    private var total = 0                        // samples sent, all sessions (credits)
    static let chunk = 3200                      // 200 ms

    /// `gate`: speech threshold (RMS; a laptop mic across a room is quiet: 0.003, a headset/call 0.006).
    private let name: String?
    init(dir: URL?, lang: String?, diarize: Bool = true, gate: Float = 0.004, name: String? = nil, terms: [String] = []) {
        self.terms = terms
        self.name = name
        self.lang = lang == "auto" ? nil : lang
        self.diarize = diarize
        self.gate = gate
        out = dir?.appendingPathComponent("rt.jsonl")
    }

    // MARK: public

    func start() { queue.async { self.connect() } }

    /// 16 kHz mono samples; `index` = meeting sample index of the first one.
    func feed(_ samples: [Float], at index: Int) {
        queue.async { [self] in
            guard !stopped, !dead else { return }
            if buf.isEmpty { bufAt = index } else if let n = next, index != n { flushGate(); bufAt = index; buf = [] }
            next = index + samples.count
            buf += samples
            while buf.count >= Self.chunk {
                gateChunk(Array(buf.prefix(Self.chunk)), at: bufAt)
                buf.removeFirst(Self.chunk); bufAt += Self.chunk
            }
        }
    }

    /// Last audio with commit, wait for the final segment, close. `cache`: where the final pass looks
    /// (Scribe.cacheURL) — written only when this stream heard the whole meeting (< 10 s of speech lost,
    /// no fatal error); otherwise the final pass runs as before.
    func finish(cache: URL? = nil, _ done: (() -> Void)? = nil) {
        queue.async { [self] in
            guard !stopped else { done.map { DispatchQueue.main.async(execute: $0) }; return }
            if open, task != nil, !dead { send([], at: next ?? 0, commit: true) }
            stopped = true
            keepalive?.cancel(); keepalive = nil
            queue.asyncAfter(deadline: .now() + (total > 0 ? 2.5 : 0)) { [self] in
                task?.cancel(with: .normalClosure, reason: nil); task = nil
                setHealthy(false)
                if total > 0 {
                    let credits = Int((Double(total) / 16000 / 60 * 18).rounded(.up))
                    Scribe.record(month: String(Control.iso(Date()).prefix(7)), credits: credits)
                    if let cache, !dead, lostVoiced <= 160_000, words.contains(where: { $0.type == "word" }),
                       let d = try? JSONEncoder().encode(Scribe.Response(language_code: lang, words: words)) {
                        try? d.write(to: cache, options: .atomic)
                        Log.line("canlı (ElevenLabs): \(cache.lastPathComponent) yazıldı, son geçiş bunu kullanacak (~\(credits) kredi)")
                    } else if cache != nil {
                        Log.line(String(format: "canlı (ElevenLabs): kapsama eksik (duyulmayan konuşma %.0f sn, hata %@), son geçiş ayrıca çalışacak",
                                        Double(lostVoiced) / 16000, dead ? "var" : "yok"))
                    }
                }
                done.map { DispatchQueue.main.async(execute: $0) }
            }
        }
    }

    // MARK: gate (queue)

    static func rms(_ x: [Float]) -> Float { x.isEmpty ? 0 : (x.reduce(0) { $0 + $1 * $1 } / Float(x.count)).squareRoot() }

    private func gateChunk(_ c: [Float], at i: Int) {
        let r = Self.rms(c)
        let voiced = r > max(gate, floor * 3) && !(suppress?(c, i) ?? false)
        if !voiced { floor = r < floor ? max(r, 0.0005) : min(0.05, floor * 0.99 + r * 0.01) }
        if voiced { hangUntil = i + Self.chunk + 25_600 }                 // + 1.6 s
        if voiced && !open {
            open = true
            for (pi, pc) in pre { send(pc, at: pi, commit: false, voiced: true) }
            pre = []
        }
        if open {
            let closing = !voiced && i + Self.chunk >= hangUntil
            send(c, at: i, commit: closing, voiced: voiced)
            if closing { open = false }
        } else {
            pre.append((i, c)); if pre.count > 2 { pre.removeFirst() }
        }
    }

    private func flushGate() {
        if open { send([], at: next ?? 0, commit: true); open = false }
        pre = []
    }

    // MARK: connection (queue)

    private func connect() {
        guard !stopped, !dead else { return }
        guard let key = Scribe.apiKey() else { dead = true; Log.line("canlı (ElevenLabs): anahtar yok, yerel"); return }
        if session == 0, let a = Scribe.account(key: key), a.limit - a.used < Scribe.reserve + 1000 {
            dead = true; Log.line("canlı (ElevenLabs): hesapta kredi az (\(a.used)/\(a.limit)), yerel Whisper"); return
        }
        // VAD commits after 0.6 s of silence (server default 1.5 s: lines came in ~30 s blocks).
        var u = URLComponents(string: "wss://api.elevenlabs.io/v1/speech-to-text/realtime")!
        u.queryItems = [("model_id", "scribe_v3_live"), ("audio_format", "pcm_16000"), ("commit_strategy", "vad"), ("vad_silence_threshold_secs", "0.6"),
                        ("include_timestamps", "true"), ("diarize", "\(diarize)")].map { URLQueryItem(name: $0.0, value: $0.1) }
            + (lang.map { [URLQueryItem(name: "language_code", value: $0)] } ?? [])
            + terms.map { URLQueryItem(name: "keyterms", value: $0) }   // encoded here: a non-ASCII name would break a hand-built URL
        guard let url = u.url else { dead = true; Log.line("canlı (ElevenLabs): adres kurulamadı, yerel"); return }
        var req = URLRequest(url: url)
        req.setValue(key, forHTTPHeaderField: "xi-api-key")
        session += 1
        sent = 0
        spans = []
        let t = URLSession.shared.webSocketTask(with: req)
        t.maximumMessageSize = 16 << 20
        task = t
        t.resume()
        receive(t)
        startKeepalive()
    }

    private func reconnect(_ why: String) {
        guard !stopped, !dead else { return }
        task?.cancel(with: .goingAway, reason: nil); task = nil
        setHealthy(false)
        attempt += 1
        let wait = min(30.0, pow(2.0, Double(min(attempt, 5))))
        Log.line("canlı (ElevenLabs): \(why); \(Int(wait)) sn sonra yeniden (yerel Whisper devrede)")
        queue.asyncAfter(deadline: .now() + wait) { [self] in connect() }
    }

    private func startKeepalive() {
        keepalive?.cancel()
        let k = DispatchSource.makeTimerSource(queue: queue)
        k.schedule(deadline: .now() + 2, repeating: 2)
        k.setEventHandler { [weak self] in
            guard let self, Date().timeIntervalSince(self.lastSend) > 8 else { return }
            // No audio for 8 s even with the gate open (the channel was turned off mid-sentence: the server
            // dropped the session every 15 s): close the sentence, keep the session.
            let close = self.open
            self.open = false
            self.send([Float](repeating: 0, count: Self.chunk), at: self.next ?? 0, commit: close)
        }
        k.resume()
        keepalive = k
    }

    private func send(_ x: [Float], at i: Int, commit: Bool, voiced: Bool = false) {
        guard let task, !dead else { if voiced { lostVoiced += x.count }; return }
        if x.isEmpty && !commit { return }
        if !x.isEmpty {
            if let l = spans.last, l.src + l.len == i, l.dst + l.len == sent {
                spans[spans.count - 1] = Scribe.Span(src: l.src, dst: l.dst, len: l.len + x.count)
            } else { spans.append(Scribe.Span(src: i, dst: sent, len: x.count)) }
        }
        let pcm = x.map { Int16(max(-1, min(1, $0)) * 32767) }
        let data = pcm.withUnsafeBufferPointer { Data(buffer: $0) }
        let msg: [String: Any] = ["message_type": "input_audio_chunk", "audio_base_64": data.base64EncodedString(),
                                  "commit": commit, "sample_rate": 16000]
        guard let j = try? JSONSerialization.data(withJSONObject: msg), let s = String(data: j, encoding: .utf8) else { return }
        sent += x.count
        total += x.count
        lastSend = Date()
        task.send(.string(s)) { [weak self] err in
            guard let self, let err else { return }
            self.queue.async { if self.task === task { self.reconnect("gönderilemedi (\(err.localizedDescription))") } }
        }
    }

    private func receive(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] r in
            guard let self else { return }
            self.queue.async {
                guard self.task === t else { return }
                switch r {
                case .failure(let e): self.reconnect("bağlantı koptu (\(e.localizedDescription))")
                case .success(let m):
                    if case .string(let s) = m { self.handle(s) } else if case .data(let d) = m, let s = String(data: d, encoding: .utf8) { self.handle(s) }
                    self.receive(t)
                }
            }
        }
    }

    // MARK: messages (queue)

    private func handle(_ s: String) {
        guard let o = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any], let type = o["message_type"] as? String else { return }
        switch type {
        case "session_started":
            attempt = 0
            setHealthy(true)
            Log.line("canlı (ElevenLabs): oturum \(session) başladı")
        case "diarized_transcript", "committed_transcript_with_timestamps":
            // With speakers on, only the diarized message counts (the other one can come first, without ids).
            if diarize, type != "diarized_transcript" { return }
            let key = ((o["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !emitted.contains(key) else { return }      // the same segment, second message
            let ws = Self.words(o, session: session, spans: spans)
            guard ws.contains(where: { $0.type == "word" && $0.start != nil }) else { return }
            emitted.append(key); if emitted.count > 20 { emitted.removeFirst() }
            if !words.isEmpty { words.append(Scribe.Word(text: " ", start: nil, end: nil, type: "spacing", speaker_id: nil)) }
            words += ws
            let l = (o["language_code"] as? String).flatMap { ["tur": "tr", "eng": "en"][$0] ?? $0 } ?? lang
            for var seg in Self.segments(ws, lang: l) {
                seg.channel = name
                write(seg)
                DispatchQueue.main.async { self.onSegment?(seg) }
            }
        case "auth_error", "quota_exceeded", "unaccepted_terms":
            dead = true
            Log.line("canlı (ElevenLabs): \(type) — bu toplantı yerel Whisper ile sürüyor")
            task?.cancel(with: .normalClosure, reason: nil); task = nil
            setHealthy(false)
        case "error", "invalid_request", "transcriber_error", "session_time_limit_exceeded", "queue_overflow",
             "resource_exhausted", "rate_limited", "input_error":
            reconnect("\(type): \((o["error"] as? String)?.prefix(120) ?? "")")
        default: break       // partial_transcript (no partial UI yet), committed_transcript (no times), warnings
        }
    }

    /// A committed message's words on the meeting timeline (session seconds → spans), speaker ids "s<n>:".
    static func words(_ o: [String: Any], session: Int, spans: [Scribe.Span]) -> [Scribe.Word] {
        func back(_ t: Double?) -> Double? {
            guard let t else { return nil }
            guard !spans.isEmpty else { return t }
            let x = Int(t * 16000)
            let s = spans.last { $0.dst <= x } ?? spans[0]
            return Double(s.src + min(max(0, x - s.dst), s.len)) / 16000
        }
        return (o["words"] as? [[String: Any]] ?? []).compactMap { w in
            guard let t = w["text"] as? String else { return nil }
            return Scribe.Word(text: t, start: back((w["start"] as? NSNumber)?.doubleValue), end: back((w["end"] as? NSNumber)?.doubleValue),
                               type: w["type"] as? String ?? "word", speaker_id: (w["speaker_id"] as? String).map { "s\(session):\($0)" })
        }
    }

    /// Words → one line per sentence and speaker (a committed segment can hold two voices and many sentences).
    static func segments(_ ws: [Scribe.Word], lang: String?) -> [Segment] {
        Scribe.turns(Scribe.Response(language_code: nil, words: ws.map {
            Scribe.Word(text: $0.text, start: $0.start, end: $0.end, type: $0.type, speaker_id: $0.speaker_id ?? "-")
        }), cutMs: 0).map { Segment(t0_ms: $0.t0_ms, t1_ms: $0.t1_ms, text: $0.text, speaker: $0.speaker == "-" ? nil : $0.speaker, lang: lang) }
    }

    private func write(_ seg: Segment) {
        guard let out, var d = try? JSONEncoder().encode(seg) else { return }
        d.append(0x0A)
        if let h = try? FileHandle(forWritingTo: out) { h.seekToEndOfFile(); h.write(d); try? h.close() }
        else { try? d.write(to: out) }
    }

    private func setHealthy(_ h: Bool) {
        guard healthy != h else { return }
        healthy = h
        DispatchQueue.main.async { self.onHealth?(h) }
    }

    /// rt.jsonl → segments (tablet: inbox/<id>/rt.jsonl, Mac: <dir>/rt.jsonl).
    static func read(_ url: URL) -> [Segment] {
        ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n")
            .compactMap { try? JSONDecoder().decode(Segment.self, from: Data($0.utf8)) }
    }
}
