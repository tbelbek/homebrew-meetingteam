import Foundation

/// ElevenLabs Scribe for the final pass: far better than local Whisper on Turkish calls,
/// both words and speakers (≈ 1000 credits/hour).
/// One mic (tablet, in person): room.wav, diarized. Calls: mic.wav (the user, not diarized) and
/// system.wav (the others, diarized), each its own request — a call hour ≈ 2000 credits. Live stays local.
/// A failed or skipped channel falls back to local Whisper for that channel only.
/// Only the voiced parts are sent (the live chunker's pieces, padded and merged, 0.4 s apart): billing
/// is by uploaded duration, so a call's two channels cost ≈ the meeting's length, not twice it.
/// Word times are mapped back to the meeting's timeline before caching.
///   <dir>/scribe.json (room) / scribe-mic.json / scribe-system.json — the raw responses, the only
///   thing reruns use (renaming a speaker or a summary retry must never pay again); uploads happen
///   only for a meeting never processed.
/// Every meeting stays local unless `defaults write com.eliq.meetingteam scribeUpload -bool true`.
/// Monthly cap per Mac: `scribeMonthlyCredits` (default 27000 ≈ 27 h, 0 = off).
/// When the key may read the account (user_read), the real balance decides instead: keep
/// `scribeReserveCredits` (default 3000) for TTS. Without it, the per-Mac ledger above (it can't see
/// the other Mac or TTS). The menu shows whichever is known (`usage`).
enum Scribe {
    struct Word: Codable { let text: String; let start: Double?; let end: Double?; let type: String; let speaker_id: String? }
    struct Response: Codable { let language_code: String?; let words: [Word] }
    struct Turn { let speaker: String; let t0_ms: Int; let t1_ms: Int; let text: String }

    static let creditsPerMinute = 21.0              // v1 measured: 17; v3 + keyterms +25 %
    static var cap: Int { UserDefaults.standard.object(forKey: "scribeMonthlyCredits") as? Int ?? 27000 }
    static var ledgerURL: URL { Diarize.root.appendingPathComponent("scribe-usage.json") }

    // MARK: result

    /// Cached result, or (upload allowed, never processed, eligible, under the cap) a fresh one.
    /// nil = use Whisper as before.
    static func cacheURL(_ dir: URL, _ source: String) -> URL {
        dir.appendingPathComponent(source == "room" ? "scribe.json" : "scribe-\(source).json")
    }

    static func result(dir: URL, meta: MeetingMeta, source: String = "room", lang: String?, upload: Bool) -> [Turn]? {
        let cache = cacheURL(dir, source)
        if let d = try? Data(contentsOf: cache), let r = try? JSONDecoder().decode(Response.self, from: d) { return turns(r) }
        guard upload, eligible(dir: dir, meta: meta, source: source) else { return nil }
        let wav = dir.appendingPathComponent("\(source).wav")
        let pieces = ((try? String(contentsOf: dir.appendingPathComponent("chunks.jsonl"), encoding: .utf8)) ?? "")
            .split(separator: "\n").compactMap { try? JSONDecoder().decode(ChunkRecord.self, from: Data($0.utf8)) }
            .filter { $0.channel == source }.map { ($0.t0_ms, $0.t1_ms) }
        guard let cut = voiced(wav, pieces: pieces) else { return nil }
        defer { if cut.url != wav { try? FileManager.default.removeItem(at: cut.url) } }
        let secs = Double(cut.samples) / 16000
        guard secs > 2 else { return nil }
        let estimate = Int((secs / 60 * creditsPerMinute).rounded(.up))
        let month = String(Control.iso(Date()).prefix(7))
        guard let key = apiKey() else { Log.line("scribe: no ELEVENLABS_API_KEY (optional), using local Whisper"); return nil }
        if let a = account(key: key) {
            guard a.limit - a.used - estimate >= reserve else {
                Log.line("scribe: hesapta kredi az (\(a.used)/\(a.limit), \(estimate) gerekli, \(reserve) TTS'e ayrılı), Whisper: \(dir.lastPathComponent)"); return nil
            }
        } else {
            let used = spent(month: month)
            guard allowed(used: used, estimate: estimate, cap: cap) else {
                Log.line("scribe: aylık sınır (\(used)+\(estimate) > \(cap) kredi), Whisper kullanılıyor: \(dir.lastPathComponent)"); return nil
            }
        }
        let t = Date()
        let terms = Glossary.savedTerms(dir) ?? Glossary.keyterms(attendees: meta.calendar?.attendees ?? [], lang: Team.language(of: meta))
        guard let (data, cost) = post(cut.url, key: key, lang: lang, diarize: source != "mic", terms: terms,
                                      onAbort: { record(month: month, credits: estimate) }) else { return nil }   // may be billed all the same
        guard let raw = try? JSONDecoder().decode(Response.self, from: data), !raw.words.isEmpty else {
            Log.line("scribe: yanıt okunamadı, Whisper kullanılıyor: \(dir.lastPathComponent)"); return nil
        }
        let r = remap(raw, cut.spans)
        if let enc = try? JSONEncoder().encode(r) { try? enc.write(to: cache, options: .atomic) }
        record(month: month, credits: cost ?? estimate)
        Log.line(String(format: "scribe: %@ %@ %.0f sn ses, %d kredi (bu ay %d/%d), %.0f sn", dir.lastPathComponent, source, secs,
                        cost ?? estimate, spent(month: month), cap, Date().timeIntervalSince(t)))
        return turns(r)
    }

    /// The channel this meeting has (room for one mic, mic/system for a call), with sound in it, never
    /// processed (no transcript, no speakers yet: a rerun must not pay), uploads opted in.
    static func eligible(dir: URL, meta: MeetingMeta, source: String = "room") -> Bool {
        let fm = FileManager.default
        let wav = dir.appendingPathComponent("\(source).wav")
        guard cap > 0, source == "system" || (meta.app == "In person") == (source == "room"),
              fm.fileExists(atPath: wav.path), audible(wav),
              !fm.fileExists(atPath: dir.appendingPathComponent("transcript.md").path),
              !fm.fileExists(atPath: dir.appendingPathComponent("diarization.json").path) else { return false }
        return UserDefaults.standard.bool(forKey: "scribeUpload")
    }

    static func allowed(used: Int, estimate: Int, cap: Int) -> Bool { cap > 0 && used + estimate <= cap }

    // MARK: voiced parts only

    struct Span: Equatable { let src: Int; let dst: Int; let len: Int }   // samples (16 kHz)
    static let gapSamples = 6400                                         // 0.4 s between parts

    /// Pieces (ms) padded by 0.25 s and merged when < 1.5 s apart → sample ranges in the source.
    static func ranges(_ pieces: [(Int, Int)], total: Int) -> [(Int, Int)] {
        var out: [(Int, Int)] = []
        for (a, b) in pieces.map({ (max(0, ($0.0 - 250) * 16), min(total, ($0.1 + 250) * 16)) }).filter({ $0.0 < $0.1 }).sorted(by: { $0.0 < $1.0 }) {
            if let l = out.last, a - l.1 < 24_000 { out[out.count - 1].1 = max(l.1, b) } else { out.append((a, b)) }
        }
        return out
    }

    /// The channel's voiced parts as one temp WAV (no pieces: the whole file). nil = no WAV.
    static func voiced(_ wav: URL, pieces: [(Int, Int)]) -> (url: URL, spans: [Span], samples: Int)? {
        guard let d = try? Data(contentsOf: wav, options: .alwaysMapped), d.count > 44 else { return nil }
        let total = (d.count - 44) / 2
        let rs = ranges(pieces, total: total)
        guard !rs.isEmpty else { return (wav, [], total) }
        var body = Data(), spans: [Span] = [], dst = 0
        for (a, b) in rs {
            if dst > 0 { body.append(Data(count: gapSamples * 2)); dst += gapSamples }
            body.append(d[(44 + a * 2)..<(44 + b * 2)])
            spans.append(Span(src: a, dst: dst, len: b - a)); dst += b - a
        }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("meetingd-voiced-\(UUID().uuidString).wav")
        guard (try? (WavWriter.header(dataBytes: UInt32(body.count)) + body).write(to: out)) != nil else { return nil }
        return (out, spans, dst)
    }

    /// Seconds in the uploaded file → seconds in the meeting (a time in a gap sticks to the part before).
    static func remap(_ r: Response, _ spans: [Span]) -> Response {
        guard !spans.isEmpty else { return r }
        func back(_ t: Double?) -> Double? {
            guard let t else { return nil }
            let x = Int(t * 16000)
            let s = spans.last { $0.dst <= x } ?? spans[0]
            return Double(s.src + min(max(0, x - s.dst), s.len)) / 16000
        }
        return Response(language_code: r.language_code, words: r.words.map {
            Word(text: $0.text, start: back($0.start), end: back($0.end), type: $0.type, speaker_id: $0.speaker_id)
        })
    }

    /// Any real sound in a 16-bit WAV (sampled): a channel of digital zeros (Safari's Meet locks the
    /// mic) or a silent system channel isn't worth paying for.
    static func audible(_ wav: URL) -> Bool {
        guard let d = try? Data(contentsOf: wav, options: .alwaysMapped), d.count > 44 else { return false }
        return d.withUnsafeBytes { raw -> Bool in
            let n = (d.count - 44) / 2
            var loud = 0
            for i in stride(from: 0, to: n, by: 97) where abs(Int(raw.loadUnaligned(fromByteOffset: 44 + i * 2, as: Int16.self))) > 160 {
                loud += 1
                if loud >= 50 { return true }
            }
            return false
        }
    }

    /// Words → speaker turns, cut at a sentence end once a piece is ≥ 20 s (paragraphs re-join them).
    /// `cutMs`: a piece is cut at a sentence end once it is this long (live view: short lines).
    static func turns(_ r: Response, cutMs: Int = 20_000) -> [Turn] {
        var out: [Turn] = []
        var sp: String?, t0 = 0, t1 = 0, text = ""
        func flush() {
            let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let sp, !s.isEmpty { out.append(Turn(speaker: sp, t0_ms: t0, t1_ms: t1, text: s)) }
            text = ""
        }
        for w in r.words where w.type != "audio_event" {
            if w.type == "word" {
                let who = w.speaker_id ?? "speaker_0"
                let a = Int((w.start ?? 0) * 1000), b = Int((w.end ?? w.start ?? 0) * 1000)
                // The text before this word ends with a spacing item: look past the trailing whitespace.
                let ended = text.trimmingCharacters(in: .whitespaces).last.map { ".?!…".contains($0) } == true
                if who != sp || (t1 - t0 >= cutMs && ended) {
                    flush(); sp = who; t0 = a
                }
                t1 = max(t1, b)
            }
            text += w.text
        }
        flush()
        return out
    }

    // MARK: usage (menu bar)

    static var reserve: Int { UserDefaults.standard.object(forKey: "scribeReserveCredits") as? Int ?? 3000 }
    struct Usage: Equatable { let used: Int; let limit: Int; let account: Bool }
    private static let lock = NSLock()
    private static var lastAccount: (used: Int, limit: Int, at: Date)?
    private static var refreshing = false

    /// The account's real balance when known (≤ 15 min old), else this Mac's Scribe spend this month.
    static func usage() -> Usage {
        lock.lock(); defer { lock.unlock() }
        if let a = lastAccount, Date().timeIntervalSince(a.at) < 900 { return Usage(used: a.used, limit: a.limit, account: true) }
        return Usage(used: spent(month: String(Control.iso(Date()).prefix(7))), limit: cap, account: false)
    }

    /// Background refresh (menu open); `done` on main when the account answered.
    static func refresh(_ done: @escaping () -> Void) {
        lock.lock()
        let fresh = lastAccount.map { Date().timeIntervalSince($0.at) < 300 } ?? false
        if fresh || refreshing { lock.unlock(); return }
        refreshing = true; lock.unlock()
        DispatchQueue.global(qos: .utility).async {
            let a = apiKey().flatMap { account(key: $0) }
            lock.lock(); refreshing = false; lock.unlock()
            if a != nil { DispatchQueue.main.async(execute: done) }
        }
    }

    /// GET /v1/user/subscription: (character_count, character_limit), nil without user_read. Off main.
    static func account(key: String) -> (used: Int, limit: Int)? {
        var req = URLRequest(url: URL(string: "https://api.elevenlabs.io/v1/user/subscription")!, timeoutInterval: 10)
        req.setValue(key, forHTTPHeaderField: "xi-api-key")
        let sem = DispatchSemaphore(value: 0)
        var out: (Int, Int)?
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            defer { sem.signal() }
            guard (resp as? HTTPURLResponse)?.statusCode == 200, let data,
                  let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let u = o["character_count"] as? Int, let l = o["character_limit"] as? Int, l > 0 else { return }
            out = (u, l)
        }.resume()
        sem.wait()
        if let out { lock.lock(); lastAccount = (out.0, out.1, Date()); lock.unlock() }
        return out
    }

    // MARK: ledger

    static func spent(month: String) -> Int {
        guard let d = try? Data(contentsOf: ledgerURL), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Int] else { return 0 }
        return o[month] ?? 0
    }

    static func record(month: String, credits: Int) {
        var o = ((try? Data(contentsOf: ledgerURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Int] }) ?? [:]
        o[month, default: 0] += credits
        if let d = try? JSONSerialization.data(withJSONObject: o, options: .sortedKeys) { try? d.write(to: ledgerURL, options: .atomic) }
    }

    // MARK: request

    /// The app is started by `open`: no shell env, so ~/Library/Application Support/meetingteam/secrets.env (0600) is read too. Never logged.
    static func apiKey() -> String? { secret("ELEVENLABS_API_KEY") }

    /// `name` from the environment, else from that file. Never logged.
    static func secret(_ name: String) -> String? {
        if let k = ProcessInfo.processInfo.environment[name], !k.isEmpty { return k }
        let f = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/meetingteam/secrets.env")
        guard let s = try? String(contentsOf: f, encoding: .utf8) else { return nil }
        for line in s.split(separator: "\n") {
            var l = line.trimmingCharacters(in: .whitespaces)
            if l.hasPrefix("export ") { l.removeFirst(7) }
            guard l.hasPrefix(name + "=") else { continue }
            let v = l.dropFirst(name.count + 1).trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
            return v.isEmpty ? nil : v
        }
        return nil
    }

    /// room.wav → AAC (billing is by duration: a smaller upload costs nothing), POST, (body, credits).
    private static func post(_ wav: URL, key: String, lang: String?, diarize: Bool, terms: [String], onAbort: () -> Void) -> (Data, Int?)? {
        let m4a = FileManager.default.temporaryDirectory.appendingPathComponent("meetingd-scribe-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: m4a) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
        p.arguments = ["-f", "m4af", "-d", "aac", "-b", "32000", wav.path, m4a.path]
        guard (try? p.run()) != nil else { return nil }
        p.waitUntilExit()
        guard p.terminationStatus == 0, let audio = try? Data(contentsOf: m4a) else { Log.line("scribe: ses sıkıştırılamadı"); return nil }

        let boundary = "meetingd-\(UUID().uuidString)"
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        field("model_id", "scribe_v3")                     // v1 is deprecated and takes no keyterms
        for t in terms { field("keyterms", t) }            // repeated parts (rare names come out right)
        field("diarize", diarize ? "true" : "false")
        field("tag_audio_events", "false")
        field("timestamps_granularity", "word")
        if let l = lang.flatMap({ ["tr": "tur", "en": "eng"][$0] }) { field("language_code", l) }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.m4a\"\r\nContent-Type: audio/mp4\r\n\r\n".utf8))
        body.append(audio)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var req = URLRequest(url: URL(string: "https://api.elevenlabs.io/v1/speech-to-text")!, timeoutInterval: 900)
        req.httpMethod = "POST"
        req.setValue(key, forHTTPHeaderField: "xi-api-key")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let sem = DispatchSemaphore(value: 0)
        var out: (Data, Int?)?
        let task = URLSession.shared.uploadTask(with: req, from: body) { data, resp, err in
            defer { sem.signal() }
            let h = resp as? HTTPURLResponse
            guard h?.statusCode == 200, let data else {
                // A timeout may still be billed: the request id lets the user check it.
                Log.line("scribe: istek başarısız (\(h?.statusCode ?? 0) \(err?.localizedDescription ?? "")) id=\(h?.value(forHTTPHeaderField: "request-id") ?? h?.value(forHTTPHeaderField: "x-trace-id") ?? "-"), Whisper kullanılıyor")
                return
            }
            out = (data, h?.value(forHTTPHeaderField: "character-cost").flatMap { Int($0) })
        }
        task.resume()
        if FinalTranscript.wait(sem) != .done { task.cancel(); onAbort(); return nil }
        return out
    }
}
