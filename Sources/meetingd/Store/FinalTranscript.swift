import Foundation

/// After a meeting: the canonical transcript. Every chunk is transcribed again, this time
/// with a fixed language — the one its live text was in (AUTO on short chunks guessed
/// wrong languages; fixed TR/EN is also 2–4× faster). Echo is removed, consecutive lines
/// of the same speaker are joined, and the result goes to
///   <meeting dir>/transcript.md, the vault copy vault/meetings/<id>.md (text only),
///   and the tablet JSON (vault/meetings/<id>.json: lines replaced, cards kept).
/// Runs off the main thread; the live text stays as a fallback if STT is down.
enum FinalTranscript {
    static let queue: DispatchQueue = {
        let q = DispatchQueue(label: "meetingd.final", qos: .utility); q.setSpecific(key: onQueue, value: true); return q
    }()
    private static let onQueue = DispatchSpecificKey<Bool>()
    private static var current: URL?            // the running pass's dir; touched on `queue` only

    /// Asked twice a second while a Claude call runs (minutes). On this queue the waiting deletions run now;
    /// true = the pass's own meeting is gone, its call can stop. Every caller re-reads its export after the call.
    static func interrupted() -> Bool {
        guard DispatchQueue.getSpecific(key: onQueue) == true else { return false }
        return current.map(deleted) ?? { Deletion.drain(); return false }()
    }
    enum Waited { case done, timedOut, deleted }
    /// Every long wait a pass can make (Claude, Whisper, speakers, upload) goes through here.
    static func wait(_ s: DispatchSemaphore, timeout: TimeInterval = .infinity) -> Waited {
        let until = Date().addingTimeInterval(min(timeout, 86_400))
        while s.wait(timeout: .now() + 0.5) == .timedOut {
            if interrupted() { return .deleted }
            if Date() > until { return .timedOut }
        }
        return .done
    }

    static func run(dir: URL, exportDir: URL? = nil, transcribe: ((URL, String) -> String?)? = nil,
                    done: ((URL?) -> Void)? = nil) {
        // Default: the local STT with this meeting's glossary hint.
        let meta = (try? Data(contentsOf: dir.appendingPathComponent("meeting.json"))).flatMap { try? JSONDecoder().decode(MeetingMeta.self, from: $0) }
        // A test recording keeps its test folder even if exportDir was reset since (a
        // restart can re-finalize test meetings). Gone → skip.
        let testDir = meta?.export_dir.map { URL(fileURLWithPath: $0, isDirectory: true) }
        if exportDir == nil, let t = testDir, !FileManager.default.fileExists(atPath: t.path) {
            Log.line("son geçiş atlandı \(dir.lastPathComponent): test klasörü yok (\(t.path))"); done?(nil); return
        }
        let exportDir = exportDir ?? testDir ?? MeetingExport.dir
        let hint = Glossary.prompt(attendees: meta?.calendar?.attendees ?? [], pack: nil, lang: Team.language(of: meta))
        // Same leak filters as the live path: a near-silent chunk can echo the hint ("the user, Acme, …").
        let cloud = transcribe == nil            // tests and custom STT never reach ElevenLabs
        let transcribe = transcribe ?? {
            LiveTranscriber.transcribe($0, lang: $1, timeout: 60, prompt: hint, mode: .final).map(Glossary.stripLeadingLeak)
                .flatMap { Glossary.isLeak($0, prompt: hint) ? nil : $0 }
        }
        queue.async {
            Deletion.drain()
            current = dir; defer { current = nil }
            // Queued twice (catch-up timer while the end-of-meeting pass ran): the second finds it done.
            let fm = FileManager.default
            if done == nil, fm.fileExists(atPath: dir.appendingPathComponent("transcript.md").path),
               !fm.fileExists(atPath: dir.appendingPathComponent("summary-pending").path) { return }
            let out = build(dir: dir, exportDir: exportDir, transcribe: transcribe, summarize: Summary.claude, scribe: cloud)
            // Every path (end of meeting, catch-up, import) gets the same after-steps, in order, on this
            // serial queue. Tablet meetings tidy and finish after their cards exist (TabletImport.makeCards).
            if out != nil {
                let url = exportDir.appendingPathComponent("\(dir.lastPathComponent).json")
                if Team.personal { PostMeeting.translate(url) }
                let cardsPending = fm.fileExists(atPath: dir.appendingPathComponent("cards-pending").path)
                if !cardsPending { PostMeeting.tidyCards(url) }
                Titles.nameFromSummary(dir.lastPathComponent, in: exportDir)
                if !cardsPending { PostMeeting.markDone(url, dir: dir) }
                if deleted(dir) { DispatchQueue.main.async { done?(nil) }; return }
                // Its new Defter entries against the earlier ones (narrow; the weekly review is the full one).
                let id = dir.lastPathComponent
                if Team.personal { LedgerReview.queue.async { LedgerReview.runMeeting(id, in: exportDir); Topics.runMeetingAsync(id, in: exportDir) { Translations.sweepAsync() } } }   // then the tree
                else if Team.background("toplantı sonrası defter") { LedgerReview.queue.async { LedgerReview.runMeeting(id, in: exportDir); Topics.runMeetingAsync(id, in: exportDir) } }   // then the tree (no translations in team)
            }
            DispatchQueue.main.async { done?(out) }
        }
    }

    /// TR/EN guess from text: Turkish letters or common Turkish words vs English stopwords.
    static func language(of s: String) -> String? {
        let w = EchoFilter.words(s)
        guard !w.isEmpty else { return nil }
        let tr: Set<String> = ["ve", "bir", "bu", "ne", "mi", "mı", "mu", "mü", "için", "ama", "da", "de", "ben", "sen", "biz",
                               "var", "yok", "evet", "hayır", "tamam", "şey", "çok", "gibi", "olarak", "daha", "nasıl",
                               "neden", "şimdi", "sonra", "zaten", "yani", "o", "şu", "kadar", "hem", "ile", "değil", "olur"]
        let en: Set<String> = ["the", "and", "is", "to", "we", "you", "that", "it", "of", "in", "this", "what", "can",
                               "are", "be", "have", "do", "not", "for", "with", "so", "yeah", "okay", "on", "at", "our",
                               "i", "my", "a", "an", "will", "would", "should", "great", "good", "thanks", "thank", "yes",
                               "no", "if", "then", "there", "here", "they", "he", "she", "was", "were", "just", "let", "lets",
                               "everyone", "team", "job", "sure", "right", "hi", "hello", "please", "need", "also", "how",
                               "why", "when", "who", "which", "next", "week", "today", "tomorrow", "about", "from", "but"]
        let trScore = w.filter { tr.contains($0) }.count + s.filter { "çğıöşüÇĞİÖŞÜ".contains($0) }.count
        let enScore = w.filter { en.contains($0) }.count
        if trScore == 0 && enScore == 0 { return nil }
        return trScore >= enScore ? "tr" : "en"
    }

    /// Rebuild chunks/ and chunks.jsonl from the channel WAVs (the full record) with today's chunker:
    /// a live pass that dropped speech (quiet room under the old gate) can be redone
    /// with `--rechunk <dir>` then `--final <dir> <vault>`. The old log stays as chunks.jsonl.bak.
    static func rechunk(dir: URL) -> Int {
        let fm = FileManager.default, log = dir.appendingPathComponent("chunks.jsonl")
        let bak = dir.appendingPathComponent("chunks.jsonl.bak")
        if fm.fileExists(atPath: log.path), !fm.fileExists(atPath: bak.path) { try? fm.copyItem(at: log, to: bak) }
        try? fm.createDirectory(at: dir.appendingPathComponent("chunks"), withIntermediateDirectories: true)
        var out = "", n = 0
        for name in ["room", "mic", "system"] {
            guard let s = Simulate.samples(dir.appendingPathComponent("\(name).wav")) else { continue }
            var ch = Chunker()
            if name == "room" { ch.rmsGate = Chunker.roomGate }
            // No live latency here: longer pieces (up to 24 s, Whisper's window is 30) mean fewer
            // mid-word cuts in continuous speech.
            ch.minSeconds = 4; ch.maxSeconds = 24; ch.silenceToClose = 0.5
            var cs = stride(from: 0, to: s.count, by: 16000).flatMap { ch.feed(Array(s[$0 ..< min($0 + 16000, s.count)])) }
            if let c = ch.flush() { cs.append(c) }
            for c in cs {
                let t0 = c.startSample * 1000 / 16000, t1 = (c.startSample + c.samples.count) * 1000 / 16000
                let file = "chunks/\(name)-\(String(format: "%08d", t0)).wav"
                guard (try? WavWriter.write(c.samples, to: dir.appendingPathComponent(file))) != nil,
                      let j = try? JSONEncoder().encode(ChunkRecord(channel: name, t0_ms: t0, t1_ms: t1, file: file)) else { continue }
                out += String(decoding: j, as: UTF8.self) + "\n"; n += 1
            }
        }
        guard n > 0 else { return 0 }                                   // nothing found: keep the old log
        try? out.write(to: log, atomically: true, encoding: .utf8)
        return n
    }

    /// A safe point of the pass: waiting deletions run now. true = this meeting was one of them, stop.
    private static func deleted(_ dir: URL) -> Bool {
        Deletion.drain()
        return !FileManager.default.fileExists(atPath: dir.appendingPathComponent("meeting.json").path)
    }

    static func build(dir: URL, exportDir: URL, transcribe: (URL, String) -> String?,
                      summarize: ((String) -> String?)? = nil, lang: String? = nil, scribe: Bool = false) -> URL? {
        let fm = FileManager.default
        guard let meta = (try? Data(contentsOf: dir.appendingPathComponent("meeting.json")))
                .flatMap({ try? JSONDecoder().decode(MeetingMeta.self, from: $0) }) else { return nil }
        guard let sp = speech(dir: dir, meta: meta, lang: lang, transcribe: transcribe, scribe: scribe) else { return nil }
        var lines = sp.lines
        let dominant = sp.dominant, redone = sp.redone, chunks = sp.chunks
        // Meetings folded into this one (--merge-meetings): their cached speech, shifted onto this timeline. Never uploads.
        var partScreens: [(ScreenSnap, URL)] = [], partCards = ""
        for (pid, pd, pm) in parts(of: meta, dir: dir) {
            let off = Int(pm.started_at - meta.started_at)
            let tag = pm.app == "In person" ? "Room" : pm.app
            if let ps = speech(dir: pd, meta: pm, lang: nil, transcribe: transcribe, scribe: false, part: true) {
                lines += ps.lines.map { l in
                    LiveLine(channel: l.channel, t0_ms: l.t0_ms + off, t1_ms: l.t1_ms + off, text: l.text,
                             speaker: l.speaker.map { "\(tag) · \($0)" } ?? (l.channel == "mic" ? "You" : tag))
                }
            }
            partScreens += ((try? String(contentsOf: pd.appendingPathComponent("screen.jsonl"), encoding: .utf8)) ?? "")
                .split(separator: "\n").compactMap { try? JSONDecoder().decode(ScreenSnap.self, from: Data($0.utf8)) }
                .filter { fm.fileExists(atPath: pd.appendingPathComponent($0.file).path) }
                .map { (ScreenSnap(t_ms: $0.t_ms + off, file: "\(pid)/\($0.file)", text: $0.text), pd.appendingPathComponent($0.file)) }
            let pc = PageBuilder.publicMinutes((try? String(contentsOf: pd.appendingPathComponent("minutes.md"), encoding: .utf8)) ?? "")
            if !pc.isEmpty { partCards += "\n\n## From the \(tag) part (\(MeetingRef.ref(pid) ?? pid))\n\n" + pc.replacingOccurrences(of: "# Live minutes", with: "") }
            Log.line("son geçiş: \(pid) bu toplantıya katıldı (\(off / 1000) sn)")
        }
        if deleted(dir) { return nil }
        lines = EchoFilter.dedupe(lines.sorted { $0.t0_ms < $1.t0_ms })
        let paras = joinTurns(lines)
        let other = meta.app == "In person" ? nil : Speaker.otherName(meta.calendar?.attendees ?? [])   // 1:1 → a name

        let start = Date(timeIntervalSince1970: Double(meta.started_at) / 1000)
        let clock = DateFormatter(); clock.dateFormat = "HH:mm:ss"
        let day = DateFormatter(); day.dateFormat = "yyyy-MM-dd HH:mm"
        let title = Titles.load(in: exportDir)[meta.id] ?? MeetingExport.cleanTitle(meta.calendar?.title ?? meta.window_title ?? meta.app)   // a rename survives reruns
        let cards = PageBuilder.publicMinutes((try? String(contentsOf: dir.appendingPathComponent("minutes.md"), encoding: .utf8)) ?? "") + partCards
        func at(_ ms: Int) -> String { clock.string(from: start.addingTimeInterval(Double(ms) / 1000)) }

        // Screen: kept frames (with their OCR) and the share time-lapse. Copied next to the
        // vault transcript (<exportDir>/<id>/…) so the note and the tablet can show them.
        let ocrShots = ((try? String(contentsOf: dir.appendingPathComponent("screen.jsonl"), encoding: .utf8)) ?? "")
            .split(separator: "\n").compactMap { try? JSONDecoder().decode(ScreenSnap.self, from: Data($0.utf8)) }
            .filter { fm.fileExists(atPath: dir.appendingPathComponent($0.file).path) }
        let shots = ocrShots.map { ($0, dir.appendingPathComponent($0.file)) } + partScreens
        let screens = shots.map(\.0).sorted { $0.t_ms < $1.t_ms }
        let assets = exportDir.appendingPathComponent(meta.id, isDirectory: true)
        for (s, src) in shots {
            let to = assets.appendingPathComponent(s.file)
            try? fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: to); try? fm.copyItem(at: src, to: to)
        }

        // Detailed summary at the top (Opus, from the clean transcript + cards + screen text).
        var summaryMD: String?
        if let summarize {
            var input = "MEETING: \(title) — \(day.string(from: start)) (\(meta.app))\n"
            if let a = meta.calendar?.attendees, !a.isEmpty { input += "ATTENDEES: \(a.joined(separator: ", "))\n" }
            input += "SUMMARY LANGUAGE: \(Team.languageName(Team.personal ? "en" : dominant))\n"
            let voices = paras.contains { $0.speaker != nil }
            let voiceNote = "speakers were separated by VOICE: \"Sen\" = the user; names (e.g. Dana) matched voices the user named earlier, use that name; \"Speaker N\" is the same person throughout this meeting but the NAME IS UNKNOWN — do not give a name unless the transcript says it explicitly, and do not write \"Speaker N\" as an owner in the ledger"
            input += meta.app == "In person"
                ? (voices ? "\nTRANSCRIPT (in-person meeting, single microphone; \(voiceNote)):\n"
                          : "\nTRANSCRIPT (in-person meeting, single microphone: Oda = everyone in the room, the user included; there is NO speaker separation, do not guess who said what):\n")
                : voices ? "\nTRANSCRIPT (Sen = the user; for the other side \(voiceNote)):\n"
                : "\nTRANSCRIPT (Sen = the user, \(other ?? "Them") = \(other == nil ? "the others" : "the other side, one-to-one meeting")):\n"
            input += paras.map { "[\(at($0.t0_ms))] \($0.speaker ?? Speaker.label($0.channel, other: other)): \($0.text)" }.joined(separator: "\n")
            if !cards.isEmpty { input += "\n\nCARDS THE ASSISTANT PRODUCED DURING THE MEETING:\n\(cards)" }
            let bms = marks("bookmarks.jsonl").compactMap(\.t_ms)
            if !bms.isEmpty {
                input += "\n\nBOOKMARKED: İŞARETLEDİĞİ ANLAR / MOMENTS THE USER BOOKMARKED AS IMPORTANT (highlight them in the summary):\n" + bms.map { t in
                    let near = paras.filter { abs($0.t0_ms - t) < 45_000 }.map { "\($0.speaker ?? Speaker.label($0.channel, other: other)): \($0.text)" }
                    return "[\(at(t))] " + near.joined(separator: " / ")
                }.joined(separator: "\n")
            }
            if !screens.isEmpty {
                input += "\n\nEKRANDA GÖSTERİLENLER (OCR) / SHOWN ON SCREEN:\n" + screens.filter { !$0.text.isEmpty }.map { "[\(at($0.t_ms))] \($0.text.prefix(1200))" }.joined(separator: "\n---\n")
            }
            // Open ledger items for these people/company: the summary can say what was closed.
            let org = Topics.Tree(Topics.loadAll(in: exportDir)).firma(of: meta.id).flatMap(Org.init(rawValue:))   // set by hand wins
                ?? Org.classify(windowTitle: meta.window_title, event: meta.calendar.map {
                CalEvent(id: $0.event_id, title: $0.title, calendar: $0.calendar, start: start, end: start, appHint: nil, attendees: $0.attendees) })
            let open = Ledger.relevant(org: org, title: title, attendees: meta.calendar?.attendees ?? [], excluding: meta.id,
                                       limit: 25, entries: Ledger.loadAll(in: exportDir))
            if !open.isEmpty { input += "\n\nOPEN ITEMS FROM EARLIER MEETINGS (say in the summary if one was closed in this meeting):\n" + Ledger.lines(open) }
            if let n = meta.owner_note, !n.isEmpty {
                input += "\n\nTHE USER'S PRE-MEETING NOTE (written by them): \(n.prefix(3000))\nIf questions/topics in this note were not covered in the meeting, list them in the summary as \"Left open from your note\" and add each to the ledger as açık-soru."
            }
            let pending = dir.appendingPathComponent("summary-pending")
            let rawSummary = summarize(String(input.prefix(180_000)))
            if deleted(dir) { return nil }
            if rawSummary == nil { fm.createFile(atPath: pending.path, contents: nil) }   // catch-up retries it
            else { try? fm.removeItem(at: pending) }
            if let raw = rawSummary {
                let (sum, ledger) = Summary.split(raw)
                summaryMD = sum
                if let ledger {
                    let iso = ISO8601DateFormatter(); iso.timeZone = .current
                    let entries = Ledger.parse(ledger, meetingID: meta.id, at: iso.string(from: start), org: org, title: title,
                                               attendees: meta.calendar?.attendees ?? [])
                    Ledger.replace(meetingID: meta.id, with: entries, at: exportDir.appendingPathComponent(Ledger.fileName))
                    // A re-run of a meeting finalized before per-machine files: drop its old copy there.
                    let legacy = exportDir.appendingPathComponent("ledger.jsonl")
                    if Ledger.load(from: legacy).contains(where: { $0.meeting_id == meta.id }) { Ledger.replace(meetingID: meta.id, with: [], at: legacy) }
                    // Only ids it was shown. A decision is never closed: what happened to it becomes a note,
                    // its history; archiving is by hand. Dated at the meeting's start, so a re-run writes the same note again (idempotent).
                    var closed: [String] = []
                    let still = Set(Ledger.loadAll(in: exportDir).map(\.id))   // a meeting deleted during the call took its entries along
                    for l in Ledger.later(ledger) {
                        guard let e = open.first(where: { $0.id == l.id }), still.contains(e.id) else { continue }
                        if e.kind == "karar" || l.kind == "değişti" {
                            let how = l.how.isEmpty ? (l.kind == "kapandı" ? (Team.personal ? "kapandı olarak geçti" : "mentioned as closed") : (Team.personal ? "değişti" : "changed")) : l.how
                            LedgerNotes.add(e, text: String("\(MeetingRef.ref(meta.id) ?? meta.id) · \(how)".prefix(300)), ek: meta.id, in: exportDir, now: start)
                        } else { Ledger.setStatus(id: e.id, done: true, in: exportDir); closed.append(e.id) }
                    }
                    Log.line("defter: \(meta.id) → \(entries.count) madde\(closed.isEmpty ? "" : ", \(closed.count) eski madde kapandı")")
                }
            }
        }

        var md = """
        ---
        type: meeting-transcript
        ref: \(MeetingRef.ref(meta.id) ?? meta.id)
        date: \(day.string(from: start))
        app: \(meta.app)
        title: "\(title.replacingOccurrences(of: "\"", with: "'"))"
        attendees: [\((meta.calendar?.attendees ?? []).map { "\"\($0.replacingOccurrences(of: "\\", with: "").replacingOccurrences(of: "\"", with: "'"))\"" }.joined(separator: ", "))]
        language: \(dominant)
        meeting_dir: "\(dir.path)"
        ---
        # \(title) — \(day.string(from: start)) (\(meta.app))


        """
        if let s = summaryMD { md += "## Summary\n\n\(s)\n\n" }
        // Links said or shown (chat isn't captured; a URL on a shared screen or read out is).
        let links = Self.links(in: paras.map(\.text) + screens.map(\.text))
        if !links.isEmpty { md += "## Links\n\n" + links.map { "- \($0)" }.joined(separator: "\n") + "\n\n" }
        md += "## Transcript\n\n"
        // Bookmarks and pause intervals (the user's own marks) join the timeline.
        struct Mark: Decodable { let t_ms: Int?; let note: String?; let t0_ms: Int?; let t1_ms: Int? }
        func marks(_ f: String) -> [Mark] {
            ((try? String(contentsOf: dir.appendingPathComponent(f), encoding: .utf8)) ?? "").split(separator: "\n")
                .compactMap { try? JSONDecoder().decode(Mark.self, from: Data($0.utf8)) }
        }
        var extra: [(Int, String)] = marks("bookmarks.jsonl").compactMap { m in
            m.t_ms.map { ($0, "- [\(at($0))] 🔖 **Bookmark**\(m.note.map { ": \($0)" } ?? "")\n") } }
        extra += marks("pauses.jsonl").compactMap { m in
            guard let a = m.t0_ms, let b = m.t1_ms else { return nil }
            return (a, "- [\(at(a))–\(at(b))] ⏸ *Paused — this span was not recorded*\n") }
        // Screens, bookmarks and pauses in one time-ordered stream, merged with the speech.
        extra += screens.map { ($0.t_ms, screenLine($0, at: at($0.t_ms))) }
        extra.sort { $0.0 < $1.0 }
        var ei = 0
        // Speech and screen, interleaved in time.
        for p in paras {
            while ei < extra.count, extra[ei].0 <= p.t0_ms { md += extra[ei].1; ei += 1 }
            let who = p.speaker ?? Speaker.label(p.channel, other: other)
            md += "- [\(at(p.t0_ms))] **\(who):** \(p.text)\n"
        }
        while ei < extra.count { md += extra[ei].1; ei += 1 }
        if !cards.isEmpty {
            md += "\n" + cards.replacingOccurrences(of: "\n## ", with: "\n### ")
                .replacingOccurrences(of: "# Live minutes", with: "## Cards from the meeting")
        }

        // Same markdown, two homes: local paths in the meeting dir, <id>/… next to the vault copy.
        let local = dir.appendingPathComponent("transcript.md")
        try? md.replacingOccurrences(of: "@ASSET@", with: "").write(to: local, atomically: true, encoding: .utf8)
        try? fm.createDirectory(at: exportDir, withIntermediateDirectories: true)
        try? md.replacingOccurrences(of: "@ASSET@", with: "\(meta.id)/")
            .write(to: exportDir.appendingPathComponent("\(meta.id).md"), atomically: true, encoding: .utf8)
        updateExport(exportDir.appendingPathComponent("\(meta.id).json"), lines: lines, start: start,
                     screens: screens.map { ($0, "\(meta.id)/\($0.file)") }, summary: summaryMD, links: links,
                     language: meta.language, languageManual: meta.language_manual, source: meta.source)
        MeetingAttach.refresh(meta.id, root: dir.deletingLastPathComponent(), exportDir: exportDir)   // the rewrite dropped "## Attachments"
        Log.line("transkript hazır: \(meta.id) (\(paras.count) paragraf, \(redone)/\(chunks.count) parça yeniden çevrildi, dil \(dominant), ekran \(screens.count), özet \(summaryMD != nil))")
        return local
    }

    /// Same speaker, same language, < 4 s apart → one paragraph (sentences keep their end
    /// punctuation; a bare fragment gets a full stop so they don't run together).
    struct Speech { let lines: [LiveLine]; let dominant: String; let redone: Int; let chunks: [ChunkRecord] }

    /// One recording dir's speech lines on its own timeline: cached/fetched Scribe, else Whisper per chunk, else the live text.
    /// nil = STT unreachable for every chunk (the catch-up retries).
    static func speech(dir: URL, meta: MeetingMeta, lang: String?, transcribe: (URL, String) -> String?, scribe: Bool, part: Bool = false) -> Speech? {
        let fm = FileManager.default
        // Picked/detected during the meeting (or --lang): every chunk in it. A *detected* language
        // doesn't bind the room channel (forced EN translated Turkish there).
        var picked = Team.language(of: meta)
        // A pick that contradicts what was spoken (a TR meeting set to EN on the tablet): sample
        // three speech chunks in auto (the STT server picks TR or EN); two disagreeing drop the pick.
        if Team.personal, lang == nil, let p = picked, let chunkLog = try? String(contentsOf: dir.appendingPathComponent("chunks.jsonl"), encoding: .utf8) {
            let recs = chunkLog.split(separator: "\n").compactMap { try? JSONDecoder().decode(ChunkRecord.self, from: Data($0.utf8)) }
            let sample = stride(from: 0, to: recs.count, by: max(1, recs.count / 3)).prefix(3).map { recs[$0] }
            let heard = sample.compactMap { r in transcribe(dir.appendingPathComponent(r.file), "auto").flatMap(language(of:)) }
            if heard.filter({ $0 != p }).count >= 2 {
                Log.line("son geçiş: seçilen dil \(p) konuşmayla uyuşmuyor (\(heard)), dil parça başına belirlenecek")
                picked = nil
            }
        }
        let roomLang = lang ?? (meta.language_manual == true || !Team.personal ? picked : nil)
        let lang = lang ?? picked
        // One mic (tablet, in person): ElevenLabs Scribe's words and speakers when allowed (Scribe.swift);
        // fetched before diarization() so its turns, not FluidAudio's, become the cached speakers.
        // Calls: the user's channel and the others' channel, each on its own (a failed one stays on Whisper).
        if deleted(dir) { return nil }           // before the paid upload
        var cloud: [String: [Scribe.Turn]] = [:]
        for src in meta.app == "In person" ? ["room", "system"] : ["mic", "system"] {
            cloud[src] = Scribe.result(dir: dir, meta: meta, source: src, lang: roomLang, upload: scribe)
        }
        // Who spoke when (Diarize): the room's one mic, or a call's other side — never a 1:1 call.
        let diar = diarization(dir: dir, meta: meta, scribe: cloud["room"] ?? cloud["system"])
        if deleted(dir) { return nil }
        // With voices, a Mac room recording is re-cut into ≤ 24 s pieces first (as tablet imports are):
        // the live 8 s chunks split sentences between two speakers.
        if cloud["room"] == nil, diar?.source == "room", meta.source != "tablet", !fm.fileExists(atPath: dir.appendingPathComponent("chunks.jsonl.bak").path) {
            Log.line("son geçiş: oda kaydı 24 sn'lik parçalara yeniden bölündü (\(rechunk(dir: dir)) parça)")
        }
        let live = readLines(dir.appendingPathComponent("live.jsonl"))
        let chunks = (try? String(contentsOf: dir.appendingPathComponent("chunks.jsonl"), encoding: .utf8))?
            .split(separator: "\n").compactMap { try? JSONDecoder().decode(ChunkRecord.self, from: Data($0.utf8)) } ?? []
        // A few live words ("Evet.") don't decide a meeting's language: Acme meetings are English
        // (forced Turkish turns an English call into gibberish).
        let liveText = live.map(\.text).joined(separator: " ")
        let acme = meta.calendar.map { Org.classify(windowTitle: nil, event: CalEvent(id: "", title: $0.title, calendar: $0.calendar,
            start: Date(), end: Date(), appHint: nil, attendees: $0.attendees)) == .acme } ?? false
        let dominant = lang ?? (EchoFilter.words(liveText).count >= 20 ? language(of: liveText) : nil)
            ?? (acme ? "en" : nil) ?? language(of: liveText) ?? "auto"   // nothing known: Whisper decides (one EN sentence came out as forced TR)

        let hint = Glossary.prompt(attendees: meta.calendar?.attendees ?? [], pack: nil, lang: dominant)

        var lines: [LiveLine] = []
        for (src, turns) in cloud {
            let room = src == "mic" ? Self.roomVoices(turns) : [:]
            lines += turns.map { LiveLine(channel: src, t0_ms: $0.t0_ms, t1_ms: $0.t1_ms,
                                          text: LiveTranscriber.collapseRepeats(LiveTranscriber.stripHallucinations($0.text)),
                                          speaker: diar?.source == src ? diar?.labels[$0.speaker] : room[$0.speaker]) }.filter { !$0.text.isEmpty }
        }
        var redone = cloud.count
        var attempted = 0, sttFailed = 0
        for c in chunks where fm.fileExists(atPath: dir.appendingPathComponent(c.file).path) && cloud[c.channel] == nil {
            let liveText = live.first { $0.channel == c.channel && $0.t0_ms == c.t0_ms }?.text
            // Room: never the detected language by default (it translated Turkish), Whisper decides.
            let lang = c.channel == "room" ? (roomLang ?? liveText.flatMap(language(of:)) ?? "auto")
                : (lang ?? liveText.flatMap(language(of:)) ?? dominant)
            if deleted(dir) { return nil }
            attempted += 1
            // A chunk holding several voices is cut at their turns; each piece is transcribed in the
            // chunk's language. If any piece fails, the whole chunk goes as before, without a speaker.
            if let d = diar, c.channel == d.source,
               let w = LiveTranscriber.words(dir.appendingPathComponent(c.file), lang: lang, prompt: hint) {
                // Whole chunk, one request; each word to whoever spoke at that moment.
                let whole = LiveTranscriber.collapseRepeats(LiveTranscriber.stripHallucinations(
                    w.text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")))
                if !whole.isEmpty, !LiveTranscriber.hasForeignScript(whole), !Glossary.isLeak(whole, prompt: hint) {
                    for part in Diarize.attribute(w.words, chunkT0: c.t0_ms, turns: d.turns) {
                        let t = LiveTranscriber.collapseRepeats(LiveTranscriber.stripHallucinations(part.text))
                        if !t.isEmpty { lines.append(LiveLine(channel: c.channel, t0_ms: part.t0, t1_ms: part.t1, text: t, speaker: d.labels[part.speaker])) }
                    }
                    redone += 1
                }
                continue
            }
            if let d = diar, c.channel == d.source {
                let ps = Diarize.pieces(t0: c.t0_ms, t1: c.t1_ms, turns: d.turns)
                if ps.count == 1 || ps.isEmpty {
                    if let raw = transcribe(dir.appendingPathComponent(c.file), lang) {
                        let clean = LiveTranscriber.collapseRepeats(LiveTranscriber.stripHallucinations(
                            raw.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")))
                        if !clean.isEmpty, !LiveTranscriber.hasForeignScript(clean) {
                            lines.append(LiveLine(channel: c.channel, t0_ms: c.t0_ms, t1_ms: c.t1_ms, text: clean,
                                                  speaker: ps.first.flatMap { d.labels[$0.speaker] })); redone += 1
                        }
                        continue
                    }
                    sttFailed += 1
                } else if let audio = Simulate.samples(dir.appendingPathComponent(c.file)) {
                    var got: [LiveLine] = [], failed = false
                    for (k, p) in ps.enumerated() {
                        let a = max(0, (p.t0_ms - c.t0_ms) * 16), b = min(audio.count, (p.t1_ms - c.t0_ms) * 16)
                        guard b > a else { continue }
                        let file = dir.appendingPathComponent(c.file).deletingPathExtension().path + "-p\(k).wav"
                        guard (try? WavWriter.write(Array(audio[a..<b]), to: URL(fileURLWithPath: file))) != nil,
                              let raw = transcribe(URL(fileURLWithPath: file), lang) else { failed = true; break }
                        let clean = LiveTranscriber.collapseRepeats(LiveTranscriber.stripHallucinations(
                            raw.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")))
                        if !clean.isEmpty, !LiveTranscriber.hasForeignScript(clean) {
                            got.append(LiveLine(channel: c.channel, t0_ms: p.t0_ms, t1_ms: p.t1_ms, text: clean, speaker: d.labels[p.speaker]))
                        }
                    }
                    if !failed { lines += got; redone += 1; continue }
                }
            }
            let got = transcribe(dir.appendingPathComponent(c.file), lang)
            if got == nil { sttFailed += 1 }
            if let raw = got {
                let clean = LiveTranscriber.collapseRepeats(LiveTranscriber.stripHallucinations(
                    raw.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")))
                if !clean.isEmpty, !LiveTranscriber.hasForeignScript(clean) {
                    lines.append(LiveLine(channel: c.channel, t0_ms: c.t0_ms, t1_ms: c.t1_ms, text: clean)); redone += 1
                    continue
                }
            }
            if let t = liveText, !LiveTranscriber.hasForeignScript(t) { lines.append(LiveLine(channel: c.channel, t0_ms: c.t0_ms, t1_ms: c.t1_ms, text: t)) }
        }
        // Chunk audio already pruned (30 days) or STT gave nothing: keep the live text.
        // STT unreachable for every chunk: don't write a hollow transcript; the catch-up
        // (launch and every 6 h) retries while the audio is still there.
        // Nor overwrite an existing one with live text only (the launch catch-up can run before
        // the STT server is up, and every chunk then fails).
        if attempted > 0, sttFailed == attempted,
           live.isEmpty || (!part && fm.fileExists(atPath: dir.appendingPathComponent("transcript.md").path)) {   // a folded part keeps its live text
            Log.line("transkript ertelendi: ses tanıma yanıt vermiyor (\(dir.lastPathComponent))"); return nil
        }
        if lines.isEmpty { lines = live.filter { !LiveTranscriber.hasForeignScript($0.text) } }
        return Speech(lines: lines, dominant: dominant, redone: redone, chunks: chunks)
    }

    /// The meetings folded into this one, oldest first: (id, dir, meta). Only dirs that say they were merged into it.
    static func parts(of meta: MeetingMeta, dir: URL) -> [(String, URL, MeetingMeta)] {
        (meta.parts ?? []).compactMap { pid in
            let pd = dir.deletingLastPathComponent().appendingPathComponent(pid, isDirectory: true)
            guard let pm = (try? Data(contentsOf: pd.appendingPathComponent("meeting.json"))).flatMap({ try? JSONDecoder().decode(MeetingMeta.self, from: $0) }),
                  pm.merged_into == meta.id else { return nil }
            return (pid, pd, pm)
        }.sorted { $0.2.started_at < $1.2.started_at }
    }

    /// The meeting's voices: room.wav for in person/tablet, system.wav for a call with several others
    /// (1:1 keeps the calendar name). Cached in the dir (segments and labels only, no voice prints);
    /// a call also teaches the user's voice from mic.wav. nil = no speakers (as before).
    static func diarization(dir: URL, meta: MeetingMeta, scribe: [Scribe.Turn]? = nil) -> (source: String, turns: [Diarize.Segment], labels: [String: String])? {
        let cacheURL = dir.appendingPathComponent("diarization.json")
        // A cache from before Scribe (FluidAudio ids, `rebuild` of an older meeting) mustn't hide its speakers.
        if let c = (try? Data(contentsOf: cacheURL)).flatMap({ try? JSONDecoder().decode(Diarize.Cache.self, from: $0) }),
           scribe.map({ s in s.contains { c.labels[$0.speaker] != nil } }) ?? true {
            return (c.source, c.turns, c.labels)
        }
        let fm = FileManager.default
        let room = meta.app == "In person"
        if !room, Speaker.otherName(meta.calendar?.attendees ?? []) != nil { return nil }
        let source = room ? "room" : "system"
        let wav = dir.appendingPathComponent("\(source).wav")
        var turns: [Diarize.Segment]
        if let scribe, fm.fileExists(atPath: wav.path) {
            turns = Diarize.turns(scribe.map { Diarize.Segment(t0_ms: $0.t0_ms, t1_ms: $0.t1_ms, speaker: $0.speaker) })
        } else {
            guard fm.fileExists(atPath: wav.path), let r = Diarize.run(wav), !r.segments.isEmpty else { return nil }
            turns = Diarize.turns(r.segments)
        }
        // Per-turn voice prints: fix misfiled turns, then name the voices the user named before.
        var idx = Diarize.long(turns)
        var cents: [String: (vec: [Double], secs: Double)] = [:]
        if let embs = Diarize.embed(wav, idx.map { turns[$0] }) {
            let fixed = scribe != nil ? turns : Diarize.refine(turns, idx: idx, embs: embs)   // Scribe's split stands
            if fixed.count != turns.count || zip(fixed, turns).contains(where: { $0.speaker != $1.speaker }) {
                turns = fixed; idx = Diarize.long(turns)
                cents = Diarize.embed(wav, idx.map { turns[$0] }).map { Diarize.centroids(turns, idx, $0) } ?? [:]
            } else { cents = Diarize.centroids(turns, idx, embs) }
        }
        let labels = Diarize.labels(turns: turns, centroids: cents, source: source)
        if let d = try? JSONEncoder().encode(Diarize.Cache(source: source, turns: turns, labels: labels)) { try? d.write(to: cacheURL, options: .atomic) }
        Log.line("konuşmacılar\(scribe != nil ? " (Scribe)" : ""): \(dir.lastPathComponent) → \(Set(labels.values).sorted().joined(separator: ", ")) (\(turns.count) sıra)")
        return (source, turns, labels)
    }

    /// A call's mic, diarized: the voice with the most talk is the user (no label → "You"); another voice
    /// with ≥ 15 % of the talk is someone in the room with them ("Room 1…"); smaller splits are the user too
    /// (a headset call shouldn't grow a phantom second person).
    static func roomVoices(_ turns: [Scribe.Turn]) -> [String: String] {
        var ms: [String: Int] = [:]
        for t in turns { ms[t.speaker, default: 0] += max(0, t.t1_ms - t.t0_ms) }
        let total = max(1, ms.values.reduce(0, +))
        guard let main = ms.max(by: { $0.value < $1.value })?.key else { return [:] }
        var out: [String: String] = [:], n = 0
        for (sp, v) in ms.sorted(by: { $0.value > $1.value }) where sp != main && Double(v) / Double(total) >= 0.15 {
            n += 1; out[sp] = (Team.personal ? "Odada" : "Room") + " \(n)"
        }
        return out
    }

    static func joinTurns(_ lines: [LiveLine]) -> [LiveLine] {
        var out: [LiveLine] = []
        for l in lines {
            // One speaker in a row stays one paragraph, but never longer than ~30 s (search lands on the moment): a one-mic room
            // ("Room") would turn a whole meeting into two paragraphs.
            if let last = out.last, last.channel == l.channel, last.speaker == l.speaker, l.t0_ms - last.t1_ms < 4000, l.t1_ms - last.t0_ms < 30_000,
               language(of: last.text) == language(of: l.text) || language(of: l.text) == nil {
                let sep = last.text.last.map { ".?!…:;,".contains($0) } == true ? " " : ". "
                out[out.count - 1] = LiveLine(channel: l.channel, t0_ms: last.t0_ms, t1_ms: max(last.t1_ms, l.t1_ms),
                                              text: last.text + sep + l.text, speaker: l.speaker)
            } else { out.append(l) }
        }
        return out
    }

    static func screenLine(_ s: ScreenSnap, at time: String) -> String {
        let gist = s.text.split(separator: "\n").prefix(3).joined(separator: " · ")
        let head = gist.isEmpty ? "🖥 **Screen (changed)**" : "🖥 **Screen:** \(String(gist.prefix(160)))"
        return "- [\(time)] \(head)\n\n  ![ekran \(time)](@ASSET@\(s.file))\n"
    }

    /// Tablet JSON: replace the transcript lines with the final ones, keep the cards, add the
    /// screen frames (kind "screen", OCR text or "" for a change-only frame) and the summary.
    /// URLs in the transcript and the OCR'd frames, deduplicated in order. OCR splits a URL at line
    /// ends and adds trailing punctuation; both trimmed.
    static func links(in texts: [String]) -> [String] {
        var seen = Set<String>(), out: [String] = []
        for t in texts {
            let ns = t as NSString
            let rx = try! NSRegularExpression(pattern: #"https?://[A-Za-z0-9.-]+\.[A-Za-z]{2,}[^\s<>"'`]*"#)
            for m in rx.matches(in: t, range: NSRange(location: 0, length: ns.length)) {
                let u = ns.substring(with: m.range).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:)]}>"))
                if seen.insert(u.lowercased()).inserted { out.append(u) }
            }
        }
        return Array(out.prefix(40))
    }

    private static let iso: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.timeZone = .current; return f }()

    static func updateExport(_ url: URL, lines: [LiveLine], start: Date, screens: [(ScreenSnap, String)] = [],
                             summary: String? = nil, links: [String]? = nil,
                             language: String? = nil, languageManual: Bool? = nil, source: String? = nil) {
        guard var doc = MeetingExport.read(url) else { return }
        doc.language = language ?? doc.language
        doc.language_manual = languageManual ?? doc.language_manual
        doc.source = source ?? doc.source
        if let links, !links.isEmpty { doc.links = links }
        let clock = DateFormatter(); clock.dateFormat = "HH:mm:ss"
        let cards = doc.items.filter { $0.kind == "card" }
        let shots = screens.map { s, path in
            MeetingExport.Item(kind: "screen", t_ms: s.t_ms, time: clock.string(from: start.addingTimeInterval(Double(s.t_ms) / 1000)),
                               text: String(s.text.prefix(600)), image: path) }
        if let s = summary, s != doc.summary { doc.summary_en = nil }   // a new summary needs a new English copy
        doc.summary = summary ?? doc.summary
        let fresh = lines.map { l -> MeetingExport.Item in
            var i = MeetingExport.Item(kind: Speaker.exportKind(l.channel), t_ms: l.t0_ms,
                                       time: clock.string(from: start.addingTimeInterval(Double(l.t0_ms) / 1000)), text: l.text)
            i.speaker = l.speaker
            return i
        }
        doc.items = (fresh + cards + shots).sorted { $0.t_ms < $1.t_ms }
        doc.transcript = "final"
        // A meeting cut off by a crash / power loss is finished now (the tablet showed it live forever).
        if doc.status == "live" {
            doc.status = "done"
            if doc.ended_at == nil, let last = doc.items.last {
                doc.ended_at = iso.string(from: start.addingTimeInterval(Double(last.t_ms) / 1000))
            }
        }
        doc.updated_at = iso.string(from: Date())
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try? enc.encode(doc).write(to: url, options: .atomic)
    }

    static func readLines(_ url: URL) -> [LiveLine] {
        ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n")
            .compactMap { try? JSONDecoder().decode(LiveLine.self, from: Data($0.utf8)) }
    }
}
