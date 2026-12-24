import AppKit
import SwiftUI

/// Defter › Ağaç: a second view of the same entries. Firma is a switch, never a
/// level (Acme and Globex never share a screen); the sidebar is Proje › İlgili taraf › Konu; the middle is
/// the chosen topic as a small map (sayı → risk/soru → karar → taahhüt, left to right, so edges run one
/// way); the right is the chosen entry: what blocks it, what it blocks, its numbers, reasons, meetings.
/// Model edges are dashed until confirmed. Entries with no edge are listed, never dropped.

/// One resolved snapshot for a render: roots, placements and edges, all through `same_as` roots.
struct TreeData {
    let byID: [String: Ledger.Entry]
    let roots: [Ledger.Entry]                        // this company's visible roots
    let topics: [(topic: Topics.Rec, project: Topics.Rec, party: Topics.Rec)]
    let archived: [(topic: Topics.Rec, project: Topics.Rec, party: Topics.Rec)]   // "olay geçti": hidden, kept
    let placed: [String: Set<String>]                // root id → topic ids
    let edges: [Topics.Rec]                          // live, ends resolved to roots
    let tree: Topics.Tree

    init(model: HistoryModel) {
        let ledger = model.ledger
        byID = Dictionary(ledger.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        func root(_ id: String) -> String {
            var cur = id, n = 0
            while let s = ledger.first(where: { $0.id == cur })?.same_as, !s.isEmpty, n < 64 { cur = s; n += 1 }
            return cur
        }
        var rootOf: [String: String] = [:]
        for e in ledger { rootOf[e.id] = e.folded ? root(e.id) : e.id }
        tree = model.tree
        let firma = model.treeFirma
        roots = ledger.filter { $0.org == firma && !$0.folded && ($0.reason_for ?? "").isEmpty
            && ($0.status == "open" || (model.showDone && $0.status == "done")) && (!$0.isArchived || model.showArchived) }
        let tr = model.tree, all = tr.topics(firma)
        topics = all.filter { !tr.archived($0) }
        archived = all.filter { tr.archived($0) }
        var placed: [String: Set<String>] = [:]
        for r in tree.recs.values where r.t == "member" && r.state != "out" {
            guard let e = r.entry, let t = tree.node(r.topic)?.id, let rid = rootOf[e] else { continue }
            if tree.keptOut(rid, t) { continue }
            placed[rid, default: []].insert(t)
        }
        self.placed = placed
        edges = tree.recs.values.compactMap { r -> Topics.Rec? in
            guard r.t == "edge", r.state != "rejected", let f = r.from.flatMap({ rootOf[$0] }), let t = r.to.flatMap({ rootOf[$0] }), f != t else { return nil }
            var r = r; r.from = f; r.to = t; return r
        }
    }

    func members(_ topic: String) -> [Ledger.Entry] {
        if topic == Topics.unplaced { return roots.filter { (placed[$0.id] ?? []).isEmpty } }
        return roots.filter { placed[$0.id]?.contains(topic) == true }
    }
    func count(_ topic: String) -> Int { members(topic).count }
    func topicName(_ id: String) -> String {
        guard let x = (topics + archived).first(where: { $0.topic.id == id }) else { return "?" }
        return "\(x.party.name ?? "") › \(x.topic.name ?? "")"
    }
}

extension HistoryModel {
    /// The Firma question: answering it rewrites the meeting's entries and places them.
    func setFirma(_ meeting: String, _ org: String) {
        Topics.setFirma(meeting: meeting, org: org)
        reload()
        guard org != "other" else { message = "Won't go into the tree; items stay in the Ledger list"; return }
        message = "Company saved, placing items in the tree"
        Topics.runMeetingAsync(meeting) { [weak self] in self?.reload() }
    }
    func buildTree() {
        guard !Topics.isRunning else { return }
        building = true; message = "Building the tree: placing meeting by meeting, then a deep scan (a few minutes)"
        Topics.buildAsync { [weak self] in self?.building = false; self?.reload(); self?.message = "Tree updated" }
    }
    func treeEdit(_ id: String, name: String? = nil, state: String? = nil, delete: Bool = false, mergeInto: String? = nil, archive: Bool? = nil) {
        var a: [String: Any] = ["op": "node", "id": id, "at": nowMs]
        if let name { a["name"] = name }
        if delete { a["state"] = "deleted" } else if let state { a["state"] = state }
        if let mergeInto { a["into"] = mergeInto }
        if let archive { a["archived"] = archive }
        send("tree", json(a)); reload()
    }
    func renameNode(_ r: Topics.Rec) {
        let a = NSAlert(); a.messageText = "New name"
        let f = NSTextField(string: r.name ?? ""); f.frame = NSRect(x: 0, y: 0, width: 280, height: 24); a.accessoryView = f
        a.addButton(withTitle: "Save"); a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = f
        if a.runModal() == .alertFirstButtonReturn { treeEdit(r.id, name: f.stringValue) }
    }
    /// Dropped on a sidebar topic: moved out of the topic on screen (or just added, from "Unplaced").
    func dropOnTopic(_ ids: [String], _ topic: String) -> Bool {
        guard let id = ids.first else { return false }
        let from = treeTopic == Topics.unplaced ? nil : treeTopic
        send("tree", json(["op": "move", "entry": id, "from": from ?? NSNull(), "to": topic, "at": nowMs])); reload()
        message = "Item moved: \(TreeData(model: self).topicName(topic))"
        return true
    }
    // through the control path (HistoryModel.send): the other Mac gets the same edit
    func alsoPlace(_ id: String, _ topic: String) { send("tree", json(["op": "move", "entry": id, "to": topic, "at": nowMs])); reload() }
    func unplace(_ id: String) {
        if let t = treeTopic, t != Topics.unplaced { send("tree", json(["op": "out", "entry": id, "from": t, "at": nowMs])); treeNode = nil; reload() }
    }
    func setEdge(_ id: String, _ state: String) { send("tree", json(["op": "edge", "id": id, "state": state, "at": nowMs])); reload() }
    /// Dropped on a rail: `dropped` blocks/supports the chosen entry.
    func dropEdge(_ ids: [String], onto target: Ledger.Entry, type: String) -> Bool {
        guard let id = ids.first, let e = ledger.first(where: { $0.id == id }) else { return false }
        if send("tree", json(["op": "edge", "from": e.id, "to": target.id, "type": type, "at": nowMs]))?.ok == true { reload(); return true }
        message = type == "supports" ? "Only a figure can be support" : "The blocker must be a risk or an open question; the target a decision, commitment or question"
        return false
    }
}

struct ViewSwitch: View {
    @ObservedObject var model: HistoryModel
    var body: some View {
        HStack(spacing: 8) {
            Picker("View", selection: $model.treeMode) { Text("List").tag(false); Text("Tree").tag(true) }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            LangSwitch()
        }
    }
}

struct TreePane: View {
    @ObservedObject var model: HistoryModel

    var body: some View {
        let d = TreeData(model: model)
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Ledger").font(.system(size: 22, weight: .bold))
                    Text("\(d.topics.count) topics · \(d.roots.count) items · \(d.count(Topics.unplaced)) unplaced").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                ViewSwitch(model: model)
                if model.building { ProgressView().controlSize(.small) }
                Button { model.buildTree() } label: { Label(d.topics.isEmpty ? "Build tree" : "Update tree", systemImage: "point.3.connected.trianglepath.dotted") }
                    .disabled(model.building)
                    .help("Place unplaced items meeting by meeting, then deep-scan unlinked risks")
                Toggle("Show closed too", isOn: $model.showDone).toggleStyle(.switch).controlSize(.small)
            }
            .padding(.horizontal, 22).padding(.top, 20).padding(.bottom, 12)
            ReviewStrip(model: model, d: d)
            Divider()
            HStack(spacing: 0) {
                TreeSidebar(model: model, d: d).frame(width: 260)
                Divider()
                TopicView(model: model, d: d).frame(maxWidth: .infinity, maxHeight: .infinity)
                if let id = model.treeNode, let e = d.byID[id] {
                    Divider()
                    NodeRails(model: model, d: d, e: e).frame(width: 290)
                }
            }
        }
    }
}

/// What the scans left for the user: meetings with no company, proposed projects, look-alike parties.
private struct ReviewStrip: View {
    @ObservedObject var model: HistoryModel
    let d: TreeData

    var body: some View {
        let firma = Team.personal ? Topics.needsFirma(entries: model.ledger, tree: model.tree) : []   // team: no company question
        let projects = model.tree.projects(model.treeFirma).filter { $0.state == "proposed" }
        let parties = model.tree.parties(model.treeFirma).filter { $0.state == "proposed" }
        if !firma.isEmpty || !projects.isEmpty || !parties.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Text("Pending").font(.caption.weight(.semibold))
                    ForEach(firma.prefix(8), id: \.id) { m in
                        // the meeting's current name (renamed after the summary), not the ledger's stale "Tablet kaydı …"
                        chip("\(model.all.first { $0.id == m.id }?.title ?? m.title) (\(m.count)): which company?") {
                            Button("Acme") { model.setFirma(m.id, "acme") }
                            Button("Globex") { model.setFirma(m.id, "globex") }
                            Button("Other") { model.setFirma(m.id, "other") }.help("Personal or other work: not added to the tree, stays in the Ledger list")
                        }
                    }
                    if firma.count > 8 { Text("+\(firma.count - 8) meetings").font(.caption).foregroundStyle(.secondary) }
                    ForEach(projects, id: \.id) { p in
                        chip("New project: \(p.name ?? "")") {
                            Button("Add") { model.treeEdit(p.id, state: "active") }
                            Button("Rename") { model.renameNode(p) }
                            Button("No") { model.treeEdit(p.id, delete: true) }
                        }
                    }
                    ForEach(parties, id: \.id) { y in
                        let near = model.tree.node(y.party)
                        chip("\"\(y.name ?? "")\"" + (near.map { " = \($0.name ?? "")?" } ?? "?")) {
                            if let near { Button("Same") { model.treeEdit(y.id, mergeInto: near.id) } }
                            Button("Different") { model.treeEdit(y.id, state: "active") }
                        }
                    }
                }.padding(.horizontal, 22).padding(.vertical, 8)
            }
            .background(Color.orange.opacity(0.09))
        }
    }

    private func chip<B: View>(_ text: String, @ViewBuilder buttons: () -> B) -> some View {
        HStack(spacing: 6) {
            Text(text).font(.caption).lineLimit(1)
            buttons().buttonStyle(.bordered).controlSize(.mini)
        }
        .padding(.horizontal, 9).padding(.vertical, 4)
        .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.1)))
    }
}

private struct TreeSidebar: View {
    @ObservedObject var model: HistoryModel
    let d: TreeData

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if Team.personal {   // team: one company, no picker
                Picker("Company", selection: $model.treeFirma) { Text("Acme").tag("acme"); Text("Globex").tag("globex") }
                    .pickerStyle(.segmented).labelsHidden().padding(10)
                    .onChange(of: model.treeFirma) { _, _ in model.treeTopic = nil; model.treeNode = nil }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    let byProject = Dictionary(grouping: d.topics, by: { $0.project.id })
                    ForEach(model.tree.projects(model.treeFirma).filter { $0.archived != true }, id: \.id) { p in
                        let ts = byProject[p.id] ?? []
                        row(p.name ?? "", count: ts.reduce(0) { $0 + d.count($1.topic.id) }, level: 0, node: p,
                            note: p.state == "proposed" ? "suggested" : nil)
                        let parties = Dictionary(grouping: ts, by: { $0.party.id }).values.sorted { ($0[0].party.name ?? "") < ($1[0].party.name ?? "") }
                        ForEach(parties, id: \.first!.party.id) { g in
                            row(g[0].party.name ?? "", count: nil, level: 1, node: g[0].party, note: nil)
                            ForEach(g, id: \.topic.id) { x in topicRow(x.topic) }
                        }
                    }
                    if d.topics.isEmpty {
                        Text("The tree isn't built yet. \"Build tree\" at the top right places items into topics.")
                            .font(.caption).foregroundStyle(.secondary).padding(12)
                    }
                }.padding(.horizontal, 6)
            }
            Divider()
            archive
            Button { model.treeTopic = Topics.unplaced; model.treeNode = nil } label: {
                HStack { Text("Unplaced"); Spacer(); Text("\(d.count(Topics.unplaced))").foregroundStyle(.secondary).monospacedDigit() }
                    .padding(.horizontal, 10).padding(.vertical, 7).contentShape(Rectangle())
                    .background(model.treeTopic == Topics.unplaced ? Color.accentColor.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 6))
            }.buttonStyle(.plain).padding(6)
        }
        .background(Color.primary.opacity(0.025))
    }

    /// "Arşiv": projects and topics put away ("olay geçti"); open one to look, or bring it back.
    @ViewBuilder private var archive: some View {
        let projects = model.tree.projects(model.treeFirma).filter { $0.archived == true }
        let topics = d.archived.filter { $0.project.archived != true }
        if !projects.isEmpty || !topics.isEmpty {
            DisclosureGroup(isExpanded: $model.treeArchiveOpen) {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(projects, id: \.id) { p in
                        Text(p.name ?? "").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.secondary).padding(.vertical, 3)
                            .contextMenu { Button("Unarchive") { model.treeEdit(p.id, archive: false) } }
                        ForEach(d.archived.filter { $0.project.id == p.id }, id: \.topic.id) { x in archivedRow(x.topic, restore: p) }
                    }
                    ForEach(topics, id: \.topic.id) { x in archivedRow(x.topic, restore: x.topic) }
                }
            } label: {
                HStack { Text("Archive"); Spacer(); Text("\(projects.count + topics.count)").foregroundStyle(.secondary).monospacedDigit() }
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
        }
    }

    private func archivedRow(_ t: Topics.Rec, restore: Topics.Rec) -> some View {
        Button { model.treeTopic = t.id; model.treeNode = nil } label: {
            HStack { Text(t.name ?? "").lineLimit(1); Spacer(); Text("\(d.count(t.id))").monospacedDigit() }
                .font(.system(size: 12)).foregroundStyle(.secondary).padding(.leading, 12).padding(.vertical, 3).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { Button(restore.t == "project" ? "Unarchive project" : "Unarchive") { model.treeEdit(restore.id, archive: false) } }
    }

    private func row(_ name: String, count: Int?, level: Int, node: Topics.Rec, note: String?) -> some View {
        HStack(spacing: 6) {
            Text(level == 0 ? name : name.uppercased())   // party names are mostly not Turkish: no locale-aware (dotted İ) uppercasing
                .font(level == 0 ? .system(size: 13, weight: .semibold) : .system(size: 10.5, weight: .semibold))
                .foregroundStyle(level == 0 ? (note == nil ? Color.primary : Color.secondary) : Color.secondary)
                .lineLimit(1)
            if let note { Text(note).font(.caption2).foregroundStyle(.orange) }
            Spacer(minLength: 4)
            if let count { Text("\(count)").font(.caption).foregroundStyle(.secondary).monospacedDigit() }
        }
        .padding(.leading, level == 0 ? 6 : 16).padding(.trailing, 6).padding(.top, level == 0 ? 10 : 6).padding(.bottom, 2)
        .contextMenu {
            Button("Rename…") { model.renameNode(node) }
            if node.t == "project" {
                Button("Archive (event is over)") { model.treeEdit(node.id, archive: true) }
                    .help("The project and its topics leave the tree and stay in the Archive; new items won't be placed there")
            }
            Button("Delete (its items go back to Unplaced)", role: .destructive) { model.treeEdit(node.id, delete: true) }
        }
    }

    private func topicRow(_ t: Topics.Rec) -> some View {
        let on = model.treeTopic == t.id, hover = model.dropTarget == "t:\(t.id)"
        let fresh = t.by == "llm" && t.state == "new" && (ISO8601DateFormatter().date(from: t.ts).map { Date().timeIntervalSince($0) < 7 * 86400 } ?? false)
        return Button { model.treeTopic = t.id; model.treeNode = nil } label: {
            HStack(spacing: 6) {
                Text(t.name ?? "").lineLimit(1)
                if fresh { Text("NEW").font(.system(size: 9, weight: .bold)).foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 3).overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(Color.accentColor)) }
                Spacer(minLength: 4)
                Text("\(d.count(t.id))").foregroundStyle(.secondary).monospacedDigit()
            }
            .font(.system(size: 12.5))
            .padding(.leading, 26).padding(.trailing, 6).padding(.vertical, 5).contentShape(Rectangle())
            .background(hover ? Color.accentColor.opacity(0.25) : on ? Color.accentColor.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(hover ? Color.accentColor : .clear, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3])))
        }
        .buttonStyle(.plain)
        .dropDestination(for: String.self) { ids, _ in model.dropOnTopic(ids, t.id) } isTargeted: { model.hover("t:\(t.id)", $0) }
        .contextMenu {
            Button("Rename…") { model.renameNode(t) }
            Button("Archive (event is over)") { model.treeEdit(t.id, archive: true); if model.treeTopic == t.id { model.treeTopic = nil } }
            Button("Delete topic (its items go back to Unplaced)", role: .destructive) { model.treeEdit(t.id, delete: true) }
        }
    }
}

private struct NodeAnchors: PreferenceKey {
    static let defaultValue: [String: Anchor<CGRect>] = [:]
    static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) { value.merge(nextValue()) { $1 } }
}

/// The chosen topic: the map of its linked entries, then its loose ones.
private struct TopicView: View {
    @ObservedObject var model: HistoryModel
    let d: TreeData
    static let columns: [(title: String, kinds: [String])] = [("Figure", ["sayı"]), ("Risk · question", ["risk", "açık-soru"]), ("Decision", ["karar"]), ("Commitment", ["taahhüt"])]

    var body: some View {
        if let tid = model.treeTopic {
            let es = d.members(tid)
            let ids = Set(es.map(\.id))
            let edges = d.edges.filter { ids.contains($0.from ?? "") && ids.contains($0.to ?? "") }
            let linked = Set(edges.flatMap { [$0.from ?? "", $0.to ?? ""] })
            let flagged = es.filter { !linked.contains($0.id) && model.tree.flag($0.id) != nil }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header(tid, es)
                    if tid != Topics.unplaced && !linked.isEmpty {
                        HStack(spacing: 14) {
                            Label("confirmed link", systemImage: "line.diagonal")
                            Label("model's suggestion (dashed)", systemImage: "line.diagonal").foregroundStyle(.secondary)
                        }.font(.caption).foregroundStyle(.secondary)
                        HStack(alignment: .top, spacing: 28) {
                            ForEach(Self.columns, id: \.title) { c in
                                VStack(alignment: .leading, spacing: 10) {
                                    Text(c.title.uppercased()).font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(kindStyle(c.kinds[0]).color)
                                    ForEach(es.filter { linked.contains($0.id) && c.kinds.contains($0.kind) }, id: \.id) { e in card(e) }
                                }.frame(maxWidth: .infinity, alignment: .topLeading)
                            }
                        }
                        .overlayPreferenceValue(NodeAnchors.self) { anchors in
                            GeometryReader { g in
                                ForEach(edges, id: \.id) { x in
                                    if let a = anchors[x.from ?? ""], let b = anchors[x.to ?? ""] {
                                        let ra = g[a], rb = g[b]
                                        // Same column (a risk blocking a question): a loop on the right edge, not across the cards.
                                        let same = abs(ra.minX - rb.minX) < 4
                                        let p1 = CGPoint(x: ra.maxX, y: ra.midY), p2 = CGPoint(x: same ? rb.maxX : rb.minX, y: rb.midY)
                                        let c1 = same ? CGPoint(x: p1.x + 22, y: p1.y) : CGPoint(x: (p1.x + p2.x) / 2, y: p1.y)
                                        let c2 = same ? CGPoint(x: p2.x + 22, y: p2.y) : CGPoint(x: (p1.x + p2.x) / 2, y: p2.y)
                                        Path { p in p.move(to: p1); p.addCurve(to: p2, control1: c1, control2: c2) }
                                        .stroke(x.state == "confirmed" ? Color.primary.opacity(0.7) : Color.secondary.opacity(0.8),
                                                style: StrokeStyle(lineWidth: 1.5, dash: x.state == "confirmed" ? [] : [5, 4]))
                                        Circle().fill(x.state == "confirmed" ? Color.primary.opacity(0.7) : Color.secondary).frame(width: 6, height: 6).position(p2)
                                    }
                                }
                            }.allowsHitTesting(false)
                        }
                    }
                    let loose = es.filter { !linked.contains($0.id) }
                    if !loose.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(tid == Topics.unplaced ? "Items not placed in any topic: drag one onto a topic on the left" : "Loose items")
                                .font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 10, alignment: .top)], alignment: .leading, spacing: 10) {
                                ForEach(loose, id: \.id) { e in card(e) }
                            }
                        }
                    }
                    if !flagged.isEmpty { Text("\(flagged.count) items weren't counted as risks in the deep scan; they're still here.").font(.caption).foregroundStyle(.secondary) }
                }
                .padding(20).frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            ContentUnavailableView("Select a topic", systemImage: "point.3.connected.trianglepath.dotted",
                                   description: Text("Pick a topic on the left. To move an item to another topic, drag it onto that topic on the left."))
        }
    }

    @ViewBuilder private func header(_ tid: String, _ es: [Ledger.Entry]) -> some View {
        if tid == Topics.unplaced {
            Text("Unplaced").font(.system(size: 18, weight: .bold))
        } else if let x = d.topics.first(where: { $0.topic.id == tid }) {
            let meetings = Set(es.flatMap { [$0] + model.folded(under: $0) }.map(\.meeting_id))
            VStack(alignment: .leading, spacing: 3) {
                Text(x.topic.name ?? "").font(.system(size: 18, weight: .bold))
                Text("\(x.project.name ?? "") › \(x.party.name ?? "") · \(es.count) items · \(meetings.count) meetings")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func card(_ e: Ledger.Entry) -> some View {
        let k = kindStyle(e.kind), on = model.treeNode == e.id
        let flag = model.tree.flag(e.id)
        return Button { model.treeNode = on ? nil : e.id } label: {
            VStack(alignment: .leading, spacing: 4) {
                LangText(text: e.text, enFont: .system(size: 12)) {
                    Text(e.text).font(.system(size: 12.5)).strikethrough(e.status == "done").foregroundStyle(e.status == "done" ? .secondary : .primary)
                }
                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    Text(k.label).foregroundStyle(k.color)
                    Text("\(model.when(e)) · \(model.meetingName(e))").lineLimit(1)
                    let n = Set(([e] + model.folded(under: e)).map(\.meeting_id)).count
                    if n > 1 { Text("· \(n) meetings") }
                }.font(.caption2).foregroundStyle(.secondary)
                if let f = flag { Text("not a risk: \(f.why ?? "deep scan")").font(.caption2).foregroundStyle(.orange) }
                let away = d.edges.filter { ($0.from == e.id || $0.to == e.id) && !(d.placed[$0.from == e.id ? $0.to ?? "" : $0.from ?? ""] ?? []).contains(model.treeTopic ?? "") }.count
                if away > 0 { Label("\(away) links in another topic", systemImage: "arrow.up.right").font(.caption2).foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 10).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay(alignment: .leading) { Rectangle().fill(k.color).frame(width: 3).clipShape(RoundedRectangle(cornerRadius: 2)) }
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(on ? Color.accentColor : Color.primary.opacity(0.1), lineWidth: on ? 2 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(e.status == "done" ? "Reopen" : "Close") { model.setDone(e, e.status != "done") }
        }
        .anchorPreference(key: NodeAnchors.self, value: .bounds) { [e.id: $0] }
        .draggable(e.id) { Label(String(e.text.prefix(60)), systemImage: "square.stack").padding(6).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6)) }
    }
}

/// The chosen entry: its edges (model ones to confirm), reasons, other placements, meetings.
private struct NodeRails: View {
    @ObservedObject var model: HistoryModel
    let d: TreeData
    let e: Ledger.Entry

    var body: some View {
        let k = kindStyle(e.kind)
        let into = d.edges.filter { $0.to == e.id }, out = d.edges.filter { $0.from == e.id }
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("SELECTED · \(k.label.uppercased())").font(.system(size: 10, weight: .bold)).foregroundStyle(k.color)
                    LangText(text: e.text) { Text(e.text).font(.system(size: 13)) }.textSelection(.enabled)
                }
                rail("Blocked by", into.filter { $0.type == "blocks" }, other: \.from)
                if ["karar", "taahhüt", "açık-soru"].contains(e.kind) {
                    zone("Drop a risk or question here: it becomes a blocker", key: "eb:\(e.id)") { model.dropEdge($0, onto: e, type: "blocks") }
                }
                rail("This blocks", out.filter { $0.type == "blocks" }, other: \.to)
                rail("Supporting figures", into.filter { $0.type == "supports" }, other: \.from)
                if e.kind != "sayı" {
                    zone("Drop a figure here: it becomes support", key: "es:\(e.id)") { model.dropEdge($0, onto: e, type: "supports") }
                }
                rail("It supports", out.filter { $0.type == "supports" }, other: \.to)
                let reasons = model.reasons(of: e)
                if !reasons.isEmpty {
                    section("Reason") { ForEach(reasons, id: \.id) { r in Text("\(model.when(r)) · \(r.text)").font(.caption) } }
                }
                let elsewhere = (d.placed[e.id] ?? []).filter { $0 != model.treeTopic }
                if !elsewhere.isEmpty {
                    section("Also elsewhere") { ForEach(Array(elsewhere), id: \.self) { t in
                        Button(d.topicName(t)) { model.treeTopic = t }.buttonStyle(.link).font(.caption)
                    } }
                }
                section("Meetings where it came up") {
                    ForEach(([e] + model.folded(under: e)).sorted { $0.at < $1.at }, id: \.id) { c in
                        Button { model.openMeeting(of: c) } label: {
                            HStack { Text(model.meetingName(c)).lineLimit(1); Spacer(); Text(model.when(c)).foregroundStyle(.secondary) }.font(.caption)
                        }.buttonStyle(.plain)
                    }
                }
                Button(e.status == "done" ? "Reopen" : "Close (done)") { model.setDone(e, e.status != "done") }
                    .buttonStyle(.bordered).controlSize(.small)
                if let t = model.treeTopic, t != Topics.unplaced {
                    Button("Remove from this topic") { model.unplace(e.id) }.buttonStyle(.link).font(.caption)
                        .help("The item isn't deleted; if it has no other topic it goes back to Unplaced, and scans won't put it back here")
                }
            }.padding(14)
        }
    }

    @ViewBuilder private func rail(_ title: String, _ edges: [Topics.Rec], other: KeyPath<Topics.Rec, String?>) -> some View {
        if !edges.isEmpty {
            section(title) {
                ForEach(edges, id: \.id) { x in
                    let o = x[keyPath: other].flatMap { d.byID[$0] }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(o.map { "\(kindStyle($0.kind).label): \($0.text)" } ?? "(deleted item)").font(.caption)
                        if let o, !(d.placed[o.id] ?? []).contains(model.treeTopic ?? "") {
                            Text("→ " + ((d.placed[o.id] ?? []).first.map(d.topicName) ?? "unplaced")).font(.caption2).foregroundStyle(.secondary)
                        }
                        if let w = x.why, x.state == "proposed" { Text(w).font(.caption2).foregroundStyle(.secondary) }
                        HStack(spacing: 6) {
                            if x.state == "proposed" {
                                Button("Confirm") { model.setEdge(x.id, "confirmed") }
                                Button("Wrong") { model.setEdge(x.id, "rejected") }
                            } else { Button("Remove") { model.setEdge(x.id, "rejected") } }
                        }.buttonStyle(.bordered).controlSize(.mini)
                    }
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.15), style: StrokeStyle(lineWidth: 1, dash: x.state == "confirmed" ? [] : [4, 3])))
                }
            }
        }
    }

    private func section<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased()).font(.system(size: 10, weight: .bold)).foregroundStyle(.secondary)
            content()
        }
    }

    private func zone(_ text: String, key: String, _ drop: @escaping ([String]) -> Bool) -> some View {
        let hover = model.dropTarget == key
        return Text(hover ? "Drop" : text).font(.caption2).foregroundStyle(hover ? Color.white : Color.secondary)
            .frame(maxWidth: .infinity, alignment: .leading).padding(7)
            .background(hover ? Color.accentColor.opacity(0.85) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.15), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
            .dropDestination(for: String.self) { ids, _ in drop(ids) } isTargeted: { model.hover(key, $0) }
    }
}
