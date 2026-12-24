import UserNotifications
import AppKit
import ServiceManagement
import AVFoundation
import Carbon.HIToolbox

/// Tablet control channel, status.json, meeting page, menu actions.
extension AppController {
    // MARK: tablet control (Control.swift)


    /// Tablet recording → meeting: chunks/language on the import queue, then the usual final pass
    /// (transcript, summary, ledger) and cards from the transcript. Never during a live recording
    /// (the STT is the meeting's): those wait for importPending() at its end.
    func importTablet(_ id: String) {
        TabletImport.run(id) { dir in
            guard let dir else { return }
            FinalTranscript.run(dir: dir) { out in
                guard out != nil else { return }
                FinalTranscript.queue.async { TabletImport.makeCards(dir: dir) }   // after every write to this export
            }
        }
    }

    func importPending() {
        guard !recorder.isRecording else { return }
        for id in TabletImport.pending() { importTablet(id) }
        // This Mac's meetings of the last 30 days without the English summary (made before it existed,
        // or the call failed): the History window's TR/EN switch only shows when it's there.
        let dir = MeetingExport.dir
        for u in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        where u.pathExtension == "json" && u.lastPathComponent.hasPrefix("20") {
            guard let d = MeetingExport.read(u), let sum = d.summary, !sum.isEmpty, !PostMeeting.translated(d.summary_en, of: sum),
                  d.recorded_on == nil || d.recorded_on == Machine.short,
                  let t = ISO8601DateFormatter().date(from: d.started_at), Date().timeIntervalSince(t) < 30 * 86400 else { continue }
            FinalTranscript.queue.async { PostMeeting.translate(u) }
        }
        Translations.sweepAsync()   // English of entries/cards/names still missing (Haiku, its own queue)
        // Cards that failed last time (claude offline): one more try for recent ones.
        let fm = FileManager.default
        for d in (try? fm.contentsOfDirectory(at: MeetingStore.root, includingPropertiesForKeys: nil)) ?? []
        where fm.fileExists(atPath: d.appendingPathComponent("cards-pending").path)
            && fm.fileExists(atPath: d.appendingPathComponent("transcript.md").path) {
            FinalTranscript.queue.async { TabletImport.makeCards(dir: d) }
        }
    }

    /// "x@1700000000000" → ("x", that instant); no suffix → now. Never later than now.
    static func stamped(_ arg: String) -> (String, Date) {
        guard let r = arg.range(of: "@", options: .backwards), let ms = Double(arg[r.upperBound...]) else { return (arg, Date()) }
        return (String(arg[..<r.lowerBound]), min(Date(timeIntervalSince1970: ms / 1000), Date()))
    }

    func apply(_ c: Control.Command) {
        var ok = true, msg = "tamam"
        switch c.cmd {
        case "prep":   // "prep <event key>" — the tablet's "Toplantıya hazırlan": generate the note now
            if let k = c.arg, let e = observer.calendar.week().first(where: { Prep.key($0) == k }) {
                if !Prep.now(e) { msg = "hazırlanıyor" } else { msg = "hazırlık başladı" }
            } else { ok = false; msg = "toplantı bulunamadı (prep <anahtar>)" }
        case "prep-note":   // "prep-note <event key> <text>[@<epoch ms>]" — the user's own note; empty text deletes it
            let (raw, at) = Self.stamped(c.arg ?? "")
            let parts = raw.split(separator: " ", maxSplits: 1).map(String.init)
            if let k = parts.first, !k.isEmpty, PrepNotes.set(k, parts.count > 1 ? parts[1] : "", now: at) {
                Upcoming.write(observer.calendar.week(), skip: skipKeys)     // the tablet sees it on the next poll
            } else { ok = false; msg = "prep-note <anahtar> <metin>" }
        case "tablet-live":   // the tablet records, this Mac transcribes live (contract with the tablet app)
            if let id = c.arg, let err = startTabletLive(id) { ok = false; msg = err }
            else if c.arg == nil { ok = false; msg = "tablet-live <YYYY-MM-DD-HHMMSS-tablet>" }
        case "import":   // the tablet's own recording, dropped into inbox/<id> by the hub
            if let id = c.arg, TabletImport.valid(id) {
                if tabletLiveID == id { endTabletLive(why: "tablet bitirdi") }
                if recorder.isRecording { msg = "kayıt sürüyor: toplantı bitince içe aktarılacak" }
                else { importTablet(id); msg = "içe aktarma başladı" }
            } else { ok = false; msg = "import <YYYY-MM-DD-HHMMSS-tablet>" }
        case "attach":   // {"meeting":"<id>","dir":"<token>"} — the hub dropped the tablet's files in inbox-ek/<token>
            struct E: Decodable { let meeting: String; let dir: String }
            guard let a = c.arg, let e = try? JSONDecoder().decode(E.self, from: Data(a.utf8)) else { ok = false; msg = #"attach {"meeting","dir"}"#; break }
            if let err = MeetingAttach.fromInbox(meeting: e.meeting, token: e.dir) { ok = false; msg = err }
        case "attach-note":   // {"meeting","text","id"?,"at"?} — no id: a new note; id + "": delete it
            struct N: Decodable { let meeting: String; let text: String; let id: String?; let at: Double? }
            guard let a = c.arg, let n = try? JSONDecoder().decode(N.self, from: Data(a.utf8)) else { ok = false; msg = #"attach-note {"meeting","text","id"?}"#; break }
            let r = MeetingAttach.note(n.meeting, text: n.text, noteID: n.id, at: n.at.map { min(Date(timeIntervalSince1970: $0 / 1000), Date()) } ?? Date())
            if let err = r.error { ok = false; msg = err } else { msg = r.id ?? "" }
        case "attach-remove":   // {"meeting","name"} — a file out (trash, 30 days)
            struct R: Decodable { let meeting: String; let name: String }
            guard let a = c.arg, let r = try? JSONDecoder().decode(R.self, from: Data(a.utf8)) else { ok = false; msg = #"attach-remove {"meeting","name"}"#; break }
            if let err = MeetingAttach.remove(r.meeting, name: r.name) { ok = false; msg = err }
        case "start-inperson":
            if inPerson != nil || detector.activeApp != nil { ok = false; msg = "zaten bir toplantı var" }
            else { startInPerson(title: (c.arg?.isEmpty == false ? c.arg! : Titles.inPerson)) }
        case "end":
            if tabletLive != nil { ok = false; msg = "tablet toplantısı: tabletten bitir" }
            else if inPerson == nil && detector.activeApp == nil { ok = false; msg = "toplantı yok" } else { forceEnd() }
        case "discard":
            if tabletLive != nil { ok = false; msg = "tablet toplantısı: tabletten at" }
            else if !recorder.isRecording { ok = false; msg = "kayıt yok" } else { discardRecording() }
        case "ask":
            if brain == nil { ok = false; msg = "toplantı yok" } else { askBrain(question: c.arg) }
        case "language":
            if let l = c.arg, (Team.personal ? ["tr", "en", "auto"] : ["tr", "en"]).contains(l) {
                if !setMeetingLanguage(l) { ok = false; msg = "kayıt yok" }
            } else { ok = false; msg = "dil: tr|en|auto" }
        case "ledger":   // "ledger <entry id>:done|open|dismissed|archive|unarchive[@<epoch ms>]" — the tablet's offline queue sends when it was tapped
            let (arg, at) = Self.stamped(c.arg ?? "")
            let parts = arg.components(separatedBy: ":")
            if parts.count >= 2, let st = parts.last, ["archive", "unarchive"].contains(st) {   // by hand only, never automatic
                let id = parts.dropLast().joined(separator: ":")
                if !Ledger.setArchived(id: id, st == "archive", now: at), !Ledger.setArchived(id: id, st == "archive", in: MeetingExport.vaultDir, now: at) {
                    ok = false; msg = "madde bulunamadı"
                }
            } else if parts.count >= 2, let st = parts.last, ["done", "open", "dismissed"].contains(st) {
                let id = parts.dropLast().joined(separator: ":")
                if !Ledger.setStatus(id: id, status: st, now: at), !Ledger.setStatus(id: id, status: st, in: MeetingExport.vaultDir, now: at) {
                    ok = false; msg = "madde bulunamadı"
                }
            } else { ok = false; msg = "ledger <madde id>:done|open|dismissed|archive|unarchive" }
        case "ledger-note":   // {"id","text","ek"?,"close"?:true,"at"?} — a note on an entry; close: the reason, and it closes (tablet)
            struct N: Decodable { let id: String; let text: String; let ek: String?; let close: Bool?; let at: Double? }
            guard let a = c.arg, let n = try? JSONDecoder().decode(N.self, from: Data(a.utf8)) else { ok = false; msg = #"ledger-note {"id","text","close"?}"#; break }
            let at = n.at.map { min(Date(timeIntervalSince1970: $0 / 1000), Date()) } ?? Date()
            guard let e = Ledger.loadAll().first(where: { $0.id == n.id }) ?? Ledger.loadAll(in: MeetingExport.vaultDir).first(where: { $0.id == n.id })
            else { ok = false; msg = "madde bulunamadı"; break }
            // the note first: a note without its close is harmless, a close without its reason is what we'd lose
            if let err = LedgerNotes.add(e, text: n.text, ek: n.ek, close: n.close == true, now: at) { ok = false; msg = err; break }
            if n.close == true, !Ledger.setStatus(id: e.id, status: "done", now: at), !Ledger.setStatus(id: e.id, status: "done", in: MeetingExport.vaultDir, now: at) {
                ok = false; msg = "not yazıldı, madde kapatılamadı"
            }
        case "cloud-merge":   // "cloud-merge <öneri id>:accept|reject|undo[@<epoch ms>]" — the owner's word on an M proposal (tablet, Mac)
            let (arg, at) = Self.stamped(c.arg ?? "")
            let to = ["accept": "accepted", "reject": "rejected", "undo": "proposed"]
            if let i = arg.lastIndex(of: ":"), let st = to[String(arg[arg.index(after: i)...])] {
                if !Clouds.decide(String(arg[..<i]), status: st, now: at) { ok = false; msg = "öneri bulunamadı" }
            } else { ok = false; msg = "cloud-merge <öneri id>:accept|reject|undo" }
        case "cloud-engel":   // "cloud-engel <engel id>:asked|answered|not_blocking|open[@ms]" — Soruldu / Cevaplandı / Engel değil / Geri al
            let (arg, at) = Self.stamped(c.arg ?? "")
            if let i = arg.lastIndex(of: ":"), Clouds.markEngel(String(arg[..<i]), String(arg[arg.index(after: i)...]), now: at) {} else {
                ok = false; msg = "cloud-engel <engel id>:asked|answered|not_blocking|open"
            }
        case "cloud-move", "cloud-branch", "cloud-rename":   // by hand (tablet, Mac): JSON, a user record over the model's
            struct A: Decodable { let card: String?; let cloud: String?; let new: String?; let branches: [String]?; let id: String?; let title: String?; let at: Double? }
            guard let a = c.arg, let x = try? JSONDecoder().decode(A.self, from: Data(a.utf8)) else { ok = false; msg = "\(c.cmd) JSON bekler"; break }
            let at = x.at.map { min(Date(timeIntervalSince1970: $0 / 1000), Date()) } ?? Date()
            let done: Bool
            switch c.cmd {
            case "cloud-move": done = x.card.flatMap { Clouds.moveCard($0, to: x.cloud, newTitle: x.new, now: at) } != nil   // {"card","cloud"} or {"card","new"}
            case "cloud-branch": done = x.cloud.map { Clouds.setBranches($0, x.branches ?? [], now: at) } ?? false   // {"cloud","branches":[…]}
            default: done = x.id.flatMap { id in x.title.map { Clouds.rename(id, $0, now: at) } } ?? false   // {"id","title"}
            }
            if !done { ok = false; msg = "uygulanamadı" }
        case "clouds-build":   // Bulut backfill / catch-up: K for every placed card not in a cloud, oldest meeting first
            if Clouds.isRunning { msg = "bulutlar zaten kuruluyor" } else { Clouds.buildAsync { Translations.sweepAsync() }; msg = "bulutlar kuruluyor" }
        case "translate":   // English of whatever is still missing (also after every meeting and at start)
            Translations.sweepAsync(); msg = "çeviri başladı"
        case "ledger-meeting":   // "ledger-meeting <meeting id>:done[@<epoch ms>]" — close a meeting's open entries at once (tablet)
            let (arg, at) = Self.stamped(c.arg ?? "")
            if let i = arg.lastIndex(of: ":"), arg[arg.index(after: i)...] == "done" {
                let n = Ledger.closeMeeting(String(arg[..<i]), now: at)
                msg = n == 0 ? "açık madde yok" : "\(n) madde kapandı"
            } else { ok = false; msg = "ledger-meeting <toplantı id>:done" }
        case "ledger-merge":   // {"keep":"…","ids":["…"],"text":"…"} — any number of entries (tablet and Mac)
            struct M: Decodable { let keep: String; let ids: [String]; let text: String?; let at: Double? }   // at: epoch ms
            if let a = c.arg, let m = try? JSONDecoder().decode(M.self, from: Data(a.utf8)), !m.ids.isEmpty {
                let at = m.at.map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date()
                if !Ledger.merge(keep: m.keep, ids: m.ids, text: m.text, now: min(at, Date())) { ok = false; msg = "birleştirilemedi" }
            } else { ok = false; msg = #"ledger-merge {"keep":"…","ids":["…"],"text":"…"}"# }
        case "ledger-unmerge":
            let (k, at) = Self.stamped(c.arg ?? "")
            if !k.isEmpty { if !Ledger.unmerge(keep: k, now: at) { ok = false; msg = "birleşik madde yok" } }
            else { ok = false; msg = "ledger-unmerge <tutulan madde id>" }
        case "ledger-review":   // run the Defter clean-up now (Mac "Tara", tablet)
            LedgerReview.runAsync(); msg = "defter taranıyor"
        case "ledger-review-apply":   // {"merge":[{"keep","ids"}],"hide":["id"],"reject":[{"keep","ids"}],"at":ms}
            if let a = c.arg, let x = try? JSONDecoder().decode(LedgerReview.Apply.self, from: Data(a.utf8)) {
                let at = x.at.map { min(Date(timeIntervalSince1970: $0 / 1000), Date()) } ?? Date()
                msg = "\(LedgerReview.apply(x, now: at))" + (Team.personal ? " değişiklik" : " changes")
            } else { ok = false; msg = #"ledger-review-apply {"merge":[…],"hide":[…],"reject":[…]}"# }
        case "ledger-review-undo":   // "<batch>" (scan:<at>): undo one review's automatic merges
            if let b = c.arg, b.hasPrefix("scan:") { msg = "\(Ledger.undoBatch(b))" + (Team.personal ? " madde ayrıldı" : " items split") } else { ok = false; msg = "ledger-review-undo scan:<at>" }
        case "ledger-split":   // {"ids":["…"]} — branches out of their trees
            struct S: Decodable { let ids: [String]; let at: Double? }
            if let a = c.arg, let s = try? JSONDecoder().decode(S.self, from: Data(a.utf8)), !s.ids.isEmpty {
                if !Ledger.split(ids: s.ids, now: s.at.map { min(Date(timeIntervalSince1970: $0 / 1000), Date()) } ?? Date()) { ok = false; msg = "ayrılacak madde yok" }
            } else { ok = false; msg = #"ledger-split {"ids":["…"]}"# }
        case "ledger-reason":   // {"id":"…","of":"<decision id>"|null} — a reason under a decision (same company)
            struct R: Decodable { let id: String; let of: String?; let at: Double? }
            if let a = c.arg, let r = try? JSONDecoder().decode(R.self, from: Data(a.utf8)) {
                if !Ledger.setReason(id: r.id, of: r.of, now: r.at.map { min(Date(timeIntervalSince1970: $0 / 1000), Date()) } ?? Date()) {
                    ok = false; msg = "gerekçe bağlanamadı (aynı madde, başka şirket ya da madde yok)"
                }
            } else { ok = false; msg = #"ledger-reason {"id":"…","of":"…"}"# }
        case "tree":   // Defter › Ağaç edits from the tablet: {"op":…}
            struct T: Decodable { let op: String; let meeting: String?; let org: String?; let entry: String?; let from: String?; let to: String?
                                  let id: String?; let state: String?; let name: String?; let into: String?; let type: String?; let at: Double?
                                  let archived: Bool? }
            guard let a = c.arg, let t = try? JSONDecoder().decode(T.self, from: Data(a.utf8)) else { ok = false; msg = #"tree {"op":"…"}"#; break }
            let at = t.at.map { min(Date(timeIntervalSince1970: $0 / 1000), Date()) } ?? Date()
            switch t.op {
            case "firma":   // {"meeting","org":"acme"|"globex"|"other"} — other: personal, never placed
                guard let m = t.meeting, let o = t.org, ["acme", "globex", "other"].contains(o) else { ok = false; msg = "firma: meeting + org"; break }
                Topics.setFirma(meeting: m, org: o, now: at); if o != "other" { Topics.runMeetingAsync(m) }
            case "move":    // {"entry","from"?,"to"}: from nil = also place (two parties)
                guard let e = t.entry, let to = t.to else { ok = false; msg = "move: entry + to"; break }
                Topics.move(e, from: t.from, to: to, now: at)
            case "out":     // {"entry","from"}
                guard let e = t.entry, let f = t.from else { ok = false; msg = "out: entry + from"; break }
                Topics.remove(e, from: f, now: at)
            case "edge":    // {"id","state":"confirmed"|"rejected"} or {"from","to","type"} for a new hand edge
                if let id = t.id, let st = t.state, ["confirmed", "rejected"].contains(st) { Topics.setEdge(id, state: st, now: at) }
                else if let f = t.from, let to = t.to, let ty = t.type {
                    let all = Ledger.loadAll()
                    guard let a = all.first(where: { $0.id == f }), let b = all.first(where: { $0.id == to }),
                          Topics.addEdge(from: a, to: b, type: ty, now: at) else { ok = false; msg = "bu bağ kurulamaz (tür kuralı ya da başka şirket)"; break }
                } else { ok = false; msg = "edge: id + state, ya da from + to + type" }
            case "node":    // {"id","name"?,"state"?:"active","into"?:<party id>,"delete"?} via state "deleted"
                guard let id = t.id else { ok = false; msg = "node: id"; break }
                Topics.edit(id, name: t.name, state: t.state == "deleted" ? nil : t.state, delete: t.state == "deleted", mergeInto: t.into,
                            archive: t.archived, now: at)   // archived: true = "olay geçti", false = back
            case "build":
                Topics.buildAsync(); msg = "ağaç kuruluyor"
            case "feedback":   // {"entry"|"node","verdict":"ok"|"wrong","what":"place"|"gist"|"name"|"other","shown":{…},"note"?,"tree"?}
                if let err = TreeFeedback.record(a, now: at) { ok = false; msg = err }
            default: ok = false; msg = "tree: bilinmeyen op \(t.op)"
            }
        case "research":
            if let id = c.arg, !id.isEmpty { overlay.model.research(id); if overlay.model.items.first(where: { $0.cardID == id }) == nil, !research(cardID: id) { ok = false; msg = "kart bulunamadı" } }
            else { ok = false; msg = "research <kart id>" }
        case "feedback":
            let parts = (c.arg ?? "").split(separator: ":").map(String.init)
            if parts.count == 2, ["up", "down"].contains(parts[1]) { recordFeedback(parts[0], up: parts[1] == "up") }
            else { ok = false; msg = "feedback <kart id>:up|down" }
        case "bookmark":
            if recorder.isRecording { bookmark(note: c.arg) } else { ok = false; msg = "kayıt yok" }
        case "pause", "resume":
            if !recorder.isRecording { ok = false; msg = "kayıt yok" }
            else if recorder.paused == (c.cmd == "pause") { msg = c.cmd == "pause" ? "zaten duraklatılmış" : "zaten kayıtta" }
            else { togglePause() }
        case "skip", "unskip":
            if let k = c.arg, observer.calendar.week().contains(where: { Prep.key($0) == k }) { setSkip(k, c.cmd == "skip") }
            else { ok = false; msg = "toplantı bulunamadı (anahtar: upcoming.json key)" }
        case "speaker-name":   // {"id":"<meeting id>","names":{"Speaker 3":"You"}} — name voices; the final pass re-runs
            struct N: Decodable { let id: String; let names: [String: String] }
            if let a = c.arg, let n = try? JSONDecoder().decode(N.self, from: Data(a.utf8)), !n.names.isEmpty,
               let d = Control.meetingDir(n.id), FileManager.default.fileExists(atPath: d.appendingPathComponent("transcript.md").path) {
                // On the final pass's serial queue: never while that meeting's pass is running.
                FinalTranscript.queue.async {
                    if let err = Diarize.name(dir: d, n.names) { Log.line("konuşmacı adı: \(err)"); return }
                    FinalTranscript.run(dir: d, done: { _ in })
                }
                msg = "adlar yazıldı, transkript yeniden hazırlanıyor"
            } else { ok = false; msg = #"speaker-name {"id":"…","names":{"Speaker 1":"Ad"}} (bitmiş toplantı)"# }
        case "rebuild":   // "<meeting id>": the final pass again (transcript, summary, ledger); scribe.json if there, never uploads
            if let d = Control.meetingDir(c.arg), FileManager.default.fileExists(atPath: d.appendingPathComponent("transcript.md").path) {
                FinalTranscript.queue.async { FinalTranscript.run(dir: d, done: { _ in }) }
                msg = "transkript yeniden hazırlanıyor"
            } else { ok = false; msg = "rebuild <bitmiş toplantı id>" }
        case "delete":   // "<meeting id>" (tablet via the hub): idempotent
            if let id = c.arg, Deletion.valid(id) {
                if recorder.dir?.lastPathComponent == id || tabletLiveID == id { ok = false; msg = "sürmekte olan toplantı silinemez" }
                else { FinalTranscript.queue.async { Deletion.delete(id) }; msg = "silindi (30 gün çöp klasöründe)" }
            } else { ok = false; msg = "geçersiz toplantı kimliği" }
        case "recards":   // "<meeting id>": cards again from the current transcript (replaces the meeting's cards)
            if let d = Control.meetingDir(c.arg), FileManager.default.fileExists(atPath: d.appendingPathComponent("transcript.md").path) {
                FinalTranscript.queue.async {     // after any final pass queued for it
                    FileManager.default.createFile(atPath: d.appendingPathComponent("cards-pending").path, contents: nil)
                    TabletImport.makeCards(dir: d)
                }
                msg = "kartlar yeni transkriptten üretiliyor"
            } else { ok = false; msg = "recards <bitmiş toplantı id>" }
        case "build-page":
            if let d = Control.meetingDir(c.arg) { buildPage(dir: d) } else { ok = false; msg = "toplantı bulunamadı" }
        default:
            ok = false; msg = "bilinmeyen komut"
        }
        Log.line("kontrol (\(c.from ?? "tablet")): \(c.cmd)\(c.arg.map { " \($0)" } ?? "") → \(ok ? "ok" : msg)")
        lastCommand = Control.Result(cmd: c.cmd, ok: ok, message: msg, at: Control.iso(Date()), from: c.from)
        if ok, c.from == "mac" { Peer.forward(c) }   // the tablet already sends to both; "peer" never goes back
        render()
    }

    func writeStatus() {
        let active = detector.activeApp ?? inPerson.map { _ in "In person" } ?? tabletLive.map { _ in "Tablet" }
        let state = active != nil && recorder.isRecording ? "recording" : (detector.isCandidate ? "candidate" : "idle")
        Control.write(Control.Status(
            state: state, app: active, title: active == nil ? nil : overlay.model.title,
            meeting_id: recorder.dir?.lastPathComponent, started_at: recorder.startDate.map(Control.iso),
            ending_in: overlay.model.endingIn, in_person: inPerson != nil, language: recorder.language,
            warning: recorder.warning, last_meeting_id: lastMeetingDir?.lastPathComponent, last_command: lastCommand,
            brain_status: overlay.model.status, paused: recorder.paused, tablet_live: tabletLiveID, language_hint: recorder.languageHint,
            next_meeting: observer.calendar.week().first { Prep.worthPrep($0) && $0.start > Date() && $0.start.timeIntervalSinceNow < 12 * 3600 }
                .map { Control.Next(key: Prep.key($0), title: $0.title, start: Control.iso($0.start),
                                    prep: Prep.packName(for: $0) != nil, skip: Prep.skipped($0, skipKeys)) }))
    }

    /// "Hazırla" (notification) or the menu: open the page-building session for a meeting.
    func buildPage(dir: URL) {
        // Company from the full window title (carries the Teams tenant) + calendar.
        let m = (try? Data(contentsOf: dir.appendingPathComponent("meeting.json")))
            .flatMap { try? JSONDecoder().decode(MeetingMeta.self, from: $0) }
        let ev = m?.calendar.map { CalEvent(id: $0.event_id, title: $0.title, calendar: $0.calendar, start: Date(), end: Date(),
                                             appHint: nil, attendees: $0.attendees) }
        let org = Org.classify(windowTitle: m?.window_title, event: ev)
        PageBuilder.start(dir: dir, org: org)
    }

    @objc func bookmarkMenu() { bookmark(note: nil) }
    @objc func pauseMenu() { togglePause() }

    @objc func buildLastPage() {
        let dir = lastMeetingDir ?? ((try? FileManager.default.contentsOfDirectory(at: MeetingStore.root, includingPropertiesForKeys: nil)) ?? [])
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("transcript.md").path) }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }.first
        guard let dir else { Log.line("sayfa: transkripti olan toplantı yok"); return }
        buildPage(dir: dir)
    }

    @objc func showHistory() { history.show() }

    /// "Claude ile araştır" on a whole past meeting: a research session briefed with its summary
    /// and transcript (same read-only session as a card's, Research.start).
    func researchMeeting(_ m: HistoryMeeting) -> Bool {
        let card = Card(type: "derin", title: "Toplantının tamamı: \(m.title)", body: String((m.doc.summary ?? "(özet yok)").prefix(4000)),
                        sources: m.doc.links, id: "toplanti")
        let said = m.doc.items.filter { ["me", "them", "room"].contains($0.kind) }
            .map { ($0.kind == "me" ? "You: " : "Them: ") + ($0.text ?? "") }.joined(separator: "\n")
        let dir = MeetingStore.root.appendingPathComponent(m.id)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return Research.start(card: card, dir: dir, org: m.org, recent: String(said.suffix(8000))) != nil
    }
}
