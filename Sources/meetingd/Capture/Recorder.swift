import Foundation
import AVFoundation
import QuartzCore

/// Recording lifecycle, driven by the detector (main thread):
///   begin   (CANDIDATE) → capture starts immediately so the first 20 s aren't lost
///   confirm (START)     → metadata filled in, it's now a meeting
///   discard (ABANDONED) → never became a meeting: directory removed
///   finish  (END)       → files closed, meeting.json final
final class Recorder {
    private(set) var dir: URL?
    private var meta: MeetingMeta?
    private var mic: MicAudio?
    private var sys: SystemAudio?
    private var chMic: AudioChannel?
    private var chSys: AudioChannel?
    private var chunkLog: FileHandle?
    private let chunkLock = NSLock()
    private var live: LiveTranscriber?
    private var screen: ScreenCapture?
    var onScreen: ((ScreenSnap) -> Void)?    // main thread
    private var sckMicSeen = false            // set from the SCK queue; a stale read only delays the fallback
    private let micLock = NSLock()
    private var fallbackMic = false           // guarded by micLock: AVAudioEngine took over, ignore SCK mic
    var onLine: ((LiveLine) -> Void)?        // main thread
    private var rts: [String: Realtime] = [:]     // ElevenLabs live per channel ("room" | "mic" | "system")
    private var rtHealthy = Set<String>()         // main: channels whose live text comes from ElevenLabs now
    private var rtLabels: [String: String] = [:]  // main: "s1:speaker_0" → "Speaker N" (live view only)
    private var tabletRTAt: Date?                 // main: the tablet's own live text arrived lately

    var isRecording: Bool { dir != nil }
    /// Menu bar meter: mic (or room) and the other side, 0…1.
    var levels: (mic: Float, system: Float) { (chMic?.level ?? 0, chSys?.level ?? 0) }
    var micZeroSeconds: Double { chMic?.zeroSeconds ?? 0 }
    var micMutedLevel: Float { muted.contains("mic") && !paused ? chMic?.mutedLevel ?? 0 : 0 }
    /// Wall-clock time of timeline 0 (line t0_ms are relative to this).
    var startDate: Date? { meta.map { Date(timeIntervalSince1970: Double($0.started_at) / 1000) } }
    private(set) var warning: String?        // shown in the menu while recording
    private(set) var lastMissing: String?    // the finished recording missed a channel (end toast says so)
    var onWarning: ((String?) -> Void)?      // main thread
    var onScreenLost: ((String?) -> Void)?   // main thread: the screen capture stopped (message) / resumed (nil)

    /// Tablet live: the tablet records, the hub drops its pieces into inbox/<id>; this Mac transcribes
    /// them live like its own mic ("room", in person). No audio device, no screen. Same id as the
    /// tablet's so `import <id>` at the end finds and finishes this session.
    func beginTablet(id: String, start: Date) -> Bool {
        if isRecording { discard() }
        let d = MeetingStore.root.appendingPathComponent(id, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: d.appendingPathComponent("chunks.jsonl").path, contents: nil)
            chunkLog = try FileHandle(forWritingTo: d.appendingPathComponent("chunks.jsonl"))
            let lang = Team.personal ? nil : Team.language
            let lt = makeLive(d, lang: lang)
            let onChunk: (ChunkRecord) -> Void = { [weak self] r in self?.logChunk(r); lt.enqueue(r) }
            chMic = try AudioChannel(name: "room", dir: d, startTime: CACurrentMediaTime(), onChunk: onChunk)
            chMic?.padToWallClock = false
            chMic?.emitChunks = false
            chSys = nil
            dir = d
            meta = MeetingMeta(id: id, started_at: Int64(start.timeIntervalSince1970 * 1000), app: "In person", status: "recording")
            meta?.source = "tablet"
            meta?.tablet_live = true
            if let lang { meta?.language = lang; meta?.language_manual = true }
            if let c = chMic { startRealtime(d, [(c, "room")]) }
            if let o = UserDefaults.standard.string(forKey: "exportDir"), !o.isEmpty { meta?.export_dir = o }
            MeetingStore.write(meta!, to: d)
            Log.line("REC begin \(id) (tablet canlı)")
            return true
        } catch {
            Log.line("tablet canlı başlatılamadı: \(error.localizedDescription)")
            stopCapture(); teardown()
            return false
        }
    }

    /// A decoded tablet piece at its place on the meeting's timeline (16 kHz sample index). The tablet
    /// already cut it at a pause: its speech goes to the live STT on its own (running
    /// pieces through one chunker filled a lost piece with digital silence → Whisper loops, 8–16 s
    /// per chunk; hard cuts mid-word). A silent piece sends nothing.
    func feedTablet(_ samples: [Float], at sample: Int) {
        chMic?.appendAt(samples, sample: sample)
        guard let d = dir, let lt = live else { return }
        tabletQueue.async { [weak self] in
            var c = Chunker()
            c.rmsGate = Chunker.roomGate
            c.minSeconds = 12; c.maxSeconds = 12   // one piece = one request: the chunker only gates silence and trims lead-in
            // The chunker only says whether there is speech; the piece goes whole (trimming its lead-in
            // clipped first words — the tablet already cut at a pause).
            var parts = c.feed(samples)
            if let f = c.flush() { parts.append(f) }
            guard !parts.isEmpty else { return }
            let t0 = sample * 1000 / 16000, t1 = t0 + samples.count * 1000 / 16000
            let file = "chunks/room-\(String(format: "%08d", t0)).wav"
            guard (try? WavWriter.write(samples, to: d.appendingPathComponent(file))) != nil else { return }
            let r = ChunkRecord(channel: "room", t0_ms: t0, t1_ms: t1, file: file)
            self?.logChunk(r); lt.enqueue(r)
        }
    }
    private let tabletQueue = DispatchQueue(label: "meetingd.tablet.chunks")

    /// ElevenLabs live (Realtime.swift) for each channel. v1: only when meetings may leave this Mac at all
    /// (`scribeUpload` on); `realtimeLive` false turns it off.
    /// mic = the user (no speaker split), system/room split by voice.
    private func startRealtime(_ d: URL, _ channels: [(AudioChannel, String)]) {
        guard UserDefaults.standard.object(forKey: "realtimeLive") as? Bool ?? true, UserDefaults.standard.bool(forKey: "scribeUpload"),
              Scribe.cap > 0, Scribe.apiKey() != nil else { return }
        let lang = meta?.language_manual == true ? meta?.language : nil
        let gate = EchoGate()
        echo = gate
        for (ch, name) in channels {
            // mic is diarized too: people in the room with the user (the final pass names the main voice "You").
            let rt = Realtime(dir: d, lang: lang, diarize: true, gate: name == "room" ? 0.003 : name == "mic" ? 0.006 : 0.004, name: name,
                              terms: Glossary.keyterms(attendees: meta?.calendar?.attendees ?? [], lang: language))
            rt.onHealth = { [weak self] h in if h { self?.rtHealthy.insert(name) } else { self?.rtHealthy.remove(name) } }
            rt.onSegment = { [weak self] s in self?.deliverRealtime(s, channel: name) }
            if name == "mic" || name == "room" { rt.suppress = { gate.isEcho($0, at: $1) } }
            ch.onSamples = name == "system" ? { [weak rt] x, i in gate.note(x, at: i); rt?.feed(x, at: i) } : { [weak rt] x, i in rt?.feed(x, at: i) }
            rt.start()
            rts[name] = rt
        }
    }

    /// The tablet streams to ElevenLabs itself: this Mac's own stream of the same audio stops (paying
    /// twice), and the tablet's segments are the live text. Its silence > 45 s brings local Whisper back.
    func feedTabletRealtime(_ segs: [Realtime.Segment]) {
        if let rt = rts["room"] {
            rt.finish(); rts["room"] = nil; rtHealthy.remove("room")
            Log.line("canlı: tablet kendi ElevenLabs akışını gönderiyor, Mac'inki kapatıldı")
        }
        tabletRTAt = Date()
        for s in segs { deliverRealtime(s, channel: "room") }
    }

    private func deliverRealtime(_ s: Realtime.Segment, channel: String) {
        var label: String?
        if channel != "mic", let sp = s.speaker {      // mic: "You" live (who else is in the room is settled in the final pass)
            label = rtLabels[sp] ?? { let l = "Speaker \(Set(rtLabels.values).count + 1)"; rtLabels[sp] = l; return l }()
        }
        let text = LiveTranscriber.collapseRepeats(s.text)
        guard !text.isEmpty else { return }
        onLine?(LiveLine(channel: channel, t0_ms: s.t0_ms, t1_ms: s.t1_ms, text: text, speaker: label))
    }

    /// The live transcriber of a recording, wired to this recorder's callbacks.
    private func makeLive(_ d: URL, lang: String?) -> LiveTranscriber {
        let lt = LiveTranscriber(dir: d, lang: lang)
        lt.prompt = Glossary.prompt(attendees: [], pack: nil, lang: lang)   // from the first chunk; the attendees join once the event is known
        // Local Whisper keeps transcribing underneath (live.jsonl, the fallback); its lines show only
        // while ElevenLabs isn't connected for that channel.
        lt.onLine = { [weak self] l in
            guard let self, !self.rtHealthy.contains(l.channel),
                  !(l.channel == "room" && self.tabletRTAt.map { Date().timeIntervalSince($0) < 45 } == true) else { return }
            self.onLine?(l)
        }
        lt.onHealth = { [weak self, weak lt] w in guard let self, let lt, self.live === lt else { return }; self.setWarning(w) }
        lt.onLanguage = { [weak self, weak lt] l, manual in
            guard let self, let lt, self.live === lt else { return }
            if !manual, lt.isManual || lt.current != (l ?? "auto") { return }   // the user picked meanwhile
            self.saveLanguage(l, manual: manual); self.onLanguage?(l, manual)
        }
        lt.onLanguageHint = { [weak self, weak lt] heard in
            guard let self, let lt, self.live === lt else { return }
            self.languageHint = heard
        }
        lt.warmUp()
        live = lt
        return lt
    }

    /// `key`: the browser call's meeting code — a suspended recording (app restarted mid-meeting)
    /// of the same app and call continues in its own folder instead of starting a second one.
    func begin(app: MeetingApp, key: String? = nil) {
        if isRecording { discard() }
        let now = Date()
        let back = Resume.take(app: app.name, key: key)
        if back == nil, let old = Resume.expire() { FinalTranscript.run(dir: old) }   // another meeting: the suspended one is over
        do {
            let d = try back?.dir ?? MeetingStore.newDir(app: app.name, at: now)
            // Timeline: what the WAVs hold + the time the app was away (not started_at: the host
            // clock stops in sleep and the WAV is padded to host time).
            let start = CACurrentMediaTime() - (back.map { $0.seconds + now.timeIntervalSince1970 - $0.state.at } ?? 0)
            captureStart = start
            resumed = back != nil
            let cl = d.appendingPathComponent("chunks.jsonl")
            if !FileManager.default.fileExists(atPath: cl.path) { FileManager.default.createFile(atPath: cl.path, contents: nil) }
            chunkLog = try FileHandle(forWritingTo: cl)
            chunkLog?.seekToEndOfFile()
            // A resumed meeting goes on in the language it started in.
            let lang = Team.personal ? nil : back.map { Team.language(of: $0.meta) } ?? Team.language
            let lt = makeLive(d, lang: lang)
            let onChunk: (ChunkRecord) -> Void = { [weak self] r in self?.logChunk(r); lt.enqueue(r) }

            // In-person: one mic hears the whole room → its own channel name, never "You".
            let cm = try AudioChannel(name: app.bundlePrefixes.isEmpty ? "room" : "mic", dir: d, startTime: start, append: resumed, onChunk: onChunk)
            let cs = try AudioChannel(name: "system", dir: d, startTime: start, append: resumed, onChunk: onChunk)
            dir = d; chMic = cm; chSys = cs
            if var m = back?.meta {
                m.status = "recording"; m.ended_at = nil
                meta = m
                Log.line(String(format: "REC devam %@ (%.0f sn ara sessizlikle dolduruldu)", d.lastPathComponent,
                                now.timeIntervalSince1970 - back!.state.at))
            } else {
                meta = MeetingMeta(id: d.lastPathComponent, started_at: Int64(now.timeIntervalSince1970 * 1000),
                                   app: app.name, status: "recording")
                if let o = UserDefaults.standard.string(forKey: "exportDir"), !o.isEmpty { meta?.export_dir = o }
            }
            if let lang { meta?.language = lang; meta?.language_manual = true }
            MeetingStore.write(meta!, to: d)

            guard Bundle.main.bundleIdentifier != nil else { throw NSError(domain: "meetingd", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "running unbundled: no recording"]) }
            MicAudio.requestAccess { [weak self] ok in
                guard let self, self.chMic === cm else { return }
                guard ok else {
                    Log.line("mic: izin yok, kullanıcı kanalı kaydedilmiyor")
                    self.setWarning("no microphone permission")
                    return
                }
                // Mic comes from the SCK stream; AVAudioEngine only if SCK brings no mic audio in 5 s.
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                    guard let self, self.chMic === cm, !self.sckMicSeen else { return }
                    self.startMicFallback(cm, why: "ScreenCaptureKit delivered no microphone")
                }
            }
            sckMicSeen = false
            startRealtime(d, app.bundlePrefixes.isEmpty ? [(cm, "room"), (cs, "system")] : [(cm, "mic"), (cs, "system")])
            // In-person (no meeting app): mic only, straight from AVAudioEngine.
            if app.bundlePrefixes.isEmpty {
                MicAudio.requestAccess { [weak self] ok in
                    guard let self, ok, self.chMic === cm else { return }
                    self.sckMicSeen = true                     // no SCK fallback timer needed
                    let m = MicAudio()
                    m.onBuffer = { cm.append($0, at: $1) }
                    m.onGiveUp = { [weak self] w in if self?.chMic === cm { self?.setWarning(w) } }
                    m.start(); self.mic = m
                }
                // The computer's sound too (a call started by hand, any app); the user turns
                // either channel off from the panel or the menu.
                let s = SystemAudio()
                s.onBuffer = { b, t in cs.append(b, at: t) }
                s.onGiveUp = { [weak self] w in if self?.chSys === cs { self?.setWarning(w) } }
                s.start(bundlePrefixes: []); sys = s
                Log.line("REC begin \(d.lastPathComponent) (elle: mikrofon + bilgisayar sesi)")
                return
            }
            fallbackMic = false
            let w = ScreenWatcher(dir: d, startTime: start)
            w.onSnap = { [weak self] snap in self?.onScreen?(snap) }
            startAppCapture(app, cm: cm, cs: cs, watcher: w)
            Log.line("REC begin \(d.lastPathComponent)")
        } catch {
            Log.line("kayıt başlatılamadı: \(error.localizedDescription)")
            if let d = dir, resumed { stopCapture(); var m = meta; m?.status = "suspended"; m.map { MeetingStore.write($0, to: d) } }   // never delete the first part
            else if let d = dir { stopCapture(); try? FileManager.default.removeItem(at: d) }   // no "recording" ghost dir
            teardown()
        }
    }

    /// Every warning reaches the menu/overlay (give-ups used to set it silently).
    func setWarning(_ w: String?) {
        DispatchQueue.main.async { self.warning = w; self.onWarning?(w) }
    }

    /// AVAudioEngine takes over the mic channel (once per recording).
    private func startMicFallback(_ cm: AudioChannel, why: String) {
        micLock.lock()
        if fallbackMic { micLock.unlock(); return }
        fallbackMic = true
        micLock.unlock()
        Log.line("mic: \(why), AVAudioEngine'e geçiliyor")
        DispatchQueue.main.async { [weak self] in
            guard let self, self.chMic === cm else { return }
            let m = MicAudio()
            m.onBuffer = { cm.append($0, at: $1) }
            m.onGiveUp = { [weak self] w in if self?.chMic === cm { self?.setWarning(w) } }
            m.start(); self.mic = m
        }
    }

    private var captureGen = 0                // guarded by micLock: buffers from a replaced stream are dropped

    /// System audio (+ SCK mic) and the screen for the meeting app's processes/windows.
    private func startAppCapture(_ app: MeetingApp, cm: AudioChannel, cs: AudioChannel, watcher: ScreenWatcher) {
        micLock.lock(); captureGen += 1; let gen = captureGen; micLock.unlock()
        let s = SystemAudio()
        s.captureMic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        s.onMic = { [weak self] b, t in
            guard let self else { return }
            self.micLock.lock(); let off = self.fallbackMic || self.captureGen != gen; self.micLock.unlock()
            if off { return }                       // one source only: two would interleave in one file
            guard self.chMic === cm else { return }    // a late buffer from the previous stream
            if !self.sckMicSeen { self.sckMicSeen = true; Log.line("mic: ScreenCaptureKit'ten geliyor") }
            cm.append(b, at: t)
        }
        s.onBuffer = { [weak self] b, t in
            guard let self else { return }
            self.micLock.lock(); let stale = self.captureGen != gen; self.micLock.unlock()
            if !stale { cs.append(b, at: t) }
        }
        let micViaSCK = s.captureMic
        s.onGiveUp = { [weak self] w in
            guard let self, self.chSys === cs else { return }
            self.setWarning(w)
            // The mic came through the same SCK stream: without it, the AVAudioEngine fallback.
            if micViaSCK { self.startMicFallback(cm, why: "system audio stream stopped") }
        }
        s.start(bundlePrefixes: app.bundlePrefixes)
        sys = s
        let sc = ScreenCapture(watcher: watcher)
        sc.setMeeting(meetingID)
        sc.onLost = { [weak self] m in self?.onScreenLost?(m) }
        sc.start(bundlePrefixes: app.bundlePrefixes)
        screen = sc
    }

    /// The same meeting went on in another app (Meet code, Safari → Brave): one recording, its
    /// audio and screen now from the new app. Channels, transcript and timeline continue.
    func retarget(app: MeetingApp) {
        guard let cm = chMic, let cs = chSys, let w = screen?.watcher, !app.bundlePrefixes.isEmpty else { return }
        sys?.stop(); screen?.stop()
        startAppCapture(app, cm: cm, cs: cs, watcher: w)
        if paused { cm.paused = true; cs.paused = true }
        Log.line("REC retarget → \(app.name)")
    }

    /// Which meeting's window the screen capture may use (browsers; nil = any call window of the app).
    func setMeeting(_ id: String?) { screen?.setMeeting(id); meetingID = id }
    private var meetingID: String?

    var onLanguage: ((String?, Bool) -> Void)?   // main: detected/picked language
    /// This meeting's language: "tr" | "en" once picked or detected, else "auto".
    var language: String { live?.current ?? LiveTranscriber.language }
    var languagePrior: String? { live?.prior }
    /// The speech seems to be in this language while the user's pick says otherwise (status.json, the
    /// tablet offers "EN'e geç"); cleared by any language change and at the next meeting.
    private(set) var languageHint: String?
    func setLanguage(_ l: String) {
        languageHint = nil
        live?.setLanguage(l)
        // An ElevenLabs stream can't change language: local Whisper goes on live, the final pass redoes it all.
        if !Team.personal { for rt in rts.values { rt.finish() }; rts = [:]; rtHealthy = [] }
        saveLanguage(l == "auto" ? nil : l, manual: l != "auto")
    }
    private func saveLanguage(_ l: String?, manual: Bool) {
        guard let d = dir, var m = meta else { return }
        m.language = l; m.language_manual = l == nil ? nil : manual; meta = m
        MeetingStore.write(m, to: d)
    }

    /// Glossary hint for the live STT (set once the meeting is known).
    func setSTTPrompt(_ p: String) { live?.prompt = p }

    /// The user shares their own screen: capture the whole screen instead of the meeting app.
    func setSharing(_ on: Bool) { screen?.setWholeScreen(on) }
    /// While the meeting is ending (signals gone, the END countdown runs) no frames: the "You left
    /// the meeting" page and whatever follows aren't shared content.
    private var held = false
    func holdScreen(_ on: Bool) { held = on; if !paused { screen?.watcher.paused = on } }

    /// Pause/resume: audio and screen stop at the source; intervals go to pauses.jsonl.
    private(set) var paused = false
    private var pausedAt: Int?
    /// A call heard twice (it plays on another device in the room AND on this Mac): the user turns
    /// one channel off for this recording — it records silence, so neither
    /// the transcript nor ElevenLabs gets it.
    private(set) var muted = Set<String>()
    /// Three ways to meet: .room — one mic, everyone around it; .online — the user on the mic,
    /// the others in the computer's sound (the speakers' echo in the mic is dropped); .roomOnline —
    /// joined only for the picture, the call's sound is on another device: the mic hears everyone.
    enum Scenario: String, CaseIterable { case room, online, roomOnline }
    private(set) var scenario: Scenario = .online
    private var echo: EchoGate?
    private var captureStart: CFTimeInterval = 0
    private(set) var resumed = false          // this recording continues a suspended one (app restarted mid-meeting)
    func setScenario(_ s: Scenario) {
        guard hasSystem else { return }
        scenario = s
        muted = s == .online ? [] : ["system"]
        applyPause()
        echo?.enabled = s == .online
        ensureScreen()
        Log.line("senaryo: \(s.rawValue)")
        setWarning(nil)
    }
    /// Any recording without a screen (started by hand, any scenario: a share is always
    /// recorded): the call window's picture once one is on screen, like a detected call. Main thread,
    /// cheap: called at a scenario change and every 30 s while recording.
    func ensureScreen() {
        guard isRecording, screen == nil, chSys != nil, let d = dir else { return }
        let wins = WindowProbe.windows()
        guard let (app, title) = meetingApps.lazy.compactMap({ a -> (MeetingApp, String)? in
            wins.first { a.ownerNames.contains($0.owner) && ($0.title.map(a.titleMatches) ?? false) }.flatMap { w in w.title.map { (a, $0) } }
        }).first else { return }
        let w = ScreenWatcher(dir: d, startTime: captureStart)
        w.onSnap = { [weak self] snap in self?.onScreen?(snap) }
        let sc = ScreenCapture(watcher: w)
        sc.setMeeting(MeetingDetector.browsers.contains(app.name) ? MeetingDetector.meetingID(title) : nil)
        sc.onLost = { [weak self] m in self?.onScreenLost?(m) }
        sc.start(bundlePrefixes: app.bundlePrefixes)
        screen = sc
        Log.line("ekran: \(app.name) toplantı penceresi alınıyor")
    }
    /// Every recording with the computer's sound (calls and meetings started by hand; not the tablet).
    var hasSystem: Bool { isRecording && chSys != nil }
    func setMuted(_ ch: String, _ on: Bool) {
        guard hasSystem, ["mic", "system"].contains(ch), on != muted.contains(ch) else { return }
        if on { muted.insert(ch) } else { muted.remove(ch) }
        applyPause()
        Log.line("\(ch == "mic" ? "mikrofon" : "toplantı sesi") \(on ? "alınmıyor" : "yeniden alınıyor") (elle)")
        setWarning(muted.isEmpty ? nil : muted.contains("mic") ? "microphone is not being captured" : "meeting audio is not being captured")
    }
    private func applyPause() {
        chMic?.paused = paused || muted.contains("mic")
        chSys?.paused = paused || muted.contains("system")
    }

    func setPaused(_ on: Bool) {
        guard isRecording, on != paused, let start = startDate else { return }
        paused = on
        applyPause(); screen?.watcher.paused = on || held   // resume inside the END countdown stays held
        let t = Int(Date().timeIntervalSince(start) * 1000)
        if on { pausedAt = t; Log.line("kayıt duraklatıldı") }
        else if let p = pausedAt, let d = dir {
            pausedAt = nil
            let row = "{\"t0_ms\":\(p),\"t1_ms\":\(t)}\n"
            let url = d.appendingPathComponent("pauses.jsonl")
            if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); try? h.write(contentsOf: Data(row.utf8)); try? h.close() }
            else { try? Data(row.utf8).write(to: url) }
            Log.line("kayıt devam ediyor")
        }
    }

    /// Bookmark: "this moment matters" → bookmarks.jsonl (the transcript and summary show it).
    @discardableResult
    func bookmark(note: String? = nil) -> Int? {
        guard isRecording, let start = startDate, let d = dir else { return nil }
        let t = Int(Date().timeIntervalSince(start) * 1000)
        var row: [String: Any] = ["t_ms": t]
        if let note, !note.isEmpty { row["note"] = note }
        if var data = try? JSONSerialization.data(withJSONObject: row) {
            data.append(0x0A)
            let url = d.appendingPathComponent("bookmarks.jsonl")
            if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); try? h.write(contentsOf: data); try? h.close() }
            else { try? data.write(to: url) }
        }
        Log.line("yer imi: \(t / 1000) sn")
        return t
    }

    func confirm(title: String?, event: CalEvent?, signals: [String]) {
        guard let d = dir, var m = meta else { return }
        m.window_title = title
        m.detected_by = signals
        if let e = event {
            m.owner_note = PrepNotes.load()[Prep.key(e)]
            m.calendar = .init(event_id: e.id, calendar: e.calendar, title: e.title, attendees: e.attendees,
                               scheduled_start: Int64(e.start.timeIntervalSince1970 * 1000),
                               scheduled_end: Int64(e.end.timeIntervalSince1970 * 1000))
        }
        meta = m
        MeetingStore.write(m, to: d)
        switch Org.classify(windowTitle: title, event: event) {   // a hint for detection and the start prompt
        case .acme: live?.prior = "en"
        case .globex: live?.prior = "tr"
        case .unknown: live?.prior = nil
        }
    }

    func discard() {
        guard let d = dir else { return }
        // A resumed recording holds the meeting's first part: never delete it (a candidate abandoned after a restart).
        if resumed { suspend(); return }
        if meta?.source != "tablet" { for rt in rts.values { rt.finish() }; rts = [:]; rtHealthy = []; rtLabels = [:] }
        // A tablet session is the tablet's meeting: sleep/quit/a new begin end it as batch, never delete
        // it (the pieces are in the inbox; `import <id>` rebuilds it).
        if meta?.source == "tablet" { finish(); return }
        stopCapture()
        try? FileManager.default.removeItem(at: d)
        Log.line("REC discard \(d.lastPathComponent) (toplantı olmadı)")
        teardown()
    }

    func finish() {
        if paused { setPaused(false) }          // record the open pause interval
        guard let d = dir, var m = meta else { return }
        stopCapture()
        m.ended_at = Int64(Date().timeIntervalSince1970 * 1000)
        m.mic_seconds = chMic?.seconds
        m.system_seconds = chSys?.seconds
        // A channel that recorded nothing is a partial meeting, not a silent success.
        let micOnly = m.app == "In person"
        let micGot = (chMic?.capturedSeconds ?? 0) + (m.prior_captured?["mic"] ?? 0)
        let sysGot = (chSys?.capturedSeconds ?? 0) + (m.prior_captured?["system"] ?? 0)
        m.status = micGot < 1 || (!micOnly && sysGot < 1) ? "partial" : "done"
        if m.status == "partial" {
            Log.line(String(format: "REC eksik kanal: mic %.0f sn, sistem %.0f sn gerçekten geldi", micGot, sysGot))
        }
        lastMissing = m.status == "partial" ? (micGot < 1 ? "microphone was not recorded" : "the other side was not recorded") : nil
        MeetingStore.write(m, to: d)
        // ElevenLabs live: close, and let the final pass wait (≤ 8 s) for the caches it may reuse.
        if !rts.isEmpty {
            let g = DispatchGroup()
            // Resumed: the live stream heard only the last part; its "whole meeting" cache would drop the first.
            for (name, rt) in rts { g.enter(); rt.finish(cache: resumed ? nil : Scribe.cacheURL(d, name)) { g.leave() } }
            rts = [:]; rtHealthy = []; rtLabels = [:]
            FinalTranscript.queue.async { _ = g.wait(timeout: .now() + 8) }
        }
        if tabletRTAt != nil { tabletRTAt = nil; rtLabels = [:]
        }
        Log.line(String(format: "REC %@ %@ mic=%.1fs system=%.1fs", m.status, d.lastPathComponent,
                        m.mic_seconds ?? 0, m.system_seconds ?? 0))
        teardown()
    }

    /// The app quits mid-meeting (a redeploy, a restart): close the files but don't end the meeting.
    /// The next launch continues the same folder if the meeting is seen again within Resume.window.
    func suspend(inPersonTitle: String? = nil) {
        if paused { setPaused(false) }
        guard let d = dir, var m = meta, m.source != "tablet" else { finish(); return }
        stopCapture()
        for rt in rts.values { rt.finish() }     // no cache: it heard only part of the meeting
        rts = [:]; rtHealthy = []; rtLabels = [:]
        let now = Date()
        m.status = "suspended"
        m.ended_at = Int64(now.timeIntervalSince1970 * 1000)
        m.mic_seconds = chMic?.seconds
        m.system_seconds = chSys?.seconds
        m.prior_captured = ["mic": (m.prior_captured?["mic"] ?? 0) + (chMic?.capturedSeconds ?? 0),
                            "system": (m.prior_captured?["system"] ?? 0) + (chSys?.capturedSeconds ?? 0)]
        MeetingStore.write(m, to: d)
        Resume.save(Resume.State(id: d.lastPathComponent, app: m.app, key: meetingID, title: inPersonTitle,
                                 at: now.timeIntervalSince1970))
        Log.line(String(format: "REC askıda %@ mic=%.1fs system=%.1fs — %d dk içinde yeniden açılırsa aynı kayda devam",
                        d.lastPathComponent, m.mic_seconds ?? 0, m.system_seconds ?? 0, Int(Resume.window / 60)))
        teardown()
    }

    private func stopCapture() {
        mic?.stop()
        sys?.stop()
        screen?.stop()
        chMic?.close()
        chSys?.close()
        live?.stop()
        chunkLock.lock(); try? chunkLog?.close(); chunkLog = nil; chunkLock.unlock()
    }

    private func teardownPause() { paused = false; pausedAt = nil }

    private func teardown() {
        teardownPause()
        meetingID = nil
        dir = nil; meta = nil; mic = nil; sys = nil; chMic = nil; chSys = nil; warning = nil; live = nil; screen = nil; languageHint = nil
        muted = []; scenario = .online; echo = nil; resumed = false
    }

    /// Called from channel queues.
    private func logChunk(_ r: ChunkRecord) {
        guard var line = try? JSONEncoder().encode(r) else { return }
        line.append(0x0A)
        chunkLock.lock(); try? chunkLog?.write(contentsOf: line); chunkLock.unlock()
    }
}


/// Online scenario: the mic hears the call again through the laptop's speakers. A mic second whose loudness
/// follows the call's own, 0–1 s later, is that echo; a voice in the room (the user, a colleague) has its
/// own shape and stays. Loudness per 20 ms, compared as log-energy shapes (Pearson), best lag wins.
final class EchoGate {
    private let lock = NSLock()
    private var sys: [Int: Float] = [:], mic: [Int: Float] = [:]   // 20 ms frame index → log energy
    /// Samples not yet a whole frame, per stream: SCK delivers the call's sound in ~340-sample pieces, and
    /// frames that straddled two pieces were dropped — the call's shape had holes, no echo ever matched
    /// (0.9+ correlation offline, nothing suppressed live).
    private var carry: [Bool: (at: Int, x: [Float])] = [:]
    private var on = true
    var enabled: Bool { get { lock.withLock { on } } set { lock.withLock { on = newValue } } }
    static let frame = 320, window = 50, maxLag = 50
    static let threshold: Float = 0.65

    private func frames(_ x: [Float], at i: Int, mic isMic: Bool, into d: inout [Int: Float]) -> Int {
        // Join to what's left of the previous piece when it continues it; a gap starts over.
        var start = i, buf = x
        if let c = carry[isMic], c.at + c.x.count == i { start = c.at; buf = c.x + x }
        var f = (start + Self.frame - 1) / Self.frame          // first whole frame at or after `start`
        var k = f * Self.frame - start
        while k + Self.frame <= buf.count {
            d[f] = log10(Realtime.rms(Array(buf[k..<(k + Self.frame)])) + 1e-4)
            k += Self.frame; f += 1
        }
        carry[isMic] = k < buf.count ? (start + k, Array(buf[k...])) : nil
        return f
    }
    func note(_ x: [Float], at i: Int) {
        lock.lock(); defer { lock.unlock() }
        let e = frames(x, at: i, mic: false, into: &sys)
        if sys.count > 2000 { sys = sys.filter { $0.key > e - 1000 } }
    }
    func isEcho(_ x: [Float], at i: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let e = frames(x, at: i, mic: true, into: &mic)
        if mic.count > 2000 { mic = mic.filter { $0.key > e - 1000 } }
        guard on else { return false }
        let m = ((e - Self.window)..<e).map { mic[$0] ?? -4 }
        guard (m.max() ?? -4) > -2.5 else { return false }                 // the mic is quiet: nothing to judge
        var best: Float = 0
        for lag in 0...Self.maxLag {
            let s = ((e - Self.window - lag)..<(e - lag)).map { sys[$0] ?? -4 }
            guard (s.max() ?? -4) > -2.7 else { continue }                  // the call was silent then
            best = max(best, Self.corr(m, s))
        }
        return best > Self.threshold
    }
    static func corr(_ a: [Float], _ b: [Float]) -> Float {
        let n = Float(a.count), ma = a.reduce(0, +) / n, mb = b.reduce(0, +) / n
        var num: Float = 0, da: Float = 0, db: Float = 0
        for k in 0..<a.count { let x = a[k] - ma, y = b[k] - mb; num += x * y; da += x * x; db += y * y }
        return da > 0 && db > 0 ? num / (da * db).squareRoot() : 0
    }
}
