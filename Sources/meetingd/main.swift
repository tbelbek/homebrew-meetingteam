import UserNotifications
import AppKit
import SwiftUI
import ServiceManagement
import AVFoundation
import Carbon.HIToolbox

let args = CommandLine.arguments
Team.registerDefaults()
if args.contains("--selftest") { Log.toFile = false; SelfTest.run(); exit(0) }
if args.contains("--probe") { Probe.dump(); exit(0) }
let testToast = Toast()
if args.contains("--notify-demo") {
    Toast.capturable = true
    Log.line("notify-demo başladı")
    let nt = Notifier()
    nt.onAuthorized = {
        // A real upcoming call link for the Katıl line (the demo's buttons only log).
        let up = try? JSONDecoder().decode(Upcoming.Doc.self, from: Data(contentsOf: Upcoming.url))
        let e = up?.events.first { $0.work && $0.join_url != nil }
        Log.line("notify-demo: izin=\(Notifier.authorized), 5 örnek gönderiliyor")
        nt.demo(join: e?.join_url.flatMap(URL.init(string:)), calendar: e?.calendar ?? "")
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { exit(0) }
    }
    nt.setUp()
    NSApplication.shared.run()
}
// Notification permission only: ask, log the answer and the settings, wait for a click, exit.
if args.contains("--notify-test") {
    Toast.capturable = true
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { ok, err in
        Log.line("notify-test \(Bundle.main.bundleIdentifier ?? "-"): izin=\(ok) hata=\(err.map { "\($0)" } ?? "-")")
        UNUserNotificationCenter.current().getNotificationSettings { s in
            Log.line("notify-test ayar: authorizationStatus=\(s.authorizationStatus.rawValue) alert=\(s.alertSetting.rawValue)")
            if ok {   // a real system notification too
                let n = UNMutableNotificationContent(); n.title = "meetingd · test notification"; n.body = "Notifications are working."
                UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "test", content: n, trigger: nil))
            }
            // The fallback when notifications are off: meetingd's own prompt.
            DispatchQueue.main.async {
                let st = Date().addingTimeInterval(75)
                let hm = DateFormatter(); hm.dateFormat = "HH:mm"
                testToast.show(id: "test", title: "SAMPLE · Weekly Status", subtitle: "\(hm.string(from: st)) · Google Meet · Prep ready ✓",
                               body: Notifier.remaining(st),
                               actions: [.init(title: "Join", symbol: Sym.join, style: .primary) { Log.line("notify-test: Katıl"); exit(0) },
                                         .init(title: "Don't record", symbol: Sym.skip) { Log.line("notify-test: Kaydetme"); exit(0) }],
                               seconds: 60, live: { Notifier.remaining(st) })
            }
        }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 65) { Log.line("notify-test: tıklanmadı"); exit(1) }
    NSApplication.shared.run()
}
if let i = args.firstIndex(of: "--ax"), i + 1 < args.count { Probe.ax(bundleID: args[i + 1]); exit(0) }
if let i = args.firstIndex(of: "--brain-test"), i + 1 < args.count { Probe.brainTest(args[i + 1]) }
if let i = args.firstIndex(of: "--two-stage-test"), i + 1 < args.count { Probe.twoStageTest(args[i + 1], context: i + 2 < args.count ? args[i + 2] : "") }
if args.contains("--reformat-granola") { GranolaReformat.run(); exit(0) }
/// Dev: `meetingd --import <id> -exportDir /tmp/x` — a tablet inbox meeting end to end (chunks, final pass, cards).
if let i = args.firstIndex(of: "--import"), i + 1 < args.count {
    TabletImport.run(args[i + 1]) { dir in
        guard let dir else { print("olmadı"); exit(1) }
        FinalTranscript.run(dir: dir) { out in
            FinalTranscript.queue.async {
                TabletImport.makeCards(dir: dir)
                print("bitti: \(out?.path ?? "transkript yok")"); exit(0)
            }
        }
    }
    RunLoop.main.run()
}
/// Dev: `meetingd --rt-replay <meeting dir> [room|mic|system] [--seconds N] [--zeros N] [--speed X] [--final]` — stream a recorded
/// channel through ElevenLabs realtime at real-time pace (paid: ~18 credits/min); segments, latency and the
/// account balance before/after are printed; rt.jsonl + the Scribe-format cache go to a temp dir, never the meeting.
if let i = args.firstIndex(of: "--rt-replay"), i + 1 < args.count {
    func opt(_ k: String) -> Double? { args.firstIndex(of: k).flatMap { $0 + 1 < args.count ? Double(args[$0 + 1]) : nil } }
    Log.toFile = false                                      // a replay must not write the real meetingd.log
    let dir = URL(fileURLWithPath: args[i + 1])
    let source = i + 2 < args.count && !args[i + 2].hasPrefix("--") ? args[i + 2] : "room"
    let speed = opt("--speed") ?? 1
    guard var audio = Simulate.samples(dir.appendingPathComponent("\(source).wav")) else { print("ses yok: \(source).wav"); exit(1) }
    if let n = opt("--seconds") { audio = Array(audio.prefix(Int(n * 16000))) }
    audio += [Float](repeating: 0, count: Int((opt("--zeros") ?? 0) * 16000))
    let out = FileManager.default.temporaryDirectory.appendingPathComponent("meetingd-rt-\(getpid())")
    try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let meta = (try? Data(contentsOf: dir.appendingPathComponent("meeting.json"))).flatMap { try? JSONDecoder().decode(MeetingMeta.self, from: $0) }
    let lang = args.firstIndex(of: "--lang").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? meta?.language
    let key = Scribe.apiKey()
    let before = key.flatMap { Scribe.account(key: $0) }
    print("akış: \(source).wav \(audio.count / 16000) sn, dil \(lang ?? "auto"), hız \(speed)x, bakiye önce \(before.map { "\($0.used)/\($0.limit)" } ?? "?")")
    let rt = Realtime(dir: out, lang: lang, terms: Glossary.keyterms(attendees: meta?.calendar?.attendees ?? [], lang: lang))
    let t0 = Date()
    var lags: [Double] = []
    rt.onSegment = { seg in
        let lag = Date().timeIntervalSince(t0) - Double(seg.t1_ms) / 1000 / speed
        lags.append(lag)
        print(String(format: "[%6.1f s +%.1f] %@: %@", Double(seg.t0_ms) / 1000, lag, seg.speaker ?? "-", seg.text))
    }
    rt.onHealth = { print("bağlantı: \($0 ? "açık" : "kapalı")") }
    rt.start()
    DispatchQueue.global().async {
        var k = 0
        while k < audio.count {
            let n = min(Realtime.chunk, audio.count - k)
            let due = t0.addingTimeInterval(Double(k + n) / 16000 / speed)
            if due > Date() { Thread.sleep(until: due) }
            rt.feed(Array(audio[k..<(k + n)]), at: k)
            k += n
        }
        rt.finish(cache: out.appendingPathComponent(source == "room" ? "scribe.json" : "scribe-\(source).json")) {
            let s = lags.sorted()
            print(String(format: "bitti: %d segment, gecikme medyan %.2f sn, p90 %.2f sn", s.count, s.isEmpty ? 0 : s[s.count / 2], s.isEmpty ? 0 : s[Int(Double(s.count) * 0.9)]))
            DispatchQueue.global().asyncAfter(deadline: .now() + 30) {   // the balance settles after the session
                let after = key.flatMap { Scribe.account(key: $0) }
                print("bakiye sonra: \(after.map { "\($0.used)/\($0.limit)" } ?? "?")" + (before != nil && after != nil ? " → \(after!.used - before!.used) kredi" : ""))
                // --final: the meeting's final pass on a temp copy, reusing this stream's cache (no batch, no summary).
                if args.contains("--final") {
                    let fm = FileManager.default, m = out.appendingPathComponent("meeting")
                    try? fm.createDirectory(at: m, withIntermediateDirectories: true)
                    for f in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
                    where !["transcript.md", "diarization.json", "scribe.json", "scribe-mic.json", "scribe-system.json", "rt.jsonl"].contains(f) {
                        try? fm.copyItem(at: dir.appendingPathComponent(f), to: m.appendingPathComponent(f))
                    }
                    for f in ["scribe.json", "scribe-mic.json", "scribe-system.json"] where fm.fileExists(atPath: out.appendingPathComponent(f).path) {
                        try? fm.copyItem(at: out.appendingPathComponent(f), to: m.appendingPathComponent(f))
                    }
                    let r = FinalTranscript.build(dir: m, exportDir: out.appendingPathComponent("export"),
                                                  transcribe: { LiveTranscriber.transcribe($0, lang: $1, timeout: 60, mode: .final) })
                    let t = (try? String(contentsOf: m.appendingPathComponent("transcript.md"), encoding: .utf8)) ?? ""
                    print("son geçiş: \(r == nil ? "olmadı" : "tamam")\n" + t.components(separatedBy: "## Transcript").dropFirst().joined().split(separator: "\n").prefix(12).joined(separator: "\n"))
                }
                print("çıktı: \(out.path)  (ses kopyası içerir, işin bitince sil)")
                exit(0)
            }
        }
    }
    RunLoop.main.run()
}
/// Dev: `meetingd --echo-test <meeting dir> [seconds]` — mic.wav + system.wav through the EchoGate the way they
/// arrive live (the call in ~341-sample pieces, the mic in 200 ms chunks): how many loud mic chunks count as echo.
if let i = args.firstIndex(of: "--echo-test"), i + 1 < args.count {
    let dir = URL(fileURLWithPath: args[i + 1])
    let secs = i + 2 < args.count ? Double(args[i + 2]) ?? 20 : 20
    guard let mic = Simulate.samples(dir.appendingPathComponent("mic.wav")), let sys = Simulate.samples(dir.appendingPathComponent("system.wav")) else { print("ses yok"); exit(1) }
    let n = min(Int(secs * 16000), mic.count, sys.count)
    let g = EchoGate()
    var s = 0, loud = 0, echo = 0
    for m in stride(from: 0, to: n - 3200, by: 3200) {
        while s < m + 3200 { let k = min(341, n - s); g.note(Array(sys[s..<(s + k)]), at: s); s += k }
        let c = Array(mic[m..<(m + 3200)])
        guard Realtime.rms(c) > 0.006 else { continue }
        loud += 1
        if g.isEcho(c, at: m) { echo += 1 }
    }
    print("ilk \(Int(secs)) sn: \(loud) sesli mikrofon bloğu, \(echo) tanesi yankı sayıldı")
    exit(0)
}
if let i = args.firstIndex(of: "--rechunk"), i + 1 < args.count {
    print("parça: \(FinalTranscript.rechunk(dir: URL(fileURLWithPath: args[i + 1])))")
    exit(0)
}
if let i = args.firstIndex(of: "--final"), i + 1 < args.count {
    // Post-meeting pass on a recorded meeting dir; export copies go to $2 (default: a temp dir, not the vault).
    // --scribe: one-mic recordings through ElevenLabs Scribe (a never-processed dir only).
    let out = i + 2 < args.count && !args[i + 2].hasPrefix("--") ? URL(fileURLWithPath: args[i + 2])
        : FileManager.default.temporaryDirectory.appendingPathComponent("meetingd-final-\(getpid())")
    let r = FinalTranscript.build(dir: URL(fileURLWithPath: args[i + 1]), exportDir: out,
                                  transcribe: { LiveTranscriber.transcribe($0, lang: $1, timeout: 60, mode: .final) },
                                  summarize: args.contains("--no-summary") ? nil : Summary.claude,
                                  lang: args.firstIndex(of: "--lang").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil },
                                  scribe: args.contains("--scribe"))   // ElevenLabs (paid): only when asked
    print(r.map { "yazıldı: \($0.path)  (kopya: \(out.path))" } ?? "olmadı")
    exit(0)
}
if args.contains("--simulate") { Simulate.run(args) }
/// Dev: `meetingd --tree-build -exportDir /tmp/x` builds the Defter Ağaç on that copy (model calls), then exits.
if args.contains("--tree-build") { Topics.build(); exit(0) }
/// Dev: `meetingd --clouds-build [N] -exportDir /tmp/x` files every placed card into a cloud on that copy (K, model calls).
/// On the real vault use the control command `clouds-build` instead: it runs inside the app, never beside a live K.
if let i = args.firstIndex(of: "--clouds-build") {   // optional N: only the N oldest meetings (a dry run; no "built" mark)
    let n = i + 1 < args.count ? Int(args[i + 1]) : nil
    print("\(Clouds.build(limit: n)) kart buluta girdi"); exit(0)
}
/// Dev: `meetingd --translate -exportDir /tmp/x` fills the English of everything still missing (as the app does after a meeting).
/// `meetingd --meeting T0115-1030` (or a full id): where a meeting's transcript, data and Defter are, with its
/// entries and cards — for any Claude session handed a meeting ref.
/// `meetingteam --merge-meetings <keep id> <from id>`: fold one recording into another (MeetingMerge), then the keeper's
/// final pass (cached Scribe only for the folded part; its own audio may reach Scribe only if never processed).
if let i = args.firstIndex(of: "--merge-meetings"), i + 2 < args.count {
    let keep = args[i + 1], from = args[i + 2]
    if let why = MeetingMerge.merge(keep: keep, from: from) { print("could not merge: \(why)"); exit(1) }
    FinalTranscript.run(dir: MeetingStore.root.appendingPathComponent(keep, isDirectory: true), done: { out in
        print(out.map { "merged: \($0.path)" } ?? "merged, but the final pass could not be written (see the log)"); exit(out == nil ? 1 : 0)
    })
    RunLoop.main.run()
}
/// `meetingteam --attach <T-ref|id> <file>…`: files into the meeting's note (MeetingAttach).
if let i = args.firstIndex(of: "--attach"), i + 2 < args.count {
    let ids = MeetingRef.resolve(args[i + 1])
    guard ids.count == 1 else { print(ids.isEmpty ? "meeting not found: \(args[i + 1])" : "more than one: \(ids.joined(separator: ", "))"); exit(1) }
    let files = args[(i + 2)...].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
    if let why = MeetingAttach.add(files, to: ids[0]) { print("could not attach: \(why)"); exit(1) }
    print("attached: \(ids[0]) ← \(files.map(\.lastPathComponent).joined(separator: ", "))"); exit(0)
}
if let i = args.firstIndex(of: "--meeting"), i + 1 < args.count { print(MeetingRef.digest(args[(i + 1)...].joined(separator: " "))); exit(0) }
if args.contains("--translate") { print("\(Translations.sweep()) metin çevrildi"); exit(0) }
/// Dev: `meetingd --tree-snapshot out.png [topic name] -exportDir /tmp/x` draws the Ağaç view to a PNG (no window).
if let i = args.firstIndex(of: "--tree-snapshot"), i + 1 < args.count {
    MainActor.assumeIsolated {
        let m = HistoryModel(); m.reload(); m.tab = .ledger; m.treeMode = true
        if i + 2 < args.count, !args[i + 2].hasPrefix("-") {
            m.treeTopic = m.tree.recs.values.first { $0.t == "topic" && ($0.name ?? "").localizedCaseInsensitiveContains(args[i + 2]) }?.id
            let d = TreeData(model: m)
            m.treeNode = m.treeTopic.flatMap { t in d.members(t).first { e in d.edges.contains { $0.to == e.id || $0.from == e.id } } }?.id
        }
        // An off-screen window, not ImageRenderer: native controls and scroll views draw only in a real view tree.
        let v = NSHostingView(rootView: TreePane(model: m).frame(width: 1500, height: 1000))
        let w = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 1500, height: 1000), styleMask: [.borderless], backing: .buffered, defer: false)
        w.appearance = NSAppearance(named: UserDefaults.standard.string(forKey: "snapshotDark") == nil ? .aqua : .darkAqua)
        w.backgroundColor = .windowBackgroundColor
        w.contentView = v; w.orderFrontRegardless()
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        v.layoutSubtreeIfNeeded()
        if let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
            v.cacheDisplay(in: v.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[i + 1])); print("yazıldı")
        }
        w.orderOut(nil)
    }
    exit(0)
}
/// Dev: `meetingd --history -exportDir /tmp/x [-historyQuery kafka]` opens only the history window on test data.
if args.contains("--history") {
    let h = HistoryWindow()
    NSApplication.shared.setActivationPolicy(.regular)
    h.show()
    h.model.query = UserDefaults.standard.string(forKey: "historyQuery") ?? ""
    if h.model.query.isEmpty == false { h.model.selected = h.model.filtered.first?.id }
    NSApplication.shared.run()
}
/// Dev: `meetingteam --start-shot out.png -exportDir /tmp/x [-meetingLanguage tr]`: the start window drawn to a file (no permission needed).
if let i = args.firstIndex(of: "--start-shot"), i + 1 < args.count {
    NSApplication.shared.setActivationPolicy(.accessory)
    let w = StartWindow()
    w.model.status = "Running. Waiting for a meeting."
    if let a = UserDefaults.standard.string(forKey: "shotAppearance") { NSApplication.shared.appearance = NSAppearance(named: a == "dark" ? .darkAqua : .aqua) }
    if UserDefaults.standard.bool(forKey: "shotNotes"), UserDefaults.standard.string(forKey: "exportDir") != nil {     // everything that can appear, at once
        w.model.iconHidden = true; w.model.gettingLanguage = "tr"; w.model.words = "Workday, a:b"; w.model.addWords()
    }
    w.show()
    DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
        guard let v = w.window?.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { exit(1) }
        w.window?.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSColor.windowBackgroundColor.setFill(); v.bounds.fill(); NSGraphicsContext.restoreGraphicsState()
        }
        v.cacheDisplay(in: v.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: args[i + 1])); exit(0)
    }
    NSApplication.shared.run()
}
if let i = args.firstIndex(of: "--soak"), i + 1 < args.count, let n = Int(args[i + 1]) {
    Probe.soak(turns: n, pack: i + 2 < args.count ? args[i + 2] : nil)
}
// Silent prep probe: a synthetic event, output to a temp dir (never the vault).
if let i = args.firstIndex(of: "--prep-test"), i + 1 < args.count {
    Log.toFile = false
    let e = CalEvent(id: "prep-test", title: args[i + 1], calendar: "test", start: Date().addingTimeInterval(600),
                     end: Date().addingTimeInterval(4200), appHint: "Teams",
                     attendees: i + 2 < args.count ? args[i + 2].split(separator: ",").map(String.init) : [])
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("meetingd-prep-\(getpid())")
    let t = Date()
    let text = Prep.generate(e, org: Org.classify(windowTitle: nil, event: e), past: AppController.pastMeetings(title: e.title, event: e), workDir: tmp)
    print(text ?? "(hazırlık alınamadı)")
    print(String(format: "\nsüre: %.0f sn · terimler: %@", Date().timeIntervalSince(t), Glossary.prepTerms(text).joined(separator: ", ")))
    exit(text == nil ? 1 : 0)
}
if args.contains("--export-backfill") {
    // Past meetings → vault/meetings/<id>.json (lines from live.jsonl, cards timed by brain.jsonl).
    var n = 0
    for dir in (try? FileManager.default.contentsOfDirectory(at: MeetingStore.root, includingPropertiesForKeys: nil)) ?? [] {
        guard let m = (try? Data(contentsOf: dir.appendingPathComponent("meeting.json")))
                .flatMap({ try? JSONDecoder().decode(MeetingMeta.self, from: $0) }),
              m.status != "recording", m.window_title != nil,
              !FileManager.default.fileExists(atPath: MeetingExport.dir.appendingPathComponent("\(m.id).json").path),
              let live = try? String(contentsOf: dir.appendingPathComponent("live.jsonl"), encoding: .utf8) else { continue }
        let start = Date(timeIntervalSince1970: Double(m.started_at) / 1000)
        let ev = m.calendar.map { CalEvent(id: $0.event_id, title: $0.title, calendar: $0.calendar,
                                           start: start, end: start, appHint: nil, attendees: $0.attendees) }
        let x = MeetingExport(id: m.id, title: m.calendar?.title ?? m.window_title ?? m.app, app: m.app, event: ev, start: start)
        for l in live.split(separator: "\n") {
            if let line = try? JSONDecoder().decode(LiveLine.self, from: Data(l.utf8)) { x.line(line) }
        }
        let brain = (try? String(contentsOf: dir.appendingPathComponent("brain.jsonl"), encoding: .utf8)) ?? ""
        for row in brain.split(separator: "\n") {
            guard let o = try? JSONSerialization.jsonObject(with: Data(row.utf8)) as? [String: Any],
                  (o["dir"] as? String)?.hasPrefix("in") == true, let t = o["t"] as? Int, let text = o["text"] as? String else { continue }
            for c in Brain.parseCards(text) { x.card(c, at: Date(timeIntervalSince1970: Double(t))) }
        }
        x.finish(endedAt: m.ended_at.map { Date(timeIntervalSince1970: Double($0) / 1000) })
        n += 1
    }
    print("\(n) toplantı yazıldı → \(MeetingExport.dir.path)")
    exit(0)
}
if let i = args.firstIndex(of: "--chunk-stats"), i + 1 < args.count {
    // Replay a recorded 16 kHz WAV through the current Chunker: how many chunks, how much voice.
    let f = try! AVAudioFile(forReading: URL(fileURLWithPath: args[i + 1]))
    let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length))!
    try! f.read(into: buf)
    var c = Chunker()
    var out = c.feed(Array(UnsafeBufferPointer(start: buf.floatChannelData![0], count: Int(buf.frameLength))))
    if let l = c.flush() { out.append(l) }
    print("\(out.count) parça: " + out.map { String(format: "%.0f-%.0fs", Double($0.startSample) / 16000,
          Double($0.startSample + $0.samples.count) / 16000) }.joined(separator: " "))
    exit(0)
}

let bundleID = Bundle.main.bundleIdentifier ?? "com.eliq.meetingteam"
if NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).count > 1 {
    print("meetingd is already running"); exit(0)
}
// The binary run directly (e.g. a script calling an unknown flag) is not yet a registered app when the
// check above runs, so it passed and a second recorder started. An exclusive lock is held for the process's life.
let instanceLock: Int32 = {
    let dir = MeetingStore.root.deletingLastPathComponent()
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let fd = open(dir.appendingPathComponent("meetingd.lock").path, O_CREAT | O_RDWR, 0o644)
    if fd >= 0, flock(fd, LOCK_EX | LOCK_NB) != 0 { print("meetingd is already running"); exit(0) }
    return fd
}()
_ = instanceLock

// pkill/launchctl send SIGTERM, which skips applicationWillTerminate and left the
// recording "recording" (marked failed at next launch). Route it through terminate.
signal(SIGPIPE, SIG_IGN)   // a child (claude) closing its pipe early must raise EPIPE, not kill us
signal(SIGTERM, SIG_IGN)
let sigterm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
sigterm.setEventHandler { NSApp.terminate(nil) }
sigterm.resume()

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let controller = AppController()
app.delegate = controller
app.run()
