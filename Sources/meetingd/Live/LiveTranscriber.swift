import Foundation

struct LiveLine: Codable {
    let channel: String      // mic | system
    let t0_ms: Int
    let t1_ms: Int
    let text: String
    var speaker: String? = nil   // final pass, voice-based: "You" / "Speaker N" (Diarize)
}

/// L1: live chunks → the local STT server (127.0.0.1:5057, mlx-whisper, warm) → live.jsonl.
/// One request at a time (the server is serial anyway). If it falls behind, chunks
/// more than 90 s older than the newest are skipped: live text must stay *live*; the
/// canonical transcript is the post-meeting pass (P2).
/// shortcut: no echo dedupe yet (speaker → mic hears the other side too); needed before
/// L3 triage, harmless for the L1 display. Headphones recommended.
final class LiveTranscriber {
    // MEETINGD_STT_URL: tests only (point at a dead port to exercise the STT-down path).
    static let endpoint = URL(string: ProcessInfo.processInfo.environment["MEETINGD_STT_URL"] ?? "http://127.0.0.1:5057/")!
    private let dir: URL
    /// Before a meeting's language is known: "auto" (Whisper detects per chunk). The language is
    /// per meeting: picked at START or detected, then kept — no global setting.
    static var language: String { override ?? (Team.personal ? "auto" : Team.language) }
    /// In-memory only (--simulate --lang): must not stick to later runs.
    static var override: String?
    /// Sticky AUTO: once a channel's language is known, most chunks use it directly (fixed
    /// TR/EN is ~3× faster than auto on short chunks); every 4th chunk, or a suspect result,
    /// goes back to auto so a switch of language is still noticed.
    private var stickyLang: [String: String] = [:]   // queue only
    private var stickyCount: [String: Int] = [:]     // queue only
    /// This meeting's language once picked (manual) or detected. A detected lock leaves the "room"
    /// channel on auto: forced EN made Whisper silently TRANSLATE Turkish there.
    private var locked: (lang: String, manual: Bool)?   // guarded by lock
    /// Calendar hint (Acme → en, Globex → tr): fewer votes needed, never locks on its own.
    var prior: String? {
        get { lock.lock(); defer { lock.unlock() }; return _prior }
        set { lock.lock(); _prior = newValue; lock.unlock() }
    }
    private var _prior: String?                      // guarded by lock (set on main, read on the queue)
    private var votes: [String: Int] = [:]           // guarded by lock: "AUTO" clears them at once
    private var wrongRun = 0                         // guarded by lock
    private var checkCount = 0                       // queue only: every 4th chunk of a detected lock is checked
    private var checkWrong = 0                       // queue only: checks in a row that came back in the other language
    var onLanguage: ((String?, Bool) -> Void)?       // main: locked (lang, manual) / unlocked (nil)
    var onLanguageHint: ((String) -> Void)?          // main: the user's pick contradicts what is spoken (heard tr|en)

    /// "tr" | "en" locks (manual); "auto" unlocks and detects again.
    func setLanguage(_ l: String, manual: Bool = true) {
        lock.lock(); locked = l == "auto" ? nil : (l, manual); votes = [:]; wrongRun = 0; lock.unlock()
        Log.line("dil: \(l)\(manual ? "" : " (algılandı)")")
    }
    var current: String { lock.lock(); defer { lock.unlock() }; return locked?.lang ?? Self.language }
    var isManual: Bool { lock.lock(); defer { lock.unlock() }; return locked?.manual ?? false }
    /// The lock applies to every channel. A detected lock is checked every 4th chunk (auto) and
    /// dropped if those checks keep hearing the other language (a mixed room: forced EN would
    /// silently translate Turkish) — the room no longer pays auto's 2× on every chunk.
    private func base(for channel: String) -> String {
        lock.lock(); defer { lock.unlock() }
        return locked?.lang ?? Self.language
    }

    /// Undecided: each clean chunk of ≥ 4 words votes; lock at 4 votes (2 if the calendar agrees)
    /// with a 3:1 margin. A single "okay" in a Turkish meeting must not decide it.
    static func decide(_ votes: [String: Int], prior: String?) -> String? {
        for l in ["en", "tr"] {
            let mine = votes[l, default: 0], other = votes[l == "en" ? "tr" : "en", default: 0]
            if mine >= (prior == l ? 2 : 4), mine >= 3 * other { return l }
        }
        return nil
    }
    private func vote(_ clean: String) {
        guard Self.override == nil, EchoFilter.words(clean).count >= 4, let l = FinalTranscript.language(of: clean) else { return }
        lock.lock()
        guard locked == nil else { lock.unlock(); return }
        votes[l, default: 0] += 1
        let won = Self.decide(votes, prior: _prior) == l
        if won { locked = (l, false) }
        let tally = votes
        lock.unlock()
        guard won else { return }
        Log.line("dil algılandı: \(l) (oylar \(tally))")
        DispatchQueue.main.async { self.onLanguage?(l, false) }
    }
    private let queue = DispatchQueue(label: "meetingd.live")
    private let lock = NSLock()
    private var backlog: [ChunkRecord] = []      // guarded by lock
    private var busy = false                     // guarded by lock
    private var newestEnd = 0                    // guarded by lock
    private var stopped = false                  // guarded by lock
    private let out: FileHandle?
    var onLine: ((LiveLine) -> Void)?            // main thread
    var onHealth: ((String?) -> Void)?          // main thread: STT down / back
    private var failStreak = 0                  // drain queue only
    /// Live: skip chunks > 90 s behind. Off for --simulate, which feeds a whole meeting at once.
    var skipStale = true
    private var recentText: [String] = []        // queue only
    private let promptLock = NSLock()
    private var _prompt = ""
    /// Glossary hint for Whisper; set at START (attendees, prep terms), read per chunk.
    var prompt: String {
        get { promptLock.lock(); defer { promptLock.unlock() }; return _prompt }
        set { promptLock.lock(); _prompt = newValue; promptLock.unlock() }
    }
    private var processedCount = 0               // guarded by lock
    var processed: Int { lock.lock(); defer { lock.unlock() }; return processedCount }

    /// `lang`: this meeting's language, locked from the first chunk (nil = personal edition, detected).
    init(dir: URL, lang: String? = nil) {
        self.dir = dir
        locked = lang.map { ($0, true) }
        let url = dir.appendingPathComponent("live.jsonl")
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        out = try? FileHandle(forWritingTo: url)
        out?.seekToEndOfFile()                   // a resumed recording keeps its earlier lines
    }

    /// The model unloads after 10 min idle; load it while the detector is still deciding.
    func warmUp() {
        let url = dir.appendingPathComponent("chunks/warmup.wav")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? WavWriter.write([Float](repeating: 0, count: 8000), to: url)
        queue.async {
            let t = Date()
            _ = Self.transcribe(url, lang: self.current, timeout: 60)
            try? FileManager.default.removeItem(at: url)
            Log.line(String(format: "stt ısındı (%.1f s)", Date().timeIntervalSince(t)))
        }
    }

    func enqueue(_ r: ChunkRecord) {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return }
        backlog.append(r)
        newestEnd = max(newestEnd, r.t1_ms)
        if !busy { busy = true; queue.async { self.drain() } }
    }

    /// Non-blocking: an in-flight STT request may take seconds; finishing a recording
    /// (and quitting the app) must not wait for it. drain() re-checks `stopped` before writing.
    func stop() {
        lock.lock(); stopped = true; backlog = []; lock.unlock()
        queue.async { try? self.out?.close() }
    }

    private func drain() {
        while true {
            lock.lock()
            guard !stopped, !backlog.isEmpty else { busy = false; lock.unlock(); return }
            let r = backlog.removeFirst()
            let stale = skipStale && newestEnd - r.t1_ms > 90_000
            lock.unlock()
            // Counted once handled (every path), so --simulate never stops before the last line.
            defer { lock.lock(); processedCount += 1; lock.unlock() }
            if stale { Log.line("live: geride kaldı, atlandı \(r.file)"); continue }

            let t = Date()
            let wav = dir.appendingPathComponent(r.file)
            let lang = base(for: r.channel)
            var used = lang
            // A detected lock (not the user's pick): every 4th chunk goes out in auto, so a wrong lock is
            // noticed (forced EN on Turkish comes back as fluent English — no Turkish letters to spot).
            var checking = false
            if lang != "auto", Team.personal {     // the user's pick is checked too (a TR meeting set to EN)
                checkCount += 1
                if checkCount % 4 == 0 { used = "auto"; checking = true }
            }
            // "room" (in person): several people, mixed languages on one channel — a sticky guess made
            // Whisper TRANSLATE Turkish into English. Auto every chunk there.
            if lang == "auto", r.channel != "room", let s = stickyLang[r.channel] {
                let n = stickyCount[r.channel, default: 0] + 1
                stickyCount[r.channel] = n
                if n % 4 != 0 { used = s }
            }
            let hint = prompt
            guard var text = Self.transcribe(wav, lang: used, timeout: 30, prompt: hint, mode: .live) else {
                // STT down: audio is still recorded (final pass re-transcribes), but say so once.
                failStreak += 1
                if failStreak == 3 { DispatchQueue.main.async { self.onHealth?("speech recognition is not responding (:5057) — audio is still being recorded, the transcript will be made later") } }
                continue
            }
            if failStreak >= 3 { DispatchQueue.main.async { self.onHealth?(nil) } }
            failStreak = 0
            if used != lang, !checking, Self.suspect(text) || Self.wrongLanguage(text, used: used) {   // sticky guess was wrong: back to auto
                stickyLang[r.channel] = nil
                if let a = Self.transcribe(wav, lang: "auto", timeout: 30, prompt: hint, mode: .live) { text = a; used = "auto" }
            }
            // AUTO on 3–5 s of fast casual Turkish guessed Korean/Chinese/English garbage.
            // Meetings are TR/EN only: non-Latin script → redo as TR once.
            if lang == "auto", Self.suspect(text) {
                // Redo in the language the meeting has been in lately (TR if nothing yet).
                let recentLang = FinalTranscript.language(of: recentText.suffix(6).joined(separator: " ")) ?? "tr"
                if let again = Self.transcribe(wav, lang: recentLang, timeout: 30, prompt: hint, mode: .live), !Self.suspect(again) {
                    text = again; used = recentLang
                } else if Self.hasForeignScript(text) {
                    Log.line("live: dil tutmadı, atlandı \(r.file)"); continue
                }   // else: Latin text that only *looked* odd ("Login page deployment failed") — keep it
            }
            let joined = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }.joined(separator: " ")
            var clean = Self.collapseRepeats(Self.stripHallucinations(Glossary.stripLeadingLeak(joined)))
            if Glossary.isLeak(clean, prompt: hint) { clean = "" }      // Whisper echoing the prompt on near-silence
            guard !clean.isEmpty else { continue }
            lock.lock(); let gone = stopped; lock.unlock()
            if gone { busy = false; return }
            if lang == "auto", !Self.suspect(clean), let l = FinalTranscript.language(of: clean) { stickyLang[r.channel] = l }
            if lang == "auto" { if used == "auto" { vote(clean) } }   // sticky echoes (forced) never vote
            else {
                // Locked but the text keeps looking wrong: say so once; never flip silently.
                let warn: Bool
                if checking {
                    let other = EchoFilter.words(clean).count >= 4 && FinalTranscript.language(of: clean).map { $0 != lang } == true
                    checkWrong = other ? checkWrong + 1 : 0
                    let manual = isManual
                    warn = other && checkWrong == 2 && manual   // his pick: tell him, never switch it
                    if warn, let heard = FinalTranscript.language(of: clean) { DispatchQueue.main.async { self.onLanguageHint?(heard) } }
                    if other && checkWrong == 2 && !manual {     // detected, and wrong twice: back to detecting
                        lock.lock(); if locked?.manual == false { locked = nil; votes = [:] }; lock.unlock()
                        checkWrong = 0
                        Log.line("dil kilidi kaldırıldı: kontrol parçaları başka dil duydu (karışık toplantı?)")
                        DispatchQueue.main.async { self.onLanguage?(nil, false) }
                    }
                } else {
                    let off = Self.suspect(clean) || Self.wrongLanguage(clean, used: lang)
                    lock.lock(); wrongRun = off ? wrongRun + 1 : 0; let run = wrongRun; lock.unlock()
                    warn = off && run == 3
                }
                if warn {
                    let name = Team.languageName(lang), place = Team.personal ? "in the panel" : "from the menu (Meeting language)"
                    DispatchQueue.main.async { self.onHealth?("language \(name) is selected but the speech seems to be in another language — change it \(place)") }
                }
            }
            recentText.append(clean)
            if recentText.count > 12 { recentText.removeFirst() }
            let line = LiveLine(channel: r.channel, t0_ms: r.t0_ms, t1_ms: r.t1_ms, text: clean)
            if var d = try? JSONEncoder().encode(line) { d.append(0x0A); try? out?.write(contentsOf: d) }
            let lag = Date().timeIntervalSince(t)
            if lag > 5 { Log.line(String(format: "live: stt yavaş %.1f s (%@)", lag, r.file)) }
            DispatchQueue.main.async { self.onLine?(line) }
        }
    }

    /// Whisper's stock phrases on silence/noise (YouTube outro captions it was trained on).
    static func isHallucination(_ s: String) -> Bool { stripHallucinations(s).isEmpty }

    /// Hangul, CJK, kana, Cyrillic, Arabic, Hebrew, Thai, Devanagari…: anything a TR/EN
    /// meeting can't contain.
    static func hasForeignScript(_ s: String) -> Bool {
        s.unicodeScalars.contains { u in
            switch u.value {
            case 0x0370...0x03FF, 0x0400...0x052F, 0x0590...0x06FF, 0x0900...0x0DFF, 0x0E00...0x0E7F,
                 0x1100...0x11FF, 0x3040...0x30FF, 0x3130...0x318F, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xAC00...0xD7AF:
                return true
            default: return false
            }
        }
    }

    /// Decoded in the wrong language: Turkish letters in an "English" result ("fatura gönderdi
    /// that one…" — a Turkish speaker on an English-sticky channel), or an
    /// English-looking result forced through "tr".
    static func wrongLanguage(_ s: String, used: String) -> Bool {
        if used == "en" { return s.contains { "çğıöşüÇĞİÖŞÜ".contains($0) } }
        if used == "tr" { return FinalTranscript.language(of: s) == "en" && !s.contains { "çğıöşüÇĞİÖŞÜ".contains($0) } }
        return false
    }

    /// AUTO guessed wrong: non-Latin script, or ≥ 3 words that look neither Turkish nor English
    /// (a jumble of languages decoded from noise).
    static func suspect(_ s: String) -> Bool {
        hasForeignScript(s) || (EchoFilter.words(s).count >= 3 && FinalTranscript.language(of: s) == nil)
    }

    /// "Kaydedildi, kaydedildi, kaydedildi, kaydedildi" → "Kaydedildi": Whisper loops on unclear audio.
    static func collapseRepeats(_ s: String) -> String {
        var out = s
        for n in (1...4).reversed() {                      // phrases of up to 4 words
            let w = #"[\p{L}\p{N}'’]+"#
            let phrase = "(" + Array(repeating: w, count: n).joined(separator: #"\s+"#) + ")"
            let re = try! NSRegularExpression(pattern: phrase + #"(?:[\s,.;!?…-]+\1\b){2,}"#, options: [.caseInsensitive])
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1")
        }
        return dropLoops(out)
    }

    /// Longer loops the regex above can't see (a 10-word sentence written
    /// ×10 from 3 s of audio): ≥ 5 identical words again later in one
    /// piece (2–24 s) is Whisper repeating itself, not speech. Keep the first, drop every later copy
    /// and a cut-off copy at the very end ("…sayfa açıldı. Sayfa aç").
    static func dropLoops(_ s: String) -> String {
        var toks: [(o: String, k: String)] = []
        for w in s.split(whereSeparator: \.isWhitespace) {
            let k = String(w.lowercased(with: Locale(identifier: "tr_TR")).filter { $0.isLetter || $0.isNumber })
            if k.isEmpty, !toks.isEmpty { toks[toks.count - 1].o += " " + w } else { toks.append((String(w), k)) }
        }
        guard toks.count >= 10 else { return s }
        var removed: [[String]] = []
        search: while true {
            let keys = toks.map(\.k)
            for n in stride(from: min(30, keys.count / 2), through: 5, by: -1) {
                var first: [String: Int] = [:]
                for i in 0...(keys.count - n) {
                    let g = keys[i..<i + n].joined(separator: " ")
                    if let f = first[g] {
                        guard i >= f + n else { continue }     // overlapping self-similar run, not a copy
                        let p = Array(keys[i..<i + n])
                        toks.removeSubrange(i..<i + n); removed.append(p)
                        // What's left is the start of yet another copy, cut off: drop it too.
                        let rest = toks[i...].map(\.k)
                        if !rest.isEmpty, rest.count <= n,
                           zip(rest.indices, rest).allSatisfy({ j, t in j == rest.count - 1 ? p[j].hasPrefix(t) : p[j] == t }) {
                            toks.removeSubrange(i...)
                        }
                        continue search
                    }
                    first[g] = i
                }
            }
            break
        }
        guard !removed.isEmpty else { return s }
        let keys = toks.map(\.k)
        cut: for p in removed {
            guard keys.count >= p.count, let f = (0...(keys.count - p.count)).first(where: { Array(keys[$0..<$0 + p.count]) == p }) else { continue }
            for k in stride(from: min(p.count - 1, keys.count - f - p.count), through: 1, by: -1) {
                let tail = Array(keys.suffix(k))
                if zip(tail.indices, tail).allSatisfy({ i, t in i == k - 1 ? p[i].hasPrefix(t) : p[i] == t }) {
                    toks.removeLast(k); break cut
                }
            }
        }
        return toks.map(\.o).joined(separator: " ")
    }

    /// Remove the stock phrases wherever they sit (they also get glued in front of real
    /// speech: "abone ol abone ol sipariş sayfası…"), then drop what's left if it's only
    /// punctuation.
    static func stripHallucinations(_ s: String) -> String {
        var out = s
        for p in hallucinationPatterns {
            out = p.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: " ")
        }
        // Whisper's sound annotations: [Müzik], (gürültü), ♪, *alkış*
        out = out.replacingOccurrences(of: #"[\[\(\*][^\]\)\*]{0,30}[\]\)\*]|[♪♫]+"#, with: " ", options: .regularExpression)
        out = out.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
            // Trim spaces and stray *leading* punctuation only: the closing "?" / "." is content
            // (it carried question detection and sentence ends; trimming it broke both).
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while let f = out.first, ",.;:-–—…".contains(f) { out.removeFirst() }
        out = out.trimmingCharacters(in: .whitespacesAndNewlines)
        if out.allSatisfy({ $0.isPunctuation || $0.isWhitespace }) { return "" }
        // Only filler left ("hmm", "ıı", "eee", "tık")? Real short answers (evet, tamam, ok) stay.
        let words = out.lowercased(with: Locale(identifier: "tr_TR"))
            .split { !$0.isLetter }.map(String.init)
        if !words.isEmpty, words.allSatisfy({ fillers.contains($0) }) { return "" }
        return out.count < 2 ? "" : out
    }
    private static let fillers: Set<String> = ["hmm", "hm", "mm", "mhm", "ıı", "ııı", "ıh", "eee", "ee", "aa", "aaa",
                                                "uh", "um", "uhm", "ah", "oh", "tık", "tak", "tık tık", "çıt", "şş", "pff", "of"]
    private static let hallucinationPatterns: [NSRegularExpression] = [
        #"(abone ol(un|mayı unutmayın)?[\s.,!]*)+"#, #"[iİ]zlediğiniz için teşekkür ederi[mz][\s.,!]*"#,
        #"altyazı:?\s*m\.?\s*k\.?[\s.,!]*"#, #"(thanks|thank you) for watching[\s.,!]*"#, #"please subscribe[\s.,!]*"#,
    ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    /// POST the WAV path (the server reads the file itself). nil on any failure.
    /// The server is HTTP/1.0 and closes each connection; URLSession sometimes reuses the
    /// dead one and gets -1005 (connection lost) → one retry.
    /// `live`: 15 s audio context (~2× faster, a little less accurate; the final pass redoes every
    /// chunk at full context). `final`: temperature 0 (same text, no 13 s fallback loops on a wrong
    /// language). Older servers ignore both headers.
    enum Mode { case plain, live, final }

    /// Final pass with each word's time (seconds from the file's start), for who-said-what (Diarize).
    static func words(_ wav: URL, lang: String, prompt: String = "", timeout: TimeInterval = 90) -> (text: String, words: [(String, Double, Double)])? {
        var req = URLRequest(url: endpoint, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue(lang, forHTTPHeaderField: "X-Lang")
        req.setValue("0", forHTTPHeaderField: "X-Temp")
        req.setValue("1", forHTTPHeaderField: "X-Words")
        if !prompt.isEmpty { req.setValue(Data(prompt.utf8).base64EncodedString(), forHTTPHeaderField: "X-Prompt-B64") }
        req.httpBody = Data(wav.path.utf8)
        let sem = DispatchSemaphore(value: 0)
        var out: (String, [(String, Double, Double)])?
        let task = URLSession.shared.dataTask(with: req) { data, resp, _ in
            defer { sem.signal() }
            guard (resp as? HTTPURLResponse)?.statusCode == 200, let data,
                  let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let text = o["text"] as? String,
                  let ws = o["words"] as? [[Any]] else { return }       // an older server: no words → caller falls back
            out = (text, ws.compactMap { w in
                guard w.count == 3, let t = w[0] as? String, let a = (w[1] as? NSNumber)?.doubleValue, let b = (w[2] as? NSNumber)?.doubleValue else { return nil }
                return (t, a, b)
            })
        }
        task.resume()
        if FinalTranscript.wait(sem) != .done { task.cancel(); return nil }
        return out
    }
    /// The STT server answers at all (any HTTP status). Blocking, ≤ 2 s.
    static func reachable() -> Bool {
        var req = URLRequest(url: endpoint, timeoutInterval: 2)
        req.httpMethod = "GET"
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        URLSession.shared.dataTask(with: req) { _, resp, _ in ok = resp is HTTPURLResponse; sem.signal() }.resume()
        _ = sem.wait(timeout: .now() + 3)
        return ok
    }

    /// Is this language's model on disk? The server starts the download if not. Blocking, ≤ 5 s.
    /// nil: no answer (down, or busy transcribing). A server from before this call answers 501 → "outdated".
    static func modelState(_ lang: String) -> String? {
        let req = URLRequest(url: URL(string: "model?lang=\(lang)", relativeTo: endpoint)!, timeoutInterval: 5)
        let sem = DispatchSemaphore(value: 0)
        var out: String?
        URLSession.shared.dataTask(with: req) { data, resp, err in
            defer { sem.signal() }
            guard let code = (resp as? HTTPURLResponse)?.statusCode else {
                if (err as? URLError)?.code == .timedOut { out = "busy" }     // it serves one request at a time; nil = nobody there
                return
            }
            out = code == 200 ? data.map { String(decoding: $0, as: UTF8.self) } : "outdated"
        }.resume()
        sem.wait()
        return out
    }

    static func transcribe(_ wav: URL, lang: String, timeout: TimeInterval, prompt: String = "", mode: Mode = .plain) -> String? {
        var lost = false
        if let r = post(wav, lang: lang, timeout: timeout, prompt: prompt, mode: mode, lost: &lost) { return r }
        guard lost else { return nil }
        var again = false
        return post(wav, lang: lang, timeout: timeout, prompt: prompt, mode: mode, lost: &again)
    }

    private static func post(_ wav: URL, lang: String, timeout: TimeInterval, prompt: String, mode: Mode, lost: inout Bool) -> String? {
        var req = URLRequest(url: endpoint, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue(lang, forHTTPHeaderField: "X-Lang")
        switch mode {
        case .live: req.setValue("15", forHTTPHeaderField: "X-Context"); req.setValue("0", forHTTPHeaderField: "X-Temp")
        case .final: req.setValue("0", forHTTPHeaderField: "X-Temp")
        case .plain: break
        }
        // Glossary as Whisper initial_prompt (stt_server.py; older servers ignore it).
        if !prompt.isEmpty { req.setValue(Data(prompt.utf8).base64EncodedString(), forHTTPHeaderField: "X-Prompt-B64") }
        req.httpBody = Data(wav.path.utf8)
        let sem = DispatchSemaphore(value: 0)
        var result: String?
        var connectionLost = false
        let task = URLSession.shared.dataTask(with: req) { data, resp, err in
            defer { sem.signal() }
            if let err = err as? URLError, err.code == .networkConnectionLost { connectionLost = true; return }
            if let err { Log.line("stt hatası: \(err.localizedDescription)"); return }
            guard (resp as? HTTPURLResponse)?.statusCode == 200, let data else {
                Log.line("stt hatası: HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1)"); return
            }
            result = String(decoding: data, as: UTF8.self)
        }
        task.resume()
        if FinalTranscript.wait(sem) != .done { task.cancel(); return nil }
        lost = connectionLost
        return result
    }
}
