import Foundation
import AppKit
import CoreText
import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// `meetingd --selftest`: assert-based checks for the detector rules (no XCTest in CLT).
enum SelfTest {
    static func run() {
        UserDefaults.standard.register(defaults: ["personalFeatures": true])   // in-process only: the tests cover the full pipeline
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        func at(_ s: Int) -> Date { t0.addingTimeInterval(TimeInterval(s)) }
        let micWin = Observation(micApps: ["Teams"], windowTitles: ["Teams": "Weekly sync | Microsoft Teams"])
        let ev = CalEvent(id: "1", title: "Weekly sync", calendar: "acme", start: at(0), end: at(3600),
                          appHint: "Teams", attendees: ["a", "b"])

        func run(_ d: inout MeetingDetector, _ o: Observation, from: Int, to: Int) -> [(Int, DetectorEvent)] {
            (from...to).compactMap { s in d.step(o, now: at(s)).map { (s, $0) } }
        }
        func starts(_ evs: [(Int, DetectorEvent)]) -> [Int] {
            evs.compactMap { if case .start = $0.1 { return $0.0 }; return nil }
        }

        // mic + window → START after 20 s
        var d = MeetingDetector()
        precondition(starts(run(&d, micWin, from: 0, to: 30)) == [20], "mic+window should start at 20s")

        // mic alone (voice memo) → never
        d = MeetingDetector()
        precondition(starts(run(&d, Observation(micApps: ["Teams"]), from: 0, to: 120)).isEmpty, "mic alone must not start")

        // window + calendar, no mic → never (calendar is never a gate)
        d = MeetingDetector()
        let noMic = Observation(windowTitles: ["Teams": "Weekly sync"], calendar: [ev])
        precondition(starts(run(&d, noMic, from: 0, to: 120)).isEmpty, "no mic must not start")

        // mic + calendar alone → never (calendar never qualifies anything)
        d = MeetingDetector()
        precondition(starts(run(&d, Observation(micApps: ["Teams"], calendar: [ev]), from: 0, to: 120)).isEmpty, "mic+calendar alone must not start")

        // mic + window + calendar → START after 5 s, with the event attached
        d = MeetingDetector()
        let withCal = run(&d, Observation(micApps: ["Teams"], windowTitles: micWin.windowTitles, calendar: [ev]), from: 0, to: 10)
        precondition(starts(withCal) == [5], "calendar should shorten debounce to 5s")
        if case .start(_, _, let picked, _)? = withCal.first(where: { if case .start = $0.1 { return true }; return false })?.1 {
            precondition(picked == ev, "calendar event should be attached")
        }

        // signal flickers off for 15 s mid-meeting → no END; off for 20 s (endGrace) → END
        d = MeetingDetector()
        _ = run(&d, micWin, from: 0, to: 100)
        let gap = run(&d, Observation(), from: 101, to: 115)
        precondition(!gap.contains { if case .end = $0.1 { return true }; return false }, "15s gap must not end")
        _ = run(&d, micWin, from: 116, to: 200)
        let ended = run(&d, Observation(), from: 201, to: 270)
        precondition(ended.contains { if case .end = $0.1 { return $0.0 == 220 }; return false }, "20s silence should end at 220")

        // candidate interrupted before debounce → abandoned, then restarts the clock
        d = MeetingDetector()
        _ = run(&d, micWin, from: 0, to: 10)
        // a one-tick miss keeps the candidate (no new recording dir); 5 s of nothing abandons it
        precondition(run(&d, Observation(), from: 11, to: 14).isEmpty, "short miss keeps the candidate")
        let ab = run(&d, Observation(), from: 15, to: 16)
        precondition(ab.first.map { $0.1 == .abandoned(app: "Teams") } ?? false, "interrupted candidate should abandon: \(ab)")
        precondition(starts(run(&d, micWin, from: 17, to: 45)) == [37], "debounce restarts after abandon")

        // event picking prefers matching app link over closer start
        let meet = CalEvent(id: "2", title: "Meet thing", calendar: "x", start: at(60), end: at(900),
                            appHint: "Meet", attendees: [])
        let teamsLater = CalEvent(id: "3", title: "Teams thing", calendar: "x", start: at(-100), end: at(900),
                                  appHint: "Teams", attendees: [])
        precondition(MeetingDetector.pickEvent([meet, teamsLater], app: "Teams", now: at(0)) == teamsLater)

        // force end: no new recording while Teams still holds the mic; once released, normal again
        d = MeetingDetector()
        _ = run(&d, micWin, from: 0, to: 30)
        precondition(d.endingIn(now: at(30)) == nil, "no countdown while mic is held")
        precondition(d.forceEnd(now: at(31)) != nil && d.activeApp == nil, "force end")
        precondition(starts(run(&d, micWin, from: 32, to: 90)).isEmpty, "cooldown: no restart while mic held")
        _ = run(&d, Observation(), from: 91, to: 92)
        precondition(starts(run(&d, micWin, from: 93, to: 120)) == [113], "after release, detection is normal again")
        _ = run(&d, Observation(), from: 121, to: 131)
        precondition(abs((d.endingIn(now: at(131)) ?? -1) - 10) < 1.5, "countdown ~10 s left")

        // listen-only (muted) in a browser: the meeting's tab + its leave control + audio → START at 5 s
        let code = "Meet - abc-defg-hij"
        d = MeetingDetector()
        let listen = Observation(windowTitles: ["Chrome": code], axApps: ["Chrome"], audioApps: ["Chrome"])
        precondition(starts(run(&d, listen, from: 0, to: 10)) == [5], "listen-only path should start")
        // the meeting's tab + audio (+ calendar) but no leave control ever (lobby, YouTube in a Meet-titled tab) → never
        d = MeetingDetector()
        let noLeave = Observation(windowTitles: ["Chrome": code], calendar: [ev], audioApps: ["Chrome"])
        precondition(starts(run(&d, noLeave, from: 0, to: 120)).isEmpty, "code tab without leave must not start")

        // after START, AX alone (generic "Leave" dialog) must not keep it alive
        d = MeetingDetector()
        _ = run(&d, micWin, from: 0, to: 30)
        let axOnly = run(&d, Observation(axApps: ["Teams"]), from: 31, to: 100)
        precondition(axOnly.contains { if case .end = $0.1 { return true }; return false }, "AX alone must not extend")
        // audio without the meeting's tab (YouTube after hang-up) must not keep it alive
        d = MeetingDetector()
        _ = run(&d, listen, from: 0, to: 10)
        let yt = run(&d, Observation(windowTitles: ["Chrome": "Lofi beats - YouTube"], audioApps: ["Chrome"]), from: 11, to: 80)
        precondition(yt.contains { if case .end = $0.1 { return true }; return false }, "audio without the meeting tab must end")

        // case a: Meet HOME page in Brave + audio + mic + calendar → never
        d = MeetingDetector()
        let home = Observation(micApps: ["Brave"], windowTitles: [:], calendar: [ev], audioApps: ["Brave"])
        precondition(meetingApps.first { $0.name == "Brave" }!.titleMatches("Google Meet") == false, "home title must not match")
        precondition(starts(run(&d, home, from: 0, to: 120)).isEmpty, "Meet home must not start")

        // case b: lobby (code + mic + "Join now" + calendar) never records; joining → START within 5 s
        d = MeetingDetector()
        let lobby = Observation(micApps: ["Safari"], windowTitles: ["Safari": code], calendar: [ev], audioApps: ["Safari"], joinApps: ["Safari"])
        let lob = run(&d, lobby, from: 0, to: 120)
        precondition(lob.isEmpty, "lobby must not even be a candidate: \(lob)")
        let joined = Observation(micApps: ["Safari"], windowTitles: ["Safari": code], axApps: ["Safari"], calendar: [ev], audioApps: ["Safari"])
        precondition(starts(run(&d, joined, from: 121, to: 130)) == [126], "joining after the lobby should start at 5 s")
        // "You left the meeting" (rejoin control) ends it
        let left = run(&d, Observation(micApps: [], windowTitles: ["Safari": code], audioApps: ["Safari"], joinApps: ["Safari"]), from: 131, to: 160)
        precondition(left.contains { if case .end = $0.1 { return $0.0 == 150 }; return false }, "rejoin page should end after grace")

        // case c: same Meet code Safari → Brave is one meeting (moved, no END, no new START)
        d = MeetingDetector()
        let inSafari = Observation(micApps: ["Safari"], windowTitles: ["Safari": code], axApps: ["Safari"], audioApps: ["Safari"])
        _ = run(&d, inSafari, from: 0, to: 30)
        let inBrave = Observation(micApps: ["Brave"], windowTitles: ["Brave": code], audioApps: ["Brave"])
        let mv = run(&d, inBrave, from: 31, to: 90)
        precondition(mv.first.map { $0.1 == .moved(from: "Safari", to: "Brave") } ?? false, "same code in Brave should move: \(mv)")
        precondition(mv.count == 1 && d.activeApp == "Brave", "one moved event, still on: \(mv)")
        // background tab after the latch: code from the tab strip, no leave in AX → stays on; tab closed → ends
        let bg = run(&d, Observation(micApps: ["Brave"], windowTitles: ["Brave": code], audioApps: ["Brave"]), from: 91, to: 200)
        precondition(bg.isEmpty, "background call tab stays on")
        let closed = run(&d, Observation(audioApps: ["Brave"]), from: 201, to: 240)
        precondition(closed.contains { if case .end = $0.1 { return true }; return false }, "closing the call tab ends")
        // left in a background tab: mic released, the tab's audio lingers → END 20 s after the mic, not the audio
        d = MeetingDetector()
        _ = run(&d, inSafari, from: 0, to: 30)
        let linger = run(&d, Observation(windowTitles: ["Safari": code], audioApps: ["Safari"]), from: 31, to: 60)
        precondition(linger.contains { if case .end = $0.1 { return $0.0 == 50 }; return false }, "lingering audio must not hold: \(linger)")
        // listen-only (never had the mic): audio keeps it on
        d = MeetingDetector()
        precondition(run(&d, listen, from: 0, to: 200).filter { if case .end = $0.1 { return true }; return false }.isEmpty, "listen-only stays on")

        // the next meeting's lobby in another window of the same browser doesn't end the call (leave visible)
        d = MeetingDetector()
        _ = run(&d, inSafari, from: 0, to: 30)
        let twoWin = run(&d, Observation(micApps: ["Safari"], windowTitles: ["Safari": code], axApps: ["Safari"], audioApps: ["Safari"], joinApps: ["Safari"]), from: 31, to: 90)
        precondition(twoWin.isEmpty, "other lobby window must not end the call: \(twoWin)")
        // the same without a leave control (the call came in blind): the other window's lobby still doesn't end it
        d = MeetingDetector()
        let blindCall = Observation(micApps: ["Brave"], windowTitles: ["Brave": code], audioApps: ["Brave"])
        _ = run(&d, blindCall, from: 0, to: 70)
        precondition(d.activeApp == "Brave", "blind call started")
        var otherLobby = blindCall; otherLobby.joinApps = ["Brave"]; otherLobby.joinIDs = ["Brave": ["meet - qrs-tuvw-xyz"]]
        precondition(run(&d, otherLobby, from: 71, to: 130).isEmpty, "another window's lobby must not end a blind call")
        var ownLeft = blindCall; ownLeft.joinApps = ["Brave"]; ownLeft.joinIDs = ["Brave": [code.lowercased()]]
        precondition(run(&d, ownLeft, from: 131, to: 160).contains { if case .end = $0.1 { return true }; return false }, "own Rejoin ends it")

        // after END the leave latch is gone: the old tab + another tab's audio doesn't restart it
        d = MeetingDetector()
        _ = run(&d, inSafari, from: 0, to: 30)
        _ = run(&d, Observation(), from: 31, to: 60)
        precondition(d.activeApp == nil, "ended")
        precondition(starts(run(&d, Observation(windowTitles: ["Safari": code], audioApps: ["Safari"]), from: 61, to: 200)).isEmpty, "finished meeting must not restart on audio")
        precondition(!meetingApps.first { $0.name == "Brave" }!.titleMatches("Calls | Microsoft Teams"), "Calls tab is not a call")
        precondition(meetingApps.first { $0.name == "Brave" }!.titleMatches("Meeting with Robin | Microsoft Teams"), "Teams web meeting title")

        // a different meeting code is a different meeting (no move)
        d = MeetingDetector()
        _ = run(&d, inSafari, from: 0, to: 30)
        let other = run(&d, Observation(micApps: ["Brave"], windowTitles: ["Brave": "Meet - xyz-wxyz-xyz"], axApps: ["Brave"], audioApps: ["Brave"]), from: 31, to: 60)
        precondition(!other.contains { if case .moved = $0.1 { return true }; return false }, "other code must not move")

        // a lobby candidate can't happen, but a candidate moving browsers keeps its clock
        d = MeetingDetector()
        _ = run(&d, inSafari, from: 0, to: 2)
        precondition(starts(run(&d, inBrave, from: 3, to: 10)) == [5], "candidate move keeps the debounce clock")

        // joined in a background browser (AX can't see in): tab + mic → silent candidate at once, START at 60 s;
        // brought to the front as a lobby ("Join now") → abandoned
        d = MeetingDetector()
        let blind = Observation(micApps: ["Brave"], windowTitles: ["Brave": code], audioApps: ["Brave"])
        let bl = run(&d, blind, from: 0, to: 70)
        precondition(bl.first.map { $0.0 == 0 && $0.1 == .candidate(app: "Brave") } ?? false && starts(bl) == [60], "blind join: \(bl)")
        d = MeetingDetector()
        _ = run(&d, blind, from: 0, to: 30)
        let back = run(&d, Observation(micApps: ["Brave"], windowTitles: ["Brave": code], joinApps: ["Brave"]), from: 31, to: 40)
        precondition(back.contains { $0.1 == .abandoned(app: "Brave") }, "lobby in front abandons the blind candidate: \(back)")

        // no Accessibility permission: a browser call tab + mic still starts (old rule)
        d = MeetingDetector(); d.axTrusted = false
        precondition(starts(run(&d, Observation(micApps: ["Brave"], windowTitles: ["Brave": code]), from: 0, to: 30)) == [20], "no-AX fallback")

        // Teams web chat tab + mic (dictation) → never; Teams native call with leave + mic → START at 5 s (21 s call)
        d = MeetingDetector()
        let chat = Observation(micApps: ["Brave"], windowTitles: [:], audioApps: ["Brave"])
        precondition(meetingApps.first { $0.name == "Brave" }!.titleMatches("Chat | Robin | Microsoft Teams") == false)
        precondition(starts(run(&d, chat, from: 0, to: 120)).isEmpty, "Teams chat tab must not start")
        d = MeetingDetector()
        precondition(starts(run(&d, Observation(micApps: ["Teams"], axApps: ["Teams"]), from: 0, to: 21)) == [5], "native leave+mic starts at 5 s")

        // cooldown is per meeting: "bitir" on one Meet doesn't block another code
        d = MeetingDetector()
        _ = run(&d, inSafari, from: 0, to: 30)
        _ = d.forceEnd(now: at(31))
        precondition(starts(run(&d, inSafari, from: 32, to: 90)).isEmpty, "cooldown: same meeting doesn't restart")
        let otherCode = Observation(micApps: ["Brave"], windowTitles: ["Brave": "Meet - xyz-wxyz-xyz"], axApps: ["Brave"], audioApps: ["Brave"])
        precondition(!starts(run(&d, otherCode, from: 91, to: 100)).isEmpty, "another meeting starts during cooldown")

        // the event whose link carries the tab's code wins
        let meetEv = CalEvent(id: "m", title: "Meet one", calendar: "x", start: at(600), end: at(900), appHint: "Meet",
                              attendees: [], joinURL: URL(string: "https://meet.google.com/abc-defg-hij"))
        let near = CalEvent(id: "n", title: "Near", calendar: "x", start: at(0), end: at(900), appHint: "Meet", attendees: [])
        precondition(MeetingDetector.pickEvent([near, meetEv], app: "Brave", now: at(0), title: code) == meetEv)

        // stable event key: moved 5 min earlier keeps the key; next week's occurrence differs
        let occ = Date(timeIntervalSince1970: 1_800_000_000)
        let orig = CalEvent(id: "EXT-1", title: "Sync", calendar: "x", start: occ, end: occ.addingTimeInterval(1800), appHint: "Meet",
                            attendees: ["a"], occurrence: occ)
        let movedEv = CalEvent(id: "EXT-1", title: "Sync (moved)", calendar: "x", start: occ.addingTimeInterval(-300),
                               end: occ.addingTimeInterval(1500), appHint: "Meet", attendees: ["a"], occurrence: occ)
        let nextWeek = CalEvent(id: "EXT-1", title: "Sync", calendar: "x", start: occ.addingTimeInterval(7 * 86400),
                                end: occ.addingTimeInterval(7 * 86400 + 1800), appHint: "Meet", attendees: ["a"], occurrence: occ.addingTimeInterval(7 * 86400))
        precondition(Prep.key(orig) == Prep.key(movedEv), "moved event keeps its key")
        precondition(Prep.key(orig) != Prep.key(nextWeek), "each occurrence has its own key")
        precondition(Prep.key(orig).hasPrefix(Control.iso(occ).prefix(10)), "key starts with the date (skipKeys pruning)")
        // ledger: each Mac writes only its own file; the newest updated_at wins across files
        do {
            let ld = FileManager.default.temporaryDirectory.appendingPathComponent("meetingd-ledger-\(getpid())")
            try? FileManager.default.removeItem(at: ld)
            try? FileManager.default.createDirectory(at: ld, withIntermediateDirectories: true)
            let foreign = Ledger.Entry(id: "x1", meeting_id: "m-other", at: "2026-11-26T10:00:00+01:00", kind: "taahhüt", text: "Diğer Mac'in maddesi",
                                       org: "acme", title: "T", attendees: [], status: "open")
            let otherFile = ld.appendingPathComponent("ledger-other-mac.jsonl")
            Ledger.replace(meetingID: "m-other", with: [foreign], at: otherFile)
            let before = try? String(contentsOf: otherFile, encoding: .utf8)
            precondition(Ledger.setStatus(id: "x1", done: true, in: ld, now: t0.addingTimeInterval(100)), "foreign entry closable")
            precondition((try? String(contentsOf: otherFile, encoding: .utf8)) == before, "the other Mac's file is never edited")
            precondition(Ledger.loadAll(in: ld).count == 1 && Ledger.loadAll(in: ld)[0].status == "done", "merged: one entry, done")
            precondition(Ledger.setStatus(id: "x1", done: false, in: ld, now: t0.addingTimeInterval(200)), "reopen")
            precondition(Ledger.loadAll(in: ld).map(\.status) == ["open"] && Ledger.load(from: ld.appendingPathComponent(Ledger.fileName)).count == 1, "one copy, reopened")
            // hand merge of three, a new sentence, undo; dismiss and restore (contract with the tablet app)
            var more = [foreign]
            for n in 2...3 { var e = foreign; e.id = "x\(n)"; e.text = "Madde \(n)"; more.append(e) }
            Ledger.replace(meetingID: "m-other", with: more, at: otherFile)
            precondition(Ledger.merge(keep: "x1", ids: ["x2", "x3"], text: "Birleşik", in: ld, now: t0.addingTimeInterval(300)), "merge 3")
            var all = Ledger.loadAll(in: ld)
            precondition(all.filter(\.folded).map(\.same_as) == ["x1", "x1"] && all.first { $0.id == "x1" }?.text == "Birleşik"
                         && all.first { $0.id == "x1" }?.orig_text == "Diğer Mac'in maddesi", "merged under x1 with a new sentence")
            precondition(Ledger.unmerge(keep: "x1", in: ld, now: t0.addingTimeInterval(400)), "unmerge")
            all = Ledger.loadAll(in: ld)
            precondition(!all.contains(where: \.folded) && all.first { $0.id == "x1" }?.text == "Diğer Mac'in maddesi", "unmerged, text back")
            precondition(Ledger.setStatus(id: "x2", status: "dismissed", in: ld, now: t0.addingTimeInterval(500))
                         && Ledger.loadAll(in: ld).first { $0.id == "x2" }?.status == "dismissed", "dismiss")
            precondition((try? String(contentsOf: otherFile, encoding: .utf8))?.contains("same_as") == false, "still never the other Mac's file")
            // an offline tablet tap older than the last change is ignored
            precondition(Ledger.setStatus(id: "x2", status: "done", in: ld, now: t0.addingTimeInterval(450))
                         && Ledger.loadAll(in: ld).first { $0.id == "x2" }?.status == "dismissed", "an older command doesn't roll back")
            try? FileManager.default.removeItem(at: ld)
        }

        // skip: old-key skips still count; a moved event keeps its skip;
        // another occurrence of the series is not skipped
        precondition(Prep.skipped(orig, [Prep.legacyKey(orig)]) && Prep.skipped(movedEv, [Prep.key(orig)]), "legacy/moved skip")
        precondition(!Prep.skipped(nextWeek, [Prep.key(orig)]), "skip is per occurrence")
        // the same meeting in two calendars (different ids) → one copy, the same whichever order EventKit returns
        let copyA = CalEvent(id: "AAA", title: "Globex sync", calendar: "Calendar · Globex", start: occ, end: occ.addingTimeInterval(1800), appHint: "Teams", attendees: ["a"], occurrence: occ)
        let copyB = CalEvent(id: "BBB", title: "Globex sync", calendar: "Globex shared", start: occ, end: occ.addingTimeInterval(1800), appHint: "Teams", attendees: ["a"], occurrence: occ)
        precondition(CalendarProbe.dedupe([copyA, copyB]) == [copyA] && CalendarProbe.dedupe([copyB, copyA]) == [copyA], "stable dedupe")
        // a Meet event with a different code is never this call; joined early → the event whose link has the code
        let otherMeet = CalEvent(id: "o", title: "Skipped long one", calendar: "x", start: at(-600), end: at(3000), appHint: "Meet",
                                 attendees: [], joinURL: URL(string: "https://meet.google.com/zzz-zzzz-zzz"))
        precondition(MeetingDetector.pickEvent([otherMeet], app: "Brave", now: at(0), title: code) == nil, "other code must not match")
        precondition(MeetingDetector.pickEvent([otherMeet], app: "Teams", now: at(0), title: "Weekly | Microsoft Teams") == nil, "another app's event is never picked")
        let plain = CalEvent(id: "p", title: "Room thing", calendar: "x", start: at(-60), end: at(600), appHint: nil, attendees: ["a"])
        precondition(MeetingDetector.pickEvent([otherMeet, plain], app: "Teams", now: at(0)) == plain, "a link-less event still matches")
        precondition(MeetingDetector.earlyEvent([otherMeet, meetEv], app: "Brave", title: code) == meetEv, "early join by code")
        precondition(MeetingDetector.earlyEvent([otherMeet], app: "Brave", title: code) == nil, "early join: no code match → none")

        // starting prompt window: just before, and up to 5 min after the start (moved to "now")
        do {   // team: a meeting is transcribed in its own language only, whatever the menu or the live text says
            UserDefaults.standard.register(defaults: ["personalFeatures": false])
            defer { UserDefaults.standard.register(defaults: ["personalFeatures": true]) }
            let ld = FileManager.default.temporaryDirectory.appendingPathComponent("meetingd-lang-\(getpid())")
            defer { try? FileManager.default.removeItem(at: ld) }
            try! FileManager.default.createDirectory(at: ld.appendingPathComponent("chunks"), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: ld.appendingPathComponent("meeting.json").path, contents: Data("{}".utf8))   // without it the pass takes the meeting for deleted
            try! WavWriter.write([Float](repeating: 0.1, count: 16000), to: ld.appendingPathComponent("chunks/room-0.wav"))
            try! #"{"channel":"room","t0_ms":0,"t1_ms":1000,"file":"chunks/room-0.wav"}"#.write(to: ld.appendingPathComponent("chunks.jsonl"), atomically: true, encoding: .utf8)
            try! #"{"channel":"room","t0_ms":0,"t1_ms":1000,"text":"we will ship this on Friday and that is the plan"}"#.write(to: ld.appendingPathComponent("live.jsonl"), atomically: true, encoding: .utf8)
            func asked(_ saved: String?) -> [String] {
                var m = MeetingMeta(id: "lang", started_at: 0, app: "In person", status: "done"); m.language = saved
                var used: [String] = []
                let sp = FinalTranscript.speech(dir: ld, meta: m, lang: nil, transcribe: { used.append($1); return "tamam" }, scribe: false)
                return used + [sp?.dominant ?? "-"]
            }
            precondition(asked("tr") == ["tr", "tr"], "a Turkish meeting stays Turkish: \(asked("tr"))")
            precondition(asked("en") == ["en", "en"] && asked(nil) == ["en", "en"], "from before the setting: English")
            let lt = LiveTranscriber(dir: ld, lang: "tr")
            precondition(lt.current == "tr" && lt.isManual, "live: locked from the first chunk")
        }
        do {   // menu "Sıradaki" line
            let now = Date(), e = CalEvent(id: "x", title: "Sprint", calendar: "c", start: now.addingTimeInterval(12 * 60 + 5),
                                           end: now.addingTimeInterval(3600), appHint: "Teams", attendees: [])
            let t = AppController.nextTitle(e, now: now)
            precondition(t.hasPrefix("Sıradaki: ") && t.contains("· Sprint (Teams)") && t.hasSuffix("· 12 dk sonra"), t)
        }
        precondition(Prep.startingSoon(60) && Prep.startingSoon(-60) && !Prep.startingSoon(-400) && !Prep.startingSoon(200))

        // question detector + hallucination filter
        precondition(QuestionDetector.isQuestion("Ses sunucusunun portu neydi"))
        precondition(QuestionDetector.isQuestion("Bunu bu hafta mı yapıyoruz"))
        precondition(QuestionDetector.isQuestion("When do we ship this"))
        precondition(!QuestionDetector.isQuestion("Tamam, bunu yarın yaparız."))
        precondition(!QuestionDetector.isQuestion("Mimari tarafta sorun yok."))
        // more question / not-a-question cases
        for q in ["Can we ship it on Friday?", "Is this ready", "Does it work on prod", "Bunu yapabilir misiniz",
                  "Deploy oldu muydu", "Hazır mıyım", "Bunu kim yapacak", "What's the plan for Kafka",
                  "Bunu yarın mı deploy ediyoruz?"] {
            precondition(QuestionDetector.isQuestion(q), "should be a question: \(q)")
        }
        for n in ["That's what I said yesterday", "I know how it works", "When we deploy, the service which scales",
                  "Ne kadar güzel olmuş", "Nasıl olsa yarın bakarız", "Bu gecikmeye neden oluyor",
                  "Tamam, cuma günü yaparız."] {
            precondition(!QuestionDetector.isQuestion(n), "should not be a question: \(n)")
        }
        // the closing "?" survives the filters
        precondition(LiveTranscriber.stripHallucinations("Can we ship it on Friday?") == "Can we ship it on Friday?")
        precondition(LiveTranscriber.stripHallucinations("... evet, tamam.") == "evet, tamam.")
        precondition(LiveTranscriber.isHallucination("İzlediğiniz için teşekkür ederim."))
        precondition(!LiveTranscriber.isHallucination("Ses sunucusunun portu neydi?"))
        precondition(LiveTranscriber.stripHallucinations("abone ol abone ol abone ol bu sayfa güzel çalışıyor")
                     == "bu sayfa güzel çalışıyor", LiveTranscriber.stripHallucinations("abone ol abone ol abone ol bu sayfa güzel çalışıyor"))
        precondition(LiveTranscriber.isHallucination("Abone olmayı unutmayın!"))

        precondition(LiveTranscriber.hasForeignScript("아마따지. 네?") && LiveTranscriber.hasForeignScript("嘛 Several존"))
        precondition(!LiveTranscriber.hasForeignScript("Çok iyi, kahveyi aldım. Deploy on Friday?"))
        precondition(LiveTranscriber.suspect("Literally Sax unser Matrix") && LiveTranscriber.suspect("嘛 Several존"))
        precondition(!LiveTranscriber.suspect("Great job everyone") && !LiveTranscriber.suspect("Thanks, see you tomorrow"))
        precondition(!LiveTranscriber.suspect("Bunu yarın deploy ederiz") && !LiveTranscriber.suspect("We ship it on Friday")
                     && !LiveTranscriber.suspect("Evet"))
        precondition(LiveTranscriber.collapseRepeats("Tamamdır, tamamdır. Tamamdır. Tamamdır. Her şey hazır")
                     == "Tamamdır. Her şey hazır", LiveTranscriber.collapseRepeats("Tamamdır, tamamdır. Tamamdır. Tamamdır. Her şey hazır"))
        precondition(LiveTranscriber.collapseRepeats("bu bir test, bu bir test, bu bir test") == "bu bir test")
        precondition(LiveTranscriber.collapseRepeats("evet evet, tamam") == "evet evet, tamam")   // 2× is normal speech
        do {   // long loops: first copy kept, later copies and a cut-off tail dropped
            let a = LiveTranscriber.collapseRepeats("Bizim planımız şu yani. Bu raporlar... ...bizim planımız şu yani. Bu raporlar... ...bizim planımız şu yani. Bu ra")
            precondition(a == "Bizim planımız şu yani. Bu raporlar...", a)
            let b = LiveTranscriber.collapseRepeats("Ayrıca bir de çünkü zaten sayfada da liste var Tablo var. Ayrıca bir de. Ayrıca bir de. Çünkü zaten sayfada da liste var Tablo var. Ayrıca bir de. Çünkü zaten sayfada da liste var Tablo var. Ayrıca bir de. Ç")
            precondition(!b.lowercased().contains("tablo var. ayrıca bir de. çünkü zaten sayfada"), b)
            let c = LiveTranscriber.collapseRepeats("The whole thing is that the whole thing is that the whole thing is that the whole th")
            precondition(c == "The whole thing is that", c)
            let keep = "Bence onu da bu hafta bitirelim yani. Ay sonu olduğu için raporu mutlaka teslim etmemiz gerekiyor."
            precondition(LiveTranscriber.collapseRepeats(keep) == keep, "no loop: untouched")
        }

        // bundle prefix + title regex
        let teams = meetingApps.first { $0.name == "Teams" }!
        precondition(teams.owns(bundleID: "com.microsoft.teams2.helper"))
        precondition(!teams.owns(bundleID: "com.tinyspeck.slackmacgap"))
        let chrome = meetingApps.first { $0.name == "Chrome" }!
        precondition(chrome.titleMatches("Meet - abc-defg-hij"))
        precondition(!chrome.titleMatches("Meeting notes - Google Docs"))
        precondition(CalendarProbe.hint("Join: https://teams.microsoft.com/l/meetup-join/x") == "Teams")

        captureChecks()
        print("selftest OK")
    }

    static func exportChecks(tmp: URL) {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let ev = CalEvent(id: "e", title: "Weekly sync", calendar: "alex@acme.com", start: start, end: start + 3600,
                          appHint: "Teams", attendees: ["Ali", "Ayşe"])
        let x = MeetingExport(id: "m1", title: "Weekly sync", app: "Teams", event: ev, start: start, root: tmp)
        x.line(LiveLine(channel: "system", t0_ms: 5000, t1_ms: 8000, text: "Deploy cuma mı?"))
        x.line(LiveLine(channel: "mic", t0_ms: 2000, t1_ms: 4000, text: "Merhaba"))        // arrives late, sorts first
        x.finish()
        guard let d = MeetingExport.read(tmp.appendingPathComponent("m1.json")) else { preconditionFailure("export unreadable") }
        precondition(d.schema == 1 && d.status == "done" && d.ended_at != nil && d.calendar?.attendees.count == 2)
        precondition(d.items.map(\.kind) == ["me", "them"] && d.items[0].text == "Merhaba", "export order")
        let clock = DateFormatter(); clock.dateFormat = "HH:mm:ss"
        precondition(d.items[1].time == clock.string(from: start + 5), "export local time")
        precondition(MeetingExport.cleanTitle("Meeting with Alex Doe | globex.com | t@f.com") == "Meeting with Alex Doe")
        let y = MeetingExport(id: "m2", title: "t", app: "Teams", event: nil, start: start, root: tmp)
        y.discard()
        precondition(!FileManager.default.fileExists(atPath: tmp.appendingPathComponent("m2.json").path), "discard removes")
    }

    static func v3Checks(tmp: URL) {
        // Org: the Teams tenant in the window title decides
        precondition(Org.classify(windowTitle: "Meeting with X | globex.com | x@globex.com", event: nil) == .globex)
        let acmeEv = CalEvent(id: "1", title: "Sync", calendar: "alex@acme.com", start: Date(), end: Date(),
                              appHint: "Meet", attendees: ["a@acme.com"])
        precondition(Org.classify(windowTitle: "Meet - abc", event: acmeEv) == .acme)
        precondition(Org.classify(windowTitle: "Meet - abc", event: nil) == .unknown)

        // Echo: the mic copy of the other side's sentence is dropped, real replies stay
        let sys = LiveLine(channel: "system", t0_ms: 10_000, t1_ms: 14_000, text: "Deploy'u cuma günü yapalım mı sence")
        let echoMic = LiveLine(channel: "mic", t0_ms: 10_400, t1_ms: 14_200, text: "deploy u cuma günü yapalım mı sence")
        let reply = LiveLine(channel: "mic", t0_ms: 14_500, t1_ms: 17_000, text: "Bence perşembe daha iyi olur çünkü")
        precondition(EchoFilter.isEcho(echoMic, of: [sys]) && !EchoFilter.isEcho(reply, of: [sys]))
        // bag-of-words false positive: a short real reply vs a long system line with the same words scattered
        let longSys = LiveLine(channel: "system", t0_ms: 30_000, t1_ms: 40_000,
                               text: "Evet ben de düşündüm, bence bu konuda haklısın ama öyle değil, de bir bakalım")
        let realReply = LiveLine(channel: "mic", t0_ms: 31_000, t1_ms: 33_000, text: "Evet bence de öyle")
        precondition(!EchoFilter.isEcho(realReply, of: [longSys]), "scattered words are not an echo")
        precondition(EchoFilter.dedupe([sys, echoMic, reply]).map(\.channel) == ["system", "mic"])
        let ef = EchoFilter()
        let t0 = Date(timeIntervalSince1970: 0)
        precondition(ef.add(echoMic, now: t0).isEmpty, "mic held")
        precondition(ef.add(sys, now: t0 + 1).map(\.channel) == ["system"] && ef.dropped == 1, "echo dropped on system arrival")
        _ = ef.add(reply, now: t0 + 2)
        precondition(ef.tick(now: t0 + 6).isEmpty && ef.tick(now: t0 + 10.1).map(\.text) == [reply.text], "reply released after hold cap")
        // …or earlier, as soon as a later system line shows transcription has moved past it
        let ef2 = EchoFilter()
        _ = ef2.add(reply, now: t0)
        let later = LiveLine(channel: "system", t0_ms: 20_000, t1_ms: 23_000, text: "Tamam, perşembe olsun")
        precondition(ef2.add(later, now: t0 + 1).map(\.channel) == ["system", "mic"], "released when system passes it")

        // Final transcript helpers
        precondition(FinalTranscript.language(of: "Bunu yarın deploy ederiz, tamam mı?") == "tr")
        precondition(FinalTranscript.language(of: "What did we decide in the Northwind meeting today?") == "en")
        let joined = FinalTranscript.joinTurns([
            LiveLine(channel: "mic", t0_ms: 0, t1_ms: 3000, text: "a"), LiveLine(channel: "mic", t0_ms: 4000, t1_ms: 6000, text: "b"),
            LiveLine(channel: "system", t0_ms: 6500, t1_ms: 8000, text: "c"), LiveLine(channel: "mic", t0_ms: 20000, t1_ms: 21000, text: "d")])
        precondition(joined.map(\.text) == ["a. b", "c", "d"], "joinTurns \(joined.map(\.text))")
        let mixed = FinalTranscript.joinTurns([
            LiveLine(channel: "mic", t0_ms: 0, t1_ms: 3000, text: "Bunu yarın yaparız."),
            LiveLine(channel: "mic", t0_ms: 3500, t1_ms: 6000, text: "What do we ship this week?")])
        precondition(mixed.count == 2, "TR and EN stay separate paragraphs")

        // Final transcript end-to-end on a fake meeting dir, with a fake STT
        let md = tmp.appendingPathComponent("m-final")
        try! FileManager.default.createDirectory(at: md.appendingPathComponent("chunks"), withIntermediateDirectories: true)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        MeetingStore.write(MeetingMeta(id: "m-final", started_at: Int64(start.timeIntervalSince1970 * 1000), ended_at: nil,
                                       app: "Teams", window_title: "Weekly | globex.com", status: "done"), to: md)
        let rows = [("mic", 0, "chunks/mic-0.wav", "Merhaba herkese"), ("system", 4000, "chunks/system-4000.wav", "Selam, deploy cuma mı"),
                    ("mic", 9000, "chunks/mic-9000.wav", "嘛 Several존")]
        var cj = "", lj = ""
        for (ch, t, f, text) in rows {
            try! WavWriter.write([0, 0, 0], to: md.appendingPathComponent(f))
            cj += "{\"channel\":\"\(ch)\",\"t0_ms\":\(t),\"t1_ms\":\(t + 3000),\"file\":\"\(f)\"}\n"
            lj += "{\"channel\":\"\(ch)\",\"t0_ms\":\(t),\"t1_ms\":\(t + 3000),\"text\":\"\(text)\"}\n"
        }
        try! cj.write(to: md.appendingPathComponent("chunks.jsonl"), atomically: true, encoding: .utf8)
        try! lj.write(to: md.appendingPathComponent("live.jsonl"), atomically: true, encoding: .utf8)
        var asked: [String] = []
        let out = FinalTranscript.build(dir: md, exportDir: tmp.appendingPathComponent("exp")) { url, lang in
            asked.append(lang)
            return url.lastPathComponent == "mic-9000.wav" ? "嘛" : "\(lang): " + url.lastPathComponent
        }
        let txt = try! String(contentsOf: out!, encoding: .utf8)
        precondition(asked == ["tr", "tr", "tr"], "chunk languages \(asked)")
        precondition(txt.contains("**You:** tr: mic-0.wav") && txt.contains("**Them:** tr: system-4000.wav"))
        precondition(!txt.contains("嘛") && !txt.contains("Several"), "foreign garbage neither from STT nor live")
        precondition(FileManager.default.fileExists(atPath: tmp.appendingPathComponent("exp/m-final.md").path), "vault copy")

        // Screens (with text, and a picture-only frame) + summary in the final transcript (fake summarizer)
        func jpg(_ url: URL, gray: CGFloat) {
            let ctx = CGContext(data: nil, width: 320, height: 180, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(CGColor(gray: gray, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
            let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(d, ctx.makeImage()!, nil); CGImageDestinationFinalize(d)
        }
        try! FileManager.default.createDirectory(at: md.appendingPathComponent("frames"), withIntermediateDirectories: true)
        jpg(md.appendingPathComponent("frames/0001.jpg"), gray: 0.5)
        jpg(md.appendingPathComponent("frames/0002.jpg"), gray: 0.2)
        try! ("{\"t_ms\":5000,\"file\":\"frames/0001.jpg\",\"text\":\"Q3 roadmap\\nKafka migration\\nOwner: Ali\"}\n"
              + "{\"t_ms\":7000,\"file\":\"frames/0002.jpg\",\"text\":\"\"}\n")
            .write(to: md.appendingPathComponent("screen.jsonl"), atomically: true, encoding: .utf8)
        try! "{\"t_ms\":4500,\"note\":\"Kafka kararı\"}\n".write(to: md.appendingPathComponent("bookmarks.jsonl"), atomically: true, encoding: .utf8)
        try! "{\"t0_ms\":10000,\"t1_ms\":20000}\n".write(to: md.appendingPathComponent("pauses.jsonl"), atomically: true, encoding: .utf8)
        let exp = tmp.appendingPathComponent("exp2")
        _ = MeetingExport(id: "m-final", title: "Weekly", app: "Teams", event: nil, start: start, root: exp)
        var summaryInput = ""
        let out2 = FinalTranscript.build(dir: md, exportDir: exp, transcribe: { _, lang in "\(lang): metin" },
                                         summarize: { summaryInput = $0; return "**Kısaca:** test özeti.\n### Kararlar\n- X\n---DEFTER---\n[{\"tür\":\"karar\",\"metin\":\"Roadmap Q3 onaylandı\"}]" })
        let t2 = try! String(contentsOf: out2!, encoding: .utf8)
        precondition(summaryInput.contains("EKRANDA GÖSTERİLENLER") && summaryInput.contains("Kafka migration"), "summary gets screen text")
        precondition(t2.contains("## Summary") && t2.range(of: "## Summary")!.lowerBound < t2.range(of: "## Transcript")!.lowerBound, "summary on top")
        precondition(t2.contains("🖥 **Screen:** Q3 roadmap") && t2.contains("](frames/0001.jpg)"), "screen line + local image")
        precondition(t2.contains("🖥 **Screen (changed)**") && t2.contains("](frames/0002.jpg)"), "picture-only frame inline")
        precondition(t2.contains("🔖 **Bookmark**: Kafka kararı") && t2.contains("⏸ *Paused"), "bookmark + pause in transcript")
        precondition(summaryInput.contains("İŞARETLEDİĞİ ANLAR"), "summary sees bookmarks")
        // bookmark sits between the 4.0 s line and the 5.0 s screen frame
        let bi = t2.range(of: "Bookmark")!.lowerBound, si = t2.range(of: "Q3 roadmap")!.lowerBound
        precondition(bi < si, "bookmark in time order")

        // MeetingMerge: an in-person start folded into the call that followed; the keeper's timeline and id stay, the
        // part's lines come in earlier (negative t_ms) with their own speaker tag, its frames under <keep>/<part>/, its card moves
        do {
            let mr = tmp.appendingPathComponent("merge-root"), mx = tmp.appendingPathComponent("merge-exp"), mb = tmp.appendingPathComponent("merge-bin")
            let t0 = Date(timeIntervalSince1970: 1_800_100_000)
            for (id, app, at, text) in [("p-room", "In person", t0, "Demo prep"), ("k-call", "Safari", t0.addingTimeInterval(1200), "Demo starts")] {
                let d = mr.appendingPathComponent(id)
                try! FileManager.default.createDirectory(at: d.appendingPathComponent("frames"), withIntermediateDirectories: true)
                MeetingStore.write(MeetingMeta(id: id, started_at: Int64(at.timeIntervalSince1970 * 1000), ended_at: nil, app: app, window_title: "Demo", status: "done"), to: d)
                try! "{\"channel\":\"\(app == "Safari" ? "system" : "room")\",\"t0_ms\":1000,\"t1_ms\":3000,\"text\":\"\(text)\"}\n"
                    .write(to: d.appendingPathComponent("live.jsonl"), atomically: true, encoding: .utf8)
                let e = MeetingExport(id: id, title: "Demo", app: app, event: nil, start: at, root: mx)
                e.card(Card(type: "işaret", title: "Card \(id)", body: "b", sources: nil, deep: nil), at: at.addingTimeInterval(2)); e.finish()
            }
            jpg(mr.appendingPathComponent("p-room/frames/0001.jpg"), gray: 0.4)
            try! "{\"t_ms\":2500,\"file\":\"frames/0001.jpg\",\"text\":\"slide\"}\n".write(to: mr.appendingPathComponent("p-room/screen.jsonl"), atomically: true, encoding: .utf8)
            Ledger.replace(meetingID: "p-room", with: [Ledger.Entry(id: "p-room#1", meeting_id: "p-room", at: Control.iso(t0), kind: "karar", text: "old", owner: nil, due: nil, asked_by: nil,
                                        org: "acme", title: "Demo", attendees: [], status: "open")],
                           at: mx.appendingPathComponent(Ledger.fileName))
            precondition(MeetingMerge.merge(keep: "k-call", from: "k-call", root: mr, exportDir: mx, bin: mb) != nil, "not into itself")
            precondition(MeetingMerge.merge(keep: "k-call", from: "p-room", root: mr, exportDir: mx, bin: mb) == nil, "merge")
            precondition(MeetingMerge.merge(keep: "k-call", from: "p-room", root: mr, exportDir: mx, bin: mb) != nil, "only once")
            let fm = FileManager.default
            precondition(!fm.fileExists(atPath: mx.appendingPathComponent("p-room.json").path) && fm.fileExists(atPath: mr.appendingPathComponent("p-room/live.jsonl").path),
                         "its note goes, its recording stays")
            precondition(Ledger.loadAll(in: mx).allSatisfy { $0.meeting_id != "p-room" }, "its Defter rows go")
            var uploads = false
            let out = FinalTranscript.build(dir: mr.appendingPathComponent("k-call"), exportDir: mx, transcribe: { _, _ in uploads = true; return nil })
            let t = try! String(contentsOf: out!, encoding: .utf8)
            precondition(!uploads, "no chunks, no STT")
            precondition(t.contains("**Room:** Demo prep") && t.contains("Demo starts") && t.range(of: "Demo prep")!.lowerBound < t.range(of: "Demo starts")!.lowerBound,
                         "part first, tagged: \(t)")
            let doc = MeetingExport.read(mx.appendingPathComponent("k-call.json"))!
            precondition(doc.items.first { $0.text == "Demo prep" }?.t_ms == 1000 - 1_200_000, "negative t_ms on the keeper's timeline")
            precondition(doc.items.contains { $0.title == "Card p-room" && $0.t_ms == 2000 - 1_200_000 } && doc.items.contains { $0.title == "Card k-call" }, "cards joined")
            precondition(doc.items.contains { $0.image == "k-call/p-room/frames/0001.jpg" } && fm.fileExists(atPath: mx.appendingPathComponent("k-call/p-room/frames/0001.jpg").path), "part frames")
            precondition(Deletion.delete("k-call", vault: true, root: mr, exportDir: mx, bin: mb) == nil && !fm.fileExists(atPath: mr.appendingPathComponent("p-room").path),
                         "deleting the keeper takes its parts")
        }
        // MeetingAttach: several files + hand notes; a rebuild keeps them; a removed file stays removed (tombstone beats
        // the recording's copy); the inbox drop from the hub
        do {
            let ar = tmp.appendingPathComponent("att-root"), ax = tmp.appendingPathComponent("att-exp"), ab = tmp.appendingPathComponent("att-bin")
            let fm = FileManager.default, at = Date(timeIntervalSince1970: 1_800_200_000), d = ar.appendingPathComponent("a-m")
            try! fm.createDirectory(at: d, withIntermediateDirectories: true)
            MeetingStore.write(MeetingMeta(id: "a-m", started_at: Int64(at.timeIntervalSince1970 * 1000), ended_at: nil, app: "Safari", window_title: "Att", status: "done"), to: d)
            try! "{\"channel\":\"system\",\"t0_ms\":1000,\"t1_ms\":3000,\"text\":\"Hello\"}\n".write(to: d.appendingPathComponent("live.jsonl"), atomically: true, encoding: .utf8)
            let e = MeetingExport(id: "a-m", title: "Att", app: "Safari", event: nil, start: at, root: ax); e.finish()
            precondition(FinalTranscript.build(dir: d, exportDir: ax, transcribe: { _, _ in nil }) != nil, "first pass")
            let src = tmp.appendingPathComponent("att-src"); try! fm.createDirectory(at: src, withIntermediateDirectories: true)
            for n in ["deck.pdf", "screen 1.png"] { try! Data(n.utf8).write(to: src.appendingPathComponent(n)) }
            let files = ["deck.pdf", "screen 1.png"].map { src.appendingPathComponent($0) }
            precondition(MeetingAttach.add(files, to: "b-none", root: ar, exportDir: ax) != nil, "no note, no attach")
            precondition(MeetingAttach.add(files, to: "a-m", root: ar, exportDir: ax) == nil, "attach two")
            precondition(MeetingAttach.add([files[0]], to: "a-m", root: ar, exportDir: ax) == nil, "same name again")
            let n1 = MeetingAttach.note("a-m", text: "Contract draft by Friday", at: at, root: ar, exportDir: ax)
            precondition(n1.error == nil && MeetingAttach.note("a-m", text: "   ", root: ar, exportDir: ax).error != nil, "note; empty refused")
            let n2 = MeetingAttach.note("a-m", text: "to be deleted", at: at.addingTimeInterval(5), root: ar, exportDir: ax)
            _ = MeetingAttach.note("a-m", text: "", noteID: n2.id, root: ar, exportDir: ax)
            // the guard keeps an existing transcript when STT fails for every chunk; no chunks here, so it rebuilds
            precondition(FinalTranscript.build(dir: d, exportDir: ax, transcribe: { _, _ in nil }) != nil, "rebuild")
            var v = try! String(contentsOf: ax.appendingPathComponent("a-m.md"), encoding: .utf8)
            precondition(v.contains("## Attachments") && v.contains("[deck.pdf](<a-m/attachments/deck.pdf>)") && v.contains("[deck-2.pdf](<a-m/attachments/deck-2.pdf>)")
                         && v.contains("![screen 1.png](<a-m/attachments/screen 1.png>)") && v.contains("## Notes") && v.contains("Contract draft by Friday")
                         && !v.contains("to be deleted"), "rebuild keeps them: \(v)")
            precondition(v.components(separatedBy: "## Attachments").count == 2 && v.range(of: "## Attachments")!.lowerBound < v.range(of: "## Transcript")!.lowerBound, "once, before the transcript")
            let loc = try! String(contentsOf: d.appendingPathComponent("transcript.md"), encoding: .utf8)
            precondition(loc.contains("(<attachments/deck.pdf>)") && fm.fileExists(atPath: d.appendingPathComponent("attachments/deck.pdf").path), "local copy and links")
            let doc = MeetingExport.read(ax.appendingPathComponent("a-m.json"))!
            precondition(doc.attachments == ["deck-2.pdf", "deck.pdf", "screen 1.png"] && doc.notes?.map(\.text) == ["Contract draft by Friday"], "json for the tablet")
            // Share/save: the transcript section only, as spoken (no attachment links, no screen lines)
            precondition(HistoryModel.spoken(v).map { $0.contains("Hello") && !$0.contains("](") && !$0.contains("Contract draft") } == true, "share text")
            precondition(MeetingAttach.remove("a-m", name: "deck-2.pdf", root: ar, exportDir: ax, bin: ab) == nil, "remove")
            try! Data("x".utf8).write(to: d.appendingPathComponent("attachments/deck-2.pdf"))   // the other Mac's copy, still there
            MeetingAttach.refresh("a-m", root: ar, exportDir: ax)
            v = try! String(contentsOf: ax.appendingPathComponent("a-m.md"), encoding: .utf8)
            precondition(!v.contains("deck-2.pdf") && !fm.fileExists(atPath: ax.appendingPathComponent("a-m/attachments/deck-2.pdf").path), "a removed file stays removed")
            let inbox = tmp.appendingPathComponent("att-inbox"); try! fm.createDirectory(at: inbox.appendingPathComponent("tok1"), withIntermediateDirectories: true)
            try! Data("t".utf8).write(to: inbox.appendingPathComponent("tok1/tablet.jpg"))
            precondition(MeetingAttach.fromInbox(meeting: "a-m", token: "../x", inbox: inbox, root: ar, exportDir: ax) != nil, "token checked")
            precondition(MeetingAttach.fromInbox(meeting: "a-m", token: "tok1", inbox: inbox, root: ar, exportDir: ax) == nil
                         && fm.fileExists(atPath: ax.appendingPathComponent("a-m/attachments/tablet.jpg").path)
                         && !fm.fileExists(atPath: inbox.appendingPathComponent("tok1").path), "inbox drop")
        }
        precondition(!t2.contains("mp4"), "no video")
        let vmd = try! String(contentsOf: exp.appendingPathComponent("m-final.md"), encoding: .utf8)
        precondition(vmd.contains("](m-final/frames/0001.jpg)") && vmd.contains("](m-final/frames/0002.jpg)"), "vault paths")
        precondition(FileManager.default.fileExists(atPath: exp.appendingPathComponent("m-final/frames/0001.jpg").path)
                     && FileManager.default.fileExists(atPath: exp.appendingPathComponent("m-final/frames/0002.jpg").path), "assets copied")
        let ej = MeetingExport.read(exp.appendingPathComponent("m-final.json"))!
        precondition(ej.summary?.contains("test özeti") == true && !(ej.summary ?? "").contains("DEFTER") && ej.transcript == "final")
        precondition(Ledger.loadAll(in: exp).map(\.text) == ["Roadmap Q3 onaylandı"], "final pass fills the ledger")
        precondition(ej.items.contains { $0.kind == "screen" && $0.image == "m-final/frames/0001.jpg" }, "export screen item")
        precondition(ej.items.filter { $0.kind == "screen" && $0.text == "" }.count == 1, "picture-only frame exported")

        // Ledger: parse, replace (no duplicates on re-run), relevance by company + people/title
        let lurl = tmp.appendingPathComponent("ledger.jsonl")
        let raw = """
        [{"tür":"karar","metin":"Kafka göçü Q1'de yapılacak","sahip":"Ali"},
         {"tür":"taahhüt","metin":"Ali API dokümanını gönderecek","sahip":"Ali","tarih":"cuma"},
         {"tür":"uydurma","metin":"x"}, {"tür":"sayı","metin":"Sayfa sınırı 11 MB","sahip":"belirsiz"}]
        """
        let es = Ledger.parse(raw, meetingID: "m1", at: "2026-11-20T10:00:00+01:00", org: .acme, title: "Northwind weekly",
                              attendees: ["Ali", "Ayşe"])
        precondition(es.count == 3 && es[1].owner == "Ali" && es[1].due == "cuma" && es[2].owner == nil, "ledger parse")
        Ledger.replace(meetingID: "m1", with: es, at: lurl)
        Ledger.replace(meetingID: "m1", with: es, at: lurl)
        precondition(Ledger.load(from: lurl).count == 3, "re-run replaces, no duplicates")
        let lid = Ledger.load(from: lurl)[0].id
        if lurl.lastPathComponent.hasPrefix("ledger") {
            precondition(Ledger.setStatus(id: lid, done: true, in: lurl.deletingLastPathComponent()), "close a ledger item")
            precondition(Ledger.loadAll(in: lurl.deletingLastPathComponent()).first { $0.id == lid }?.status == "done", "closed (merged view)")
            Ledger.setStatus(id: lid, done: false, in: lurl.deletingLastPathComponent())
        }
        precondition(Ledger.relevant(org: .acme, title: "Planning", attendees: ["ali"], from: lurl).count == 3, "shared person")
        precondition(Ledger.relevant(org: .acme, title: "Northwind sprint review", attendees: [], from: lurl).count == 3, "shared title word")
        precondition(Ledger.relevant(org: .globex, title: "Northwind weekly", attendees: ["Ali"], from: lurl).isEmpty, "other company")
        precondition(Ledger.relevant(org: .acme, title: "Northwind weekly", attendees: [], excluding: "m1", from: lurl).isEmpty, "exclude self")
        let (sum, led) = Summary.split("**Kısaca:** x\n---DEFTER---\n[]")
        precondition(sum == "**Kısaca:** x" && led?.contains("[") == true, "summary split")

        // Glossary prompt + leak filter
        let gp = Glossary.prompt(attendees: ["ali.veli@acme.com", "Ayşe"], pack: "…\nTERİMLER: SSO, OAuth, Kafka\n", me: "Alex", lang: "tr")
        precondition(gp.hasPrefix("Alex, SSO, OAuth, Kafka, ali.veli, Ayşe") && gp.count < 700, gp)
        precondition(["SAP CPI", "ABAP", "Fiori"].allSatisfy(gp.contains), "built-in terms in a Turkish hint: \(gp)")
        precondition(Glossary.keyterms(attendees: [], me: "Alex", lang: "tr").contains("ABAP")
                     && !Glossary.prompt(attendees: [], pack: nil, lang: "en").contains("HANA"), "Turkish only")
        do {   // words added in the start window
            let u = FileManager.default.temporaryDirectory.appendingPathComponent("glossary-\(getpid()).md")
            defer { try? FileManager.default.removeItem(at: u) }
            try? "# head\nTeams, deploy".write(to: u, atomically: true, encoding: .utf8)          // no newline at the end, like the seed
            let a = Glossary.add("Workday, deploy,teams\n#x, a:b, ---, Şükrü Öz", to: u)!
            precondition(a.added == ["Workday", "Şükrü Öz"] && a.known == ["deploy", "teams"] && a.rejected == ["#x", "a:b", "---"], "\(a)")
            precondition((try? String(contentsOf: u, encoding: .utf8)) == "# head\nTeams, deploy\nWorkday, Şükrü Öz\n", "appended on its own line")
            precondition(Glossary.add("workday", to: u)?.known == ["workday"], "read back from the file")
            let bad = Data([0xFF, 0xFE, 0x41])
            try? bad.write(to: u)
            precondition(Glossary.add("Workday", to: u) == nil && (try? Data(contentsOf: u)) == bad, "an unreadable list is never overwritten")
            try? FileManager.default.removeItem(at: u)
            precondition(Glossary.add("Workday", to: u)?.added == ["Workday"] && (try? String(contentsOf: u, encoding: .utf8))?.hasPrefix("---") == true, "missing: the seed first")
        }
        precondition(StartWindow.engine("busy").1 && !StartWindow.engine(nil).1
                     && StartWindow.engine("ready").2 == nil, "busy is not stopped")
        precondition(Glossary.stripLeadingLeak("Terimler, Great. And for the record") == "Great. And for the record")
        precondition(LiveTranscriber.wrongLanguage("This is the search sayfası that one", used: "en"))
        precondition(!LiveTranscriber.wrongLanguage("Our plan assumes eleven servers", used: "en"))
        precondition(LiveTranscriber.wrongLanguage("What were the main risks we identified", used: "tr"))
        precondition(Glossary.isLeak("SSO, OAuth, Kafka.", prompt: gp) && !Glossary.isLeak("Kafka göçünü cuma yapalım", prompt: gp))
        let trail = "{\"cards\":[{\"type\":\"risk\",\"title\":\"T\",\"body\":\"B\"}]}\nNot: {ek} bilgi."
        precondition(Brain.parseCards(trail).count == 1 && Brain.hasCardsJSON(trail))
        precondition(Brain.hasCardsJSON("{\"cards\": []}") && !Brain.hasCardsJSON("cards bulunamadı {"))
        func ev(_ t: String, _ min: Double, _ n: Int, link: Bool = true) -> CalEvent {
            CalEvent(id: t, title: t, calendar: "alex@acme.com", start: Date(), end: Date().addingTimeInterval(min * 60),
                     appHint: link ? "Meet" : nil, attendees: (0..<n).map { "p\($0)@x.com" })
        }
        precondition(Prep.worthPrep(ev("Platform Team - Weekly Status", 30, 5)) && Prep.worthPrep(ev("Alex / Jordan 1:1", 25, 2)))
        precondition(!Prep.worthPrep(ev("REMINDER: Backlog cleaning", 30, 3)) && !Prep.worthPrep(ev("Enter time off", 5, 6)))
        precondition(!Prep.worthPrep(CalEvent(id: "p", title: "Private appointment", calendar: "Personal · someone@example.com",
                                              start: Date(), end: Date().addingTimeInterval(3600), appHint: nil, attendees: ["a", "b"])))
        precondition(Org.classify(windowTitle: nil, event: CalEvent(id: "f", title: "Sprint", calendar: "Calendar · Alex Doe Globex",
                                  start: Date(), end: Date(), appHint: "Teams", attendees: ["Chris"])) == .globex)
        precondition(!Prep.worthPrep(ev("All Hands", 30, 20)) && !Prep.worthPrep(ev("Team Lunch!", 90, 3, link: false)))
        do {   // upcoming.json: written once per change, skip flag by Prep.key
            let u = FileManager.default.temporaryDirectory.appendingPathComponent("meetingd-up-\(getpid()).json")
            let w = ev("Platform Team - Kick Off", 30, 5)
            Upcoming.write([w], skip: [Prep.key(w)], to: u)
            let d = try? JSONDecoder().decode(Upcoming.Doc.self, from: Data(contentsOf: u))
            precondition(d?.events.count == 1 && d?.events.first?.skip == true && d?.events.first?.key == Prep.key(w))
            let m1 = (try? FileManager.default.attributesOfItem(atPath: u.path)[.modificationDate]) as? Date
            Thread.sleep(forTimeInterval: 0.05)
            Upcoming.write([w], skip: [Prep.key(w)], to: u)
            precondition(m1 == (try? FileManager.default.attributesOfItem(atPath: u.path)[.modificationDate]) as? Date)
            let md = (try? String(contentsOf: u.deletingPathExtension().appendingPathExtension("md"), encoding: .utf8)) ?? ""
            precondition(md.contains("**Platform Team - Kick Off** · İŞ (acme)") && md.contains("KAYDEDİLMEYECEK"), md)
            try? FileManager.default.removeItem(at: u.deletingPathExtension().appendingPathExtension("md"))
            precondition(!Machine.slug.isEmpty && Machine.idleSeconds >= 0)
            try? FileManager.default.removeItem(at: u)
        }
        let tj = Join.url(in: "Join: <https://teams.microsoft.com/l/meetup-join/19%3ameeting_X%40thread.v2/0?context=%7b%7d> more")
        precondition(tj?.absoluteString == "https://teams.microsoft.com/l/meetup-join/19%3ameeting_X%40thread.v2/0?context=%7b%7d")
        precondition(Join.target(tj!, calendar: "").absoluteString.hasPrefix("msteams:/l/meetup-join/"))
        let mj = Join.url(in: "Google Meet: https://meet.google.com/abc-defg-hij.")!
        precondition(Join.target(mj, calendar: "alex@acme.com").absoluteString == "https://meet.google.com/abc-defg-hij?authuser=alex@acme.com")
        precondition(Join.url(in: "Ofis, 3. kat") == nil && Join.account("Personal · someone@example.com (personal)") == "someone@example.com")
        precondition(AXProbe.callTab("group ✅Claude – 2 Tabs, •  New tab, •  Meet - qrs-tuvw-xyz – Expanded") == "Meet - qrs-tuvw-xyz")
        precondition(AXProbe.callTab("Meet - Inactive tab - 39.4 MB freed up") == nil && AXProbe.callTab("Google Meet") == nil)
        precondition(AXProbe.callTab("Chat | GlobexDesk Support | Microsoft Teams") == nil)
        precondition(AXProbe.callTab("Chat | GlobexDesk Support | Microsoft Teams 🔊") == nil)   // logged-in tab, not a call
        precondition(AXProbe.callTab("Meeting with Alex Doe | Microsoft Teams") != nil)
        precondition(AXProbe.callTab("Spring Release Planning Prep …s Review | Microsoft Teams 🔊") != nil, "a calendar meeting's own title in Teams web")
        precondition("Spring Release Planning Prep …s Review | Microsoft Teams 🔊".range(of: ScreenCapture.callTitle, options: .regularExpression) != nil,
                     "screen capture finds the call window detection found")
        precondition(AXProbe.callTab("Activity | Microsoft Teams") == nil && AXProbe.callTab("Takvim | Microsoft Teams") == nil
                     && AXProbe.callTab("Calendar | Microsoft Teams 🔊") == nil, "Teams' own sections are not meetings")
        precondition(Brain.saysNothing(Card(type: "yanıt", title: "Bu bilgi bağlamda yok", body: "")))
        precondition(!Brain.saysNothing(Card(type: "yanıt", title: "Port: 5056", body: "STT sunucusu")))
        precondition(!Team.personal || FileManager.default.fileExists(atPath: Brain.memoryDir) || ProcessInfo.processInfo.environment["CI"] != nil, "memory dir: \(Brain.memoryDir)")
        precondition(Ledger.closedIDs(#"[{"tür":"karar","metin":"x"},{"tür":"kapandı","id":"m1#0","metin":"y"}]"#) == ["m1#0"])
        precondition(FinalTranscript.links(in: ["see https://developer.example.com/apis/v2/overview.", "and https://developer.example.com/apis/v2/overview again", "no link"]) == ["https://developer.example.com/apis/v2/overview"])
        precondition(Speaker.otherName(["alex@acme.com", "jordan@acme.com"], me: ["alex"]) == "Jordan")
        precondition(Speaker.otherName(["Alex Doe", "Robin Hill"], me: ["alex"]) == "Robin")
        precondition(Speaker.otherName(["alex@acme.com", "a@acme.com", "b@acme.com"], me: ["alex"]) == nil)
        precondition(MeetingExport.cleanTitle("Meet - qrs-tuvw-xyz 🔊") == "Meet - qrs-tuvw-xyz")
        let ct = ScreenCapture.callTitle
        precondition("Meet - qrs-tuvw-xyz".range(of: ct, options: .regularExpression) != nil)
        precondition("Web admin console".range(of: ct, options: .regularExpression) == nil && "Google Meet".range(of: ct, options: .regularExpression) == nil)
        let pa = Card(type: "yanıt", title: "Ses sunucusu portu: büyük ihtimalle :5056", body: "")
        precondition(pa.repeats(Card(type: "yanıt", title: "Ses (STT) sunucusu: :5056", body: "")))
        precondition(!pa.repeats(Card(type: "risk", title: "Ses sunucusu portu açık", body: "")))
        precondition(!pa.repeats(Card(type: "yanıt", title: "Kafka göçü sahibi: belirsiz", body: "")))

        // Page offer + brief
        precondition(PageBuilder.worthOffering(dir: md), "screen.jsonl present → offer")
        let br = PageBuilder.brief(dir: md, org: .globex)
        precondition(br.contains("RUNBOOK.md") && br.contains(md.path) && br.contains("vault/globex/meetings")
                     && br.contains("Acme hesabıyla YAYINLAMA"), "brief")

        // In-person room channel labels
        precondition(Speaker.label("room") == "Room" && Speaker.prefix("mic") == "You: " && Speaker.exportKind("room") == "them")

        // Tablet control: inbox files applied in order and removed; ids can't escape meetings/
        let inbox = tmp.appendingPathComponent("control")
        try! FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        try! #"{"cmd":"start-inperson","arg":"Planlama"}"#.write(to: inbox.appendingPathComponent("1.json"), atomically: true, encoding: .utf8)
        try! #"{"cmd":"end"}"#.write(to: inbox.appendingPathComponent("2.json"), atomically: true, encoding: .utf8)
        try! "bozuk".write(to: inbox.appendingPathComponent("3.json"), atomically: true, encoding: .utf8)
        let cmds = Control.take(from: inbox)
        precondition(cmds.map(\.cmd) == ["start-inperson", "end"] && cmds[0].arg == "Planlama", "control order")
        precondition(((try? FileManager.default.contentsOfDirectory(atPath: inbox.path)) ?? []).isEmpty, "inbox emptied")
        precondition(Control.meetingDir("m-final", root: tmp) != nil, "valid meeting id")
        precondition(Control.meetingDir("../m-final", root: tmp) == nil && Control.meetingDir("a/b", root: tmp) == nil
                     && Control.meetingDir("nope", root: tmp) == nil, "ids can't escape or invent")

        // Past meetings: same distinctive title only (generic "Meeting with" ignored)
        let pr = tmp.appendingPathComponent("past")
        let a = MeetingExport(id: "2026-01-01-a", title: "Northwind weekly", app: "Teams", event: nil, start: start, root: pr)
        a.card(Card(type: "aksiyon", title: "Ali API'yi bitirecek", body: "cuma", sources: nil, deep: nil)); a.finish()
        let g = MeetingExport(id: "2026-01-02-g", title: "Meeting with Robin", app: "Teams", event: nil, start: start, root: pr)
        g.card(Card(type: "önemli", title: "x", body: "y", sources: nil, deep: nil)); g.finish()
        precondition(AppController.pastMeetings(title: "Northwind weekly", event: nil, root: pr).count == 1)
        precondition(AppController.pastMeetings(title: "Meeting with Robin", event: nil, root: pr).isEmpty)
    }

    static func screenChecks(tmp: URL) {
        // Resume: a WAV reopened for append keeps its samples and the header counts both parts.
        let wurl = tmp.appendingPathComponent("resume-test.wav")
        let w1 = try! WavWriter(url: wurl); w1.write([Float](repeating: 0.1, count: 16000)); w1.close()
        let w2 = try! WavWriter(url: wurl, append: true)
        precondition(w2.frames == 16000, "resume: appended WAV starts at its length")
        w2.write([Float](repeating: 0.2, count: 8000)); w2.close()
        let wd = try! Data(contentsOf: wurl)
        precondition(wd.count == 44 + 48000 && wd[40..<44].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) } == 48000, "resume: WAV header covers both parts")
        var ck = Chunker(); ck.startAt(160_000)
        let cks = ck.feed((0..<48000).map { Float(sin(Double($0) * 0.2)) * 0.3 }) + [ck.flush()].compactMap { $0 }
        precondition(cks.first.map { $0.startSample >= 160_000 } == true, "resume: chunk positions continue")
        // Synthetic 1280×720 frames, drawn with CoreGraphics, through the real Vision OCR.
        func frame(_ draw: (CGContext) -> Void) -> CVPixelBuffer {
            var px: CVPixelBuffer?
            CVPixelBufferCreate(nil, 1280, 720, kCVPixelFormatType_32BGRA, nil, &px)
            CVPixelBufferLockBaseAddress(px!, [])
            let ctx = CGContext(data: CVPixelBufferGetBaseAddress(px!), width: 1280, height: 720, bitsPerComponent: 8,
                                bytesPerRow: CVPixelBufferGetBytesPerRow(px!), space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 1280, height: 720))
            draw(ctx)
            CVPixelBufferUnlockBaseAddress(px!, [])
            return px!
        }
        func text(_ lines: [String]) -> (CGContext) -> Void {
            { ctx in
                for (i, l) in lines.enumerated() {
                    let a = NSAttributedString(string: l, attributes: [.font: NSFont.systemFont(ofSize: 34),
                                                                         .foregroundColor: NSColor.black])
                    let line = CTLineCreateWithAttributedString(a)
                    ctx.textPosition = CGPoint(x: 60, y: 640 - i * 60)
                    CTLineDraw(line, ctx)
                }
            }
        }
        let slide1 = ["Q3 roadmap for the Northwind integration", "Kafka migration owner Ali due Friday",
                      "Invoice export API version two", "Open risk refresh token rotation weekly"]
        let slide2 = ["Architecture review of search service", "Container cluster scaling plan",
                      "Database partitioning by tenant region", "Rollback strategy for failed deploys"]
        let w = ScreenWatcher(dir: tmp.appendingPathComponent("scr"), startTime: 0)
        precondition(w.feedForTest(frame { _ in }, t: 0) == 0, "blank: nothing")
        precondition(w.feedForTest(frame(text(slide1)), t: 5000) == 0, "new view: waits to settle")
        precondition(w.feedForTest(frame(text(slide1)), t: 6000) == 1, "held still 1 s: kept")
        precondition(w.feedForTest(frame(text(slide1)), t: 11000) == 1, "same slide: not kept again")
        let tiny = frame { ctx in text(slide1)(ctx); ctx.setFillColor(CGColor(gray: 0, alpha: 1)); ctx.fill(CGRect(x: 1200, y: 20, width: 30, height: 30)) }
        precondition(w.feedForTest(tiny, t: 17000) == 1, "tiny change (camera tile): not kept")
        let diagram = frame { ctx in
            ctx.setFillColor(CGColor(red: 0.1, green: 0.3, blue: 0.9, alpha: 1))
            for k in 0..<6 { ctx.fill(CGRect(x: 80 + k * 200, y: 200 + (k % 2) * 200, width: 160, height: 120)) }
        }
        precondition(w.feedForTest(diagram, t: 18000) == 1, "diagram: pending")
        precondition(w.feedForTest(frame(text(slide2)), t: 19000) == 1, "moved on after 1 s: diagram dropped")
        precondition(w.feedForTest(frame(text(slide1)), t: 21000) == 2, "slide2 stayed 2 s with no frames: kept when the next view came")
        // Endless panning (alternating views every second for 40 s): one per 15 s, not one per frame.
        var n = 2
        for i in 0..<40 { n = w.feedForTest(i % 2 == 0 ? diagram : frame(text(slide2)), t: 22000 + i * 1000) }
        precondition(n >= 3 && n <= 5, "panning: a few frames, got \(n - 2)")
        let lines = (try? String(contentsOf: tmp.appendingPathComponent("scr/screen.jsonl"), encoding: .utf8)) ?? ""
        precondition(lines.split(separator: "\n").count == n, "screen.jsonl: one line per kept frame")
    }

    static func captureChecks() {
        // Chunker (2–8 s, closes on 0.3 s silence): 2 s voice, 1 s silence, 12 s voice, 20 s silence
        func tone(_ sec: Double) -> [Float] { (0..<Int(sec * 16000)).map { Float(sin(Double($0) * 0.2)) * 0.3 } }
        func quiet(_ sec: Double) -> [Float] { [Float](repeating: 0, count: Int(sec * 16000)) }
        var c = Chunker()
        var chunks = c.feed(tone(2) + quiet(1) + tone(12) + quiet(20))
        if let last = c.flush() { chunks.append(last) }
        let lens = chunks.map { Double($0.samples.count) / 16000 }
        // 2 s voice + 0.3 s silence → closes (≈2.3 s); then 12 s of voice → hard cut at 8 s,
        // the remaining 4 s closes on silence.
        precondition(chunks.count == 3, "chunker: expected 3 chunks, got \(lens)")
        precondition(lens[0] >= 2.2 && lens[0] <= 2.45 && chunks[0].startSample == 0, "chunker: first closes on 0.3 s silence after 2 s, got \(lens)")
        precondition(abs(lens[1] - 8) < 0.05, "chunker: hard cut at 8 s, got \(lens)")
        precondition(lens[2] >= 2 && lens[2] <= 8, "chunker: last closes on silence, got \(lens)")
        var led = Chunker()
        var lc = led.feed(quiet(14.5) + tone(3) + quiet(10))
        if let f = led.flush() { lc.append(f) }
        precondition(!lc.isEmpty && lc[0].startSample >= 14 * 16000, "chunker: silence-led chunk must start near speech, got \(lc.map(\.startSample))")
        // Noise must not become speech: keyboard-like clicks (3 ms bursts, 8/s) and a steady hum.
        var clicks = [Float](repeating: 0, count: 6 * 16000)
        var rng = SystemRandomNumberGenerator()
        for k in stride(from: 0, to: clicks.count - 48, by: 2000) {
            for j in 0..<48 { clicks[k + j] = Float.random(in: -0.6...0.6, using: &rng) }
        }
        var ck = Chunker()
        precondition(ck.feed(clicks).isEmpty && ck.flush() == nil, "chunker: clicks must not count as voice")
        let hum: [Float] = (0..<(10 * 16000)).map { (i: Int) -> Float in Float(sin(Double(i) * 0.04) * 0.02) }   // steady −34 dBFS hum
        var hk = Chunker()
        precondition(hk.feed(hum).isEmpty && hk.flush() == nil, "chunker: steady hum must not count as voice")
        // Speech-like: a tone whose level rises and falls 4×/s (syllables), over the same hum.
        var syllables = [Float](repeating: 0, count: 3 * 16000)
        for i in syllables.indices {
            let carrier = sin(Double(i) * 0.2)
            let envelope = abs(sin(Double(i) * 2 * Double.pi * 4 / 16000))
            syllables[i] = Float(carrier * envelope * 0.3)
        }
        var sp = Chunker()                                   // speech over the hum still passes
        let speech: [Float] = zip(syllables, hum.prefix(48000)).map { $0 + $1 }
        var spOut = sp.feed(hum + speech + hum)
        if let f = sp.flush() { spOut.append(f) }
        precondition(!spOut.isEmpty, "chunker: speech over hum must pass")
        precondition(LiveTranscriber.stripHallucinations("[Müzik] ♪") == "")
        precondition(LiveTranscriber.stripHallucinations("Hmm.") == "")
        precondition(LiveTranscriber.stripHallucinations("Evet.") == "Evet.")
        precondition(LiveTranscriber.stripHallucinations("(gürültü) Deploy cuma günü") == "Deploy cuma günü")
        // A voice across the table at ≈ −44 dBFS: under the call gate, kept by the room gate.
        let roomNoise = (0..<(16000)).map { _ in Float.random(in: -0.002...0.002, using: &rng) }   // ≈ −60 dBFS room
        let farVoice: [Float] = (0..<(3 * 16000)).map { (i: Int) -> Float in
            let t = Double(i)
            return Float(sin(t * 0.2) * abs(sin(t * Double.pi / 4000)) * 0.0126)
        }
        let far = roomNoise + farVoice + quiet(2)                                      // 4 syllables/s, ≈ −44 dBFS
        var callGate = Chunker()
        precondition(callGate.feed(far).isEmpty && callGate.flush() == nil, "chunker: call gate drops a far voice")
        var room = Chunker(); room.rmsGate = Chunker.roomGate
        var roomOut = room.feed(far)
        if let f = room.flush() { roomOut.append(f) }
        precondition(!roomOut.isEmpty, "chunker: room gate keeps a voice across the table")
        // Meeting language: 4 clean votes lock (2 if the calendar agrees), with a 3:1 margin.
        precondition(Titles.generic("Tablet kaydı 15.01.2026 10:00") && Titles.generic("Yüz yüze toplantı (tablet)")
                     && !Titles.generic("Weekly Status"), "generic titles get a name from the summary")
        // Diarization: turns merge across < 0.5 s gaps; a chunk is cut at turns, < 1.5 s pieces fold into a neighbour.
        do {
            typealias S = Diarize.Segment
            let t = Diarize.turns([S(t0_ms: 0, t1_ms: 4000, speaker: "A"), S(t0_ms: 4300, t1_ms: 6000, speaker: "A"),
                                   S(t0_ms: 6000, t1_ms: 9000, speaker: "B"), S(t0_ms: 9000, t1_ms: 9800, speaker: "A"),
                                   S(t0_ms: 9800, t1_ms: 14000, speaker: "B")])
            precondition(t.map(\.speaker) == ["A", "B", "A", "B"] && t[0].t1_ms == 6000, "diar turns \(t)")
            let p = Diarize.pieces(t0: 1000, t1: 13000, turns: t)
            precondition(p.map(\.speaker) == ["A", "B"] && p.first?.t0_ms == 1000 && p.last?.t1_ms == 13000, "diar pieces \(p)")
            let a = Diarize.attribute([(" So", 0.0, 0.3), (" the", 0.3, 0.5), (" plan", 0.5, 0.9), (" Yeah", 5.1, 5.4), (" go", 5.4, 5.6)],
                                      chunkT0: 1000, turns: t)
            precondition(a.map(\.speaker) == ["A", "B"] && a[0].text == "So the plan" && a[1].text == "Yeah go", "diar words \(a)")
            // A turn edge inside a phrase moves to the sentence end: "…this. The idea | is basically" → "The idea is…" together.
            let snap = Diarize.attribute([(" this.", 0.0, 0.4), (" The", 0.45, 0.6), (" idea", 0.6, 0.9), (" is", 0.92, 1.0), (" basically", 1.0, 1.5)],
                                         chunkT0: 0, turns: [S(t0_ms: 0, t1_ms: 950, speaker: "A"), S(t0_ms: 950, t1_ms: 2000, speaker: "B")])
            precondition(snap.map(\.text) == ["this.", "The idea is basically"], "diar snap \(snap)")
            precondition(abs(Diarize.cosine([1, 0], [1, 0]) - 1) < 1e-9 && abs(Diarize.cosine([1, 0], [0, 1])) < 1e-9, "cosine")
            let l = Diarize.labels(turns: t, centroids: [:], source: "room", library: [:])
            precondition(l["A"] == "Speaker 1" && l["B"] == "Speaker 2", "diar labels \(l)")
            // Named voices: a clear match gets the name, one name per meeting, a weak/ambiguous one stays numbered.
            let lib = ["Dana": [1.0, 0, 0], "You": [0, 1.0, 0]]
            let nl = Diarize.labels(turns: t, centroids: ["A": ([0.1, 0.99, 0], 30), "B": ([0.7, 0.7, 0.14], 30)], source: "room", library: lib)
            precondition(nl["A"] == "You" && nl["B"] == "Speaker 1", "diar named \(nl)")
            let short = Diarize.labels(turns: t, centroids: ["A": ([0, 1, 0], 5)], source: "room", library: lib)
            precondition(short["A"] == "Speaker 1", "diar: < 10 s never matched \(short)")
            // A long turn whose voice is clearly another cluster's moves there.
            let rt = [S(t0_ms: 0, t1_ms: 4000, speaker: "A"), S(t0_ms: 5000, t1_ms: 9000, speaker: "A"), S(t0_ms: 10000, t1_ms: 14000, speaker: "B"),
                      S(t0_ms: 15000, t1_ms: 19000, speaker: "A")]
            let moved = Diarize.refine(rt, idx: [0, 1, 2, 3], embs: [[1, 0], [1, 0], [0, 1], [0, 1]])
            precondition(moved.map(\.speaker) == ["A", "A", "B", "B"], "diar refine \(moved)")
            let mean = Diarize.Voices.centroids(source: "room", samples: [.init(name: "N", meeting: "m", speaker: "S1", source: "room", vec: [1, 0], secs: 30),
                                                                    .init(name: "N", meeting: "m2", speaker: "S1", source: "system", vec: [0, 1], secs: 30)])
            precondition(mean["N"] == [1, 0], "voices: channels kept apart \(mean)")
        }
        precondition(LiveTranscriber.decide(["en": 3], prior: nil) == nil, "lang: 3 votes are not enough")
        precondition(LiveTranscriber.decide(["en": 4], prior: nil) == "en", "lang: 4 votes lock")
        precondition(LiveTranscriber.decide(["en": 2], prior: "en") == "en", "lang: calendar agrees → 2 votes")
        precondition(LiveTranscriber.decide(["tr": 2], prior: "en") == nil, "lang: calendar disagrees → 4 votes")
        precondition(LiveTranscriber.decide(["en": 5, "tr": 2], prior: nil) == nil, "lang: mixed meeting stays auto")
        var silent = Chunker()
        precondition(silent.feed(quiet(40)).isEmpty && silent.flush() == nil, "chunker: silence must be dropped")

        // WavWriter: header sizes match data, survives without close() (patched at write time)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("meetingd-selftest-\(getpid())")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        exportChecks(tmp: tmp)
        screenChecks(tmp: tmp)
        v3Checks(tmp: tmp)
        // Tablet live channel: pieces land at their t0, a gap is silence, an overlap is dropped, no wall-clock padding.
        do {
            let td = tmp.appendingPathComponent("tablet"); try? FileManager.default.createDirectory(at: td, withIntermediateDirectories: true)
            let ch = try! AudioChannel(name: "room", dir: td, startTime: CACurrentMediaTime(), onChunk: { _ in })
            ch.padToWallClock = false
            ch.appendAt([Float](repeating: 0.1, count: 16000), sample: 16000)     // 1–2 s (0–1 s is a gap)
            ch.appendAt([Float](repeating: 0.1, count: 16000), sample: 24000)     // half overlaps: 2–2.5 s added
            ch.close()
            precondition(abs(ch.seconds - 2.5) < 0.01, "tablet channel: t0 placement, gap and overlap (got \(ch.seconds) s)")
            precondition(TabletImport.valid("2026-01-15-100000-tablet") && !TabletImport.valid("../x-tablet"), "tablet id guard")
        }
        // Digital zeros (another app locks the mic) are counted; one real sample resets it.
        do {
            let zd = tmp.appendingPathComponent("zero"); try? FileManager.default.createDirectory(at: zd, withIntermediateDirectories: true)
            let ch = try! AudioChannel(name: "room", dir: zd, startTime: CACurrentMediaTime(), onChunk: { _ in })
            let fmt = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
            func buf(_ v: Float) -> AVAudioPCMBuffer {
                let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 1600)!; b.frameLength = 1600
                for i in 0..<1600 { b.floatChannelData![0][i] = v }; return b
            }
            ch.append(buf(0), at: nil); usleep(60_000); ch.append(buf(0), at: nil)
            precondition(ch.zeroSeconds > 0.05, "zero mic counted (\(ch.zeroSeconds))")
            ch.append(buf(0.01), at: nil)
            precondition(ch.zeroSeconds == 0, "real sound resets zero count")
            let written = ch.seconds
            ch.paused = true; ch.append(buf(0.1), at: nil)       // −20 dBFS, dropped but measured
            precondition(ch.mutedLevel > 0.7 && ch.seconds == written, "muted input measured, not written (\(ch.mutedLevel))")
            ch.close()
        }
        // Cards' private sources never reach the summary/page; transcript quotes stay.
        do {
            let md = "## Yanıtlar\n\n- **11:45 · A** — b (`memory/project_x.md:15`, `transkript: Sen - \"hi\"`)\n- **11:46 · C** — d (`claude-transcripts/a.md:2`)\n- e (not a source)"
            let out = PageBuilder.publicMinutes(md)
            precondition(!out.contains("memory/") && !out.contains("claude-transcripts"), "private paths stripped: \(out)")
            precondition(out.contains("b (`transkript: Sen - \"hi\"`)") && out.contains("— d\n") && out.hasSuffix("- e (not a source)"), "rest kept: \(out)")
        }
        // ElevenLabs keyterms: within the API's limits, people from the invite, rooms with [] dropped.
        do {
            let k = Glossary.keyterms(attendees: ["Building-1-Atrium (6) [Phone call]", "Atrium (6)", "c_188@resource.calendar.google.com",
                                                  "robin@acme.com", "alex@acme.com", "sam.lee@acme.com"], me: "Alex", lang: "en")
            precondition(!k.contains { $0.contains("Atrium") || $0.hasPrefix("C_") }, "rooms dropped: \(k)")
            precondition(k.first == "Alex" && k.contains("Robin") && k.contains("Sam Lee") && !k.contains { $0.contains("[") }
                         && k.filter { $0.lowercased() == "alex" }.count == 1, "keyterms: \(k)")
            precondition(k.count <= 100 && k.joined().count <= 1000 && k.allSatisfy { $0.count <= 50 && $0.split(separator: " ").count <= 5 }, "keyterm limits")
        }
        // A refusal saved as the English summary is redone: length check.
        do {
            let tr = String(repeating: "Toplantıda karar verildi. ", count: 40)
            precondition(!PostMeeting.translated("I can't produce this translation.", of: tr) && !PostMeeting.translated(nil, of: tr), "refusal / missing redone")
            precondition(PostMeeting.translated(String(repeating: "A decision was made. ", count: 40), of: tr), "real translation kept")
            precondition(!PostMeeting.translated("I can't produce this translation from what you've pasted.", of: "Kısa özet."), "short refusal redone")
        }
        // The other Mac gets owner edits only: no LLM runs, no deletes, no per-Mac logs.
        do {
            func f(_ c: String, _ a: String?) -> Bool { Peer.forwards(Control.Command(cmd: c, arg: a, from: "mac")) }
            precondition(f("cloud-merge", "m_x:accept@1") && f("ledger", "x:done@1") && f("tree", #"{"op":"move","entry":"e","to":"t"}"#), "edits forwarded")
            precondition(!f("delete", "m") && !f("ledger-review", nil) && !f("tree", #"{"op":"firma","meeting":"m","org":"acme"}"#)
                         && !f("tree", #"{"op":"build"}"#) && !f("tree", "bozuk"), "LLM runs, deletes and bad JSON stay here")
        }
        // Automatic room recording: one Mac, the one in the room.
        do {
            typealias P = Machine.Presence
            let air = "alex-macbook-air", pro = "alex-macbook-pro"
            precondition(!Machine.roomMac(P(idle: 10, closed: true, name: air), peer: nil), "lid shut: not in the room")
            precondition(!Machine.roomMac(P(idle: 400, closed: false, name: air), peer: nil), "untouched for minutes: not here")
            precondition(Machine.roomMac(P(idle: 10, closed: false, name: air), peer: nil), "the other Mac unreachable: record")
            precondition(Machine.roomMac(P(idle: 10, closed: false, name: air), peer: P(idle: 60, closed: false, name: pro))
                         && !Machine.roomMac(P(idle: 60, closed: false, name: pro), peer: P(idle: 10, closed: false, name: air)), "the more recently touched one, both agree")
            precondition(Machine.roomMac(P(idle: 5, closed: false, name: air), peer: P(idle: 5, closed: false, name: pro))
                         != Machine.roomMac(P(idle: 5, closed: false, name: pro), peer: P(idle: 5, closed: false, name: air)), "a tie: exactly one")
            precondition(Machine.roomMac(P(idle: 100, closed: false, name: pro), peer: P(idle: 5, closed: true, name: air)), "the other one shut: this one")
            precondition(!Machine.roomMac(P(idle: 5, closed: false, name: air), peer: P(idle: 900, closed: true, name: pro, recording: true)), "the other one recording: never a second")
        }
        // Muted-but-talking: 2 s of loud mic with the other side quiet fires once; far-end voice (speaker echo) never.
        do {
            var m = MutedSpeech(), fired = 0
            for _ in 0..<40 { if m.step(mic: 0.6, other: 0.5, dt: 0.125) { fired += 1 } }
            precondition(fired == 0, "far-end echo doesn't count")
            for _ in 0..<40 { if m.step(mic: 0.6, other: 0, dt: 0.125) { fired += 1 } }
            precondition(fired == 1, "2 s of muted talk fires once in 5 s (\(fired))")
            for _ in 0..<(8 * 130) { if m.step(mic: 0.6, other: 0, dt: 0.125) { fired += 1 } }
            precondition(fired == 2, "again after 2 min (\(fired))")
            m.reset(); precondition(m.step(mic: 0.6, other: 0, dt: 2), "reset re-arms")
        }
        // Scribe (ElevenLabs): words → speaker turns; the cap; a processed meeting never uploads again.
        do {
            func w(_ t: String, _ a: Double, _ b: Double, _ sp: String, _ type: String = "word") -> Scribe.Word {
                Scribe.Word(text: t, start: a, end: b, type: type, speaker_id: sp)
            }
            let r = Scribe.Response(language_code: "tur", words: [
                w("Merhaba.", 0, 0.5, "speaker_0"), w(" ", 0.5, 0.6, "speaker_0", "spacing"), w("Nasılsın?", 0.6, 1.2, "speaker_0"),
                w(" ", 1.2, 1.3, "speaker_1", "spacing"), w("(gülüyor)", 1.3, 1.5, "speaker_1", "audio_event"),
                w("İyiyim.", 1.5, 2.0, "speaker_1")])
            let t = Scribe.turns(r)
            precondition(t.count == 2 && t[0].text == "Merhaba. Nasılsın?" && t[0].speaker == "speaker_0" && t[0].t1_ms == 1200
                         && t[1].text == "İyiyim." && t[1].t0_ms == 1500, "scribe turns: \(t)")
            // Voiced parts only: padded, merged when close, mapped back exactly.
            let rs = Scribe.ranges([(1000, 2000), (2500, 3000), (10_000, 11_000)], total: 16000 * 20)
            precondition(rs.count == 2 && rs[0] == (12_000, 52_000) && rs[1] == (156_000, 180_000), "scribe ranges \(rs)")
            let spans = [Scribe.Span(src: 12_000, dst: 0, len: 40_000), Scribe.Span(src: 156_000, dst: 46_400, len: 24_000)]
            let mapped = Scribe.remap(Scribe.Response(language_code: nil, words: [w("a", 1.0, 1.5, "s"), w("b", 2.9, 3.1, "s")]), spans)
            precondition(abs((mapped.words[0].start ?? 0) - 1.75) < 0.001 && abs((mapped.words[1].start ?? 0) - 9.75) < 0.001
                         && abs((mapped.words[1].end ?? 0) - 9.95) < 0.001, "scribe remap \(mapped.words)")
            precondition(Scribe.allowed(used: 19000, estimate: 900, cap: 20000) && !Scribe.allowed(used: 19500, estimate: 900, cap: 20000)
                         && !Scribe.allowed(used: 0, estimate: 1, cap: 0), "scribe cap")
            let sd = tmp.appendingPathComponent("scribe"); try? FileManager.default.createDirectory(at: sd, withIntermediateDirectories: true)
            let tone = Data(count: 44) + Data((0..<32000).flatMap { i -> [UInt8] in let v = Int16(i % 2 == 0 ? 3000 : -3000); return [UInt8(truncatingIfNeeded: v), UInt8(truncatingIfNeeded: v >> 8)] })
            FileManager.default.createFile(atPath: sd.appendingPathComponent("room.wav").path, contents: tone)
            FileManager.default.createFile(atPath: sd.appendingPathComponent("system.wav").path, contents: tone)
            FileManager.default.createFile(atPath: sd.appendingPathComponent("mic.wav").path, contents: Data(count: 64_044))   // digital zeros
            let m = MeetingMeta(id: "x", started_at: 0, app: "In person", status: "done")
            let call = MeetingMeta(id: "x", started_at: 0, app: "Teams", status: "done")
            let optIn = UserDefaults.standard.object(forKey: "scribeUpload")
            defer { UserDefaults.standard.set(optIn, forKey: "scribeUpload") }
            UserDefaults.standard.set(false, forKey: "scribeUpload")
            precondition(!Scribe.eligible(dir: sd, meta: m), "no upload without the opt-in, calendar or not")
            UserDefaults.standard.set(true, forKey: "scribeUpload")
            precondition(Scribe.eligible(dir: sd, meta: m) == (Scribe.cap > 0), "fresh room recording is eligible")
            precondition(Scribe.eligible(dir: sd, meta: call, source: "system") == (Scribe.cap > 0), "a call's other side is eligible")
            precondition(!Scribe.eligible(dir: sd, meta: call, source: "mic"), "a mic of digital zeros is never paid for")
            precondition(Scribe.eligible(dir: sd, meta: m, source: "system") == (Scribe.cap > 0), "a meeting started by hand has the computer's sound too")
            precondition(!Scribe.eligible(dir: sd, meta: call) && !Scribe.eligible(dir: sd, meta: m, source: "mic"), "channel must match the meeting kind")
            FileManager.default.createFile(atPath: sd.appendingPathComponent("transcript.md").path, contents: Data())
            precondition(!Scribe.eligible(dir: sd, meta: m), "a processed meeting never uploads again")
            precondition(!Scribe.eligible(dir: sd, meta: call, source: "system"), "a processed call never uploads again")
            precondition(Scribe.result(dir: sd, meta: m, lang: "tr", upload: false) == nil, "no cache, no upload: Whisper")
            precondition(AppController.scribeText(.init(used: 250, limit: 30000, account: false)) == "Scribe bu ay (bu Mac): 250 / 30k kredi"
                         && AppController.scribeText(.init(used: 12345, limit: 45678, account: true)) == "ElevenLabs: 12,3k / 45,7k kredi", "scribe menu text")
        }
        // ElevenLabs live: session seconds → meeting timeline through spans; a committed message split per speaker.
        do {
            let spans = [Scribe.Span(src: 160_000, dst: 0, len: 32_000), Scribe.Span(src: 480_000, dst: 32_000, len: 16_000)]
            let o: [String: Any] = ["words": [["text": "Merhaba.", "start": 0.5, "end": 1.0, "type": "word", "speaker_id": "speaker_0"],
                                              ["text": " ", "type": "spacing"],
                                              ["text": "Evet.", "start": 2.2, "end": 2.6, "type": "word", "speaker_id": "speaker_1"]]]
            let ws = Realtime.words(o, session: 2, spans: spans)
            precondition(abs((ws[0].start ?? 0) - 10.5) < 0.001 && abs((ws[2].start ?? 0) - 30.2) < 0.001 && ws[2].speaker_id == "s2:speaker_1", "rt words \(ws)")
            let segs = Realtime.segments(ws, lang: "tr")
            precondition(segs.count == 2 && segs[0].text == "Merhaba." && segs[0].speaker == "s2:speaker_0" && segs[1].t0_ms == 30_200, "rt segments \(segs)")
            let two = Realtime.segments([Scribe.Word(text: "Bir.", start: 0, end: 0.5, type: "word", speaker_id: "a"),
                                         Scribe.Word(text: " ", start: nil, end: nil, type: "spacing", speaker_id: "a"),
                                         Scribe.Word(text: "İki.", start: 0.6, end: 1, type: "word", speaker_id: "a")], lang: nil)
            precondition(two.map(\.text) == ["Bir.", "İki."], "live lines: one per sentence \(two)")
            let mic = Realtime.segments([Scribe.Word(text: "Tamam", start: 1, end: 1.4, type: "word", speaker_id: nil)], lang: nil)
            precondition(mic.count == 1 && mic[0].speaker == nil, "rt mic segment has no speaker")
        }
        precondition(abs(TabletImport.coverage([(0, 10_000), (20_000, 30_000)], [(1000, 9000)]) - 0.5) < 0.001
                     && TabletImport.coverage([(0, 10_000)], []) == 0, "tablet realtime coverage")
        do {   // a call's mic voices: the main one is Sen, another with ≥ 15 % is in the room
            let t = [Scribe.Turn(speaker: "a", t0_ms: 0, t1_ms: 80_000, text: "x"), Scribe.Turn(speaker: "b", t0_ms: 0, t1_ms: 20_000, text: "y"),
                     Scribe.Turn(speaker: "c", t0_ms: 0, t1_ms: 3_000, text: "z")]
            let v = FinalTranscript.roomVoices(t)
            precondition(v["a"] == nil && v["b"] == (Team.personal ? "Odada 1" : "Room 1") && v["c"] == nil, "room voices \(v)")
        }
        do {   // delete: own copies always, the vault only on the recording Mac; idempotent; 30-day bin
            precondition(Deletion.valid("2026-01-15-100000-brave") && !Deletion.valid("../x") && !Deletion.valid("a/b") && !Deletion.valid(""), "delete id")
            let r = tmp.appendingPathComponent("del-root"), e = tmp.appendingPathComponent("del-exp"), b = tmp.appendingPathComponent("del-bin")
            let fm = FileManager.default
            for d in [r.appendingPathComponent("m1"), e] { try? fm.createDirectory(at: d, withIntermediateDirectories: true) }
            fm.createFile(atPath: r.appendingPathComponent("m1/room.wav").path, contents: Data(count: 10))
            try? "{\"id\":\"m1\",\"recorded_on\":\"pro\"}".write(to: e.appendingPathComponent("m1.json"), atomically: true, encoding: .utf8)
            try? "{\"meeting_id\":\"m1\",\"text\":\"a\"}\n{\"meeting_id\":\"m2\",\"text\":\"b\",\"same_as\":\"m1#0\"}\n".write(to: e.appendingPathComponent(Ledger.fileName), atomically: true, encoding: .utf8)
            precondition(Deletion.delete("m1", root: r, exportDir: e, bin: b, me: "air") == nil, "delete ok")
            let ledger = (try? String(contentsOf: e.appendingPathComponent(Ledger.fileName), encoding: .utf8)) ?? ""
            precondition(!fm.fileExists(atPath: r.appendingPathComponent("m1").path) && ledger.contains("m2") && !ledger.contains("\"m1\""),
                         "own recording and own ledger lines go")
            precondition(!ledger.contains("same_as"), "an entry folded under the deleted meeting is unfolded")
            precondition(fm.fileExists(atPath: e.appendingPathComponent("m1.json").path), "the vault belongs to the recording Mac (pro)")
            precondition(Deletion.delete("m1", root: r, exportDir: e, bin: b, me: "pro") == nil && !fm.fileExists(atPath: e.appendingPathComponent("m1.json").path),
                         "the recording Mac moves the vault files")
            precondition(Deletion.delete("m1", root: r, exportDir: e, bin: b, me: "pro") == nil, "an already deleted id is fine")
            let binned = (fm.enumerator(atPath: b.path)?.allObjects as? [String]) ?? []
            precondition(binned.contains { $0.hasSuffix("vault/m1.json") } && binned.contains { $0.hasSuffix("ledger.jsonl") }
                         && binned.contains { $0.hasSuffix("recording/room.wav") }, "everything waits in the bin \(binned)")
        }
        do {   // delete during a long final pass (it froze the app): another meeting goes between two chunks, its own stops the pass
            let r = tmp.appendingPathComponent("delrun-root"), e = tmp.appendingPathComponent("delrun-exp"), b = tmp.appendingPathComponent("delrun-bin"), fm = FileManager.default
            for id in ["run", "other", "sum", "old"] {
                let d = r.appendingPathComponent(id)
                try! fm.createDirectory(at: d.appendingPathComponent("chunks"), withIntermediateDirectories: true)
                try! fm.createDirectory(at: e, withIntermediateDirectories: true)
                MeetingStore.write(MeetingMeta(id: id, started_at: 1_800_300_000_000, ended_at: nil, app: "Safari", window_title: "Deneme", status: "done"), to: d)
                var log = ""
                for i in 0..<4 {
                    fm.createFile(atPath: d.appendingPathComponent("chunks/\(i).wav").path, contents: Data(count: 10))
                    log += "{\"channel\":\"system\",\"t0_ms\":\(i * 1000),\"t1_ms\":\(i * 1000 + 900),\"file\":\"chunks/\(i).wav\"}\n"
                }
                try! log.write(to: d.appendingPathComponent("chunks.jsonl"), atomically: true, encoding: .utf8)
                try! "{\"id\":\"\(id)\"}".write(to: e.appendingPathComponent("\(id).json"), atomically: true, encoding: .utf8)
            }
            func gone(_ id: String) -> Bool { !fm.fileExists(atPath: r.appendingPathComponent(id).path) && !fm.fileExists(atPath: e.appendingPathComponent("\(id).json").path) }
            // The queue is held, as by a running pass: `request` must return at once and the pass itself must do the work.
            let hold = DispatchSemaphore(value: 0)
            FinalTranscript.queue.async { hold.wait() }
            var heard = 0, otherGone = false
            let out = FinalTranscript.build(dir: r.appendingPathComponent("run"), exportDir: e, transcribe: { _, _ in
                heard += 1
                if heard == 1 { Deletion.request("other", vault: true, root: r, exportDir: e, bin: b); precondition(Deletion.isPending("other"), "waits for a safe point") }
                if heard == 2 { otherGone = gone("other"); Deletion.request("run", vault: true, root: r, exportDir: e, bin: b) }
                return "metin"
            })
            precondition(out == nil && heard == 2 && otherGone && gone("run") && !Deletion.isPending("run"), "delete mid-pass \(heard) \(otherGone)")
            precondition(!fm.fileExists(atPath: e.appendingPathComponent("run.md").path), "a deleted meeting is not written back")
            // Another meeting deleted during the summary call: its open entry must not come back as a note.
            func row(_ id: String) -> Ledger.Entry { Ledger.Entry(id: "\(id)#1", meeting_id: id, at: "2026-12-01T10:00:00Z", kind: "karar", text: "\(id) karar", owner: nil, due: nil, asked_by: nil,
                                                                  org: "unknown", title: "Deneme", attendees: [], status: "open") }
            Ledger.replace(meetingID: "old", with: [row("old")], at: e.appendingPathComponent(Ledger.fileName))
            var offered = false
            let kept = FinalTranscript.build(dir: r.appendingPathComponent("sum"), exportDir: e, transcribe: { _, _ in "metin" }, summarize: { input in
                offered = input.contains("old#1"); Deletion.request("old", vault: true, root: r, exportDir: e, bin: b); Deletion.drain()
                return "özet\n---DEFTER---\n[{\"tür\":\"değişti\",\"id\":\"old#1\",\"metin\":\"iptal\"}]" })
            precondition(offered && kept != nil && gone("old") && LedgerNotes.load(in: e).isEmpty, "a deleted entry gets no note \(offered)")
            let out2 = FinalTranscript.build(dir: r.appendingPathComponent("sum"), exportDir: e, transcribe: { _, _ in "metin" }, summarize: { _ in
                Deletion.request("sum", vault: true, root: r, exportDir: e, bin: b); return "özet" })
            precondition(out2 == nil && gone("sum") && !fm.fileExists(atPath: e.appendingPathComponent("sum.md").path), "delete during the summary")
            hold.signal(); FinalTranscript.queue.sync {}
            // Notes made from a meeting go with it; a hand-written one on another meeting's entry stays.
            let x = tmp.appendingPathComponent("delrows"), at = "2026-12-01T10:00:00Z"
            func entry(_ m: String) -> Ledger.Entry { Ledger.Entry(id: m + "#1", meeting_id: m, at: at, kind: "karar", text: m, owner: nil, due: nil, asked_by: nil, org: "unknown", title: "D", attendees: [], status: "open") }
            try! fm.createDirectory(at: x, withIntermediateDirectories: true)
            LedgerNotes.add(entry("gone"), text: "n1", in: x); LedgerNotes.add(entry("stay"), text: "gone · changed", ek: "gone", in: x); LedgerNotes.add(entry("stay"), text: "by hand", ek: "gone", in: x)
            precondition(Deletion.delete("gone", vault: true, root: r, exportDir: x, bin: b) == nil, "rows delete")
            precondition(LedgerNotes.load(in: x).map(\.text) == ["by hand"], "notes \(LedgerNotes.load(in: x).map(\.text))")
            // A Claude call on the pass's queue lets a deletion through; any other thread never does.
            try! fm.createDirectory(at: r.appendingPathComponent("late"), withIntermediateDirectories: true)
            let h2 = DispatchSemaphore(value: 0), at2 = DispatchSemaphore(value: 0)
            FinalTranscript.queue.async { at2.signal(); h2.wait(); _ = FinalTranscript.interrupted(); precondition(gone("late"), "drained during a call"); at2.signal() }
            at2.wait(); Deletion.request("late", vault: true, root: r, exportDir: e, bin: b)
            precondition(!FinalTranscript.interrupted() && !gone("late"), "not from another thread")
            h2.signal(); at2.wait()
        }
        do {   // Defter clean-up: keep = oldest, mixed kinds only ask, companies never mix, stale in code, rejected stays rejected
            let ld = tmp.appendingPathComponent("ledger-review"); try? FileManager.default.createDirectory(at: ld, withIntermediateDirectories: true)
            let now = ISO8601DateFormatter().date(from: "2026-12-07T09:00:00Z")!
            func e(_ id: String, _ at: String, _ kind: String, _ org: String, _ text: String) -> Ledger.Entry {
                Ledger.Entry(id: id, meeting_id: "m-\(id)", at: at, kind: kind, text: text, owner: nil, due: nil, asked_by: nil, org: org,
                             title: "T", attendees: [], status: "open")
            }
            let es = [e("a", "2026-09-01T10:00:00Z", "taahhüt", "acme", "Northwind API dokümanı"), e("b", "2026-11-20T10:00:00Z", "taahhüt", "acme", "Northwind API dokümanını yaz"),
                      e("c", "2026-11-25T10:00:00Z", "risk", "acme", "Northwind API gecikebilir"), e("d", "2026-12-01T10:00:00Z", "taahhüt", "acme", "Northwind API doküman"),
                      e("f", "2026-11-30T10:00:00Z", "taahhüt", "globex", "Northwind API dokümanı"), e("q", "2026-10-01T10:00:00Z", "açık-soru", "acme", "Eski soru?")]
            let enc = JSONEncoder()
            try? es.compactMap { try? String(decoding: enc.encode($0), as: UTF8.self) }.joined(separator: "\n").write(to: ld.appendingPathComponent(Ledger.fileName), atomically: true, encoding: .utf8)
            // acme numbering (by date): 1 a, 2 q, 3 b, 4 c, 5 d. The model says 3,1 same (keep must still be a), 1,4 same (mixed kinds), 5 maybe.
            let doc = LedgerReview.run(in: ld, now: now) { input in
                input.contains("Northwind") && !input.contains("globex") ? #"```json\n{"groups":[{"topic":"Northwind API","same":[[3,1],[1,4]],"maybe":[{"ids":[5,3],"why":"benzer"}]}],"repeats_done":[]}\n```"# : "{}"
            }
            let all = Ledger.loadAll(in: ld)
            precondition(all.first { $0.id == "b" }?.same_as == "a" && all.first { $0.id == "b" }?.merged_by == doc.batch, "certain: folded under the oldest, tagged")
            precondition(all.first { $0.id == "c" }?.folded == false && doc.maybe.contains { $0.ids.contains("c") }, "mixed kinds only ask")
            precondition(all.first { $0.id == "f" }?.folded == false, "another company never merges")
            precondition(doc.hide.contains { $0.id == "q" }, "a 30-day-old untouched question is proposed stale")
            LedgerReview.apply(.init(merge: nil, hide: nil, reject: [.init(keep: "a", ids: ["d"])], at: nil), in: ld, now: now)
            precondition(!LedgerReview.pending(doc, in: ld).maybe.contains { $0.ids.contains("d") }, "a rejected pair is not asked again")
            precondition(Ledger.undoBatch(doc.batch, in: ld, now: now) == 1 && Ledger.loadAll(in: ld).first { $0.id == "b" }?.folded == false, "undo one review")
            // After a meeting: its new entry joins an earlier topic when sure and same kind; otherwise a proposal.
            var n1 = e("n1", "2026-12-06T10:00:00Z", "taahhüt", "acme", "Northwind API dokümanı bitecek"); n1.meeting_id = "m-new"
            var n2 = e("n2", "2026-12-06T10:00:00Z", "risk", "acme", "Northwind gecikebilir"); n2.meeting_id = "m-new"
            Ledger.replace(meetingID: "m-new", with: [n1, n2], at: ld.appendingPathComponent(Ledger.fileName))
            LedgerReview.runMeeting("m-new", in: ld, now: now, selfAsk: { _ in "{}" }) { input in
                guard let o = input.split(separator: "\n").first(where: { $0.contains("Northwind API dokümanı") && $0.hasPrefix("Ö") }) else { return "{}" }
                let k = Int(o.dropFirst().prefix { $0.isNumber }) ?? 0
                return #"{"links":[{"new":1,"old":\#(k),"sure":true},{"new":2,"old":\#(k),"sure":true,"why":"x"}]}"#
            }
            let after = Ledger.loadAll(in: ld)
            precondition(after.first { $0.id == "n1" }?.folded == true && after.first { $0.id == "n1" }?.merged_by == "meeting:m-new", "a sure link joins the earlier topic")
            precondition(after.first { $0.id == "n2" }?.folded == false && LedgerReview.allPending(in: ld).maybe.contains { $0.ids.contains("n2") }, "a different kind only asks")
            let j = LedgerReview.join([.init(keep: "a", ids: ["b"], why: "x", topic: "T"), .init(keep: "b", ids: ["c"], why: nil, topic: nil),
                                       .init(keep: "q", ids: ["d"], why: nil, topic: nil)], entries: es)
            precondition(j.count == 2 && j.contains { $0.keep == "a" && Set($0.ids) == ["b", "c"] && $0.topic == "T" }, "proposals sharing an entry are one group \(j)")
            // One meeting's own repeats fold together at the end, the weightiest kind kept, no proposal.
            var s1 = e("s1", "2026-12-08T10:00:00Z", "risk", "acme", "Northwind gecikmesi"), s2 = e("s2", "2026-12-08T10:00:00Z", "karar", "acme", "Northwind gecikirse plan B")
            s1.meeting_id = "m-self"; s2.meeting_id = "m-self"
            Ledger.replace(meetingID: "m-self", with: [s1, s2], at: ld.appendingPathComponent(Ledger.fileName))
            LedgerReview.runMeeting("m-self", in: ld, now: now, selfAsk: { _ in #"{"same":[[1,2]]}"# }) { _ in "{}" }
            let sf = Ledger.loadAll(in: ld)
            precondition(sf.first { $0.id == "s1" }?.same_as == "s2" && sf.first { $0.id == "s2" }?.folded == false, "a meeting's own repeats fold under its decision")
            // A 2-cycle (two Macs folding opposite ways) leaves the smaller id standing; reasons stay in one company.
            var x = e("x", "2026-11-01T10:00:00Z", "karar", "acme", "X"), y = e("y", "2026-11-02T10:00:00Z", "karar", "acme", "Y")
            x.same_as = "y"; y.same_as = "x"
            let m = Ledger.merge([x, y])
            precondition(m.first { $0.id == "x" }?.folded == false && m.first { $0.id == "y" }?.same_as == "x", "a merge cycle never hides both")
            precondition(Ledger.setReason(id: "b", of: "c", in: ld, now: now) && !Ledger.setReason(id: "f", of: "c", in: ld, now: now), "reasons: same company only")
        }
        do {   // Defter Ağaç: placement, names, two parties, edges, the deep scan, the Firma gate, hand edits win
            let td = tmp.appendingPathComponent("topics"); try? FileManager.default.createDirectory(at: td, withIntermediateDirectories: true)
            let now = ISO8601DateFormatter().date(from: "2026-12-07T09:00:00Z")!
            func e(_ id: String, _ m: String, _ kind: String, _ org: String, _ text: String) -> Ledger.Entry {
                Ledger.Entry(id: id, meeting_id: m, at: "2026-12-0\(m.suffix(1))T10:00:00Z", kind: kind, text: text, owner: nil, due: nil, asked_by: nil,
                             org: org, title: "T", attendees: [], status: "open")
            }
            let es = [e("r1", "m1", "risk", "acme", "Hoş geldin e-postası erken gidiyor"), e("k1", "m1", "karar", "acme", "Gönderim planlanmadı"),
                      e("q1", "m1", "açık-soru", "acme", "Tarih formatı nasıl eşlenecek?"), e("u1", "m2", "sayı", "unknown", "Birkaç yüz kullanıcı")]
            try? es.compactMap { try? String(decoding: JSONEncoder().encode($0), as: UTF8.self) }.joined(separator: "\n")
                .write(to: td.appendingPathComponent(Ledger.fileName), atomically: true, encoding: .utf8)
            precondition(Topics.norm("Northwind Group AB") == "northwind" && Topics.norm("Northwind") == "northwind" && Topics.norm("Azure") == "azure", "names fold to one")
            // A new project (proposed), Northwind twice under two spellings (one node), q1 under two parties.
            let placeReply = #"{"place":[{"n":1,"to":[{"project":{"new":"Northwind Portal"},"party":{"new":"Northwind"},"topic":"Signup"}]},"# +
                #"{"n":2,"to":[{"project":{"new":"Northwind Portal"},"party":{"new":"Northwind Group"},"topic":"Signup"}]},"# +
                #"{"n":3,"to":[{"project":{"new":"Northwind Portal"},"party":{"new":"Northwind"},"topic":"Export"},{"project":{"new":"Northwind Portal"},"party":{"new":"Contoso"},"topic":"Export"}]}]}"#
            Topics.runMeeting("m1", in: td, now: now, place: { _ in placeReply }) { input in
                let n = input.split(separator: "\n")
                let r = (n.firstIndex { $0.contains("[risk]") } ?? 0) + 1, k = (n.firstIndex { $0.contains("[karar]") } ?? 0) + 1
                return #"{"edges":[{"from":\#(r),"to":\#(k),"type":"blocks"},{"from":\#(k),"to":\#(r),"type":"blocks"}]}"#   // the 2nd breaks the kind rule
            }
            var tree = Topics.Tree(Topics.loadAll(in: td))
            precondition(tree.projects("acme").count == 1 && tree.projects("acme")[0].state == "proposed", "a new project is only proposed")
            precondition(tree.parties("acme").map(\.name) == ["Contoso", "Northwind"], "Northwind Group is Northwind: \(tree.parties("acme").map(\.name))")
            precondition(tree.topics(of: "q1").count == 2, "an entry about two parties sits under both")
            precondition(tree.topics(of: "r1") == tree.topics(of: "k1") && tree.topics(of: "r1").count == 1, "same topic name, same project and party → one topic")
            let edges = tree.edges(touching: ["r1", "k1"])
            precondition(edges.count == 1 && edges[0].from == "r1" && edges[0].state == "proposed", "edges follow the kind rules, start proposed")
            // Hand edits win over a later model write, on any machine, whatever the time.
            let enr = tree.topics(of: "r1")[0]
            Topics.remove("r1", from: enr, in: td, now: now)
            Topics.place([es[0]], firma: "acme", all: es, in: td, now: now.addingTimeInterval(3600)) { _ in #"{"place":[{"n":1,"to":["K1","K2","K3"]}]}"# }
            tree = Topics.Tree(Topics.loadAll(in: td))
            precondition(!tree.topics(of: "r1").contains(enr), "a hand 'out' is never undone by a scan")
            Topics.setEdge(edges[0].id, state: "rejected", in: td, now: now)
            Topics.link(topics: [enr], fresh: ["k1"], entries: es, in: td, now: now.addingTimeInterval(7200)) { _ in #"{"edges":[{"from":1,"to":2,"type":"blocks"}]}"# }
            precondition(Topics.loadAll(in: td)[edges[0].id]?.state == "rejected", "a rejected edge stays rejected")
            // The deep scan: an unlinked question that is no real blocker becomes loose, never dropped.
            Topics.deep(firma: "acme", entries: es, in: td, now: now) { input in
                let n = input.split(separator: "\n"); let a = (n.firstIndex { $0.contains("A.") } ?? 0) + 1
                return #"{"items":[{"n":\#(a),"loose":true,"why":"ileride"}]}"#
            }
            precondition(Topics.Tree(Topics.loadAll(in: td)).flag("q1")?.flag == "not-risk", "deep scan: a lone question with no target is loose")
            // The Firma gate: an unknown meeting is not placed until answered, then its entries carry the company.
            tree = Topics.Tree(Topics.loadAll(in: td))
            precondition(Topics.needsFirma(entries: Ledger.loadAll(in: td), tree: tree).map(\.id) == ["m2"], "unknown meetings are asked")
            Topics.setFirma(meeting: "m2", org: "acme", in: td, now: now)
            precondition(Ledger.loadAll(in: td).first { $0.id == "u1" }?.org == "acme"
                         && Topics.needsFirma(entries: Ledger.loadAll(in: td), tree: Topics.Tree(Topics.loadAll(in: td))).isEmpty, "answered: entries rewritten")
            // Approve the project, merge a party by hand: the alias then matches without help.
            let pid = Topics.Tree(Topics.loadAll(in: td)).projects("acme")[0].id
            Topics.edit(pid, state: "active", in: td, now: now)
            let ys = Topics.Tree(Topics.loadAll(in: td)).parties("acme")
            Topics.edit(ys.first { $0.name == "Contoso" }!.id, mergeInto: ys.first { $0.name == "Northwind" }!.id, in: td, now: now)
            tree = Topics.Tree(Topics.loadAll(in: td))
            precondition(tree.projects("acme")[0].state == "active" && tree.parties("acme").count == 1
                         && tree.parties("acme")[0].aliases == ["Contoso"], "approve + party merge")
            // A bare name where a code goes ("project":"Ekip ve süreç") is a new name, not a silent drop; "P9" stays a bad code.
            let bare = Topics.place([es[1]], firma: "acme", all: es, in: td, now: now) { _ in
                #"{"place":[{"n":1,"to":[{"project":"Ekip ve süreç","party":"Acme","topic":"Deploy"},{"project":"P9","party":"Acme","topic":"X"}]}]}"# }
            precondition(bare.count == 1 && Topics.Tree(Topics.loadAll(in: td)).projects("acme").contains { $0.name == "Ekip ve süreç" }, "bare project name is placed: \(bare)")
            // "Olay geçti": an archived topic is hidden and never offered to the model again; back on unarchive.
            do {   // team: an English reply lands in the stored (Turkish) schema
                let k = Clouds.decodeEN(#"x {"cards":[{"n":0,"cloud":"NEW1","rel":"Contradicts"}],"new":[{"k":"NEW1","title":"Login page"}]}"#, Clouds.KAnswer.self)
                precondition(k?.cards?.first?.bulut == "NEW1" && k?.cards?.first?.rel == "çelişir" && k?.yeni?.first?.baslik == "Login page", "decodeEN K")
                let e = Clouds.decodeEN(#"{"code_related":"no","why":"w","options":[{"name":"A","status":"chosen","evidence":[1]}],"unclear":[{"type":"question","what":"q","who_source":"guess","evidence":[0]}]}"#, Clouds.EAnswer.self)
                precondition(e?.kod_ilgisi == "yok" && e?.neden == "w" && e?.secenekler?.first?.durum == "seçildi" && e?.secenekler?.first?.kanit == [1]
                             && e?.belirsiz?.first?.tur == "question" && e?.belirsiz?.first?.kim_kaynak == "tahmin", "decodeEN E")
                let m = Clouds.decodeEN(#"{"merge":[["B1","B2"]],"conflicts":[{"a":"B1","b":"B3","why":"c"}]}"#, Clouds.MAnswer.self)
                precondition(m?.birlestir == [["B1", "B2"]] && m?.celiski?.first?.neden == "c", "decodeEN M")
                let sa = Clouds.decodeEN(#"{"branches":[{"k":"NEW1","name":"Arch"}],"clouds":[{"b":"B1","branch":["NEW1"]}]}"#, Clouds.SAnswer.self)
                precondition(sa?.dallar?.first?.ad == "Arch" && sa?.bulutlar?.first?.dal == ["NEW1"], "decodeEN S")
            }
            do {   // Bulutlar list: the one-pass project map answers what project(of:) answers
                let t = Topics.Tree(Topics.loadAll(in: td)), ms = es.map { Clouds.Member(entry: $0, rel: "girdi") }
                let sn = Clouds.Snapshot(clouds: [:], of: [:], members: ["c_all": ms, "c_one": [ms[0]]], orphans: 0)
                let pm = Clouds.projectMap(sn, all: es, tree: t)
                precondition(pm["c_all"] != nil && pm["c_all"] == Clouds.project(of: ms, all: es, tree: t)
                             && pm["c_one"] == Clouds.project(of: [ms[0]], all: es, tree: t), "projectMap = project(of:): \(pm)")
            }
            let arch = Topics.Tree(Topics.loadAll(in: td)).topics("acme")[0]
            Topics.edit(arch.topic.id, archive: true, in: td, now: now)
            var offered = ""
            Topics.place([es[2]], firma: "acme", all: es, in: td, now: now) { offered = $0; return #"{"place":[]}"# }
            precondition(Topics.Tree(Topics.loadAll(in: td)).archived(Topics.Tree(Topics.loadAll(in: td)).topics("acme").first { $0.topic.id == arch.topic.id }!)
                         && !offered.contains("› \(arch.topic.name ?? "")"), "archived topic is not offered")
            Topics.edit(arch.topic.id, archive: false, in: td, now: now.addingTimeInterval(60))
            precondition(Topics.Tree(Topics.loadAll(in: td)).topics("acme").first { $0.topic.id == arch.topic.id }?.topic.archived == nil, "unarchive")
            // A meeting's open entries close at once; the other meeting's stay open.
            // …except its decisions: never closed, only archived by hand.
            precondition(Ledger.closeMeeting("m1", in: [td], now: now) == 2 && Ledger.loadAll(in: td).filter { $0.meeting_id == "m1" }.allSatisfy { $0.status == ($0.kind == "karar" ? "open" : "done") }
                         && Ledger.loadAll(in: td).first { $0.id == "u1" }?.status == "open", "close a meeting's entries")
            // English copies: keyed by the text, digits must survive, a reply with other keys is dropped, idempotent.
            precondition(Translations.key("Northwind  kararı\n bekliyor ") == Translations.key("Northwind kararı bekliyor") && Translations.key("İ") != Translations.key("i"), "translation key: spaces fold, case doesn't")
            var calls = 0
            let first = Translations.sweep(in: td, now: now) { input in
                calls += 1
                guard let d = try? JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: String] else { return nil }
                // every text "translated"; any digits changed on purpose for one → that one is refused
                return String(decoding: try! JSONSerialization.data(withJSONObject: d.mapValues { $0.contains("Birkaç") ? "A few 300 users" : "EN: " + $0 }), as: UTF8.self)
            }
            let en = Translations.load(in: td)
            precondition(first > 0 && en[Translations.key("Hoş geldin e-postası erken gidiyor")] == "EN: Hoş geldin e-postası erken gidiyor"
                         && en[Translations.key("Birkaç yüz kullanıcı")] == nil, "translated, and a changed number is refused: \(first)")
            precondition(Translations.sweep(in: td, now: now) { _ in #"{"wrong":"x"}"# } == 0, "missing ones retried; a reply with other keys is dropped")
            _ = calls
            // Tree feedback: kept as sent (what was shown), checked fields only; bad ones refused, nothing written.
            precondition(TreeFeedback.record(#"{"op":"feedback","entry":"m1#0","verdict":"wrong","what":"place","shown":{"project":"Ekip ve süreç"},"at":1}"#, in: td, now: now) == nil
                         && TreeFeedback.record(#"{"entry":"m1#0","verdict":"belki","what":"place"}"#, in: td, now: now) != nil
                         && TreeFeedback.record(#"{"verdict":"ok","what":"gist"}"#, in: td, now: now) != nil, "tree feedback checks")
            let fb = (try? String(contentsOf: td.appendingPathComponent(TreeFeedback.fileName), encoding: .utf8)) ?? ""
            precondition(fb.split(separator: "\n").count == 1 && fb.contains(#""project":"Ekip ve süreç""#) && !fb.contains(#""op""#), "tree feedback line: \(fb)")
            // A re-run keeps what was done by hand (same text, any position); a touched entry it no longer says is kept aside.
            let rr = td.appendingPathComponent("rerun"); try? FileManager.default.createDirectory(at: rr, withIntermediateDirectories: true)
            let rf = rr.appendingPathComponent(Ledger.fileName)
            Ledger.replace(meetingID: "m9", with: [e("m9#0", "m9", "karar", "acme", "A"), e("m9#1", "m9", "risk", "acme", "B"), e("m9#2", "m9", "sayı", "acme", "C")], at: rf)
            _ = Ledger.setStatus(id: "m9#1", status: "done", in: rr, now: now); _ = Ledger.setStatus(id: "m9#2", status: "dismissed", in: rr, now: now)
            Ledger.replace(meetingID: "m9", with: [e("m9#0", "m9", "risk", "acme", "B"), e("m9#1", "m9", "karar", "acme", "A")], at: rf)
            let after = Ledger.load(from: rf)
            precondition(after.first { $0.text == "B" }?.status == "done" && after.first { $0.text == "A" }?.status == "open" && after.count == 2
                         && ((try? String(contentsOf: rr.appendingPathComponent("defter-yetim-\(Machine.slug).jsonl"), encoding: .utf8)) ?? "").contains("\"C\""),
                         "re-run keeps hand changes: \(after.map { "\($0.id) \($0.text) \($0.status)" })")
            // Archive: by hand, keeps the status, survives a re-run, off the "open" context for later meetings, and back.
            precondition(Ledger.setArchived(id: "m9#1", true, in: rr, now: now), "archive")
            Ledger.replace(meetingID: "m9", with: [e("m9#0", "m9", "karar", "acme", "A")], at: rf)
            let ar = Ledger.load(from: rf).first { $0.text == "A" }
            precondition(ar?.isArchived == true && ar?.status == "open" && Ledger.relevant(org: .acme, title: "x", attendees: [], from: rf).isEmpty
                         && Ledger.setArchived(id: "m9#0", false, in: rr, now: now) && Ledger.load(from: rf).first { $0.text == "A" }?.isArchived == false, "archive round trip")
            // A later meeting: "kapandı" closes, "değişti" (a decision) is read with its one-line how.
            let lt = Ledger.later(#"[{"tür":"kapandı","id":"q1","metin":"cevaplandı"},{"tür":"değişti","id":"k1","metin":"B planına döndü"},{"tür":"karar","metin":"x"}]"#)
            precondition(lt.count == 2 && lt[1].kind == "değişti" && lt[1].how == "B planına döndü" && Ledger.closedIDs(#"[{"tür":"değişti","id":"k1"}]"#).isEmpty, "later items")
            // Notes on entries: written once (a resent command doesn't double it), closing reason while closed, follows the text.
            if var ne = Ledger.loadAll(in: td).first(where: { $0.meeting_id == "m1" }) {
                precondition(LedgerNotes.add(ne, text: "Doküman yanıtladı", close: true, in: td, now: now) == nil
                             && LedgerNotes.add(ne, text: "Doküman yanıtladı", close: true, in: td, now: now) == nil
                             && LedgerNotes.add(ne, text: "a\nb", in: td, now: now) != nil && LedgerNotes.load(in: td).count == 1, "note once, one line")
                _ = Ledger.setStatus(id: ne.id, status: "done", in: td, now: now)
                LedgerNotes.refresh(in: td)
                ne = Ledger.loadAll(in: td).first { $0.id == ne.id }!
                let n = LedgerNotes.of(ne)
                precondition(n.count == 1 && LedgerNotes.isClosingReason(n[0], of: ne), "closing reason shown: \(ne.updated_at ?? "nil") \(n.map(\.ts))")
                var reopened = ne; reopened.status = "open"; reopened.updated_at = Control.iso(now.addingTimeInterval(60))
                precondition(!LedgerNotes.isClosingReason(n[0], of: reopened), "reopened: just a note")
                var reworded = ne; reworded.text = "başka bir madde"
                precondition(LedgerNotes.of(reworded).isEmpty, "a renumbered entry doesn't inherit the note")
                LedgerNotes.refresh()   // back to the real vault for the UI
            } else { preconditionFailure("m1 entry for notes") }
            // Bulut (K): placed cards are filed once; a new cloud per key, an unanswered card alone; state/title by code.
            precondition(!Clouds.exists(in: td), "no clouds before the backfill")
            let kReply = { (input: String) -> String? in
                let cards = input.split(separator: "\n").filter { $0.hasPrefix("#") && !$0.contains("[SORU]") }.map { line -> String in
                    let k = line.dropFirst().prefix { $0.isNumber }
                    return #"{"n":\#(k),"bulut":"YENİ1","rel":"\#(line.contains("[KARAR]") ? "karar" : "girdi")"}"#
                }
                return #"{"cards":[\#(cards.joined(separator: ","))],"yeni":[{"k":"YENİ1","baslik":"Hoş geldin e-postası zamanı"}]}"#
            }
            // q1 unanswered (a cut-off reply): not filed, asked again next time; then K proposes a cloud of its own.
            precondition(Clouds.runMeeting("m1", in: td, now: now, ask: kReply) == 2, "two placed cards filed (q1 unanswered, u1: no company)")
            precondition(Clouds.runMeeting("m1", in: td, now: now, ask: { i in
                precondition(i.contains("[SORU]") && !i.contains("[KARAR]"), "only the unanswered card is asked again"); return #"{"cards":[{"n":0,"bulut":"YENİ1","rel":"girdi"}]}"#
            }) == 1, "the unanswered card is asked again")
            precondition(!Clouds.exists(in: td) && Clouds.build(in: td, now: now, ask: { _ in preconditionFailure("asked again") }, mAsk: { _ in nil }, sAsk: { _ in nil }, eAsk: { _ in nil }, gAsk: { _ in nil }) == 0
                         && Clouds.exists(in: td), "a filed card is never asked again; a finished backfill opens live K")
            let all = Ledger.loadAll(in: td), snap = Clouds.snapshot(entries: all, in: td)
            let ck = snap.of["k1"]?.cloud, cq = snap.of["q1"]?.cloud
            // r1 was moved to another project above: same answer key, other project → its own cloud.
            precondition(snap.clouds.count == 3 && ck != nil && snap.of["r1"] != nil && ck != snap.of["r1"]?.cloud && cq != ck && snap.of["k1"]?.rel == "karar", "clouds: \(snap.of)")
            let sk = Clouds.state(snap.members[ck!]!), tk = Clouds.title(snap.clouds[ck!]!.title!, sk)
            precondition(sk.cur?.id == "k1" && tk.hasPrefix("Hoş geldin e-postası zamanı · Son karar (") && !tk.hasSuffix("⚠"), "title: \(tk)")
            precondition(Clouds.title(snap.clouds[cq!]!.title!, Clouds.state(snap.members[cq!]!)).hasSuffix("· Karar bekleniyor"), "no decision yet")
            // A later conflicting card shows ⚠ until a card replaces the decision.
            func me(_ id: String, _ d: String, _ rel: String) -> Clouds.Member { Clouds.Member(entry: e(id, "m\(d)", "karar", "acme", id), rel: rel) }
            let sc = Clouds.state([me("a", "1", "karar"), me("b", "2", "çelişir")])
            precondition(sc.cur?.id == "a" && sc.conflict.count == 1 && Clouds.title("X", sc).hasSuffix(" ⚠")
                         && Clouds.statusLine(sc).contains("⚠ çelişki: 1 sonraki kart"), "conflict: \(Clouds.statusLine(sc))")
            let sr = Clouds.state([me("a", "1", "karar"), me("b", "2", "çelişir"), me("c", "3", "değiştirir")])
            precondition(sr.cur?.id == "c" && sr.conflict.isEmpty, "a replacing decision clears the conflict")
            let mo = Clouds.moot(sr)
            precondition(mo["a"]?.hasPrefix("geçersiz") == true && mo["c"] == nil && mo["b"] == nil, "replaced decision is moot, the current one is not: \(mo)")
            let sq = Clouds.state([Clouds.Member(entry: e("q", "m1", "açık-soru", "acme", "q"), rel: "girdi"), me("d", "2", "cevaplar")])
            precondition(Clouds.moot(sq)["q"]?.hasPrefix("cevaplandı") == true, "answered question is moot")
            precondition(Clouds.state([me("a", "1", "karar"), me("d", "2", "cevaplar")]).cur?.id == "d", "a decision answering the question is the decision")
            // Ids are positional: a renumbered card keeps its cloud by its text; a reworded one leaves it (K asks again).
            let cd = tmp.appendingPathComponent("clouds"); try? FileManager.default.createDirectory(at: cd, withIntermediateDirectories: true)
            Clouds.write([Clouds.Rec(t: "cloud", id: "c_x", by: "llm", v: "K@1", ts: "t", title: "X"),
                          Clouds.Rec(t: "in_cloud", id: "mX#1", by: "llm", v: "K@1", ts: "t", cloud: "c_x", rel: "girdi", h: Translations.key("metin"))], in: cd)
            func ex(_ id: String, _ text: String) -> Ledger.Entry { var x = e(id, "m1", "risk", "acme", text); x.meeting_id = "mX"; return x }
            let s2 = Clouds.snapshot(entries: [ex("mX#1", "başka"), ex("mX#2", "metin")], in: cd)
            let s3 = Clouds.snapshot(entries: [ex("mX#1", "başka")], in: cd)
            precondition(s2.of["mX#2"]?.cloud == "c_x" && s2.of["mX#1"] == nil && s2.orphans == 0 && s3.of.isEmpty && s3.orphans == 1,
                         "remap by text: \(s2.of) \(s3.orphans)")
            // M: a proposal is written once and only the owner applies it; "Ayrı kalsın" keeps every pair in it apart
            // (inside a bigger group too); a split leaves the cards K filed after the merge in `into`; conflicts are kept.
            let md = tmp.appendingPathComponent("merge"); try? FileManager.default.createDirectory(at: md, withIntermediateDirectories: true)
            func mx(_ id: String, _ text: String, _ d: String = "1") -> Ledger.Entry { var x = e(id, "m\(d)", "risk", "acme", text); x.meeting_id = "mM"; return x }
            func inC(_ id: String, _ c: String, _ t: String) -> Clouds.Rec {
                Clouds.Rec(t: "in_cloud", id: id, by: "llm", v: "K@1", ts: "t", cloud: c, rel: "girdi", h: Translations.key(t))
            }
            let me3 = [mx("mM#1", "a1"), mx("mM#2", "a2", "2"), mx("mM#3", "b1"), mx("mM#4", "c1")]
            func ledgerTo(_ es: [Ledger.Entry]) {   // decide() checks the proposal against the screens' view of this ledger
                try? es.compactMap { try? String(decoding: JSONEncoder().encode($0), as: UTF8.self) }.joined(separator: "\n")
                    .write(to: md.appendingPathComponent(Ledger.fileName), atomically: true, encoding: .utf8)
            }
            ledgerTo(me3)
            Clouds.write([Clouds.Rec(t: "cloud", id: "c_a", by: "llm", v: "K@1", ts: "t", title: "A"), Clouds.Rec(t: "cloud", id: "c_b", by: "llm", v: "K@1", ts: "t", title: "B"),
                          Clouds.Rec(t: "cloud", id: "c_c", by: "llm", v: "K@1", ts: "t", title: "C"),
                          inC("mM#1", "c_a", "a1"), inC("mM#2", "c_a", "a2"), inC("mM#3", "c_b", "b1"), inC("mM#4", "c_c", "c1")], in: md)
            let cs = ["c_a", "c_b", "c_c"]
            let mr = Clouds.mergeRecs(cs, Clouds.snapshot(entries: me3, in: md), known: Clouds.loadAll(in: md), project: "P", now: now, ask: { i in
                precondition(i.contains("B1 | A | 2 kart") && !i.contains("AYRI"), "M input: \(i)")
                return #"{"birlestir":[["B2","B1"],["B1","B2"]],"celiski":[{"a":"B3","b":"B1","neden":"farklı tarih"}]}"#
            })!
            precondition(mr.count == 2 && mr[0].into == "c_a" && mr[0].from == ["c_b"] && mr[1].a == "c_a" && mr[1].b == "c_c", "M recs: \(mr)")
            let mid = mr[0].id
            Clouds.write(mr, in: md)
            precondition(Clouds.mergeRecs(cs, Clouds.snapshot(entries: me3, in: md), known: Clouds.loadAll(in: md), project: "P", now: now,
                                          ask: { _ in #"{"birlestir":[["B1","B2"]]}"# })!.isEmpty, "a proposal is written once")
            let ms0 = Clouds.snapshot(entries: me3, in: md)
            precondition(ms0.merges.count == 1 && ms0.of["mM#3"]?.cloud == "c_b" && ms0.links(of: "c_c").count == 1, "proposed: not applied")
            precondition(!Clouds.decide("m_yok", status: "accepted", in: md, now: now), "no such proposal")
            precondition(Clouds.decide(mid, status: "accepted", in: md, now: now), "accept")
            var ms1 = Clouds.snapshot(entries: me3, in: md)
            precondition(ms1.of["mM#3"]?.cloud == "c_a" && ms1.members["c_a"]?.count == 3 && ms1.members["c_b"] == nil && ms1.merges.isEmpty,
                         "accepted: B's cards under A")
            Clouds.write([inC("mM#5", "c_a", "b2")], in: md)   // K after the merge sees A only
            let me5 = me3 + [mx("mM#5", "b2", "3")]
            ledgerTo(me5)
            precondition(Clouds.snapshot(entries: me5, in: md).joined(into: "c_a").map(\.id) == [mid], "Ayır is offered on A")
            precondition(Clouds.decide(mid, status: "rejected", in: md, now: now), "split (same second: one second on)")
            ms1 = Clouds.snapshot(entries: me5, in: md)
            precondition(ms1.of["mM#3"]?.cloud == "c_b" && ms1.of["mM#5"]?.cloud == "c_a" && ms1.merges.isEmpty, "split: B back, the later card stays in A")
            let again = Clouds.mergeRecs(cs, ms1, known: Clouds.loadAll(in: md), project: "P", now: now, ask: { i in
                precondition(i.contains("AYRI KALSIN (sahibi reddetti, birleştirme önerme): B1–B2"), "apart pair in M input: \(i)")
                return #"{"birlestir":[["B1","B2","B3"],["B1","B3"]]}"#
            })!
            precondition(again.count == 1 && again[0].from == ["c_c"], "a group holding a rejected pair is never proposed: \(again)")
            precondition(Clouds.decide(mid, status: "proposed", in: md, now: now) && Clouds.snapshot(entries: me5, in: md).merges.count == 1, "Geri al: proposed again")
            // A replayed older word (the other Mac, the tablet's offline queue) never undoes a later one.
            precondition(Clouds.decide(mid, status: "rejected", in: md, now: now.addingTimeInterval(-60))
                         && Clouds.loadAll(in: md)["cloud_merge|" + mid]?.status == "proposed", "stale replay skipped")
            precondition(Clouds.after(Control.iso(now), now.addingTimeInterval(-60)) == nil && Clouds.after(nil, now) == Control.iso(now), "after()")
            // A stale proposal can't be accepted: C+A once A sits under B would leave a cloud in two merges.
            Clouds.write([Clouds.Rec(t: "cloud_merge", id: "m_ab", by: "llm", v: "M@1", ts: "t", into: "c_b", from: ["c_a"], status: "proposed")], in: md)
            precondition(Clouds.decide("m_ab", status: "accepted", in: md, now: now.addingTimeInterval(10)), "B over A")
            precondition(!Clouds.decide(mid, status: "accepted", in: md, now: now.addingTimeInterval(20)), "the hidden A+B proposal is refused")
            precondition(Clouds.roots(Clouds.loadAll(in: md).values.map { $0 }) == ["c_a": "c_b"], "one root per cloud")
            precondition(Clouds.roots([Clouds.Rec(t: "cloud_merge", id: "x", by: "user", v: "", ts: "1", into: "q", from: ["r"], status: "accepted"),
                                       Clouds.Rec(t: "cloud_merge", id: "y", by: "user", v: "", ts: "2", into: "r", from: ["q"], status: "accepted")]) == ["r": "q"],
                         "a loop is skipped: no cloud under itself")
            precondition(Clouds.decide("m_ab", status: "rejected", in: md, now: now.addingTimeInterval(30)), "B and A apart again")
            // Başlık: the skeleton once (at most 8), a cloud in at most 2; then frozen: only a cloud without one is asked.
            precondition(Clouds.branchRecs("p", cs, ms1, project: "P", org: "acme", now: now, ask: { _ in preconditionFailure("under min") }) == nil, "small project: no başlık")
            let br = Clouds.branchRecs("p", cs, ms1, project: "P", org: "acme", now: now, min: 2, ask: { i in
                precondition(i.contains("(yok, önce iskeleti kur; EN FAZLA 3 dal)"), "skeleton asked, small: 3: \(i)")
                return #"{"dallar":[{"k":"YENİ1","ad":"Sözleşme"},{"k":"YENİ2","ad":"Takvim"}],"bulutlar":[{"b":"B1","dal":["YENİ1","YENİ2","YENİ1"]},{"b":"B2","dal":["YENİ2"]}]}"#
            })!
            precondition(br.filter { $0.t == "branch" }.count == 2 && br.first { $0.id == "c_a" }?.branches?.count == 2
                         && br.filter { $0.t == "in_branch" }.count == 2, "skeleton: \(br)")
            Clouds.write(br, in: md)
            let ms2 = Clouds.snapshot(entries: me5, in: md), heads = ms2.branches.values.sorted { ($0.ts, $0.id) < ($1.ts, $1.id) }
            let br2 = Clouds.branchRecs("p", cs, ms2, project: "P", org: "acme", now: now, min: 2, ask: { i in
                precondition(i.contains("dondurulmuş") && i.contains("B1 | C") && !i.contains("| A |"), "only the cloud without a başlık: \(i)")
                return #"{"dallar":[{"k":"YENİ1","ad":"Yeni"}],"bulutlar":[{"b":"B1","dal":["D2"]}]}"#
            })!
            precondition(br2.count == 1 && br2[0].id == "c_c" && br2[0].branches == [heads[1].id], "frozen: no new başlık: \(br2)")
            // Two Macs crossing the threshold at once: only the first skeleton counts.
            let late = Clouds.Rec(t: "branch", id: "b_late", by: "llm", v: "S@1", ts: "9999", m: "pro", title: "Geç", project: "p")
            precondition(Clouds.skeletons(Array(Clouds.loadAll(in: md).values) + [late])["b_late"] == nil && Clouds.skeletons([late])["b_late"] != nil,
                         "one skeleton per project")
            // E: a write-up per cloud with ≥2 cards; a blocker that goes on keeps its id (E's, else same kind on the same cards),
            // so the owner's mark stays; "asked" is still open, "not one" is not; Geri al in the same second works.
            let snapE = Clouds.snapshot(entries: me5, in: md)   // c_a: mM#1, mM#2, mM#5
            let e1 = Clouds.briefRec("c_a", snapE, known: Clouds.loadAll(in: md), now: now, ask: { i in
                precondition(i.hasPrefix("BULUT: A") && i.contains("#2 ") && !i.contains("ÖNCEKİ"), "E input: \(i)")
                return #"{"kod_ilgisi":"var","neden":"n","neden_kanit":[0],"bilinen":["b"],"belirsiz":[{"tur":"soru","ne":"X ne?","kim":"Chris","kim_kaynak":"kart","kanit":[1]},{"tur":"varsayım","ne":"Y","kanit":[2]}]}"#
            })!
            let x1 = e1.brief!.engeller
            precondition(x1.count == 2 && x1[0].kanit == ["mM#2"] && e1.h == Clouds.inputs(snapE.members["c_a"]!) && x1[0].kim_kaynak == "tahmin",
                         "E rec (Chris is in no cited card: a guess): \(x1)")
            Clouds.write([e1], in: md)
            precondition(Clouds.markEngel(x1[1].id, "not_blocking", in: md, now: now) && Clouds.markEngel(x1[0].id, "asked", in: md, now: now), "marks")
            let e2 = Clouds.briefRec("c_a", Clouds.snapshot(entries: me5, in: md), known: Clouds.loadAll(in: md), now: now.addingTimeInterval(60), ask: { i in
                precondition(i.contains("ÖNCEKİ ENGELLER:\n\(x1[0].id) | soru | X ne? | sahibi: soruldu") && i.contains("sahibi: engel değil"), "previous blockers in: \(i)")
                return #"{"kod_ilgisi":"var","neden":"n2","belirsiz":[{"tur":"soru","ne":"X hâlâ ne?","kanit":[1]},{"id":"\#(x1[1].id)","tur":"varsayım","ne":"Y'"}]}"#
            })!
            precondition(e2.brief!.engeller.map(\.id) == x1.map(\.id), "ids kept: by E and by kind+cards")
            Clouds.write([e2], in: md)
            precondition(Clouds.snapshot(entries: me5, in: md).openEngels("c_a").map(\.id) == [x1[0].id], "asked is still open, not_blocking is not")
            precondition(Clouds.markEngel(x1[1].id, "open", in: md, now: now) && Clouds.snapshot(entries: me5, in: md).openEngels("c_a").count == 2,
                         "Geri al in the same second")
            // The başlık sentence: once, again only when its clouds or their decisions change.
            let bA = heads[0].id
            let g1 = Clouds.gistRec(bA, ["c_a"], Clouds.snapshot(entries: me5, in: md), known: Clouds.loadAll(in: md), now: now, ask: { i in
                precondition(i.contains("- A | "), "gist input: \(i)"); return #"{"gist":"A kararı bekleniyor"}"#
            })!
            Clouds.write([g1], in: md)
            precondition(Clouds.gistRec(bA, ["c_a"], Clouds.snapshot(entries: me5, in: md), known: Clouds.loadAll(in: md), now: now,
                                        ask: { _ in preconditionFailure("unchanged") }) == nil
                         && Clouds.snapshot(entries: me5, in: md).gists[bA] == "A kararı bekleniyor", "gist once until its clouds change")
            // By hand: a card into a new cloud, a cloud's başlık, a rename that leaves the skeleton as it is.
            let nc = Clouds.moveCard("mM#4", to: nil, newTitle: "Yeni konu", in: md, now: now)
            let sm = Clouds.snapshot(entries: me5, in: md)
            precondition(nc != nil && sm.of["mM#4"]?.cloud == nc && sm.clouds[nc!]?.title == "Yeni konu" && Clouds.moveCard("mM#4", to: "c_yok", in: md, now: now) == nil,
                         "moved into a new cloud; no such cloud refused")
            precondition(Clouds.setBranches("c_b", [bA], in: md, now: now) && !Clouds.setBranches("c_b", ["b_yok"], in: md, now: now), "başlık by hand")
            precondition(Clouds.rename(bA, "Ad", in: md, now: now.addingTimeInterval(99)), "rename")
            let sr2 = Clouds.snapshot(entries: me5, in: md)
            precondition(sr2.branches[bA]?.title == "Ad" && sr2.branches.count == 2 && sr2.branchOf["c_b"] == [bA], "rename overlays; skeleton unchanged")
            // Meeting refs: short, derived, every match listed (a tablet and a Mac in the same minute).
            precondition(MeetingRef.ref("2026-01-15-103012-slack") == "T0115-1030" && MeetingRef.ref("bozuk") == nil, "meeting ref")
            let rd = tmp.appendingPathComponent("refs"); try? FileManager.default.createDirectory(at: rd, withIntermediateDirectories: true)
            for n in ["2026-01-15-103012-slack.json", "2026-01-15-103040-tablet.md", "2025-01-15-103000-zoom.json", "2026-01-15-120000-zoom.json", "2026-01-15-103012-slack.json.Mac-1.conflict"] {
                FileManager.default.createFile(atPath: rd.appendingPathComponent(n).path, contents: Data())
            }
            precondition(MeetingRef.resolve("te 0115 1030", dirs: [rd]) == ["2026-01-15-103040-tablet", "2026-01-15-103012-slack", "2025-01-15-103000-zoom"]
                         && MeetingRef.resolve("2026-01-15-120000-zoom", dirs: [rd]) == ["2026-01-15-120000-zoom"], "ref resolves to every match, newest first")
        }
        do {   // echo gate: the call's loudness shape coming back in the mic 0.1 s later is echo; another voice isn't
            var rng = SystemRandomNumberGenerator()
            let env = (0..<60).map { _ in Float(Int.random(in: 0...1, using: &rng)) }   // talk/pause per 20 ms frame
            func sound(_ e: [Float], gain: Float) -> [Float] { e.flatMap { v in (0..<320).map { k in (v > 0 ? 0.2 : 0.002) * gain * sin(Float(k) * 0.3) } } }
            let g = EchoGate()
            let call = sound(env, gain: 1)
            var at = 0
            while at < call.count { let n = min(341, call.count - at); g.note(Array(call[at..<(at + n)]), at: 16000 + at); at += n }   // SCK-sized pieces
            let echo = sound([0, 0, 0, 0, 0] + env.prefix(55), gain: 0.3)          // 100 ms later, quieter
            precondition(g.isEcho(Array(echo), at: 16000), "the call's own sound in the mic is echo")
            let other = (0..<60).map { _ in Float(Int.random(in: 0...1, using: &rng)) }
            let g2 = EchoGate(); g2.note(sound(env, gain: 1), at: 16000)
            precondition(!g2.isEcho(sound(other, gain: 0.5), at: 16000) || EchoGate.corr(env, other) > 0.5, "a voice of its own is not echo")
            let teams = meetingApps.first { $0.name == "Teams" }!
            precondition(teams.titleMatches("Webshop - Sipariş Sayfası Geçişi | globex.com | alex.doe@globex.com")
                         && !teams.titleMatches("Chat | globex.com | alex.doe@globex.com")
                         && !teams.titleMatches("Calendar | globex.com | alex.doe@globex.com"), "Teams desktop: a meeting window by its own name, not a section")
            precondition("Webshop - Sipariş Sayfası Geçişi | globex.com | x@y.com".range(of: ScreenCapture.teamsCallTitle, options: .regularExpression) != nil, "Teams desktop window is captured")
            precondition(AXProbe.callTab("Meet - Acme Contoso") != nil && AXProbe.callTab("Google Meet") == nil && AXProbe.callTab("Meet - abc-defg-hij") != nil, "Meet tab titles")
        }
        // Page brief: an in-person/tablet meeting is described as one mic, no slides for the tablet.
        do {
            let pd = tmp.appendingPathComponent("2026-01-15-110000-tablet")
            try? FileManager.default.createDirectory(at: pd, withIntermediateDirectories: true)
            var pm = MeetingMeta(id: pd.lastPathComponent, started_at: 0, app: "In person", status: "done"); pm.source = "tablet"
            MeetingStore.write(pm, to: pd)
            let b = PageBuilder.brief(dir: pd, org: .acme)
            precondition(b.contains("**Room:**") && b.contains("EKRAN KARESİ YOK") && b.contains("room.wav") && !b.contains("Granola'da"), "page brief: room/tablet wording")
        }
        let wurl = tmp.appendingPathComponent("t.wav")
        let w = try! WavWriter(url: wurl)
        w.write(tone(1)); w.write(tone(0.5)); w.close()
        let d = try! Data(contentsOf: wurl)
        func u32(_ o: Int) -> UInt32 { d.subdata(in: o..<o+4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) } }
        precondition(d.count == 44 + 24000 * 2 && u32(40) == 48000 && u32(4) == 36 + 48000, "wav header sizes")
        let af = try! AVAudioFile(forReading: wurl)
        precondition(af.length == 24000 && af.fileFormat.sampleRate == 16000, "wav readable by AVAudioFile")

        // Resampler, streamed like a tap: 50 × 100 ms of 48 kHz stereo → 5 s at 16 kHz.
        // The converter holds back a constant filter delay (~60 ms); it must not grow.
        let inFmt = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let rs = Resampler()
        var total = 0, afterFirst = 0
        for n in 0..<50 {
            let ib = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: 4800)!
            ib.frameLength = 4800
            for ch in 0..<2 { for i in 0..<4800 { ib.floatChannelData![ch][i] = Float(sin(Double(n * 4800 + i) * 0.05)) * 0.5 } }
            let got = rs.convert(ib).count
            total += got
            if n > 0 { afterFirst += got }
        }
        precondition(80000 - total < 1600, "resampler loses more than 100 ms: \(total)")
        precondition(abs(afterFirst - 49 * 1600) <= 400, "resampler drifts in steady state: \(afterFirst)")

        // Retention: old meeting loses audio, keeps meeting.json; recent and recording ones untouched
        func meeting(_ name: String, endedDaysAgo: Double, status: String) -> URL {
            let dir = tmp.appendingPathComponent(name)
            try! FileManager.default.createDirectory(at: dir.appendingPathComponent("chunks"), withIntermediateDirectories: true)
            try! FileManager.default.createDirectory(at: dir.appendingPathComponent("frames"), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: dir.appendingPathComponent("mic.wav").path, contents: Data([1]))
            let ended = Int64((Date().timeIntervalSince1970 - endedDaysAgo * 86400) * 1000)
            MeetingStore.write(MeetingMeta(id: name, started_at: ended - 1000, ended_at: ended, app: "Teams",
                                           status: status), to: dir)
            return dir
        }
        let old = meeting("old", endedDaysAgo: 31, status: "done")
        let recent = meeting("recent", endedDaysAgo: 5, status: "done")
        let live = meeting("live", endedDaysAgo: 40, status: "recording")
        precondition(MeetingStore.prune(days: 30, root: tmp) == 2, "prune removes mic.wav + chunks of old only")
        precondition(FileManager.default.fileExists(atPath: old.appendingPathComponent("frames").path), "screen frames are kept")
        let fm = FileManager.default
        precondition(!fm.fileExists(atPath: old.appendingPathComponent("mic.wav").path)
                     && fm.fileExists(atPath: old.appendingPathComponent("meeting.json").path), "old: audio gone, meta kept")
        precondition(fm.fileExists(atPath: recent.appendingPathComponent("mic.wav").path), "recent kept")
        precondition(fm.fileExists(atPath: live.appendingPathComponent("mic.wav").path), "recording kept")
    }
}
