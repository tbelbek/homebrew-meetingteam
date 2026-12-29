import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// "Geçmiş toplantılar": every recorded meeting, searchable by keyword, with the
/// summary, cards, slides, links and the ledger. Mac only (the tablet has its own list).
/// Note: CLT has no SwiftUI macro plugin → no @State; state lives in HistoryModel.
final class HistoryWindow: NSObject, NSWindowDelegate {
    let model = HistoryModel()
    private var window: NSWindow?
    /// Buttons that need the controller (page builder, research); set by AppController.
    var onBuildPage: ((URL) -> Void)?
    var onResearch: ((HistoryMeeting) -> Bool)?
    var onRegenerate: ((URL, @escaping (Bool) -> Void) -> Void)?
    var onRun: ((Control.Command) -> Control.Result?)?

    /// The History window on one meeting's summary ("Özeti aç" on the end toast).
    func show(meeting id: String) {
        show()
        if let m = model.all.first(where: { $0.id == id }) { model.open(m); model.showTranscript = false }
    }

    func show() {
        model.reload()
        model.onBuildPage = { [weak self] in self?.onBuildPage?($0) }
        model.onResearch = { [weak self] in self?.onResearch?($0) ?? false }
        model.onRegenerate = { [weak self] in self?.onRegenerate?($0, $1) }
        model.run = { [weak self] in self?.onRun?($0) }
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 760),
                             styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
            w.title = "Meeting history"
            w.titleVisibility = .hidden               // the sidebar runs under the title bar (Notes/Mail look)
            w.titlebarAppearsTransparent = true
            w.minSize = NSSize(width: 860, height: 520)
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: HistoryView(model: model))
            w.setFrameAutosaveName("meetingd.history")
            if !w.setFrameUsingName("meetingd.history") { w.center() }
            devDefaults(w)
            w.delegate = self
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)   // accessory app: bring the window to the front
        window?.makeKeyAndOrderFront(nil)
    }

    func windowDidBecomeKey(_ n: Notification) { model.reload() }   // the other Mac's meetings arrive by git

    /// Dev screenshots only (`meetingd --history -historyTab ledger -historyTranscript 1 -historyLine 87000
    /// -historyAppearance light -historyWidth 900 -historyHeight 1400 -historyMessage "…"`): no effect without `--history`.
    private func devDefaults(_ w: NSWindow) {
        guard CommandLine.arguments.contains("--history") else { return }
        let d = UserDefaults.standard
        if d.string(forKey: "historyTab") == "ledger" { model.tab = .ledger }
        if d.string(forKey: "historyTab") == "clouds" { model.tab = .clouds }
        if let c = d.string(forKey: "historyCloud") { model.cloudSel = c }
        if d.bool(forKey: "historyTranscript") { model.showTranscript = true }
        if d.object(forKey: "historyLine") != nil { model.showTranscript = true; model.scrollTo = d.integer(forKey: "historyLine") }
        if let a = d.string(forKey: "historyAppearance") { NSApp.appearance = NSAppearance(named: a == "light" ? .aqua : .darkAqua) }
        if let m = d.string(forKey: "historyMessage") { model.message = m }
        let width = d.integer(forKey: "historyWidth")
        if width > 0 { w.setFrame(NSRect(x: 80, y: 40, width: CGFloat(width), height: CGFloat(max(760, d.integer(forKey: "historyHeight")))), display: true) }
    }
}

final class HistoryModel: ObservableObject {
    enum Range: String, CaseIterable { case week = "7 gün", month = "30 gün", all = "Tümü"
        var label: String { switch self { case .week: "7 days"; case .month: "30 days"; case .all: "All" } }
    }
    enum Tab { case meetings, ledger, clouds }

    @Published var all: [HistoryMeeting] = []
    @Published var ledger: [Ledger.Entry] = []
    @Published var query = ""
    @Published var range: Range = .all
    @Published var org = "tümü"            // tümü | acme | globex | unknown
    @Published var app = "tümü"
    @Published var person = "tümü"
    @Published var selected: String? { didSet { if selected != oldValue { editingTitle = nil; summaryEN = false } } }
    @Published var tab: Tab = .meetings
    @Published var showTranscript = false
    @Published var scrollTo: Int?          // t_ms of the transcript line to jump to
    @Published var showDone = false
    @Published var showArchived = false   // the archive; a search looks there too
    @Published var clouds = Clouds.Snapshot(clouds: [:], of: [:], members: [:], orphans: 0)   // Defter Bulut
    @Published var cloudOpen: String?      // the Defter row whose cloud page is open
    @Published var cloudSel: String?       // Bulutlar tab: the cloud on the right
    @Published var cloudGroups: [CloudGroup] = []   // Bulutlar tab: project › başlık › cloud
    @Published var singlesShown: Set<String> = []    // Bulutlar tab: projects whose "Tekil kartlar" are unfolded
    @Published var cloudFolded: Set<String> = []     // Bulutlar tab: collapsed projects and başlık (ids)
    func folds(_ id: String) -> Binding<Bool> {      // expanded unless folded; a search opens everything
        Binding(get: { [unowned self] in !cloudFolded.contains(id) || !words.isEmpty },
                set: { [unowned self] in if $0 { cloudFolded.remove(id) } else { cloudFolded.insert(id) } })
    }
    @Published var ledgerKind = "tümü"     // Defter tab: tümü | karar | taahhüt | açık-soru | risk | sayı
    @Published var message: String?
    @Published var noteDraft = ""          // Attachments & notes: the note being written
    @Published var editingTitle: String?   // the detail header's rename field (nil: not editing)
    @Published var namingLine: Int?        // transcript line (t_ms) whose speaker is being named
    @Published var namingText = ""
    @Published var summaryEN = false       // summary card: the English copy
    @Published var showHiddenCards = false // cards the post-meeting tidy hid or merged
    @Published var mergeMode = false       // Defter: pick entries to merge (any number)
    @Published var mergeSel: [String] = [] // picked ids, first = the one kept
    @Published var review: LedgerReview.Doc?      // newest Defter review (any Mac)
    @Published var reviewChecked = Set<String>()  // "m:<keep>" merge proposals, "h:<id>" hide proposals
    @Published var scanning = false
    @Published var dropTarget: String?            // "m:<id>" merge / "r:<id>" reason: the drop cue
    @Published var expanded = Set<String>()       // Defter trees open
    // Defter › Ağaç (Topics): Firma › Proje › İlgili taraf › Konu › entries with edges
    @Published var tree = Topics.Tree([:])
    @Published var treeMode = false               // Defter: Liste | Ağaç
    @Published var treeFirma = Team.personal ? "acme" : Team.firma
    @Published var treeArchiveOpen = false
    @Published var treeTopic: String?             // a topic id, or Topics.unplaced
    @Published var treeNode: String?              // the entry shown in the rails
    @Published var building = false
    func hover(_ key: String, _ on: Bool) { if on { dropTarget = key } else if dropTarget == key { dropTarget = nil } }
    @Published var credits = Scribe.usage()  // footer: ElevenLabs credits (account, or this Mac's Scribe spend)

    /// Every owner decision goes through the control path (AppController.apply), as the tablet's do: the same
    /// command, stamped now, also reaches the other Mac (Peer) — it isn't asked again there.
    var run: ((Control.Command) -> Control.Result?)?
    @discardableResult
    func send(_ cmd: String, _ arg: String) -> Control.Result? { run?(Control.Command(cmd: cmd, arg: arg, from: "mac")) }
    var stamp: String { "@\(nowMs)" }
    var nowMs: Int { Int(Date().timeIntervalSince1970 * 1000) }
    func json(_ d: [String: Any]) -> String { String(decoding: (try? JSONSerialization.data(withJSONObject: d)) ?? Data(), as: UTF8.self) }

    func archive(_ e: Ledger.Entry) {
        send("ledger", "\(e.id):\(e.isArchived ? "unarchive" : "archive")\(stamp)")
        reload()
    }
    func dismiss(_ e: Ledger.Entry) {
        send("ledger", "\(e.id):\(e.status == "dismissed" ? "open" : "dismissed")\(stamp)")
        reload()
    }
    func toggleMerge(_ e: Ledger.Entry) {
        if let i = mergeSel.firstIndex(of: e.id) { mergeSel.remove(at: i) } else { mergeSel.append(e.id) }
    }
    /// Fold the picked entries under the first; one sentence for the group is written in the background.
    func mergeSelected() {
        guard mergeSel.count >= 2, let keep = mergeSel.first else { return }
        let ids = Array(mergeSel.dropFirst())
        // No rewrite: the keep stays, the others show under it with their dates.
        send("ledger-merge", json(["keep": keep, "ids": ids, "at": nowMs]))
        mergeSel = []; mergeMode = false
        reload()
        message = "\(ids.count + 1) items merged"
    }

    // MARK: Defter clean-up and drag & drop

    func scan() {
        guard !scanning else { return }
        scanning = true; message = Team.personal ? "Scanning the Ledger (company by company, ~1 min)" : "Scanning the Ledger (~1 min)"
        LedgerReview.runAsync { [weak self] in self?.scanning = false; self?.reload(); self?.message = "Scan finished" }
    }
    var pending: (maybe: [LedgerReview.Proposal], hide: [LedgerReview.Hide]) { LedgerReview.allPending() }
    func applyReview() {
        let p = pending
        let merge = p.maybe.filter { reviewChecked.contains("m:\($0.keep)") }.map { LedgerReview.Apply.Pair(keep: $0.keep, ids: $0.ids) }
        let hide = p.hide.map(\.id).filter { reviewChecked.contains("h:\($0)") }
        let r = send("ledger-review-apply", json(["merge": merge.map { ["keep": $0.keep, "ids": $0.ids] }, "hide": hide, "at": nowMs]))
        reviewChecked = []; reload(); message = r?.message ?? "updated"
    }
    func reject(_ p: LedgerReview.Proposal) {
        send("ledger-review-apply", json(["reject": [["keep": p.keep, "ids": p.ids]], "at": nowMs]))
        reload(); message = "Won't be suggested again"
    }
    func undoAuto() {
        guard let b = review?.batch, !b.isEmpty else { return }
        message = send("ledger-review-undo", b)?.message; reload()
    }
    func split(_ e: Ledger.Entry) { send("ledger-split", json(["ids": [e.id], "at": nowMs])); reload(); message = "Split" }
    func entry(_ id: String) -> Ledger.Entry? { ledger.first { $0.id == id } }
    func reasons(of e: Ledger.Entry) -> [Ledger.Entry] { ledger.filter { $0.reason_for == e.id } }
    /// A drop is allowed onto another root of the same company that isn't the dragged one's own child.
    func canDrop(_ id: String, onto t: Ledger.Entry) -> Bool {
        guard let d = entry(id), d.id != t.id, d.org == t.org else { return false }
        return Ledger.root(t.id, in: ledger) != d.id && Ledger.root(d.id, in: ledger) != t.id
    }
    func dropMerge(_ ids: [String], onto t: Ledger.Entry) -> Bool {
        let ok = ids.filter { canDrop($0, onto: t) }
        guard !ok.isEmpty else { message = Team.personal ? "Can't drop here (same item or a different company)" : "Can't drop here (same item)"; return false }
        send("ledger-merge", json(["keep": t.id, "ids": ok, "at": nowMs])); reload(); message = "Merged"
        return true
    }
    func dropReason(_ ids: [String], onto t: Ledger.Entry) -> Bool {
        let ok = ids.filter { canDrop($0, onto: t) }.filter { send("ledger-reason", json(["id": $0, "of": t.id, "at": nowMs]))?.ok == true }
        reload(); message = ok.isEmpty ? "Couldn't attach the reason" : "Reason added"
        return !ok.isEmpty
    }
    func unreason(_ e: Ledger.Entry) { send("ledger-reason", json(["id": e.id, "of": NSNull(), "at": nowMs])); reload() }
    func unmerge(_ e: Ledger.Entry) { send("ledger-unmerge", e.id + stamp); reload(); message = "Split" }

    /// "Kopyala" everywhere: plain text to the pasteboard, a short confirmation.
    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        message = "Copied"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in if self?.message == "Copied" { self?.message = nil } }
    }
    var onBuildPage: ((URL) -> Void)?
    var onResearch: ((HistoryMeeting) -> Bool)?
    var onRegenerate: ((URL, @escaping (Bool) -> Void) -> Void)?

    func reload() {
        let r = HistoryIndex.load()
        all = r.meetings.filter { !Deletion.isPending($0.id) }
        ledger = r.ledger
        credits = Scribe.usage()
        review = LedgerReview.latest()
        tree = Topics.Tree(Topics.loadAll())
        building = Topics.isRunning
        Translations.refresh()
        LedgerNotes.refresh()
        clouds = Clouds.snapshot(entries: ledger)
        cloudGroups = Self.groupClouds(clouds, all: ledger, tree: tree)
        if let c = cloudSel { cloudSel = clouds.root[c] ?? c }   // merged away since: show the cloud it went into
        Scribe.refresh { [weak self] in self?.credits = Scribe.usage() }
        if selected == nil || !all.contains(where: { $0.id == selected }) { selected = filtered.first?.id }
    }

    struct CloudHead: Identifiable { let id: String; let name: String; let clouds: [String] }
    struct CloudGroup: Identifiable { let id: String; let name: String; let firma: String?; let heads: [CloudHead]; let loose: [String]; let single: [String] }
    /// Bulutlar tab: project › başlık › cloud. Projects with the newest card first, "Projesiz" last; clouds newest
    /// activity first; clouds without a başlık after the başlık, the one-card ones folded away.
    static func groupClouds(_ s: Clouds.Snapshot, all: [Ledger.Entry], tree: Topics.Tree) -> [CloudGroup] {
        let pm = Clouds.projectMap(s, all: all, tree: tree)
        func last(_ c: String) -> String { s.members[c]?.last?.entry.at ?? "" }
        let live = s.members.keys.filter { s.root[$0] == nil && !(s.members[$0] ?? []).isEmpty }
        let groups = Dictionary(grouping: live) { pm[$0] ?? "" }.map { p, cs -> (String, CloudGroup) in
            let cs = cs.sorted { (last($0), $0) > (last($1), $1) }
            let heads = Set(cs.flatMap { s.branchOf[$0] ?? [] }).map { b in
                CloudHead(id: b, name: s.branches[b]?.title ?? "Topic", clouds: cs.filter { (s.branchOf[$0] ?? []).contains(b) })
            }.sorted { ($0.clouds.count, $1.name) > ($1.clouds.count, $0.name) }
            let rest = cs.filter { (s.branchOf[$0] ?? []).isEmpty }
            let n = tree.node(p)
            return (cs.first.map(last) ?? "", CloudGroup(id: p.isEmpty ? "-" : p, name: n?.name ?? "No project", firma: n?.firma, heads: heads,
                                                         loose: rest.filter { (s.members[$0]?.count ?? 0) > 1 },
                                                         single: rest.filter { (s.members[$0]?.count ?? 0) <= 1 }))
        }
        return groups.sorted { ($0.1.id == "-" ? 0 : 1, $0.0, $0.1.id) > ($1.1.id == "-" ? 0 : 1, $1.0, $1.1.id) }.map(\.1)
    }

    var words: [String] { HistoryIndex.words(query) }

    var filtered: [HistoryMeeting] {
        let w = words
        let since: Date? = switch range {
        case .week: Date().addingTimeInterval(-7 * 86400)
        case .month: Date().addingTimeInterval(-30 * 86400)
        case .all: nil
        }
        return all.filter { m in
            (since.map { m.start >= $0 } ?? true) && (org == "tümü" || m.org.rawValue == org)
                && (app == "tümü" || m.doc.app == app) && (person == "tümü" || m.attendees.contains(person))
                && HistoryIndex.matches(m, w)
        }
    }

    var apps: [String] { Array(Set(all.map(\.doc.app))).sorted() }
    /// Most frequent attendees first (a long tail of one-off invitees is noise).
    var people: [String] {
        let c = Dictionary(grouping: all.flatMap(\.attendees), by: { $0 }).mapValues(\.count)
        return c.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(40).map(\.key)
    }
    var current: HistoryMeeting? { all.first { $0.id == selected } }

    var filtersActive: Bool { range != .all || org != "tümü" || app != "tümü" || person != "tümü" }
    func clearFilters() { range = .all; org = "tümü"; app = "tümü"; person = "tümü" }

    /// Defter rows before the kind filter (the sidebar counts each kind from these).
    var ledgerRows: [Ledger.Entry] {
        // Typed steps, not one chain: Swift 6.3 timed out type-checking the chain.
        let w: [String] = words
        let rows: [Ledger.Entry] = ledger.filter { (e: Ledger.Entry) -> Bool in
            guard (showDone || e.status == "open") && !e.folded && (e.reason_for ?? "").isEmpty else { return false }
            guard !e.isArchived || showArchived || !w.isEmpty, org == "tümü" || e.org == org else { return false }
            let text: String = HistoryIndex.fold([e.text, e.title, e.owner ?? ""].joined(separator: " "))
            return w.allSatisfy { text.contains($0) }
        }
        return rows.sorted { $0.at > $1.at }
    }

    func entries(_ meetingID: String) -> [Ledger.Entry] {
        ledger.filter { $0.meeting_id == meetingID && !$0.folded && ($0.reason_for ?? "").isEmpty && (showDone || $0.status != "dismissed") }
    }
    /// Entries folded under `e` (hand merge or the summary's same_as).
    func folded(under e: Ledger.Entry) -> [Ledger.Entry] { ledger.filter { $0.same_as == e.id } }
    func meeting(of e: Ledger.Entry) -> HistoryMeeting? { all.first { $0.id == e.meeting_id } }
    func meetingName(_ e: Ledger.Entry) -> String { meeting(of: e)?.title ?? e.title }
    /// The meeting's day ("Dün", "2 Aralık Salı"); the entry's own time when the meeting is gone.
    func when(_ e: Ledger.Entry) -> String {
        if let m = meeting(of: e) { return dayLabel(m.start) }
        return (try? Date(e.at, strategy: .iso8601)).map(dayLabel) ?? String(e.at.prefix(10))
    }
    func openMeeting(of e: Ledger.Entry) { if let m = meeting(of: e) { open(m) } }
    /// Any entry: Ledger.setStatus writes only this Mac's file (the other Mac's entry as an updated copy).
    func canEdit(_ e: Ledger.Entry) -> Bool { true }

    func rename(_ m: HistoryMeeting, to t: String) {
        editingTitle = nil
        guard t.trimmingCharacters(in: .whitespaces) != m.title else { return }
        Titles.set(m.id, t)
        reload()
    }

    /// "Bu kim?": the same control command the tablet sends; the meeting is rebuilt with the name.
    func nameSpeaker(_ m: HistoryMeeting, _ label: String, _ name: String) {
        namingLine = nil
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, n != label,
              let arg = try? JSONSerialization.data(withJSONObject: ["id": m.id, "names": [label: n]]),
              let cmd = try? JSONEncoder().encode(Control.Command(cmd: "speaker-name", arg: String(decoding: arg, as: UTF8.self), from: "mac")) else { return }
        try? FileManager.default.createDirectory(at: Control.inbox, withIntermediateDirectories: true)
        try? cmd.write(to: Control.inbox.appendingPathComponent("\(Int(Date().timeIntervalSince1970 * 1000))-speaker.json"), options: .atomic)
        message = "\(label) → \(n): rebuilding the transcript and summary (a few minutes)"
    }

    func setDone(_ e: Ledger.Entry, _ done: Bool) {
        guard canEdit(e) else { return }
        send("ledger", "\(e.id):\(done ? "done" : "open")\(stamp)")
        reload()
    }

    func open(_ m: HistoryMeeting, line: Int? = nil) {
        tab = .meetings; selected = m.id
        if let line { showTranscript = true; scrollTo = line }
    }

    // MARK: buttons

    var exportDir: URL { MeetingExport.dir }
    func transcriptURL(_ m: HistoryMeeting) -> URL { exportDir.appendingPathComponent("\(m.id).md") }
    /// The raw recording (audio + meeting.json) exists only on the Mac that recorded it.
    func localDir(_ m: HistoryMeeting) -> URL? {
        let d = MeetingStore.root.appendingPathComponent(m.id)
        return FileManager.default.fileExists(atPath: d.appendingPathComponent("meeting.json").path) ? d : nil
    }
    func openTranscript(_ m: HistoryMeeting) {
        let u = transcriptURL(m)
        if FileManager.default.fileExists(atPath: u.path) { NSWorkspace.shared.open(u) } else { message = "Transcript file missing: \(u.lastPathComponent)" }
    }
    /// Share: the summary, with or without the transcript (as spoken; no screen images, no cards, no vault links).
    /// Team edition: in the language of the meeting. nil = no transcript file.
    func shareText(_ m: HistoryMeeting, transcript: Bool) -> String? {
        let summary = (Team.personal ? m.doc.summary_en : nil) ?? m.doc.summary ?? ""
        let fmt = DateFormatter(); fmt.dateFormat = "yyyy-MM-dd HH:mm"
        var text = "# \(m.title)\n\n\(fmt.string(from: m.start)) · \(m.doc.app)" + (m.attendees.isEmpty ? "" : " · " + m.attendees.joined(separator: ", ")) + "\n\n"
        text += "## Summary\n\n\(summary.isEmpty ? "_No summary yet._" : summary)\n"
        guard transcript else { return text }
        guard let said = (try? String(contentsOf: transcriptURL(m), encoding: .utf8)).flatMap(Self.spoken) else {
            message = "Transcript file missing: \(transcriptURL(m).lastPathComponent)"; return nil
        }
        return text + "\n## Transcript\n\n\(said)\n"
    }
    /// The note's `## Transcript` section without screen lines or images: the words said, with time and speaker.
    static func spoken(_ note: String) -> String? {
        guard let a = note.range(of: "\n## Transcript\n") else { return nil }
        let rest = note[a.upperBound...]
        let body = rest.range(of: "\n## ").map { rest[..<$0.lowerBound] } ?? rest
        let t = body.split(separator: "\n").filter { !$0.contains("](") && !$0.contains("🖥") }.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
    func shareName(_ m: HistoryMeeting) -> String {
        let fmt = DateFormatter(); fmt.dateFormat = "yyyy-MM-dd"
        return "\(String(m.title.map { "/:\\?%*|\"<>".contains($0) ? "-" : $0 }).prefix(80)) \(fmt.string(from: m.start)).md"
    }
    /// The summary alone goes as text (a mail/message body); with the transcript as a .md file. System share menu at the pointer.
    func share(_ m: HistoryMeeting, transcript: Bool) {
        guard let text = shareText(m, transcript: transcript) else { return }
        var item: Any = text
        if transcript {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("meetingteam-share", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(shareName(m))
            guard (try? text.write(to: url, atomically: true, encoding: .utf8)) != nil else { message = "Could not write the share file"; return }
            item = url
        }
        guard let w = NSApp.keyWindow, let v = w.contentView else { return }
        let at = v.convert(w.mouseLocationOutsideOfEventStream, from: nil)
        NSSharingServicePicker(items: [item]).show(relativeTo: NSRect(origin: at, size: CGSize(width: 1, height: 1)), of: v, preferredEdge: .minY)
    }
    /// "Save to Files" (the macOS share menu has none): a save panel, the same .md.
    func save(_ m: HistoryMeeting, transcript: Bool) {
        guard let text = shareText(m, transcript: transcript) else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = shareName(m); panel.allowedContentTypes = [.plainText]; panel.allowsOtherFileTypes = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        message = (try? text.write(to: url, atomically: true, encoding: .utf8)) != nil ? "Saved: \(url.lastPathComponent)" : "Could not save"
    }
    func addNote(_ m: HistoryMeeting) {
        let r = MeetingAttach.note(m.id, text: noteDraft)
        if let e = r.error { message = "Could not add the note: \(e)" } else { noteDraft = ""; reload() }
    }
    func deleteNote(_ m: HistoryMeeting, _ id: String) {
        if let e = MeetingAttach.note(m.id, text: "", noteID: id).error { message = "Could not delete the note: \(e)" } else { reload() }
    }
    func attachmentURL(_ m: HistoryMeeting, _ name: String) -> URL {
        exportDir.appendingPathComponent("\(m.id)/\(MeetingAttach.folder)/\(name)")
    }
    func removeAttachment(_ m: HistoryMeeting, _ name: String) {
        let a = NSAlert(); a.messageText = "Remove “\(name)” from the meeting?"
        a.informativeText = "The file stays in the trash folder for 30 days."
        a.addButton(withTitle: "Remove").hasDestructiveAction = true; a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        if let e = MeetingAttach.remove(m.id, name: name) { message = "Could not remove: \(e)" } else { reload() }
    }
    /// One or more files into the meeting's note (MeetingAttach): <export>/<id>/attachments/, "## Attachments" in the note.
    func attach(_ m: HistoryMeeting) {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true; p.canChooseDirectories = false; p.canChooseFiles = true
        p.prompt = "Add"; p.message = "Files to add to this meeting (several allowed, up to 25 MB each)"
        guard p.runModal() == .OK, !p.urls.isEmpty else { return }
        if let why = MeetingAttach.add(p.urls, to: m.id) { message = "Could not add: \(why)" }
        else { message = "\(p.urls.count) file\(p.urls.count == 1 ? "" : "s") added"; reload() }
    }
    func reveal(_ m: HistoryMeeting) {
        let u = transcriptURL(m)
        NSWorkspace.shared.activateFileViewerSelecting([FileManager.default.fileExists(atPath: u.path) ? u : exportDir.appendingPathComponent("\(m.id).json")])
    }
    func buildPage(_ m: HistoryMeeting) {
        guard let d = localDir(m) else { message = "The recording isn't on this Mac (\(m.doc.recorded_on ?? "?"))"; return }
        onBuildPage?(d); message = Team.personal ? "Building the page (Remote Control session)" : "Building the page with Claude — it opens when ready (a few minutes)"
    }
    /// The recording dir this Mac can re-run the final pass on (as the `rebuild` command): local and finished.
    func regenerableDir(_ m: HistoryMeeting) -> URL? {
        localDir(m).flatMap { FileManager.default.fileExists(atPath: $0.appendingPathComponent("transcript.md").path) ? $0 : nil }
    }
    func regenerate(_ m: HistoryMeeting) {
        guard let d = regenerableDir(m) else { message = "Can't regenerate: the finished recording isn't on this Mac"; return }
        message = "Regenerating the transcript and summary…"
        onRegenerate?(d) { [weak self] ok in
            self?.reload()
            guard FileManager.default.fileExists(atPath: d.path) else { return }   // deleted meanwhile
            self?.message = ok ? "Summary regenerated" : "Couldn't regenerate the summary (see the log)"
        }
    }
    func research(_ m: HistoryMeeting) {
        message = onResearch?(m) == true ? (Team.personal ? "Research session opened (in the Claude app)" : "Researching with Claude — the notes open when ready") : "Couldn't start research"
    }
    func image(_ i: MeetingExport.Item) -> URL? { i.image.map { exportDir.appendingPathComponent($0) } }

    /// "Sil": after a confirmation, to the Trash — the vault's
    /// <id>.json/.md and its images, and the recording on this Mac. Its Ledger entries go too.
    func delete(_ m: HistoryMeeting) {
        let local = localDir(m)
        let a = NSAlert()
        a.messageText = "Delete “\(m.title)”?"
        let n = entries(m.id).count
        a.informativeText = "Transcript, summary, cards" + (local != nil ? ", audio recording" : "") + (n > 0 ? " and \(n) Ledger items" : "")
            + " will be deleted; they stay in meetingd's trash folder for 30 days."
            + (local == nil && m.doc.recorded_on != nil ? " The audio recording is on the other Mac (\(m.doc.recorded_on ?? "")) and stays there." : "")
        a.addButton(withTitle: "Delete").hasDestructiveAction = true
        a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        Deletion.request(m.id, vault: true) { [weak self] error in
            self?.reload()
            self?.message = error.map { "Couldn't delete: \($0)" } ?? "Deleted (30 days in the trash folder)"
        }
        selected = nil
        reload()
        message = "Deleting…"
    }
}

// MARK: views

private struct HistoryView: View {
    @ObservedObject var model: HistoryModel

    var body: some View {
        HSplitView {
            Sidebar(model: model)
                .frame(minWidth: 320, idealWidth: 340, maxWidth: 460, maxHeight: .infinity)
                .background(Vibrancy().ignoresSafeArea())
            Group {
                if model.tab == .ledger { if model.treeMode { TreePane(model: model) } else { LedgerPane(model: model) } }
                else if model.tab == .clouds {
                    if let c = model.cloudSel, model.clouds.members[c] != nil {
                        CloudPage(model: model, id: c, from: "", wide: true).id(c)
                    } else {
                        ContentUnavailableView("Select a cloud", systemImage: "cloud", description: Text("Pick a cloud from the list on the left."))
                    }
                }
                else if let m = model.current { MeetingDetail(model: model, m: m) }
                else {
                    ContentUnavailableView(model.all.isEmpty ? "No recorded meetings yet" : "Select a meeting",
                                           systemImage: "waveform.badge.mic",
                                           description: Text(model.all.isEmpty ? "Recorded meetings are listed here." : "Pick a meeting from the list on the left."))
                }
            }
            .frame(minWidth: 520, maxWidth: .infinity, maxHeight: .infinity)
            .layoutPriority(1)
            .background(Color(nsColor: .textBackgroundColor))
            .overlay(alignment: .bottom) {
                if model.mergeMode {
                    HStack(spacing: 12) {
                        Image(systemName: "square.stack").foregroundStyle(.tint)
                        Text(model.mergeSel.count < 2 ? "Pick the items to merge (the first one picked stays)" : "\(model.mergeSel.count) items selected").font(.callout)
                        Button("Merge") { model.mergeSelected() }.disabled(model.mergeSel.count < 2).keyboardShortcut(.defaultAction)
                        Button("Cancel") { model.mergeMode = false; model.mergeSel = [] }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .background(.regularMaterial, in: Capsule()).overlay(Capsule().strokeBorder(Color.primary.opacity(0.1)))
                    .shadow(color: .black.opacity(0.18), radius: 12, y: 4).padding(.bottom, 18)
                } else if let msg = model.message { StatusPill(text: msg) { model.message = nil } }
            }
        }
        .ignoresSafeArea(.all, edges: .top)
    }
}

/// The status message: a floating pill over the detail pane.
private struct StatusPill: View {
    let text: String
    let dismiss: () -> Void
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "info.circle.fill").foregroundStyle(.tint)
            Text(text).font(.callout).lineLimit(2)
            Button("OK", action: dismiss).buttonStyle(.borderless).font(.callout.weight(.medium))
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.1)))
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
        .padding(.bottom, 18).padding(.horizontal, 20)
    }
}

private struct Vibrancy: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView(); v.material = .sidebar; v.blendingMode = .behindWindow; v.state = .followsWindowActiveState; return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

// MARK: formats, colours

private let dayFormat: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "en_US"); f.dateFormat = "EEEE, MMMM d, yyyy"; return f }()
private let dayShort: DateFormatter = { let f = DateFormatter(); f.locale = Locale(identifier: "en_US"); f.dateFormat = "EEEE, MMMM d"; return f }()
private let hm: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm"; return f }()

private func dayLabel(_ d: Date) -> String {
    let c = Calendar.current
    if c.isDateInToday(d) { return "Today" }
    if c.isDateInYesterday(d) { return "Yesterday" }
    return (c.isDate(d, equalTo: Date(), toGranularity: .year) ? dayShort : dayFormat).string(from: d)
}

private func appStyle(_ app: String) -> (symbol: String, color: Color) {
    switch app {
    case "Teams": ("person.2.fill", .indigo)
    case "Zoom": ("video.fill", .blue)
    case "Slack": ("number", .purple)
    case "Brave": ("globe", .orange)
    case "Safari": ("safari.fill", .cyan)
    case "Chrome": ("globe", .green)
    case "In person": ("person.wave.2.fill", .teal)
    default: ("waveform", .gray)
    }
}

private let ledgerKinds = ["karar", "taahhüt", "açık-soru", "risk", "sayı"]
func kindStyle(_ kind: String) -> (label: String, symbol: String, color: Color) {
    switch kind {
    case "karar": ("Decision", "checkmark.seal.fill", .green)
    case "taahhüt": ("Commitment", "flag.fill", .blue)
    case "açık-soru": ("Open question", "questionmark.circle.fill", .orange)
    case "risk": ("Risk", "exclamationmark.triangle.fill", .red)
    case "sayı": ("Figure", "number.circle.fill", .purple)
    default: (kind, "circle.fill", .gray)
    }
}

private func cardStyle(_ type: String?) -> (symbol: String, color: Color) {
    switch type {
    case "yanıt": ("lightbulb.fill", .blue)
    case "risk": ("exclamationmark.triangle.fill", .red)
    case "çelişki": ("arrow.left.arrow.right", .orange)
    case "karar": ("checkmark.seal.fill", .green)
    case "hatırlatma": ("bell.fill", .teal)
    default: ("note.text", .gray)
    }
}

private func cardLabel(_ type: String?) -> String {
    switch type {
    case "yanıt": "ANSWER"
    case "çelişki": "CONTRADICTION"
    case "karar": "DECISION"
    case "hatırlatma": "REMINDER"
    case nil: "CARD"
    default: type!.uppercased()
    }
}

private func speakerColor(_ kind: String) -> Color {
    switch kind {
    case "me": .blue
    case "them": .orange
    case "room": .teal
    case "screen": .purple
    default: .pink
    }
}

// MARK: small pieces

private struct AppGlyph: View {
    let app: String
    var size: CGFloat = 30
    var body: some View {
        let s = appStyle(app)
        RoundedRectangle(cornerRadius: size * 0.26, style: .continuous).fill(s.color.gradient)
            .frame(width: size, height: size)
            .overlay(Image(systemName: s.symbol).font(.system(size: size * 0.44, weight: .semibold)).foregroundStyle(.white))
            .help(app)
    }
}

/// A small coloured capsule; turns white on a selected (accent-coloured) list row.
struct Tag: View {
    let text: String
    var symbol: String? = nil
    var color: Color = .secondary
    var filled = true
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        let onAccent = prominence == .increased
        HStack(spacing: 3) {
            if let symbol { Image(systemName: symbol).font(.system(size: 9, weight: .semibold)) }
            if !text.isEmpty { Text(text) }
        }
        .font(.caption2.weight(.semibold)).lineLimit(1).fixedSize()
        .foregroundStyle(onAccent ? Color.white : color)
        .padding(.horizontal, filled ? 6 : 0).padding(.vertical, filled ? 2 : 0)
        .background((onAccent ? Color.white : color).opacity(filled ? (onAccent ? 0.22 : 0.15) : 0), in: Capsule())
    }
}

private struct OrgBadge: View {
    let org: Org
    var body: some View {
        if org != .unknown { Tag(text: org == .acme ? "Acme" : "Globex", color: org == .acme ? .green : .blue) }
    }
}

/// Wrapping row (attendee chips, meta labels).
private struct Flow: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(proposal.width ?? .infinity, subviews).size
    }
    func placeSubviews(in b: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (i, p) in arrange(b.width, subviews).points.enumerated() {
            subviews[i].place(at: CGPoint(x: b.minX + p.x, y: b.minY + p.y), proposal: .unspecified)
        }
    }
    private func arrange(_ width: CGFloat, _ subviews: Subviews) -> (size: CGSize, points: [CGPoint]) {
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, maxX: CGFloat = 0
        var points: [CGPoint] = []
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0, x + s.width > width { x = 0; y += line + lineSpacing; line = 0 }
            points.append(CGPoint(x: x, y: y))
            x += s.width + spacing; line = max(line, s.height); maxX = max(maxX, x - spacing)
        }
        return (CGSize(width: maxX, height: y + line), points)
    }
}

/// A section of the detail document: a subtle rounded card with an icon + title header.
private struct SectionCard<C: View>: View {
    let title: String
    let symbol: String
    var tint: Color = .secondary
    var note: String? = nil
    var copy: (() -> Void)? = nil
    @ViewBuilder let content: () -> C

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 7) {
                Image(systemName: symbol).font(.system(size: 12, weight: .semibold)).foregroundStyle(tint).frame(width: 16)
                Text(title).font(.system(size: 13, weight: .semibold))
                Spacer()
                if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
                if let copy { CopyButton(action: copy) }
            }
            content()
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.07)))
    }
}

/// A filter as a compact pill menu: shows its name, or the chosen value in the accent colour.
private struct FilterChip: View {
    let title: String
    @Binding var selection: String
    let options: [(value: String, label: String)]

    var body: some View {
        let active = selection != options.first?.value
        Menu {
            Picker(title, selection: $selection) { ForEach(options, id: \.value) { Text($0.label).tag($0.value) } }.pickerStyle(.inline)
        } label: {
            HStack(spacing: 4) {
                Text(active ? (options.first { $0.value == selection }?.label ?? selection) : title).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 7, weight: .bold)).opacity(0.6)
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(active ? Color.accentColor : Color.primary.opacity(0.75))
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(active ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.07), in: Capsule())
            .contentShape(Capsule())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
    }
}

// MARK: sidebar

private struct Sidebar: View {
    @ObservedObject var model: HistoryModel

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                Picker("", selection: $model.tab) {
                    Text("Meetings").tag(HistoryModel.Tab.meetings)
                    Text("Ledger").tag(HistoryModel.Tab.ledger)
                    Text("Clouds").tag(HistoryModel.Tab.clouds)
                }.pickerStyle(.segmented).labelsHidden()
                search
                filters
            }
            .padding(.horizontal, 12).padding(.top, 22).padding(.bottom, 10)   // clear of the traffic lights
            Divider().opacity(0.6)
            switch model.tab {
            case .meetings: MeetingList(model: model)
            case .ledger: LedgerKinds(model: model)
            case .clouds: CloudList(model: model)
            }
            Divider().opacity(0.6)
            footer.padding(.horizontal, 14).padding(.vertical, 8)
        }
    }

    private var search: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(model.tab == .meetings ? "Title, summary, transcript, card, slide…" : model.tab == .clouds ? "Cloud name…" : "Item, meeting, person…", text: $model.query)
                .textFieldStyle(.plain)
            if !model.query.isEmpty {
                Button { model.query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain).help("Clear search")
            }
        }
        .font(.system(size: 13))
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.06)))
    }

    private var orgChip: some View {
        FilterChip(title: "Company", selection: $model.org,
                   options: [("tümü", "All"), ("acme", "Acme"), ("globex", "Globex"), ("unknown", "Other")])
    }

    private var filters: some View {
        Flow {
            if model.tab == .meetings {
                FilterChip(title: "Date",
                           selection: Binding(get: { model.range.rawValue }, set: { model.range = HistoryModel.Range(rawValue: $0) ?? .all }),
                           options: [HistoryModel.Range.all, .week, .month].map { ($0.rawValue, $0 == .all ? "All" : "Last " + $0.label) })
                if Team.personal { orgChip }   // team: no company split
                FilterChip(title: "App", selection: $model.app,
                           options: [("tümü", "All")] + model.apps.map { ($0, $0) })
                FilterChip(title: "Person", selection: $model.person,
                           options: [("tümü", "All")] + model.people.map { ($0, $0) })
            } else {
                if Team.personal { orgChip }
                if model.tab == .clouds {
                    let all = model.cloudGroups.flatMap { [$0.id] + $0.heads.map(\.id) }
                    let folded = !model.cloudFolded.isEmpty
                    Button { model.cloudFolded = folded ? [] : Set(all) } label: {
                        // Same capsule as FilterChip: the Flow row aligns tops, a bare link sat higher.
                        HStack(spacing: 4) {
                            Image(systemName: folded ? "chevron.down" : "chevron.up").font(.system(size: 7, weight: .bold)).opacity(0.6)
                            Text(folded ? "Expand all" : "Collapse all").lineLimit(1)
                        }
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(Color.primary.opacity(0.75))
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Color.primary.opacity(0.07), in: Capsule()).contentShape(Capsule())
                    }.buttonStyle(.plain).fixedSize()
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var footer: some View {
        HStack {
            if model.tab == .meetings {
                let n = model.filtered.count
                Text(n == model.all.count ? "\(n) meetings" : "\(n) / \(model.all.count) meetings")
                Spacer()
                if model.filtersActive { Button("Clear filters") { model.clearFilters() }.buttonStyle(.link) }
            } else if model.tab == .clouds {
                Text("\(model.cloudGroups.reduce(0) { $0 + Set($1.heads.flatMap(\.clouds) + $1.loose + $1.single).count }) clouds · \(model.clouds.merges.count) merge suggestions")
                Spacer()
            } else {
                Text("\(model.ledger.filter { $0.status == "open" && !$0.folded }.count) open items")
                Spacer()
            }
            let u = model.credits
            HStack(spacing: 6) {
                ProgressView(value: u.limit > 0 ? min(1, Double(u.used) / Double(u.limit)) : 0).frame(width: 56)
                Text(AppController.scribeText(u)).monospacedDigit()
            }.help(u.account ? "ElevenLabs account usage this period (incl. TTS)" : "This Mac's Scribe spend and limit this month")
        }.font(.caption).foregroundStyle(.secondary)
    }
}

private struct MeetingList: View {
    @ObservedObject var model: HistoryModel

    var body: some View {
        let items = model.filtered
        let days = Dictionary(grouping: items) { Calendar.current.startOfDay(for: $0.start) }.keys.sorted(by: >)
        List(selection: $model.selected) {
            ForEach(days, id: \.self) { day in
                Section(dayLabel(day)) {
                    ForEach(items.filter { Calendar.current.isDate($0.start, inSameDayAs: day) }) { m in
                        Row(m: m).tag(m.id)
                    }
                }
            }
        }
        .listStyle(.sidebar).scrollContentBackground(.hidden)
        .overlay {
            if items.isEmpty {
                if model.all.isEmpty { ContentUnavailableView("No meetings yet", systemImage: "waveform") }
                else { ContentUnavailableView("No matching meetings", systemImage: "magnifyingglass", description: Text("Change the search or the filters.")) }
            }
        }
    }

    private struct Row: View {
        let m: HistoryMeeting
        var body: some View {
            HStack(alignment: .top, spacing: 10) {
                AppGlyph(app: m.doc.app).padding(.top, 1)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(m.title).font(.system(size: 13, weight: .semibold)).lineLimit(2)
                        Spacer(minLength: 4)
                        Text(hm.string(from: m.start)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 7) {
                        Text(m.doc.app + (m.minutes.map { " · \($0) min" } ?? "")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Spacer(minLength: 2)
                        if m.slides > 0 { Tag(text: "\(m.slides)", symbol: "rectangle.on.rectangle", filled: false).help("\(m.slides) slides") }
                        if m.openItems > 0 { Tag(text: "\(m.openItems)", symbol: "circle.dashed", color: .orange, filled: false).help("\(m.openItems) open items") }
                        if let on = m.doc.recorded_on, on != Machine.short {
                            Tag(text: on, symbol: "laptopcomputer", filled: false).help("Recorded on the other Mac (\(on))")
                        }
                        OrgBadge(org: m.org)
                    }
                }
            }.padding(.vertical, 4)
        }
    }
}

/// Defter tab: the sidebar filters by kind.
private struct LedgerKinds: View {
    @ObservedObject var model: HistoryModel

    var body: some View {
        let rows = model.ledgerRows
        ScrollView {
            VStack(spacing: 2) {
                row("tümü", "All", "tray.full.fill", .secondary, rows.count)
                ForEach(ledgerKinds, id: \.self) { k in
                    let s = kindStyle(k)
                    row(k, s.label, s.symbol, s.color, rows.filter { $0.kind == k }.count)
                }
            }.padding(10)
        }
    }

    private func row(_ kind: String, _ label: String, _ symbol: String, _ color: Color, _ count: Int) -> some View {
        Button { model.ledgerKind = kind } label: {
            HStack(spacing: 9) {
                Image(systemName: symbol).foregroundStyle(color).frame(width: 18)
                Text(label)
                Spacer()
                Text("\(count)").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
            .font(.system(size: 13)).padding(.horizontal, 10).padding(.vertical, 7)
            .background(model.ledgerKind == kind ? Color.primary.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

/// Bulutlar tab: clouds with a pending merge first, then project › başlık › cloud; one-card clouds folded per project.
private struct CloudList: View {
    @ObservedObject var model: HistoryModel

    var body: some View {
        let snap = model.clouds, w = model.words
        let hit: (String) -> Bool = { c in
            let t = HistoryIndex.fold(snap.clouds[c]?.title ?? "")
            return w.allSatisfy { t.contains($0) }
        }
        let groups = model.cloudGroups.filter { model.org == "tümü" || ($0.firma ?? "unknown") == model.org }
        let pending = Set(snap.merges.compactMap(\.into)).filter(hit).sorted { (snap.clouds[$0]?.title ?? "", $0) < (snap.clouds[$1]?.title ?? "", $1) }
        List(selection: Binding(get: { model.cloudSel }, set: { if $0.map({ snap.members[$0] != nil }) ?? false { model.cloudSel = $0 } })) {   // a başlık row is not a cloud
            if !pending.isEmpty {
                Section("Awaiting merge") { ForEach(pending, id: \.self) { row($0) } }
            }
            ForEach(groups) { g in
                let loose = g.loose.filter(hit), single = g.single.filter(hit)
                if g.heads.contains(where: { $0.clouds.contains(where: hit) }) || !loose.isEmpty || !single.isEmpty {
                    Section(isExpanded: model.folds(g.id)) {
                        ForEach(g.heads) { h in
                            let cs = h.clouds.filter(hit)
                            if !cs.isEmpty {
                                DisclosureGroup(isExpanded: model.folds(h.id)) {
                                    ForEach(cs, id: \.self) { row($0) }
                                } label: {
                                    Text("\(h.name) (\(cs.count))").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                }
                            }
                        }
                        ForEach(loose, id: \.self) { row($0) }
                        if !single.isEmpty {
                            DisclosureGroup("Single cards (\(single.count))", isExpanded: Binding(
                                get: { model.singlesShown.contains(g.id) || !w.isEmpty },
                                set: { if $0 { model.singlesShown.insert(g.id) } else { model.singlesShown.remove(g.id) } })) {
                                ForEach(single, id: \.self) { row($0) }
                            }.foregroundStyle(.secondary)
                        }
                    } header: { Text(g.name) }
                }
            }
        }
        .listStyle(.sidebar).scrollContentBackground(.hidden)
        .overlay {
            if model.cloudGroups.isEmpty {
                ContentUnavailableView {
                    Label("No clouds yet", systemImage: "cloud")
                } description: {
                    if !Team.personal { Text("Clouds follow one topic across meetings. They are built from Ledger items placed in the Tree.") }
                } actions: {
                    if !Team.personal {   // team has no tablet command for it
                        Button(Clouds.isRunning ? "Building…" : "Build clouds with Claude") {
                            model.message = "Building clouds (Claude, in the background)"
                            Clouds.buildAsync { [weak model] in model?.reload(); model?.message = "Clouds updated" }
                        }.disabled(Clouds.isRunning)
                    }
                }
            }
        }
    }

    private func row(_ c: String) -> some View {
        let s = model.clouds, st = Clouds.state(s.members[c] ?? []), name = s.clouds[c]?.title ?? "Cloud", open = s.openEngels(c).count
        return HStack(spacing: 6) {
            LangText(text: name, enFont: .system(size: 13)) { Text(name).font(.system(size: 13)) }.lineLimit(2)
            Spacer(minLength: 4)
            if !st.conflict.isEmpty || !s.links(of: c).isEmpty {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).help("Conflict")
            }
            if open > 0 { Tag(text: "\(open)", symbol: "exclamationmark.circle", color: .orange, filled: false).help("\(open) open blockers") }
            Text("\(st.items.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary).help("\(st.items.count) cards")
        }.tag(c)
    }
}

// MARK: meeting detail

private struct MeetingDetail: View {
    @ObservedObject var model: HistoryModel
    let m: HistoryMeeting

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.frame(maxWidth: 980, alignment: .leading)
                .padding(.horizontal, 26).padding(.top, 20).padding(.bottom, 14)
            Divider()
            if model.showTranscript { TranscriptView(model: model, m: m) } else { details }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                AppGlyph(app: m.doc.app, size: 42)
                VStack(alignment: .leading, spacing: 5) {
                    if let draft = model.editingTitle {
                        HStack(spacing: 6) {
                            TextField("Meeting name", text: Binding(get: { draft }, set: { model.editingTitle = $0 }))
                                .textFieldStyle(.roundedBorder).font(.system(size: 18, weight: .semibold))
                                .onSubmit { model.rename(m, to: model.editingTitle ?? "") }
                                .onExitCommand { model.editingTitle = nil }
                            Button("Save") { model.rename(m, to: model.editingTitle ?? "") }.keyboardShortcut(.defaultAction)
                            Button("Cancel") { model.editingTitle = nil }
                        }
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(m.title).font(.system(size: 22, weight: .bold)).lineLimit(2).textSelection(.enabled)
                            Button { model.editingTitle = m.title } label: {
                                Image(systemName: "pencil").font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
                            }.buttonStyle(.plain).help("Rename the meeting")
                        }
                    }
                    Flow(spacing: 14, lineSpacing: 4) {
                        Label(dayFormat.string(from: m.start), systemImage: "calendar")
                        Label(hm.string(from: m.start) + (m.end.map { "–" + hm.string(from: $0) } ?? "") + (m.minutes.map { " · \($0) min" } ?? ""), systemImage: "clock")
                        Label(m.doc.app, systemImage: appStyle(m.doc.app).symbol)
                        if let on = m.doc.recorded_on { Label(on == Machine.short ? "This Mac (\(on))" : "Other Mac (\(on))", systemImage: "laptopcomputer") }
                        if let r = MeetingRef.ref(m.id) {
                            Button {
                                let full = NSEvent.modifierFlags.contains(.option)
                                model.copy(full ? m.id : r); model.message = "Copied: \(full ? m.id : r)"
                            } label: { Label(r, systemImage: "doc.on.doc").monospacedDigit() }
                            .buttonStyle(.plain)
                            .help("Meeting ID: copy (hold ⌥ for the full id: \(m.id)). In a Claude session: meetingd --meeting \(r)")
                        }
                    }.font(.callout).foregroundStyle(.secondary).labelStyle(MetaLabel())
                }
                Spacer(minLength: 8)
                OrgBadge(org: m.org).padding(.top, 6)
            }
            if !m.attendees.isEmpty {
                Flow { ForEach(m.attendees, id: \.self) { PersonChip(name: $0) } }
            }
            HStack(spacing: 10) {
                Picker("", selection: $model.showTranscript) { Text("Summary").tag(false); Text("Transcript").tag(true) }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 190)
                Spacer(minLength: 0)
                ViewThatFits(in: .horizontal) { actions(compact: false); actions(compact: true) }
            }.padding(.top, 2)
        }
    }

    /// Full labels when they fit; in a narrow window the secondary actions shrink to icons (never truncated text).
    /// Files (one group), the page, then the main action; delete set apart, red, icon only.
    private func actions(compact: Bool) -> some View {
        let local = model.localDir(m) != nil
        let copied = model.message == "Copied"
        return HStack(spacing: 10) {
            ControlGroup {
                action("Transcript", "doc.text", compact) { model.openTranscript(m) }.help("Open the transcript")
                action("Add file", "paperclip", compact) { model.attach(m) }.help("Add files to the meeting (several allowed)")
                action("Show in vault", "folder", compact) { model.reveal(m) }.help("Show in vault")
                action(copied ? "Copied" : "Copy path", copied ? "checkmark" : "doc.on.clipboard", compact) {
                    let md = model.transcriptURL(m)
                    model.copy((FileManager.default.fileExists(atPath: md.path) ? md : model.exportDir.appendingPathComponent("\(m.id).json")).path)
                }.help("Copy the vault file's path")
            }
            .controlGroupStyle(.navigation).fixedSize()
            Menu {
                Button("Summary") { model.share(m, transcript: false) }
                Button("Summary + transcript (file)") { model.share(m, transcript: true) }
                Divider()
                Button("Save to file… (summary + transcript)") { model.save(m, transcript: true) }
            } label: { compact ? AnyView(Image(systemName: "square.and.arrow.up")) : AnyView(Label("Share", systemImage: "square.and.arrow.up")) }
                .menuIndicator(.hidden).fixedSize().help("Share the summary, or the summary + transcript, with someone")
            action("Build page", "doc.richtext", compact) { model.buildPage(m) }
                .buttonStyle(.bordered)
                .disabled(!local).help(local ? "Build the meeting page" : "Build page: the recording is on the other Mac")
            let regen = model.regenerableDir(m) != nil
            action("Regenerate summary", "arrow.clockwise", compact) { model.regenerate(m) }
                .buttonStyle(.bordered).disabled(!regen)
                .help(regen ? "Run the transcript and summary again for this meeting" : "Regenerate summary: needs the finished recording on this Mac")
            Button { model.research(m) } label: { Label("Research with Claude", systemImage: "sparkle.magnifyingglass") }
                .buttonStyle(.borderedProminent)
            Divider().frame(height: 18)
            Button(role: .destructive) { model.delete(m) } label: { Image(systemName: "trash") }
                .buttonStyle(.bordered).tint(.red).help("Delete the meeting (kept 30 days in the trash folder)")
        }
        .controlSize(.regular)
        .fixedSize()
    }

    @ViewBuilder private func action(_ title: String, _ symbol: String, _ compact: Bool, _ run: @escaping () -> Void) -> some View {
        if compact { Button(action: run) { Image(systemName: symbol) } }
        else { Button(action: run) { Label(title, systemImage: symbol) } }
    }

    private var details: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                let hits = HistoryIndex.hits(m.doc, model.words)
                if !hits.isEmpty {
                    SectionCard(title: "Where the search matched", symbol: "text.magnifyingglass", tint: .yellow, note: "\(hits.count) matches") {
                        VStack(spacing: 0) {
                            ForEach(Array(hits.prefix(40).enumerated()), id: \.offset) { n, i in
                                if n > 0 { Divider().opacity(0.5) }
                                Button { model.open(m, line: i.t_ms) } label: {
                                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                                        Text(i.time).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                        Tag(text: speaker(i, m), color: speakerColor(i.kind)).frame(width: 76, alignment: .leading)
                                        Text(highlight(hitText(i), model.words)).font(.callout).lineLimit(3)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                                    }.padding(.vertical, 7).contentShape(Rectangle())
                                }.buttonStyle(.plain).help("Go to this line in the transcript")
                            }
                        }.padding(.vertical, -4)
                    }
                }
                if let tr = m.doc.summary, !tr.isEmpty {
                    let en = m.doc.summary_en
                    let s = model.summaryEN ? (en ?? tr) : tr
                    SectionCard(title: "Summary", symbol: "text.alignleft", tint: .accentColor, copy: { model.copy(s) }) {
                        if en != nil {
                            Picker("", selection: $model.summaryEN) { Text("Turkish").tag(false); Text("English").tag(true) }
                                .pickerStyle(.segmented).labelsHidden().fixedSize()
                        }
                        MarkdownText(text: s, words: model.words)
                    }
                } else {
                    // No summary yet: say why (an empty page looks like a failure).
                    let hasMD = FileManager.default.fileExists(atPath: model.transcriptURL(m).path)
                    let recent = m.end.map { Date().timeIntervalSince($0) < 3 * 3600 } ?? true
                    SectionCard(title: "Summary", symbol: hasMD || !recent ? "exclamationmark.triangle" : "hourglass", tint: .orange) {
                        Text(m.doc.status == "live" ? "The meeting is in progress — the summary is written when it ends."
                             : !hasMD && recent ? "Preparing the summary… When the meeting ends the audio is re-transcribed from the start and the summary is written; a long meeting takes 5–10 minutes. It appears here when ready."
                             : "The summary could not be written. meetingd will retry on its next launch.")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                let entries = model.entries(m.id)
                if !entries.isEmpty {
                    SectionCard(title: "Decisions and items", symbol: "checklist", tint: .green,
                         note: "\(entries.filter { $0.status == "open" && !$0.folded }.count) open · \(entries.filter { !$0.folded }.count) items") {
                        LedgerRows(model: model, entries: entries)
                    }
                }
                let all = m.doc.items.filter { $0.kind == "card" }
                let tucked = all.filter { $0.hidden != nil || $0.merged_into != nil }
                let cards = model.showHiddenCards ? all : all.filter { $0.hidden == nil && $0.merged_into == nil }
                if !all.isEmpty {
                    SectionCard(title: "Cards", symbol: "rectangle.stack.fill", tint: .orange,
                                note: "\(all.count - tucked.count) cards" + (tucked.isEmpty ? "" : " · \(tucked.count) hidden")) {
                        HStack {
                            if !tucked.isEmpty {
                                Toggle("Also show trivial and merged cards", isOn: $model.showHiddenCards).toggleStyle(.checkbox).font(.caption)
                            }
                            Spacer()
                            LangSwitch().controlSize(.small)
                        }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), spacing: 10, alignment: .top)], alignment: .leading, spacing: 10) {
                            ForEach(Array(cards.enumerated()), id: \.offset) { _, c in
                                CardTile(c: c, words: model.words, copy: { model.copy([c.title, c.body].compactMap { $0 }.joined(separator: "\n")) })
                            }
                        }
                    }
                }
                let files = m.doc.attachments ?? [], notes = m.doc.notes ?? []
                SectionCard(title: "Attachments & notes", symbol: "paperclip", tint: .teal,
                            note: files.isEmpty && notes.isEmpty ? nil : "\(files.count) file\(files.count == 1 ? "" : "s") · \(notes.count) note\(notes.count == 1 ? "" : "s")") {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(notes, id: \.id) { n in
                            HStack(alignment: .top) {
                                Text(n.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                Button { model.deleteNote(m, n.id) } label: { Image(systemName: "xmark.circle") }
                                    .buttonStyle(.borderless).foregroundStyle(.secondary).help("Delete the note")
                            }
                        }
                        HStack(alignment: .bottom) {
                            TextField("Add note…", text: $model.noteDraft, axis: .vertical).lineLimit(1...6).textFieldStyle(.roundedBorder)
                            Button("Add") { model.addNote(m) }.disabled(model.noteDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        ForEach(files, id: \.self) { f in
                            HStack {
                                Button { NSWorkspace.shared.open(model.attachmentURL(m, f)) } label: { Label(f, systemImage: "doc") }.buttonStyle(.link)
                                Spacer()
                                Button { model.removeAttachment(m, f) } label: { Image(systemName: "trash") }
                                    .buttonStyle(.borderless).foregroundStyle(.secondary).help("Remove from the meeting")
                            }
                        }
                        Button { model.attach(m) } label: { Label("Add file…", systemImage: "plus") }.buttonStyle(.link)
                    }
                }
                let shots = m.doc.items.filter { $0.kind == "screen" && $0.image != nil }
                if !shots.isEmpty {
                    SectionCard(title: "Slides", symbol: "rectangle.on.rectangle", tint: .purple, note: "\(m.slides) distinct · \(shots.count) frames") {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 12)], spacing: 12) {
                            ForEach(Array(shots.prefix(60).enumerated()), id: \.offset) { _, s in Thumb(url: model.image(s), time: s.time) }
                        }
                    }
                }
                if let links = m.doc.links, !links.isEmpty {
                    SectionCard(title: "Links", symbol: "link", tint: .blue, note: "\(links.count)") {
                        VStack(alignment: .leading, spacing: 8) { ForEach(links, id: \.self) { l in LinkRow(link: l, copy: { model.copy(l) }) } }
                    }
                }
            }
            .frame(maxWidth: 980, alignment: .leading)
            .padding(.horizontal, 26).padding(.vertical, 18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct MetaLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) { configuration.icon.font(.caption).foregroundStyle(.tertiary); configuration.title }
    }
}

private struct PersonChip: View {
    let name: String
    private static let palette: [Color] = [.blue, .green, .orange, .purple, .pink, .teal, .indigo, .brown]
    var body: some View {
        let color = Self.palette[name.unicodeScalars.reduce(0) { ($0 + Int($1.value)) % 997 } % Self.palette.count]
        let initials = name.split(separator: " ").prefix(2).compactMap { $0.first.map(String.init) }.joined().uppercased(with: HistoryIndex.tr)
        HStack(spacing: 6) {
            Text(initials).font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                .frame(width: 20, height: 20).background(color.gradient, in: Circle())
            Text(name).font(.callout).lineLimit(1)
        }
        .padding(.leading, 3).padding(.trailing, 10).padding(.vertical, 3)
        .background(Color.primary.opacity(0.06), in: Capsule())
    }
}

/// The summary is markdown with headings and bullets; Text renders only inline markdown, so lines are laid out here.
private struct MarkdownText: View {
    let text: String
    let words: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(text.components(separatedBy: "\n").enumerated()), id: \.offset) { _, raw in
                let indent = CGFloat(raw.prefix { $0 == " " || $0 == "\t" }.count) * 6
                let l = raw.trimmingCharacters(in: .whitespaces)
                if l.hasPrefix("#") {
                    Text(inline(String(l.drop { $0 == "#" || $0 == " " }))).font(.system(size: 14, weight: .semibold)).padding(.top, 6)
                } else if l.hasPrefix("- ") || l.hasPrefix("* ") {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Circle().fill(Color.secondary.opacity(0.6)).frame(width: 4, height: 4).alignmentGuide(.firstTextBaseline) { $0[.bottom] + 3 }
                        Text(inline(String(l.dropFirst(2))))
                    }.padding(.leading, 2 + indent)
                } else if !l.isEmpty {
                    Text(inline(l))
                }
            }
        }
        .font(.system(size: 13.5)).lineSpacing(3).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func inline(_ s: String) -> AttributedString {
        highlight((try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(s), words)
    }
}

/// A small "copy" glyph: one click, no long-press.
private struct CopyButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "doc.on.doc").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                .frame(width: 20, height: 20).contentShape(Rectangle())
        }.buttonStyle(.plain).help("Copy")
    }
}

private struct CardTile: View {
    let c: MeetingExport.Item
    let words: [String]
    var copy: (() -> Void)? = nil
    var body: some View {
        let s = cardStyle(c.type)
        HStack(alignment: .top, spacing: 0) {
            s.color.frame(width: 3)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Tag(text: cardLabel(c.type), symbol: s.symbol, color: s.color)
                    if c.hidden != nil { Tag(text: "hidden", symbol: "eye.slash", color: .secondary, filled: false) }
                    if c.merged_into != nil { Tag(text: "merged", symbol: "arrow.triangle.merge", color: .secondary, filled: false) }
                    Spacer()
                    Text(c.time).font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
                    if let copy { CopyButton(action: copy) }
                }
                if let t = c.title, !t.isEmpty { LangText(text: t, enFont: .system(size: 13, weight: .semibold)) { Text(highlight(t, words)).font(.system(size: 13, weight: .semibold)) } }
                if let b = c.body, !b.isEmpty { LangText(text: b) { Text(highlight(b, words)).font(.callout).foregroundStyle(.secondary).lineSpacing(2) } }
            }
            .textSelection(.enabled)
            .padding(.horizontal, 11).padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
    }
}

private struct LinkRow: View {
    let link: String
    var copy: (() -> Void)? = nil
    var body: some View {
        HStack(spacing: 6) {
            row
            Spacer(minLength: 4)
            if let copy { CopyButton(action: copy) }
        }
    }
    @ViewBuilder private var row: some View {
        if let u = URL(string: link), let host = u.host {
            Link(destination: u) {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.up.right.square").foregroundStyle(.tint)
                    (Text(host).fontWeight(.medium).foregroundStyle(.primary) + Text(u.path).foregroundStyle(.secondary)).lineLimit(1).truncationMode(.middle)
                }.font(.callout)
            }.help(link)
        } else {
            Text(link).font(.callout).textSelection(.enabled)
        }
    }
}

private func speaker(_ i: MeetingExport.Item, _ m: HistoryMeeting) -> String {
    if let sp = i.speaker { return sp }
    return switch i.kind {
    case "me": "You"
    case "them": m.doc.them_name ?? "Other party"
    case "room": "Room"
    case "screen": "Screen"
    case "card": "Card"
    default: i.kind
    }
}

private func hitText(_ i: MeetingExport.Item) -> String {
    [i.title, i.text ?? i.body].compactMap { $0 }.joined(separator: " — ")
}

/// Query words marked in the text (case/diacritic-insensitive, on the original string).
private func highlight(_ input: AttributedString, _ words: [String]) -> AttributedString {
    guard !words.isEmpty else { return input }
    var a = input
    let s = String(a.characters)
    for w in words where !w.isEmpty {
        var from = s.startIndex
        while let r = s.range(of: w, options: [.caseInsensitive, .diacriticInsensitive], range: from..<s.endIndex, locale: HistoryIndex.tr) {
            let lo = a.characters.index(a.startIndex, offsetBy: s.distance(from: s.startIndex, to: r.lowerBound))
            let hi = a.characters.index(lo, offsetBy: s.distance(from: r.lowerBound, to: r.upperBound))
            a[lo..<hi].backgroundColor = .yellow.opacity(0.45)
            from = r.upperBound
        }
    }
    return a
}
private func highlight(_ s: String, _ words: [String]) -> AttributedString { highlight(AttributedString(s), words) }

/// Slides are full-size JPEGs; the grid shows downsampled copies (decoding 60 frames on every keystroke stalls the UI).
private let thumbCache = NSCache<NSURL, NSImage>()
private func thumbnail(_ url: URL) -> NSImage? {
    if let c = thumbCache.object(forKey: url as NSURL) { return c }
    let opts = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 720,
                kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts) else { return nil }
    let img = NSImage(cgImage: cg, size: .zero)
    thumbCache.setObject(img, forKey: url as NSURL)
    return img
}

private struct Thumb: View {
    let url: URL?
    let time: String
    var body: some View {
        Button { if let url { NSWorkspace.shared.open(url) } } label: {
            Color.primary.opacity(0.06).aspectRatio(16 / 9, contentMode: .fit)
                .overlay {
                    if let url, let img = thumbnail(url) { Image(nsImage: img).resizable().aspectRatio(contentMode: .fill) }
                    else { Image(systemName: "photo").font(.title2).foregroundStyle(.tertiary) }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
                .overlay(alignment: .bottomLeading) {
                    Text(time).font(.caption2.monospacedDigit().weight(.medium)).foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.black.opacity(0.55), in: Capsule()).padding(6)
                }
                .shadow(color: .black.opacity(0.12), radius: 3, y: 1)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help("Open full size")
    }
}

// MARK: transcript

private struct TranscriptView: View {
    @ObservedObject var model: HistoryModel
    let m: HistoryMeeting

    var body: some View {
        let lines = m.doc.items.filter { ["me", "them", "room"].contains($0.kind) }
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { n, i in
                        let color = speakerColor(i.kind)
                        let first = n == 0 || lines[n - 1].kind != i.kind || lines[n - 1].speaker != i.speaker   // a speaker's name once per run
                        HStack(alignment: .top, spacing: 12) {
                            Text(i.time).font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                                .frame(width: 56, alignment: .trailing).padding(.top, first ? 19 : 2)
                            RoundedRectangle(cornerRadius: 1.5).fill(color.opacity(0.75)).frame(width: 3)
                            VStack(alignment: .leading, spacing: 3) {
                                if first, let label = i.speaker {
                                    // A voice label: click to name it ("Bu kim?"), learned for later meetings.
                                    Button { model.namingText = label.hasPrefix("Speaker") ? "" : label; model.namingLine = i.t_ms } label: {
                                        Text(label).font(.caption.weight(.bold)).foregroundStyle(color)
                                    }.buttonStyle(.plain).help("Who is this? Give a name — the voice is recognised in later meetings")
                                    .popover(isPresented: Binding(get: { model.namingLine == i.t_ms }, set: { if !$0 { model.namingLine = nil } })) {
                                        VStack(alignment: .leading, spacing: 8) {
                                            Text("Who is \(label)?").font(.headline)
                                            TextField("Name", text: $model.namingText)
                                                .textFieldStyle(.roundedBorder).frame(width: 220)
                                                .onSubmit { model.nameSpeaker(m, label, model.namingText) }
                                            Text("All lines in this meeting change; the voice is learned for later meetings.")
                                                .font(.caption).foregroundStyle(.secondary).frame(width: 220, alignment: .leading)
                                            HStack {
                                                Spacer()
                                                Button("Cancel") { model.namingLine = nil }
                                                Button("Save") { model.nameSpeaker(m, label, model.namingText) }.keyboardShortcut(.defaultAction)
                                            }
                                        }.padding(14)
                                    }
                                } else if first { Text(speaker(i, m)).font(.caption.weight(.bold)).foregroundStyle(color) }
                                Text(highlight(i.text ?? "", model.words)).font(.system(size: 13.5)).lineSpacing(3).textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            CopyButton { model.copy(i.text ?? "") }.opacity(0.6).padding(.top, first ? 17 : 0)
                        }
                        .padding(.vertical, 5).padding(.horizontal, 8)
                        .background(model.scrollTo == i.t_ms ? Color.accentColor.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .padding(.top, first && n > 0 ? 10 : 0)
                        .id(i.t_ms)
                    }
                }
                .frame(maxWidth: 860, alignment: .leading)
                .padding(.horizontal, 18).padding(.vertical, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onAppear { jump(proxy, lines) }
            .onChange(of: model.scrollTo) { _, _ in jump(proxy, lines) }
            .overlay { if lines.isEmpty { ContentUnavailableView("No transcript lines", systemImage: "text.bubble") } }
        }
    }

    /// A card or slide hit has no transcript line of its own: jump to the line nearest its time.
    private func jump(_ proxy: ScrollViewProxy, _ lines: [MeetingExport.Item]) {
        guard let t = model.scrollTo, let near = lines.min(by: { abs($0.t_ms - t) < abs($1.t_ms - t) }) else { return }
        DispatchQueue.main.async { withAnimation { proxy.scrollTo(near.t_ms, anchor: .center) } }
    }
}

// MARK: ledger

private struct LedgerRows: View {
    @ObservedObject var model: HistoryModel
    let entries: [Ledger.Entry]
    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(entries.enumerated()), id: \.element.id) { n, e in
                if n > 0 { Divider().opacity(0.5).padding(.leading, 30) }
                LedgerRow(model: model, e: e)
            }
        }.padding(.vertical, -4)
    }
}

private struct LedgerRow: View {
    @ObservedObject var model: HistoryModel
    let e: Ledger.Entry
    private var mergeHover: Bool { model.dropTarget == "m:\(e.id)" }
    private var reasonHover: Bool { model.dropTarget == "r:\(e.id)" }
    private var open: Binding<Bool> {
        Binding(get: { model.expanded.contains(e.id) }, set: { if $0 { model.expanded.insert(e.id) } else { model.expanded.remove(e.id) } })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            main
            let under = model.folded(under: e).sorted { $0.at < $1.at }
            if !under.isEmpty {
                DisclosureGroup(isExpanded: open) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(under, id: \.id) { c in branch(c) }
                    }.padding(.top, 4)
                } label: {
                    Text(treeLabel(under))
                        .font(.caption).foregroundStyle(.secondary)
                }.padding(.leading, 30).padding(.bottom, 6)
            }
            if e.kind == "karar" {
                let rs = model.reasons(of: e)
                if !rs.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Reason").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        ForEach(rs, id: \.id) { r in
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: "arrow.turn.down.right").font(.caption).foregroundStyle(.secondary)
                                Text("\(String(r.at.prefix(10))) · \(r.text)").font(.system(size: 12.5)).textSelection(.enabled)
                                Spacer(minLength: 4)
                                Button("Remove") { model.unreason(r) }.buttonStyle(.link).font(.caption)
                            }
                        }
                    }.padding(.leading, 30).padding(.bottom, 6)
                }
                // Drop zone: an entry dropped here becomes this decision's reason.
                Text(reasonHover ? "Drop: add as reason" : "Drag an item here to add a reason")
                    .font(.caption).foregroundStyle(reasonHover ? Color.white : Color.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.vertical, 5)
                    .background(reasonHover ? Color.orange.opacity(0.85) : Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(reasonHover ? Color.orange : Color.primary.opacity(0.08), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                    .padding(.leading, 30).padding(.bottom, 6)
                    .dropDestination(for: String.self) { ids, _ in model.dropReason(ids, onto: e) } isTargeted: { model.hover("r:\(e.id)", $0) }
            }
        }
        .draggable(e.id) {
            Label(String(e.text.prefix(60)), systemImage: "square.stack").padding(6)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
        }
    }

    /// Counts meetings, not entries: two lines from one meeting are not "2 toplantı".
    private func treeLabel(_ under: [Ledger.Entry]) -> String {
        let all = [e] + under, n = Set(all.map(\.meeting_id)).count
        if n == 1 { return "Came up \(all.count) times in the same meeting" }
        let first = all.min { $0.at < $1.at }!, last = all.max { $0.at < $1.at }!
        return "Discussed in \(n) meetings · \(model.when(first)) → \(model.when(last))"
    }

    /// One meeting's own sentence in a merged topic: its date, its meeting, "Ayır".
    private func branch(_ c: Ledger.Entry) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(c.text).font(.system(size: 12.5)).textSelection(.enabled)
                Text(model.when(c) + " · " + model.meetingName(c) + (c.kind != e.kind ? " · \(kindStyle(c.kind).label)" : "") + (c.merged_by != nil ? " · by scan" : ""))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Button("Split") { model.split(c) }.buttonStyle(.link).font(.caption).help("Make this meeting's item a separate item")
        }
    }

    @ViewBuilder private var main: some View {
        let done = e.status == "done", mine = model.canEdit(e), k = kindStyle(e.kind)
        let gone = e.status == "dismissed", under = model.folded(under: e)
        HStack(alignment: .top, spacing: 10) {
            if model.mergeMode {
                let picked = model.mergeSel.firstIndex(of: e.id)
                Button { model.toggleMerge(e) } label: {
                    Image(systemName: picked == nil ? "square" : (picked == 0 ? "checkmark.square.fill" : "checkmark.square"))
                        .font(.system(size: 16)).foregroundStyle(picked == nil ? Color.secondary : Color.accentColor)
                }.buttonStyle(.plain).help(picked == 0 ? "This one stays (picked first)" : "Add to merge")
            }
            Button { model.setDone(e, !done) } label: {
                Image(systemName: done ? "checkmark.circle.fill" : "circle").font(.system(size: 17))
                    .foregroundStyle(done ? Color.green : Color.secondary).opacity(mine ? 1 : 0.4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(!mine)
            .help(mine ? (done ? "Reopen" : "Close") : "In the other Mac's ledger: close it there")
            .accessibilityLabel(done ? "Closed" : "Open")
            VStack(alignment: .leading, spacing: 5) {
                LangText(text: e.text, enFont: .system(size: 13)) {
                    Text(e.text).font(.system(size: 13.5)).strikethrough(done || gone).foregroundStyle(done || gone ? .secondary : .primary)
                }
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 10) {
                    Tag(text: k.label, symbol: k.symbol, color: k.color)
                    if let o = Org(rawValue: e.org) { OrgBadge(org: o) }
                    Button { model.openMeeting(of: e) } label: {
                        Label(model.when(e) + " · " + model.meetingName(e), systemImage: "bubble.left.and.bubble.right")
                    }.buttonStyle(.plain).help("Go to the meeting")
                    if let o = e.owner { Label(o, systemImage: "person.fill") }
                    if let d = e.due { Label(d, systemImage: "calendar") }
                    if !mine { Label("other Mac", systemImage: "laptopcomputer") }
                    if gone { Label("removed", systemImage: "trash") }
                    if e.isArchived { Label("archived", systemImage: "archivebox") }
                    if let c = model.clouds.of[e.id], let name = model.clouds.clouds[c.cloud]?.title {
                        Button { model.cloudOpen = e.id } label: {
                            Label { LangText(text: name, enFont: .caption) { Text(name) } } icon: { Image(systemName: "cloud") }
                        }
                        .buttonStyle(.plain).help(Clouds.title(name, Clouds.state(model.clouds.members[c.cloud] ?? [])))
                        .popover(isPresented: Binding(get: { model.cloudOpen == e.id }, set: { if !$0 { model.cloudOpen = nil } }), arrowEdge: .bottom) {
                            CloudPage(model: model, id: c.cloud, from: e.id)
                        }
                    }
                    if !under.isEmpty {
                        Button("Split all") { model.unmerge(e) }.buttonStyle(.link).help("Undo all merges in this topic")
                    }
                }.font(.caption).foregroundStyle(.secondary).labelStyle(MetaLabel())
                ForEach(LedgerNotes.of(e), id: \.id) { n in
                    let closing = LedgerNotes.isClosingReason(n, of: e)
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Image(systemName: closing ? "checkmark.seal" : "text.bubble").foregroundStyle(closing ? Color.green : Color.secondary)
                        Text(closing ? "Closing reason:" : "Note:").fontWeight(.semibold)
                        LangText(text: n.text, enFont: .caption) { Text(n.text) }.textSelection(.enabled)
                    }.font(.caption).foregroundStyle(.secondary)
                }
            }
            CopyButton { model.copy(e.text) }
            Button { model.archive(e) } label: {
                Image(systemName: e.isArchived ? "tray.and.arrow.up" : "archivebox").font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary).frame(width: 20, height: 20).contentShape(Rectangle())
            }.buttonStyle(.plain).help(e.isArchived ? "Unarchive" : "Archive (leaves the list, not deleted, still found by search)")
            Button { model.dismiss(e) } label: {
                Image(systemName: gone ? "arrow.uturn.backward" : "trash").font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary).frame(width: 20, height: 20).contentShape(Rectangle())
            }.buttonStyle(.plain).help(gone ? "Put back in the list" : "Remove from the list")
        }
        .padding(.vertical, 8).padding(.horizontal, mergeHover ? 6 : 0)
        // Visual cue before a drop: the target lights up and says what will happen.
        .background(mergeHover ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
        .overlay(alignment: .topTrailing) {
            if mergeHover {
                Label("Merge", systemImage: "arrow.triangle.merge").font(.caption.weight(.semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 8).padding(.vertical, 3).background(Color.accentColor, in: Capsule()).offset(y: -6)
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(mergeHover ? Color.accentColor : .clear, lineWidth: 2))
        .dropDestination(for: String.self) { ids, _ in model.dropMerge(ids, onto: e) } isTargeted: { model.hover("m:\(e.id)", $0) }
    }
}

/// Defter tab: one card per topic, its meetings as branches; the sidebar picks the kind.
/// Bulut page: the topic, its state line (code), and every card in it, oldest first, with its relation.
private struct CloudPage: View {
    @ObservedObject var model: HistoryModel
    let id: String, from: String
    var wide = false   // the Bulutlar tab's right pane, not the Defter popover
    var body: some View {
        let ms = model.clouds.members[id] ?? [], s = Clouds.state(ms), name = model.clouds.clouds[id]?.title ?? "Cloud"
        scroll(wide) { VStack(alignment: .leading, spacing: 10) {
            let snap = model.clouds
            let heads = (snap.branchOf[id] ?? []).compactMap { snap.branches[$0]?.title }
            if !heads.isEmpty { Text(heads.joined(separator: " · ")).font(.caption.weight(.semibold)).foregroundStyle(.secondary) }   // başlık
            ForEach(snap.branchOf[id] ?? [], id: \.self) { b in   // the başlık's context sentence (model; its status is code)
                if let g = snap.gists[b] { LangText(text: g, enFont: .caption) { Text(g).font(.caption) }.foregroundStyle(.secondary) }
            }
            LangText(text: name, enFont: .headline) { Text(name).font(.headline) }
            Text(Clouds.statusLine(s)).font(.callout).foregroundStyle(s.conflict.isEmpty ? Color.secondary : Color.orange).textSelection(.enabled)
            ForEach(snap.links(of: id), id: \.id) { l in   // a conflict with another cloud (M)
                let other = snap.clouds[l.a == id ? l.b ?? "" : l.a ?? ""]?.title ?? "?"
                Label("Conflicts with another cloud: \(other)" + (l.why.map { " — \($0)" } ?? ""), systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            }
            ForEach(snap.merges(of: id), id: \.id) { m in   // a pending merge proposal: the owner decides, never applied by itself
                HStack(spacing: 8) {
                    Label("May be the same topic: " + Clouds.group(m).filter { $0 != id }.compactMap { snap.clouds[$0]?.title }.joined(separator: " · "),
                          systemImage: "arrow.triangle.merge").font(.caption)
                    Spacer(minLength: 0)
                    Button("Merge") { model.send("cloud-merge", "\(m.id):accept\(model.stamp)"); model.reload() }
                    Button("Keep separate") { model.send("cloud-merge", "\(m.id):reject\(model.stamp)"); model.reload() }
                }.controlSize(.small)
            }
            ForEach(snap.joined(into: id), id: \.id) { m in   // an accepted merge: "Ayır" is its Geri al
                HStack(spacing: 8) {
                    Label("Merged: " + (m.from ?? []).compactMap { snap.clouds[$0]?.title }.joined(separator: " · "),
                          systemImage: "arrow.triangle.merge").font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Button("Split") { model.send("cloud-merge", "\(m.id):reject\(model.stamp)"); model.reload() }
                }.controlSize(.small)
            }
            if let b = snap.briefs[id] { CloudBrief(model: model, cloud: id, brief: b) }
            Divider()
            scroll(!wide) {
                VStack(alignment: .leading, spacing: 8) {
                    let moot = Clouds.moot(s), current = Set(s.curDay.map(\.id))
                    ForEach(Array(ms.reversed()), id: \.entry.id) { m in   // newest first: the decision path read back in time
                        let k = kindStyle(m.entry.kind), gone = moot[m.entry.id] != nil || m.entry.status == "dismissed"
                        HStack(alignment: .top, spacing: 8) {
                            Text(Clouds.ddmm(m.entry)).font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 40, alignment: .leading)
                            VStack(alignment: .leading, spacing: 3) {
                                LangText(text: m.entry.text, enFont: .system(size: 12.5)) { Text(m.entry.text).font(.system(size: 12.5)) }
                                    .textSelection(.enabled)
                                HStack(spacing: 8) {
                                    Tag(text: k.label, symbol: k.symbol, color: k.color)
                                    if let g = moot[m.entry.id] { Tag(text: g, symbol: "arrow.uturn.backward", color: .gray) }
                                    else if current.contains(m.entry.id) { Tag(text: "current", symbol: "checkmark.circle.fill", color: .green) }
                                    Text(Clouds.relName(m.rel)).foregroundStyle(m.rel == "çelişir" ? Color.orange : Color.secondary)
                                    Button(model.meetingName(m.entry)) { model.cloudOpen = nil; model.openMeeting(of: m.entry) }
                                        .buttonStyle(.link).help("Go to the meeting")
                                    if m.entry.status != "open" { Text(m.entry.status == "done" ? "closed" : "removed").foregroundStyle(.secondary) }
                                }.font(.caption)
                            }
                            Spacer(minLength: 0)
                        }
                        .opacity(gone ? 0.45 : 1)
                        .padding(4).background(m.entry.id == from ? Color.accentColor.opacity(0.08) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                    }
                }
            }.frame(maxHeight: wide ? nil : 440)
        }.padding(wide ? 24 : 14).frame(width: wide ? nil : 480).frame(maxWidth: wide ? 900 : nil, alignment: .leading) }
    }
    /// The popover scrolls its card list only; the wide pane scrolls the whole page (a long write-up would push the cards out).
    @ViewBuilder private func scroll<V: View>(_ on: Bool, @ViewBuilder _ v: () -> V) -> some View {
        if on { ScrollView { v() } } else { v() }
    }
}

/// E's write-up on the cloud page: why, options, settled, blockers (Soruldu / Cevaplandı / Engel değil, each undoable).
private struct CloudBrief: View {
    @ObservedObject var model: HistoryModel
    let cloud: String, brief: Clouds.Brief
    var body: some View {
        let st = model.clouds.engelState
        VStack(alignment: .leading, spacing: 6) {
            LangText(text: brief.neden, enFont: .callout) { Text(brief.neden).font(.callout) }.textSelection(.enabled)
            ForEach(brief.secenekler, id: \.ad) { o in
                Text("\(o.durum == "seçildi" ? "✓" : o.durum == "reddedildi" ? "✗" : "?") \(o.ad)" + ((o.neden ?? "").isEmpty ? "" : " — \(o.neden!)")).font(.caption)
            }
            ForEach(brief.bilinen, id: \.self) { k in Text("✓ " + k).font(.caption).foregroundStyle(.secondary) }
            if brief.kod == "yok" { Text("Unrelated to code").font(.caption).foregroundStyle(.secondary) }
            else {
                ForEach(brief.engeller, id: \.id) { e in
                    let s = st[e.id], shut = s == "answered" || s == "not_blocking"
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(e.tur).font(.caption2.weight(.semibold)).padding(.horizontal, 5).background(Color.orange.opacity(0.15), in: Capsule())
                            LangText(text: e.ne, enFont: .caption) { Text(e.ne).font(.caption) }
                        }
                        if let x = e.etki { Text(x).font(.caption2).foregroundStyle(.secondary) }
                        if let q = e.sor {
                            Text(((e.kim ?? "").isEmpty ? "" : "Ask \(e.kim!)\(e.kim_kaynak == "tahmin" ? " (guess)" : ""): ") + q).font(.caption2).textSelection(.enabled)
                        }
                        HStack(spacing: 8) {
                            ForEach([("asked", "Asked"), ("answered", "Answered"), ("not_blocking", "Not blocking")], id: \.0) { k, l in
                                Button(s == k ? "✓ " + l : l) { model.send("cloud-engel", "\(e.id):\(s == k ? "open" : k)\(model.stamp)"); model.reload() }
                            }
                        }.controlSize(.mini)
                    }.opacity(shut ? 0.5 : 1)
                }
            }
        }
    }
}

private struct LedgerPane: View {
    @ObservedObject var model: HistoryModel

    var body: some View {
        let rows = model.ledgerRows.filter { model.ledgerKind == "tümü" || $0.kind == model.ledgerKind }
        // One card per topic (root), newest activity first; its meetings are the branches inside.
        let latest = Dictionary(uniqueKeysWithValues: rows.map { r in (r.id, ([r] + model.folded(under: r)).map(\.at).max() ?? r.at) })
        let topics = rows.sorted { latest[$0.id]! > latest[$1.id]! }
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.ledgerKind == "tümü" ? "Ledger" : kindStyle(model.ledgerKind).label).font(.system(size: 22, weight: .bold))
                    Text("\(rows.count) topics").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                ViewSwitch(model: model)
                if model.scanning { ProgressView().controlSize(.small) }
                Button { model.scan() } label: { Label("Scan", systemImage: "sparkles") }.disabled(model.scanning)
                    .help(Team.personal ? "Scan every meeting's open items company by company: merge duplicates, ask about look-alikes and unneeded ones"
                          : "Scan every meeting's open items with Claude: merge duplicates, ask about look-alikes and unneeded ones")
                Button(model.mergeMode ? "Stop merging" : "Merge…") { model.mergeMode.toggle(); model.mergeSel = [] }
                    .help("Pick items that say the same thing and gather them into one (as many as you like)")
                Toggle("Show closed too", isOn: $model.showDone).toggleStyle(.switch).controlSize(.small)
                Toggle("Archive", isOn: $model.showArchived).toggleStyle(.switch).controlSize(.small)
                    .help("Archived items (not deleted). Search looks there too.")
            }
            .frame(maxWidth: 980, alignment: .leading)
            .padding(.horizontal, 26).padding(.top, 20).padding(.bottom, 14)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ReviewPanel(model: model)
                    ForEach(topics, id: \.id) { e in
                        LedgerRow(model: model, e: e)
                            .padding(.horizontal, 14).padding(.vertical, 4)
                            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.07)))
                    }
                }
                .frame(maxWidth: 980, alignment: .leading)
                .padding(.horizontal, 26).padding(.vertical, 18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .overlay {
                if rows.isEmpty {
                    ContentUnavailableView(model.showDone ? "No items" : "No open items", systemImage: "checkmark.circle",
                                           description: Text(model.query.isEmpty ? "Decisions and commitments from meetings collect here." : "No items match the search."))
                }
            }
        }
    }
}

/// The newest Defter review's open questions: likely duplicates and stale entries, with checkboxes.
private struct ReviewPanel: View {
    @ObservedObject var model: HistoryModel

    var body: some View {
        let p = model.pending, auto = model.review?.auto.count ?? 0
        if !p.maybe.isEmpty || !p.hide.isEmpty || auto > 0 {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Ledger scan", systemImage: "sparkles").font(.system(size: 13, weight: .semibold))
                    if let at = model.review?.at { Text(String(at.prefix(16)).replacingOccurrences(of: "T", with: " ")).font(.caption).foregroundStyle(.secondary) }
                    Spacer()
                    if auto > 0 { Button("Undo \(auto) auto-merged groups") { model.undoAuto() }.buttonStyle(.link).font(.caption) }
                }
                let topics = Dictionary(grouping: p.maybe, by: { $0.topic ?? "Other" })
                ForEach(topics.keys.sorted(), id: \.self) { t in
                    Text(t).font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 2)
                    ForEach(topics[t] ?? [], id: \.keep) { pr in proposal(pr) }
                }
                if !p.hide.isEmpty {
                    Text("Look unnecessary (hidden, not deleted)").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 4)
                    ForEach(p.hide, id: \.id) { h in
                        if let e = model.entry(h.id) { check("h:\(h.id)") { Text("\(String(e.at.prefix(10))) · \(e.text)").font(.system(size: 12.5)); Text(h.why).font(.caption2).foregroundStyle(.secondary) } }
                    }
                }
                HStack {
                    Spacer()
                    Button("Apply selected (\(model.reviewChecked.count))") { model.applyReview() }
                        .disabled(model.reviewChecked.isEmpty).keyboardShortcut(.defaultAction)
                }
            }
            .padding(16)
            .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.accentColor.opacity(0.25)))
        }
    }

    private func proposal(_ pr: LedgerReview.Proposal) -> some View {
        HStack(alignment: .top) {
            check("m:\(pr.keep)") {
                ForEach([pr.keep] + pr.ids, id: \.self) { id in
                    if let e = model.entry(id) {
                        Text("\(String(e.at.prefix(10))) · \(e.text)").font(.system(size: 12.5)).fontWeight(id == pr.keep ? .semibold : .regular)
                    }
                }
                if let w = pr.why { Text(w).font(.caption2).foregroundStyle(.secondary) }
            }
            Button("Not the same") { model.reject(pr) }.buttonStyle(.link).font(.caption).help("This match won't be suggested again")
        }
    }

    private func check<C: View>(_ key: String, @ViewBuilder _ content: () -> C) -> some View {
        let on = model.reviewChecked.contains(key)
        return HStack(alignment: .top, spacing: 8) {
            Button { if on { model.reviewChecked.remove(key) } else { model.reviewChecked.insert(key) } } label: {
                Image(systemName: on ? "checkmark.square.fill" : "square").font(.system(size: 15)).foregroundStyle(on ? Color.accentColor : .secondary)
            }.buttonStyle(.plain)
            VStack(alignment: .leading, spacing: 3, content: content)
        }
    }
}
