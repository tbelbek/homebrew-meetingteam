import UserNotifications
import AppKit
import ServiceManagement
import AVFoundation
import Carbon.HIToolbox

final class AppController: NSObject, NSApplicationDelegate {
    let observer = Observer()
    var detector = MeetingDetector()
    let recorder = Recorder()
    let overlay = LiveOverlay()
    var brain: Brain?
    var quickBrain: Brain?            // stage 1 of two-stage answers (Haiku, no tools)
    /// Questions get their own Sonnet session: behind an evaluation round an ask waited over a minute.
    var askerBrain: Brain?
    var export: MeetingExport?
    var liveLines: [LiveLine] = []
    var resumedCards: [Card] = []    // a resumed recording: the earlier part's cards, shown again at START
    var echo = EchoFilter()
    let notifier = Notifier()
    var inPerson: String?               // title of a manual in-person meeting, while it runs
    var tabletLive: TabletLive?         // a tablet meeting this Mac transcribes live (AppController+Tablet)
    var askedInPerson = Set<String>()   // calendar events already prompted
    /// Prep.key of events not to record; kept across restarts (keys start with the event's date).
    var skipKeys = Set(UserDefaults.standard.stringArray(forKey: "skipKeys") ?? []) {
        didSet {
            let since = String(Control.iso(Date().addingTimeInterval(-14 * 86400)).prefix(10))   // moved occurrences keep their date
            UserDefaults.standard.set(skipKeys.filter { String($0.prefix(10)) >= since }.sorted(), forKey: "skipKeys")
        }
    }
    var notifiedStarting = Set<String>()
    var currentEventKey: String?
    var otherName: String?                  // 1:1 meeting: the other person's first name
    var lastInPersonCheck = Date.distantPast
    var autoRoomBusy = false                // the room-recording election is asking the other Mac
    var autoRoomCancelled = Set<String>()   // event keys the user said "Kaydetme" to on the countdown
    var autoRoomLost = Set<String>()        // event keys the other Mac took (logged once)
    var autoRoomDir: URL?                   // an automatic room recording in its first 3 min
    var autoRoomLoud = 0                    // its meter ticks (1/8 s) above ≈ −46 dBFS
    var lastMeetingDir: URL?
    var lastPrepCheck = Date.distantPast
    var screenText: (String, Int)?       // latest shared-content OCR not yet sent to the brain
    var sharing = false
    var hotkeys: [Hotkey] = []
    var lastAuto = Date.distantPast
    var evalTimer: Timer?
    var evaluatedCount = 0         // liveLines already evaluated (by arrival, not time: held mic lines arrive late)
    var evalCount = 0
    static let evalEvery: TimeInterval = 75
    static let evalCap = 120               // per meeting (~2.5 h of evaluations)
    var pendingAuto: (why: String, at: Date)?
    lazy var inPersonItem = NSMenuItem(title: "Start in-person meeting (⌃⌥⌘ + Y)", action: #selector(toggleInPerson), keyEquivalent: "")
    lazy var backgroundItem = NSMenuItem(title: "Background Claude work (ledger review, prep, topics, clouds)", action: #selector(toggleBackground), keyEquivalent: "")
    /// Team: the meeting language, one of the two (AppController.pickLanguage).
    let languageItem = NSMenuItem(title: "Meeting language", action: nil, keyEquivalent: "")
    var wantedLanguage: String?          // picked, its speech model still downloading
    lazy var cardsItem = NSMenuItem(title: "Live assistant cards (sends transcript to Claude)", action: #selector(toggleCards), keyEquivalent: "")
    lazy var endItem = NSMenuItem(title: "End meeting", action: #selector(forceEnd), keyEquivalent: "")
    lazy var discardItem = NSMenuItem(title: "Discard this recording", action: #selector(discardRecording), keyEquivalent: "")
    lazy var muteSysItem = NSMenuItem(title: "Stop capturing computer/meeting audio", action: #selector(toggleMuteSystem), keyEquivalent: "")
    lazy var muteMicItem = NSMenuItem(title: "Stop capturing the mic", action: #selector(toggleMuteMic), keyEquivalent: "")
    lazy var scenarioItem = NSMenuItem(title: "Scenario", action: nil, keyEquivalent: "")
    static let scenarioTitles: [(Recorder.Scenario, String)] = [(.room, "In person (single mic)"), (.online, "Online (me + meeting audio)"),
                                                                 (.roomOnline, "Room + online (audio on another device)")]
    var statusItem: NSStatusItem!
    var idleSymbol = "waveform"
    var meterTimer: Timer?
    let stateLine = NSMenuItem(title: "Idle", action: nil, keyEquivalent: "")
    let permLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    lazy var nextLine = NSMenuItem(title: "", action: #selector(joinNext), keyEquivalent: "")
    lazy var nowLine = NSMenuItem(title: "", action: #selector(recordNow), keyEquivalent: "")
    var nowEvent: CalEvent?
    var nextEvent: CalEvent?
    var termsEvent: CalEvent?            // the event whose names the running recording's word hint has
    var activity: NSObjectProtocol?
    var recordingActivity: NSObjectProtocol?   // no idle sleep while recording (a listen-only call has no input)
    // moved from the extensions (they cannot hold stored properties)
    var lastEvalAt = Date.distantPast
    var seenCardIDs = Set<String>()
    var recentCards: [(Card, Date)] = []
    var meetingOrg: Org = .unknown
    var cardsByID: [String: Card] = [:]
    var pendingAsk: (transcript: String, why: String, id: String, at: Date)?
    var minutes: [String: [String]] = [:]
    var expandAfterShare = false
    var lastCommand: Control.Result?
    let history = HistoryWindow()
    let start = StartWindow()
    var lastObservation = Observation()
    var micZeroWarned: URL?             // recording already told "mic gives only zeros"
    var mutedSpeech = MutedSpeech()

    func applicationDidFinishLaunching(_ n: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.addItem(stateLine)
        menu.addItem(permLine)
        nextLine.target = self
        nowLine.target = self
        menu.addItem(nowLine)
        menu.addItem(nextLine)
        menu.delegate = self
        menu.addItem(discardItem)
        muteSysItem.target = self; muteMicItem.target = self
        let sm = NSMenu()
        for (s, t) in Self.scenarioTitles {
            let it = NSMenuItem(title: t, action: #selector(pickScenario(_:)), keyEquivalent: ""); it.representedObject = s.rawValue; it.target = self
            sm.addItem(it)
        }
        scenarioItem.submenu = sm
        menu.addItem(scenarioItem)
        menu.addItem(muteSysItem); menu.addItem(muteMicItem)
        inPersonItem.target = self
        menu.addItem(inPersonItem)
        cardsItem.target = self; cardsItem.state = Team.cardsOn ? .on : .off
        menu.addItem(cardsItem)
        if !Team.personal {
            let lm = NSMenu()
            for (l, t) in [("en", "English"), ("tr", "Türkçe")] {
                let it = NSMenuItem(title: t, action: #selector(pickLanguage(_:)), keyEquivalent: ""); it.representedObject = l; it.target = self
                lm.addItem(it)
            }
            languageItem.submenu = lm
            menu.addItem(languageItem)
            showLanguage()
        }
        if !Team.personal {   // team only: the personal edition's background work is always on
            backgroundItem.target = self; backgroundItem.state = Team.backgroundOn ? .on : .off
            menu.addItem(backgroundItem)
        }
        let startItem = NSMenuItem(title: "Open window…", action: #selector(showStart), keyEquivalent: "")
        startItem.target = self
        menu.addItem(startItem)
        for (title, sel) in [("Bookmark (⌃⌥⌘ + B)", #selector(bookmarkMenu)), ("Pause / resume (⌃⌥⌘ + P)", #selector(pauseMenu))] {
            let it = NSMenuItem(title: title, action: sel, keyEquivalent: ""); it.target = self; menu.addItem(it)
        }
        let historyItem = NSMenuItem(title: "Past meetings… (⌃⌥⌘ + H)", action: #selector(showHistory), keyEquivalent: "")
        historyItem.target = self
        menu.addItem(historyItem)
        history.onBuildPage = { [weak self] in self?.buildPage(dir: $0) }
        history.onResearch = { [weak self] in self?.researchMeeting($0) ?? false }
        history.onRegenerate = { d, done in   // the `rebuild` command's final pass; `done` always on the main queue
            FinalTranscript.queue.async { FinalTranscript.run(dir: d, done: { out in DispatchQueue.main.async { done(out != nil) } }) }
        }
        history.onRun = { [weak self] c in self?.apply(c); return self?.lastCommand }
        let pageItem = NSMenuItem(title: "Prepare page for last meeting", action: #selector(buildLastPage), keyEquivalent: "")
        pageItem.target = self
        menu.addItem(pageItem)
        endItem.target = self
        menu.addItem(endItem)
        let sizeMenu = NSMenu()
        for s in LiveOverlay.Size.allCases {
            let it = NSMenuItem(title: ["small": "Small", "medium": "Medium", "large": "Large"][s.rawValue]!, action: #selector(setSize(_:)), keyEquivalent: "")
            it.representedObject = s.rawValue
            it.target = self
            sizeMenu.addItem(it)
        }
        let sizeItem = NSMenuItem(title: "Panel size", action: nil, keyEquivalent: "")
        sizeItem.submenu = sizeMenu
        menu.addItem(sizeItem)
        menu.addItem(.separator())
        let st = NSMenuItem(title: "Test screen capture", action: #selector(screenTest), keyEquivalent: ""); st.target = self
        menu.addItem(st)
        menu.addItem(NSMenuItem(title: "Request permissions", action: #selector(requestPermissions), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Open log", action: #selector(openLog), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
        render()
        // A full menu bar on a notched Mac silently drops the icon: say so in the log.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let w = self?.statusItem.button?.window, let s = w.screen ?? NSScreen.main else {
                Log.line("menü simgesi: pencere yok (menü çubuğunda yer kalmamış olabilir)"); return }
            let notch = s.auxiliaryTopRightArea.map { w.frame.minX < $0.minX } ?? false
            Log.line("menü simgesi: x=\(Int(w.frame.minX)) görünür=\(w.isVisible && w.occlusionState.contains(.visible))"
                     + (notch ? " ⚠︎ çentiğin arkasında kalmış" : ""))
        }

        Log.line("meetingd başladı pid=\(getpid()) \(Permissions.summary())")
        if let o = UserDefaults.standard.string(forKey: "exportDir"), !o.isEmpty {
            Log.line("⚠︎ exportDir test ayarı açık: kayıtlar kasaya değil \(o) klasörüne gidiyor (defaults delete com.eliq.meetingteam exportDir)")
        }
        // Team: the start window asks for them one by one.
        if Team.personal { requestPermissions() } else { observer.calendar.logCalendars() }
        setUpStart()
        let byLogin = NSAppleEventManager.shared().currentAppleEvent?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        if !Team.personal, !(Resume.load().map { Resume.fresh($0) } ?? false), !byLogin || !Permission.mic.granted { start.show() }
        // .common: keep ticking while the menu is open; activity: no App Nap throttling.
        // Idle sleep stays allowed (an open laptop on battery drained); render() blocks it while recording.
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep],
                                                         reason: "meeting detection")
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)

        overlay.model.onEnd = { [weak self] in self?.forceEnd() }
        overlay.model.onScenario = { [weak self] s in
            guard let self, let sc = Recorder.Scenario(rawValue: s) else { return }
            self.recorder.setScenario(sc); self.render()
        }
        overlay.model.onMute = { [weak self] ch in
            guard let self else { return }
            self.recorder.setMuted(ch, !self.recorder.muted.contains(ch)); self.render()
        }
        overlay.model.onFeedback = { [weak self] id, up in self?.recordFeedback(id, up: up) }
        overlay.model.onResearch = { [weak self] id in _ = self?.research(cardID: id) }
        recorder.onScreen = { [weak self] snap in
            guard let self else { return }
            if let d = self.recorder.dir {
                self.export?.screen(snap, meetingDir: d)                          // the tablet sees it live
                self.overlay.addScreen(snap, file: d.appendingPathComponent(snap.file))   // and the panel, as a thumbnail
            }
            guard !snap.text.isEmpty else { return }
            // Every kept frame since the last evaluation, newest last, capped.
            let prev = self.screenText?.0 ?? ""
            let joined = prev.isEmpty ? snap.text : prev + "\n---\n" + snap.text
            self.screenText = (String(joined.suffix(4000)), snap.t_ms)
            // Event trigger: a new slide is the moment to look, not the next 75 s tick.
            if Date().timeIntervalSince(self.lastEvalAt) > 20 { self.evaluate() }
        }
        recorder.onScreenLost = { [weak self] m in self?.notifier.screenLost(m) }
        recorder.onWarning = { [weak self] w in
            guard let self else { return }
            self.overlay.status(w.map { "⚠︎ " + $0 })
            if let w { Log.line("uyarı: \(w)") }
            self.render()
        }
        recorder.onLine = { [weak self] l in
            guard let self else { return }
            for x in self.echo.add(l) { self.deliver(x) }
        }
        notifier.setUp()
        notifier.onDiscard = { [weak self] in self?.discardRecording() }
        notifier.onEnd = { [weak self] in self?.forceEnd() }
        notifier.onLanguage = { [weak self] l in self?.setMeetingLanguage(l) }
        overlay.model.onLanguage = { [weak self] l in self?.setMeetingLanguage(l) }
        recorder.onLanguage = { [weak self] l, manual in
            guard let self else { return }
            self.overlay.model.language = l ?? "auto"
            if !manual, let l { self.overlay.status("language detected: \(l == "en" ? "English" : "Turkish") — you can change it in the panel") }
            self.writeStatus()
        }
        notifier.onRecordInPerson = { [weak self] t in self?.startInPerson(title: t) }
        notifier.onBuildPage = { [weak self] d in self?.buildPage(dir: URL(fileURLWithPath: d)) }
        notifier.onOpenMeeting = { [weak self] id in self?.history.show(meeting: id) }
        notifier.onSkip = { [weak self] k in self?.setSkip(k, true) }
        notifier.onAuthorized = { [weak self] in self?.render() }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil,
                                                          queue: .main) { [weak self] _ in self?.willSleep() }
        registerLoginItem()
        // Caps Lock as Hyper (Raycast): ⌃⌥⇧⌘M, or ⌃⌥⌘M where Hyper leaves out ⇧. ⌃⌥M clashed with another app.
        hotkeys = [
            Hotkey(modifiers: UInt32(controlKey | optionKey | shiftKey | cmdKey), id: 1) { [weak self] in self?.askBrain() },
            Hotkey(modifiers: UInt32(controlKey | optionKey | cmdKey), id: 2) { [weak self] in self?.askBrain() },
            // Caps Lock (Hyper) + B: bookmark this moment · + P: pause/resume
            Hotkey(keyCode: UInt32(kVK_ANSI_B), modifiers: UInt32(controlKey | optionKey | shiftKey | cmdKey), id: 3) { [weak self] in self?.bookmark(note: nil) },
            Hotkey(keyCode: UInt32(kVK_ANSI_B), modifiers: UInt32(controlKey | optionKey | cmdKey), id: 4) { [weak self] in self?.bookmark(note: nil) },
            Hotkey(keyCode: UInt32(kVK_ANSI_P), modifiers: UInt32(controlKey | optionKey | shiftKey | cmdKey), id: 5) { [weak self] in self?.togglePause() },
            Hotkey(keyCode: UInt32(kVK_ANSI_P), modifiers: UInt32(controlKey | optionKey | cmdKey), id: 6) { [weak self] in self?.togglePause() },
            Hotkey(keyCode: UInt32(kVK_ANSI_H), modifiers: UInt32(controlKey | optionKey | shiftKey | cmdKey), id: 7) { [weak self] in self?.showHistory() },
            Hotkey(keyCode: UInt32(kVK_ANSI_H), modifiers: UInt32(controlKey | optionKey | cmdKey), id: 8) { [weak self] in self?.showHistory() },
            // + Y: in-person meeting now (start; again ends it)
            Hotkey(keyCode: UInt32(kVK_ANSI_Y), modifiers: UInt32(controlKey | optionKey | shiftKey | cmdKey), id: 9) { [weak self] in self?.toggleInPerson() },
            Hotkey(keyCode: UInt32(kVK_ANSI_Y), modifiers: UInt32(controlKey | optionKey | cmdKey), id: 10) { [weak self] in self?.toggleInPerson() },
        ].compactMap { $0 }
        MeetingStore.markStale()
        Glossary.ensureSeed()
        Deletion.purge()
        Deletion.resume()
        catchUpTranscripts()
        importPending()
        resumeAtLaunch()
        MeetingStore.prune()
        TabletImport.pruneDone()
        let r = Timer(timeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            MeetingStore.prune()
            TabletImport.pruneDone()
            if self?.recorder.isRecording == false { Deletion.purge(); self?.catchUpTranscripts() }
        }
        RunLoop.main.add(r, forMode: .common)
    }

    func applicationWillTerminate(_ n: Notification) {
        for x in echo.flush() { deliver(x) }
        // A candidate that never became a meeting is thrown away, not kept as "done".
        // A meeting under way is suspended, not ended: the next launch continues the same recording (Resume).
        if recorder.isRecording {
            if detector.activeApp == nil && inPerson == nil && tabletLive == nil { recorder.discard() }
            else if tabletLive != nil { recorder.finish() }
            else { recorder.suspend(inPersonTitle: inPerson) }
        }
        stopBrain()                       // a deep dive's claude would outlive us (its killer timer dies with us)
        export?.finish()
    }

    @objc func discardRecording() {
        currentEventKey = nil
        recorder.discard(); export?.discard(); export = nil; stopBrain(); overlay.hide()
        notifier.clearRecording()
        if inPerson != nil { inPerson = nil }
        else if let e = detector.forceEnd(now: Date()) { Log.line("atıldı: \(e)") }
        else { detector.cancelCandidate(now: Date()) }         // a candidate: don't let it START 20 s later
        render()
    }

    /// The app quit mid-meeting: an in-person recording goes on by itself; a call's continues when the
    /// detector sees it again (Recorder.begin). Too old: ended now, final pass.
    func resumeAtLaunch() {
        guard let s = Resume.load() else { return }
        guard Resume.fresh(s) else { if let d = Resume.expire() { FinalTranscript.run(dir: d) }; return }
        if s.app == Self.inPersonApp.name {
            DispatchQueue.main.async { [weak self] in self?.startInPerson(title: s.title ?? Titles.inPerson) }
            return
        }
        Log.line("askıdaki kayıt \(s.id): \(s.app) toplantısı yeniden görülünce devam edecek")
        Resume.schedule(s)
    }

    /// Meetings of the last 7 days that ended without a final transcript (app quit/crash during
    /// the pass) or whose summary failed get one now, one at a time in the background.
    func catchUpTranscripts() {
        let fm = FileManager.default
        let dirs = ((try? fm.contentsOfDirectory(at: MeetingStore.root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { d in
                // No transcript yet, or the summary failed (claude timeout/offline): run the pass again.
                guard !fm.fileExists(atPath: d.appendingPathComponent("transcript.md").path)
                        || fm.fileExists(atPath: d.appendingPathComponent("summary-pending").path),
                      fm.fileExists(atPath: d.appendingPathComponent("live.jsonl").path),
                      let m = (try? Data(contentsOf: d.appendingPathComponent("meeting.json")))
                        .flatMap({ try? JSONDecoder().decode(MeetingMeta.self, from: $0) }),
                      m.status != "recording", m.status != "suspended", m.merged_into == nil, !m.detected_by.isEmpty, m.tablet_live != true,   // the tablet's import finishes it
                      Date().timeIntervalSince1970 - Double(m.started_at) / 1000 < 7 * 86400 else { return false }   // a long weekend of STT down
                return true
            }
        guard !dirs.isEmpty else { return }
        Log.line("eksik transkript: \(dirs.count) toplantı sırayla tamamlanacak")
        // At launch the STT server starts with us: without this wait every chunk failed and the pass was
        // put off for 6 h. Up to 5 min, then run anyway (it defers itself).
        DispatchQueue.global(qos: .utility).async {
            let until = Date().addingTimeInterval(300)
            while !LiveTranscriber.reachable(), Date() < until { Thread.sleep(forTimeInterval: 3) }
            for d in dirs { FinalTranscript.run(dir: d) }      // serial queue: one after another
        }
    }

    /// A new recording starts from a clean slate: no lines of the previous meeting may leak
    /// into this one's export or brain.
    func resetLive() {
        termsEvent = nil
        liveLines = []
        resumedCards = []
        echo = EchoFilter()
        screenText = nil
    }

    /// A transcript line passed the echo filter: show it, export it, maybe ask about it.
    func deliver(_ l: LiveLine) {
        overlay.add(l); liveLines.append(l); export?.line(l); maybeAutoAsk(l)
    }

    /// Lid closed / sleep: close the recording cleanly (no cooldown — if the call is still
    /// on after wake, detection starts a new recording).
    func willSleep() {
        if autoRoomQuiet { Log.line("uyku: otomatik oda kaydında ses yoktu, atıldı"); discardRecording(); return }
        if inPerson != nil { Log.line("uyku: yüz yüze toplantı kapatılıyor"); endMeeting(app: "In person", duration: Date().timeIntervalSince(recorder.startDate ?? Date())); return }
        guard let e = detector.forceEnd(now: Date(), cooldown: false) else {
            if recorder.isRecording { recorder.discard() }      // a candidate that never confirmed
            detector.cancelCandidate(now: Date(), cooldown: false)   // else it STARTs right after wake, no debounce
            render()                                                  // red icon, meter, idle-sleep block off
            return
        }
        Log.line("uyku: kayıt kapatılıyor")
        handle(e)
    }

    /// Start at login (self-signed app: if SMAppService refuses, say so in the log).
    func registerLoginItem() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let s = SMAppService.mainApp
        guard s.status != .enabled else { return }
        do { try s.register(); Log.line("açılışta başlatma: açıldı") }
        catch { Log.line("açılışta başlatma açılamadı: \(error.localizedDescription) (status \(s.status.rawValue))") }
    }

    func tick() {
        for c in Control.take() { apply(c) }
        defer { writeStatus() }
        for x in echo.tick() { deliver(x) }
        flushPendingAuto()
        checkInPersonPrompt()
        if recorder.isRecording, recorder.micZeroSeconds > 10, micZeroWarned != recorder.dir {
            micZeroWarned = recorder.dir
            recorder.setWarning("no audio from the mic (total silence): if Meet is open in Safari it locks the mic — open it in Brave instead")
        }
        if Date().timeIntervalSince(lastPrepCheck) > 30 {
            lastPrepCheck = Date()
            Peer.flush()
            let week = observer.calendar.week()
            Upcoming.write(week, skip: skipKeys)
            if !recorder.isRecording, LedgerReview.due(), Team.background("defter taraması") { LedgerReview.runAsync() }   // Monday morning, the owner Mac
            recorder.ensureScreen()   // a call window (and its shares) for a recording started by hand
            // Two Macs may share the calendar: only the Mac in use preps and prompts (no double runs).
            if Machine.inUse || recorder.isRecording {   // a long presentation without touching the Mac still counts
                Prep.tick(events: observer.calendar.upcoming())
                checkStarting(observer.calendar.starting())
            }
        }
        if inPerson != nil { return }             // a manual meeting owns the recorder until it ends
        let o = observer.observe(activeApp: detector.activeApp, activeID: detector.activeID)
        lastObservation = o
        let left = detector.endingIn(now: Date())
        if overlay.model.endingIn != left.map({ Int($0.rounded()) }) {
            overlay.model.endingIn = left.map { Int($0.rounded()) }
            recorder.holdScreen(left != nil)
        }
        let nowSharing = detector.activeApp.map { o.sharingApps.contains($0) } ?? false
        if nowSharing != sharing { sharing = nowSharing; recorder.setSharing(nowSharing); minimizeForShare(nowSharing) }
        detector.axTrusted = AXProbe.trusted
        guard let e = detector.step(o, now: Date()) else { return }
        handle(e)
    }
    func render() {
        if recorder.isRecording, recordingActivity == nil {
            recordingActivity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "recording")
        } else if !recorder.isRecording, let a = recordingActivity {
            ProcessInfo.processInfo.endActivity(a); recordingActivity = nil
        }
        let symbol: String   // menu bar logo: visible at a glance, unlike the old ○ glyph
        if let app = detector.activeApp ?? inPerson.map({ _ in "In person" }) {
            symbol = recorder.isRecording ? "record.circle.fill" : "waveform.circle.fill"
            stateLine.title = "Meeting: \(app)" + (recorder.isRecording ? " — recording" : "")
                + (recorder.warning.map { " ⚠︎ \($0)" } ?? "")
        } else if detector.isCandidate {
            symbol = "waveform.circle"; stateLine.title = "Possible meeting…"
        } else {
            symbol = "waveform"; stateLine.title = "Idle"
        }
        idleSymbol = symbol
        updateIcon()
        discardItem.isHidden = !recorder.isRecording
        muteSysItem.isHidden = !recorder.hasSystem; muteMicItem.isHidden = !recorder.hasSystem; scenarioItem.isHidden = !recorder.hasSystem
        for it in scenarioItem.submenu?.items ?? [] { it.state = (it.representedObject as? String) == recorder.scenario.rawValue ? .on : .off }
        if overlay.model.scenario != recorder.scenario.rawValue { overlay.model.scenario = recorder.scenario.rawValue }
        muteSysItem.state = recorder.muted.contains("system") ? .on : .off
        muteMicItem.state = recorder.muted.contains("mic") ? .on : .off
        if overlay.model.call != recorder.hasSystem { overlay.model.call = recorder.hasSystem }
        if overlay.model.mutedSystem != recorder.muted.contains("system") { overlay.model.mutedSystem = recorder.muted.contains("system") }
        if overlay.model.mutedMic != recorder.muted.contains("mic") { overlay.model.mutedMic = recorder.muted.contains("mic") }
        endItem.isHidden = detector.activeApp == nil && inPerson == nil
        inPersonItem.title = inPerson == nil ? "Start in-person meeting (⌃⌥⌘ + Y)" : "End in-person meeting (⌃⌥⌘ + Y)"
        inPersonItem.isHidden = detector.activeApp != nil
        permLine.title = Permissions.summary()
        // A test run that died mid-way leaves exports going to its temp folder: say so loudly.
        if let o = UserDefaults.standard.string(forKey: "exportDir"), !o.isEmpty { permLine.title = "⚠︎ TEST folder: \(o) · " + permLine.title }
    }

    /// The one writer of the menu bar icon (red record / orange pause / idle symbol). The live level
    /// meter lives in the panel, not the menu bar, fed here at 8 Hz while recording.
    func updateIcon() {
        guard let button = statusItem.button else { return }
        button.title = ""
        let s = recorder.isRecording ? (recorder.paused ? "pause.circle.fill" : "record.circle.fill") : idleSymbol
        var cfg = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        if recorder.isRecording {   // the menu bar ignores contentTintColor: colour the symbol itself
            cfg = cfg.applying(.init(paletteColors: [recorder.paused ? .systemOrange : .systemRed]))
        }
        let img = NSImage(systemSymbolName: s, accessibilityDescription: "meetingd")?.withSymbolConfiguration(cfg)
        img?.isTemplate = !recorder.isRecording
        button.image = img
        button.contentTintColor = nil

        if recorder.isRecording, meterTimer == nil {
            let t = Timer(timeInterval: 0.125, repeats: true) { [weak self] _ in self?.feedMeter() }
            RunLoop.main.add(t, forMode: .common)
            meterTimer = t
        } else if !recorder.isRecording {
            meterTimer?.invalidate(); meterTimer = nil
        }
    }

    /// Panel meter: mic | other side (in person: the room only). Published only when a step changes.
    func feedMeter() {
        let lv = recorder.levels, paused = recorder.paused
        let q = (inPerson == nil ? [lv.mic, lv.system] : [lv.mic]).map { paused ? 0 : ($0 * 6).rounded() / 6 }
        if overlay.model.meter.levels != q { overlay.model.meter.levels = q }
        if autoRoomDir != nil, autoRoomDir == recorder.dir, lv.mic > 0.1 { autoRoomLoud += 1 }
        if !recorder.muted.contains("mic") { mutedSpeech.reset() }
        else if mutedSpeech.step(mic: recorder.micMutedLevel, other: lv.system, dt: 0.125) {
            Log.line("uyarı: mikrofon kapalı ama konuşuyorsun")
            notifier.mutedTalking { [weak self] in self?.recorder.setMuted("mic", false); self?.render() }
        }
    }

    @objc func requestPermissions() {
        // Unbundled runs have no usage strings; TCC would kill the process.
        guard Bundle.main.bundleIdentifier != nil else { Log.line("paketsiz çalışma: izin istenmiyor"); return }
        observer.calendar.requestAccess(); observer.calendar.logCalendars()
        MicAudio.requestAccess { ok in if !ok { Log.line("mikrofon izni yok") } }
        if !WindowProbe.canReadTitles { CGRequestScreenCaptureAccess() }
        if !AXProbe.trusted { AXProbe.prompt() }
        render()
    }

    @objc func openLog() { NSWorkspace.shared.open(Log.url) }
}

extension AppController: NSMenuDelegate {
    /// "Sıradaki" line, refreshed each time the menu opens (week() is cached 5 min, filtered live).
    func menuWillOpen(_ menu: NSMenu) {
        // A meeting running now and nothing recording (the prompt was missed, or a call wasn't detected).
        let now = Date()
        nowEvent = recorder.isRecording ? nil : observer.calendar.week().first { $0.start <= now && $0.end > now }
        nowLine.isHidden = nowEvent == nil
        if let e = nowEvent { nowLine.title = "Now: \(e.title) — start recording" }
        nextEvent = observer.calendar.week().first { $0.start > Date() }
        nextLine.isHidden = nextEvent == nil
        guard let e = nextEvent else { return }
        nextLine.title = Self.nextTitle(e)
        nextLine.isEnabled = e.joinURL != nil     // click = join; no link → plain info line
    }

    /// Records the running meeting by hand: mic + the computer's sound, linked to the calendar event.
    @objc func recordNow() {
        guard let e = nowEvent, !recorder.isRecording else { return }
        startInPerson(title: e.title)
    }

    @objc func joinNext() {
        guard let e = nextEvent, let u = e.joinURL else { return }
        Join.open(u, calendar: e.calendar)
    }

    /// "Sıradaki: 14:00 · Sprint review (Teams) · 12 dk sonra" — day word when not today.
    static func nextTitle(_ e: CalEvent, now: Date = Date()) -> String {
        let cal = Calendar.current, f = DateFormatter(), tr = Team.personal
        f.locale = Locale(identifier: tr ? "tr_TR" : "en_GB")
        f.dateFormat = cal.isDate(e.start, inSameDayAs: now) ? "HH:mm"
            : cal.isDate(e.start, inSameDayAs: now.addingTimeInterval(86400)) ? (tr ? "'yarın' HH:mm" : "'tomorrow' HH:mm") : "EEEE HH:mm"
        let mins = Int(e.start.timeIntervalSince(now) / 60)
        return (tr ? "Sıradaki" : "Next") + ": \(f.string(from: e.start)) · \(e.title)" + (e.appHint.map { " (\($0))" } ?? "")
            + (mins < 60 ? (tr ? " · \(max(mins, 1)) dk sonra" : " · in \(max(mins, 1)) min") : "")
    }
}

extension AppController {
    /// "ElevenLabs: 12,3k / 50k kredi" (account) or "Scribe bu ay (bu Mac): 150 / 27k kredi".
    static func scribeText(_ u: Scribe.Usage) -> String {
        func k(_ n: Int) -> String { n >= 1000 ? String(format: "%.1fk", Double(n) / 1000).replacingOccurrences(of: ".0k", with: "k").replacingOccurrences(of: ".", with: ",") : "\(n)" }
        return u.account ? "ElevenLabs: \(k(u.used)) / \(k(u.limit)) kredi" : "Scribe bu ay (bu Mac): \(k(u.used)) / \(k(u.limit)) kredi"
    }
}

extension AppController {
    @objc func toggleMuteSystem() { recorder.setMuted("system", !recorder.muted.contains("system")); render() }
    @objc func toggleMuteMic() { recorder.setMuted("mic", !recorder.muted.contains("mic")); render() }
}

extension AppController {
    @objc func pickScenario(_ sender: NSMenuItem) {
        guard let s = (sender.representedObject as? String).flatMap(Recorder.Scenario.init) else { return }
        recorder.setScenario(s); render()
    }
}

extension AppController {
    /// Which window a call's screen would come from, and one frame of it, shown right away, to check
    /// the detection. Read-only: the recording, if any, is untouched.
    @objc func screenTest() {
        let url = MeetingStore.root.deletingLastPathComponent().appendingPathComponent("screen-test.png")
        try? FileManager.default.removeItem(at: url)
        Task { @MainActor in
            let r = await ScreenCapture.test(to: url)
            Log.line("ekran testi: \(r)")
            let a = NSAlert(); a.messageText = "Screen capture test"; a.informativeText = r
            a.addButton(withTitle: "OK")
            if FileManager.default.fileExists(atPath: url.path) { a.addButton(withTitle: "Open frame") }
            NSApp.activate(ignoringOtherApps: true)
            if a.runModal() == .alertSecondButtonReturn { NSWorkspace.shared.open(url) }
        }
    }
}

extension AppController {
    /// Opened again while running (Finder, Spotlight, `open`): the only sign of life when the icon is hidden.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool { start.show(); return false }
    @objc func showStart() { start.show() }

    /// No window for the icon, or it sits behind the notch: the user can't see it.
    var iconHidden: Bool {
        guard let w = statusItem.button?.window, let s = w.screen ?? NSScreen.main else { return true }
        return !w.occlusionState.contains(.visible) || (s.auxiliaryTopRightArea.map { w.frame.minX < $0.minX } ?? false)
    }

    func setUpStart() {
        // An accessory app has no menu bar of its own, but ⌘C/⌘V/⌘A/⌘W in its windows go through this menu.
        let main = NSMenu(), edit = NSMenu(title: "Edit"), win = NSMenu(title: "Window")
        for (t, s, k) in [("Cut", #selector(NSText.cut(_:)), "x"), ("Copy", #selector(NSText.copy(_:)), "c"),
                          ("Paste", #selector(NSText.paste(_:)), "v"), ("Select All", #selector(NSText.selectAll(_:)), "a")] {
            edit.addItem(withTitle: t, action: s, keyEquivalent: k)
        }
        win.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let app = NSMenu(title: "meetingteam")
        app.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        for m in [app, edit, win] { let i = NSMenuItem(); i.submenu = m; main.addItem(i) }
        NSApp.mainMenu = main

        let m = start.model
        m.onInPerson = { [weak self] in self?.toggleInPerson(); self?.refreshStart() }
        m.onHistory = { [weak self] in self?.showHistory() }
        m.onLanguage = { [weak self] l in self?.pickLanguage(code: l); self?.refreshStart() }
        m.onAllow = { [weak self] p in guard let self else { return }; p.ask(calendar: self.observer.calendar) }
        m.onCapturable = { [weak self] on in self?.overlay.setCapturable(on); self?.start.model.capturable = on }
        start.onRefresh = { [weak self] in self?.refreshStart() }
    }
    func refreshStart() {
        let m = start.model
        let status = stateLine.title == "Idle" ? "Running. Waiting for a meeting." : stateLine.title
        if m.status != status { m.status = status }
        if m.recording != recorder.isRecording { m.recording = recorder.isRecording }
        if m.inPerson != (inPerson != nil) { m.inPerson = inPerson != nil }
        if m.language != Team.language { m.language = Team.language }
        if m.iconHidden != iconHidden { m.iconHidden = iconHidden }
        if m.gettingLanguage != wantedLanguage { m.gettingLanguage = wantedLanguage }
    }

    @objc func pickLanguage(_ sender: NSMenuItem) {
        if let l = sender.representedObject as? String { pickLanguage(code: l) }
    }
    func pickLanguage(code l: String) {
        wantedLanguage = nil
        if l == "tr", Team.language != "tr" { wantedLanguage = l; awaitModel(l) } else { useLanguage(l, now: true) }
        showLanguage()
    }

    /// Turkish counts as picked once its speech model is on disk: until then recordings stay in the old language.
    private func awaitModel(_ l: String, told: Bool = false, misses: Int = 0) {
        DispatchQueue.global(qos: .utility).async {
            let state = LiveTranscriber.modelState(l)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.wantedLanguage == l else { return }      // another pick meanwhile
                let name = Team.languageName(l)
                func give(up why: String) {
                    self.wantedLanguage = nil; self.showLanguage()
                    self.notifier.language("\(name) is not ready", why + " Meetings stay in \(Team.languageName(Team.language)).")
                    Log.line("language \(l): \(why)")
                }
                switch state {
                case "ready":
                    self.wantedLanguage = nil; self.useLanguage(l, now: !told); self.showLanguage()   // after a download: from the next meeting
                    self.notifier.language("Meeting language: \(name)", told && self.recorder.isRecording ? "From the next meeting on. This one stays in \(Team.languageName(self.recorder.language))."
                                            : "Recordings and transcripts are now in \(name) only.")
                case "downloading":
                    if !told { self.notifier.language("Downloading the \(name) speech model", "About 1.6 GB, once. Meetings stay in \(Team.languageName(Team.language)) until it's ready.") }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.awaitModel(l, told: true) }
                case "busy": DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.awaitModel(l, told: told, misses: misses) }
                case nil where misses < 10:       // just starting
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.awaitModel(l, told: told, misses: misses + 1) }
                case nil: give(up: "The speech engine isn't running: brew services start meetingteam.")
                case "outdated": give(up: "The speech engine is an older version: brew services restart meetingteam.")
                case let s?: give(up: "The download didn't finish (\(s.prefix(120))). Pick it again to retry.")
                }
            }
        }
    }

    private func useLanguage(_ l: String, now: Bool) {
        UserDefaults.standard.set(l, forKey: "meetingLanguage")
        Log.line("meeting language: \(l)")
        if now, recorder.isRecording, recorder.language != l { setMeetingLanguage(l) }   // picked during a meeting: that one too
    }

    func showLanguage() {
        languageItem.title = "Meeting language" + (wantedLanguage.map { " (getting \(Team.languageName($0)) ready…)" } ?? "")
        for it in languageItem.submenu?.items ?? [] { it.state = it.representedObject as? String == Team.language ? .on : .off }
    }

    @objc func toggleCards() {
        let on = !Team.cardsOn
        UserDefaults.standard.set(on, forKey: "liveCards")
        cardsItem.state = on ? .on : .off
        Log.line("live cards \(on ? "on" : "off") (applies from the next meeting)")
    }
    @objc func toggleBackground() {
        let on = !Team.backgroundOn
        UserDefaults.standard.set(on, forKey: "claudeBackground")
        backgroundItem.state = on ? .on : .off
        Log.line("background Claude work \(on ? "on" : "off")")
    }
}
