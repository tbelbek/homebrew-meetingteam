import AppKit
import SwiftUI

/// Floating meeting panel with its own chrome: header (recording dot, elapsed time,
/// meeting, S/M/L, language, hide), one scrollable chat timeline (other side left,
/// the user right, cards as distinct bubbles), status line. Never activates the app.
/// sharingType = .none is meant to keep it out of screen shares — ⚠️ unverified on
/// macOS 27 with ScreenCaptureKit-based sharing; test from a second device.
/// Note: CLT has no SwiftUI macro plugin → no @State anywhere; state lives in the model.
final class LiveOverlay {
    /// Start window's toggle: screenshots and shares may show the panel and bubbles. Off = macOS is asked to hide them.
    static var capturable: Bool { UserDefaults.standard.bool(forKey: "overlayCapturable") }
    func setCapturable(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: "overlayCapturable")
        Toast.capturable = on
        for p in [panel] + bubbles.map(\.panel) { p.sharingType = on ? .readOnly : .none }
    }
    enum Size: String, CaseIterable {
        case small, medium, large
        var frame: NSSize {
            switch self { case .small: NSSize(width: 340, height: 420)
                          case .medium: NSSize(width: 440, height: 600)
                          case .large: NSSize(width: 580, height: 800) }
        }
        var short: String { switch self { case .small: "S"; case .medium: "M"; case .large: "L" } }
    }

    private let panel: Panel
    let model = PanelModel()
    private var hiddenByUser = false          // ✕: cards keep flowing to the tablet, the panel stays closed

    init() {
        let size = Size(rawValue: UserDefaults.standard.string(forKey: "overlaySize") ?? "") ?? .medium
        panel = Panel(contentRect: NSRect(origin: .zero, size: size.frame),
                      styleMask: [.nonactivatingPanel, .borderless, .resizable],
                      backing: .buffered, defer: true)
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isMovableByWindowBackground = true
        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: panel, queue: .main) { [weak self] _ in
            guard let f = self?.panel.frame else { return }
            UserDefaults.standard.set(Double(f.maxX), forKey: "overlayMaxX")
            UserDefaults.standard.set(Double(f.maxY), forKey: "overlayMaxY")
            self?.layoutBubbles()                      // the card stack follows the pill
        }
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.sharingType = LiveOverlay.capturable ? .readOnly : .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.minSize = NSSize(width: 300, height: 300)
        model.size = size
        model.onSize = { [weak self] s in self?.resize(to: s) }
        model.onHide = { [weak self] in self?.hiddenByUser = true; self?.hide() }
        model.onMinimize = { [weak self] m in self?.applyMinimized(m) }
        let host = NSHostingView(rootView: MeetingPanelView(model: model))
        host.wantsLayer = true
        host.layer?.cornerRadius = 14
        host.layer?.masksToBounds = true
        panel.contentView = host
    }

    func show(app: String, title: String?, recordingStart: Date) {
        hiddenByUser = false
        model.items = []
        model.status = nil
        model.paused = false
        model.language = "auto"
        model.lastLine = ""
        hideBubble()
        model.app = app
        model.title = title ?? ""
        model.startedAt = recordingStart
        let f = model.minimized ? Self.mini : model.size.frame
        panel.minSize = model.minimized ? Self.mini : NSSize(width: 300, height: 300)
        // Where the user left it (its top-right corner); default the top-right of the main screen.
        let d = UserDefaults.standard
        if d.object(forKey: "overlayMaxX") != nil {
            let r = NSRect(x: d.double(forKey: "overlayMaxX") - f.width, y: d.double(forKey: "overlayMaxY") - f.height, width: f.width, height: f.height)
            if NSScreen.screens.contains(where: { $0.frame.intersects(r) }) { panel.setFrame(r, display: true) }
            else if let s = NSScreen.main?.visibleFrame {   // that display is gone
                panel.setFrame(NSRect(x: s.maxX - f.width - 16, y: s.maxY - f.height - 16, width: f.width, height: f.height), display: true)
            }
        } else if let s = NSScreen.main?.visibleFrame {
            panel.setFrame(NSRect(x: s.maxX - f.width - 16, y: s.maxY - f.height - 16, width: f.width, height: f.height),
                           display: true)
        }
        panel.orderFrontRegardless()
    }

    func hide() { panel.orderOut(nil); hideBubble() }

    /// Only the window changes size (text stays as it is). The top-right corner stays
    /// put — the panel lives in the top-right — and the result is kept on screen.
    private func resize(to s: Size) {
        UserDefaults.standard.set(s.rawValue, forKey: "overlaySize")
        place(s.frame)
    }

    // MARK: minimized mode: a pill (status + last line); cards pop out of it as a bubble.

    static let mini = NSSize(width: 340, height: 50)
    static let bubbleWidth: CGFloat = 330
    /// Cards popped from the pill, newest first: a new card appears on top and
    /// pushes the previous ones down instead of replacing them; nothing slips by unseen.
    private struct Bubble { let id = UUID(); let panel: Panel; var height: CGFloat; var timer: Timer?; var cardID: String? }
    private var bubbles: [Bubble] = []
    static let maxBubbles = 4
    static let bubbleSeconds: TimeInterval = 45

    private func makeBubblePanel() -> Panel {
        let b = Panel(contentRect: NSRect(x: 0, y: 0, width: Self.bubbleWidth, height: 120),
                      styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        b.level = .floating
        b.isFloatingPanel = true
        b.hidesOnDeactivate = false
        b.becomesKeyOnlyIfNeeded = true
        b.backgroundColor = .clear
        b.isOpaque = false
        b.hasShadow = true
        b.sharingType = LiveOverlay.capturable ? .readOnly : .none
        b.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        return b
    }

    private func applyMinimized(_ m: Bool) {
        if model.persistMinimize { UserDefaults.standard.set(m, forKey: "overlayMinimized") }
        hideBubble()
        panel.minSize = m ? Self.mini : NSSize(width: 300, height: 300)
        place(m ? Self.mini : model.size.frame)
    }

    /// A speech bubble in its own small window under the pill (tail pointing at it),
    /// sized to its content; the pill itself never grows.
    private func bubbleHost(_ item: PanelModel.Item) -> (NSView, CGFloat)? {
        guard case .card(let type) = item.kind else { return nil }
        let view = SpeechBubble(item: item, type: type,
                                research: item.cardID.map { id in { [weak self] in self?.model.research(id); self?.refillResearching(id) } }) { [weak self] in self?.model.setMinimized(false) }
            .frame(width: Self.bubbleWidth)
        let host = NSHostingView(rootView: view)
        let h = min(host.fittingSize.height, 260)
        host.frame = NSRect(x: 0, y: 0, width: Self.bubbleWidth, height: h)
        return (host, h)
    }

    /// The bubble's button turns into "Araştırılıyor" after a click.
    private func refillResearching(_ id: String) {
        guard let bi = bubbles.firstIndex(where: { $0.cardID == id }), let it = model.items.first(where: { $0.cardID == id }) else { return }
        refill(bi, it)
    }

    private func refill(_ i: Int, _ item: PanelModel.Item) {
        guard let (host, h) = bubbleHost(item) else { return }
        bubbles[i].panel.contentView = host
        bubbles[i].height = h
        layoutBubbles()
    }

    private func popUp(_ item: PanelModel.Item) {
        guard let (host, h) = bubbleHost(item) else { return }
        let b = makeBubblePanel()
        b.contentView = host
        // Starts where the newest bubble sits, then the stack slides down to make room.
        b.setFrame(slot(0, height: h), display: true)
        b.alphaValue = 0
        b.orderFrontRegardless()
        var bub = Bubble(panel: b, height: h, cardID: item.cardID)
        let id = bub.id
        bub.timer = Timer.scheduledTimer(withTimeInterval: Self.bubbleSeconds, repeats: false) { [weak self] _ in self?.dropBubble(id) }
        bubbles.insert(bub, at: 0)
        while bubbles.count > Self.maxBubbles { let old = bubbles.removeLast(); old.timer?.invalidate(); old.panel.orderOut(nil) }
        layoutBubbles()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.18; b.animator().alphaValue = 1 }
    }

    /// Frame for the i-th bubble under the pill (or above it when there's no room below).
    private func slot(_ index: Int, height: CGFloat) -> NSRect {
        let p = panel.frame
        let above = bubbles.prefix(index).reduce(CGFloat(0)) { $0 + $1.height + 6 }
        var f = NSRect(x: p.maxX - Self.bubbleWidth, y: p.minY - 2 - above - height, width: Self.bubbleWidth, height: height)
        if let v = (panel.screen ?? NSScreen.main)?.visibleFrame {
            f.origin.x = min(max(f.minX, v.minX), v.maxX - f.width)
            if p.minY - 2 - above - height < v.minY { f.origin.y = p.maxY + 2 + above }   // no room below (this one): stack upwards
        }
        return f
    }

    private func layoutBubbles() {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            for (i, b) in bubbles.enumerated() { b.panel.animator().setFrame(slot(i, height: b.height), display: true) }
        }
    }

    private func dropBubble(_ id: UUID) {
        guard let i = bubbles.firstIndex(where: { $0.id == id }) else { return }
        let b = bubbles.remove(at: i)
        b.timer?.invalidate()
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.18; b.panel.animator().alphaValue = 0 }) { b.panel.orderOut(nil) }
        layoutBubbles()
    }

    private func hideBubble() {
        for b in bubbles { b.timer?.invalidate(); b.panel.orderOut(nil) }
        bubbles = []
    }

    /// Resize keeping the top-right corner, clamped to the visible screen.
    private func place(_ size: NSSize) {
        let old = panel.frame
        var f = NSRect(x: old.maxX - size.width, y: old.maxY - size.height, width: size.width, height: size.height)
        if let v = (panel.screen ?? NSScreen.main)?.visibleFrame {
            f.size.width = min(f.width, v.width); f.size.height = min(f.height, v.height)
        }
        panel.setFrame(f, display: true, animate: true)
    }

    func add(_ l: LiveLine) {
        model.insert(.init(kind: l.channel == "mic" ? .me : l.channel == "room" ? .room : .them, t: l.t0_ms, title: nil,
                           text: l.text, sources: []))
        model.lastLine = Speaker.prefix(l.channel, other: model.otherName) + l.text
    }

    /// A kept frame of shared content as a thumbnail in the flow.
    func addScreen(_ s: ScreenSnap, file: URL) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var item = PanelModel.Item(kind: .screen, t: s.t_ms, title: nil, text: s.text, sources: [])
            item.image = file
            if let src = CGImageSourceCreateWithURL(file as CFURL, nil),
               let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                   kCGImageSourceThumbnailMaxPixelSize: 400] as CFDictionary) {
                item.thumb = NSImage(cgImage: cg, size: .zero)
            }
            DispatchQueue.main.async { self?.model.insert(item) }
        }
    }

    /// `quiet`: into the timeline only (a resumed meeting's earlier cards): no pop-up, no raising the panel.
    func showCard(_ c: Card, quiet: Bool = false) {
        // Two-stage answers: the quick card is upgraded in place when the sourced one arrives.
        if let id = c.id, let i = model.items.firstIndex(where: { $0.cardID == id }) {
            model.items[i].kind = .card(c.type)
            model.items[i].title = c.title
            model.items[i].text = c.body
            model.items[i].sources = c.sources ?? []
            model.items[i].unverified = c.unverified ?? false
            if let bi = bubbles.firstIndex(where: { $0.cardID == id }) { refill(bi, model.items[i]) }   // the bubble shows the sourced answer
            return
        }
        let t = model.items.last?.t ?? 0
        var item = PanelModel.Item(kind: .card(c.type), t: t + 1, title: c.title, text: c.body, sources: c.sources ?? [])
        item.cardID = c.id
        item.unverified = c.unverified ?? false
        item.interrupt = c.interrupt ?? true
        model.insert(item)
        if quiet { return }
        // Minimized: every card pops (stacked), so nothing slips by unseen.
        if model.minimized && !hiddenByUser && c.type != "yer-imi" { popUp(item) }
        guard item.interrupt else { return }          // minutes-only cards don't raise the hidden panel
        if !panel.isVisible && !hiddenByUser { panel.orderFrontRegardless() }
    }

    func status(_ s: String?) { model.status = s }
}

/// Borderless panels refuse key status by default; buttons inside still need clicks.
final class Panel: NSPanel {
    override var canBecomeKey: Bool { true }
}

final class PanelModel: ObservableObject {
    struct Item: Identifiable {
        enum Kind: Equatable { case me, them, room, card(String), screen }
        let id = UUID()
        var showLabel = true                  // first of a run of the same speaker (computed at insert)
        var kind: Kind
        let t: Int
        var title: String?
        var text: String
        var sources: [String]
        var cardID: String? = nil
        var unverified = false
        var interrupt = true
        var feedback: Bool? = nil             // true 👍, false 👎
        var researching = false               // a "Claude ile araştır" session was opened for it
        var image: URL? = nil                 // .screen: the kept frame (frames/NNNN.jpg)
        var thumb: NSImage? = nil             // .screen: decoded once, off the main thread
    }
    @Published var items: [Item] = []
    @Published var status: String?
    @Published var app = ""
    @Published var title = ""
    @Published var startedAt = Date()
    @Published var size: LiveOverlay.Size = .medium
    @Published var language: String = LiveTranscriber.language
    @Published var minimized = UserDefaults.standard.bool(forKey: "overlayMinimized")
    @Published var lastLine = ""
    @Published var otherName: String?          // 1:1: the other side's first name
    @Published var paused = false              // the panel says so too, not only the menu bar
    @Published var call = false                // a call: the two channel toggles show
    @Published var mutedSystem = false         // "toplantı sesini alma"
    @Published var mutedMic = false            // "mikrofonu alma"
    var onMute: ((String) -> Void)?            // "system" | "mic": toggle that channel
    @Published var scenario = "online"         // Recorder.Scenario raw value
    var onScenario: ((String) -> Void)?
    let meter = LevelMeter()                   // its own object: 8 Hz updates mustn't redraw the whole panel
    var onMinimize: ((Bool) -> Void)?
    var onEnd: (() -> Void)?
    var onFeedback: ((String, Bool) -> Void)?
    var onResearch: ((String) -> Void)?

    /// "Claude ile araştır": opens a research session for this card (once).
    func research(_ cardID: String) {
        guard let i = items.firstIndex(where: { $0.cardID == cardID }), !items[i].researching else { return }
        items[i].researching = true
        onResearch?(cardID)
    }

    func giveFeedback(_ cardID: String, up: Bool) {
        if let i = items.firstIndex(where: { $0.cardID == cardID }) { items[i].feedback = up }
        onFeedback?(cardID, up)
    }
    /// Seconds until the meeting ends on its own (signals gone), nil while it's fully on.
    @Published var endingIn: Int?
    var follow = true
    var onSize: ((LiveOverlay.Size) -> Void)?
    var onHide: (() -> Void)?

    /// Fixed: S/M/L change the window, not the text.
    let font: CGFloat = 13

    func setSize(_ s: LiveOverlay.Size) { size = s; onSize?(s) }
    /// false while meetingd itself shrinks the panel (screen share): the user's own choice is what persists.
    var persistMinimize = true
    func setMinimized(_ m: Bool, persist: Bool = true) {
        persistMinimize = persist
        minimized = m
        if !m { follow = true }               // the timeline is rebuilt at the top; resume following
        onMinimize?(m)
    }
    var onLanguage: ((String) -> Void)?
    func setLanguage(_ l: String) { language = l; onLanguage?(l) }

    /// Lines arrive per channel and slightly out of order: keep time order.
    func insert(_ i: Item) {
        let idx = items.lastIndex { $0.t <= i.t }.map { $0 + 1 } ?? 0
        var item = i
        item.showLabel = idx == 0 || items[idx - 1].kind != item.kind
        items.insert(item, at: idx)
        if idx + 1 < items.count { items[idx + 1].showLabel = items[idx + 1].kind != item.kind }
    }
}

// MARK: - Views

/// Live input levels, 0…1 per channel (mic, other side; in person just the room).
final class LevelMeter: ObservableObject { @Published var levels: [Float] = [] }

/// "Is sound arriving?": three spectrum-like bars per channel, moving with the level.
private struct LevelBars: View {
    @ObservedObject var meter: LevelMeter
    var body: some View {
        HStack(spacing: 5) {
            ForEach(Array(meter.levels.enumerated()), id: \.offset) { i, level in
                HStack(alignment: .center, spacing: 1.5) {
                    ForEach([0.6, 1.0, 0.75], id: \.self) { shape in
                        Capsule().fill(i == 0 ? Color.white.opacity(0.85) : Theme.me)
                            .frame(width: 2.5, height: 2 + 10 * CGFloat(level) * shape)
                    }
                }
                .frame(height: 12)
                .animation(.easeOut(duration: 0.12), value: level)
            }
        }
        .fixedSize()
        .help(meter.levels.count > 1 ? "Incoming audio · white: mic, blue: other side" : "Incoming audio · room mic")
    }
}

private enum Theme {
    static let me = Color(red: 0.20, green: 0.45, blue: 0.95)
    static let them = Color.white.opacity(0.10)
    static let rec = Color(red: 1.0, green: 0.27, blue: 0.27)
}

struct MeetingPanelView: View {
    @ObservedObject var model: PanelModel

    var body: some View {
        Group {
            if model.minimized { MiniView(model: model) } else { full }
        }
        .background(VisualEffect())
        // Drag from anywhere that isn't a control (the pill can sit over a browser's top bar).
        .gesture(WindowDragGesture())
        .environment(\.colorScheme, .dark)
    }

    private var full: some View {
        VStack(spacing: 0) {
            Header(model: model)
            Divider().overlay(Color.white.opacity(0.08))
            timeline
            if let s = model.status { StatusBar(text: s, font: model.font) }
        }
    }

    private var timeline: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if model.items.isEmpty { EmptyHint(font: model.font) }
                    ForEach(model.items) { item in
                        Row(item: item, showLabel: item.showLabel, font: model.font, base: model.startedAt, model: model)
                            .id(item.id)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                        .onAppear { model.follow = true }
                        .onDisappear { model.follow = false }
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
            }
            .onChange(of: model.items.count) { _, _ in
                if model.follow { withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) } }
            }
        }
    }
}

private struct Header: View {
    @ObservedObject var model: PanelModel

    /// Two rows so it fits at S (340 pt): status + window controls, then meeting + language.
    /// Every control is fixedSize; only the meeting title truncates.
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                Circle().fill(model.paused ? Color.orange : Theme.rec).frame(width: 8, height: 8)
                    .shadow(color: (model.paused ? Color.orange : Theme.rec).opacity(0.8), radius: 4)
                if model.paused {
                    Text("PAUSED").font(.system(size: 10, weight: .bold)).foregroundStyle(.orange).fixedSize()
                } else if let left = model.endingIn {
                    Text("ENDING \(left / 60):\(String(format: "%02d", left % 60))")
                        .font(.system(size: 10, weight: .bold).monospacedDigit()).foregroundStyle(.orange).fixedSize()
                } else {
                    Text("REC").font(.system(size: 10, weight: .bold)).foregroundStyle(Theme.rec).fixedSize()
                }
                LevelBars(meter: model.meter)
                SwiftUI.TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    Text(Self.elapsed(from: model.startedAt, to: ctx.date))
                        .font(.system(size: 11, weight: .medium).monospacedDigit()).foregroundStyle(.secondary)
                        .fixedSize()
                }
                Text(model.app).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Segmented(options: LiveOverlay.Size.allCases.map { ($0.rawValue, $0.short) }, selected: model.size.rawValue) {
                    if let s = LiveOverlay.Size(rawValue: $0) { model.setSize(s) }
                }
                .fixedSize()
                .help("Window size")
                if model.call {
                    Menu {
                        ForEach([("room", "In person (single mic)"), ("online", "Online (me + meeting audio)"), ("roomOnline", "Room + online (audio on another device)")], id: \.0) { s in
                            Button { model.onScenario?(s.0) } label: { Label(s.1, systemImage: model.scenario == s.0 ? "checkmark" : "") }
                        }
                    } label: {
                        Image(systemName: model.scenario == "online" ? "video.fill" : model.scenario == "room" ? "person.3.fill" : "rectangle.inset.filled.and.person.filled")
                            .font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().frame(width: 20, height: 20)
                    .background(Color.white.opacity(0.08), in: Circle()).help("Scenario: in person / online / room + online")
                    channelToggle("system", off: model.mutedSystem, on: "speaker.wave.2.fill", offIcon: "speaker.slash.fill",
                                  help: model.mutedSystem ? "Computer/meeting audio is muted — click to capture again" : "Stop capturing computer/meeting audio")
                    channelToggle("mic", off: model.mutedMic, on: "mic.fill", offIcon: "mic.slash.fill",
                                  help: model.mutedMic ? "Mic is muted — click to capture again" : "Stop capturing the mic")
                }
                Button(action: { model.onEnd?() }) {
                    Image(systemName: "stop.fill").font(.system(size: 8, weight: .bold)).foregroundStyle(Theme.rec)
                        .frame(width: 20, height: 20).background(Theme.rec.opacity(0.15), in: Circle())
                }
                .buttonStyle(.plain).help("End meeting (stop recording now, without waiting)")
                Button(action: { model.setMinimized(true) }) {
                    Image(systemName: "minus").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                        .frame(width: 20, height: 20).background(Color.white.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain).help("Minimize (transcript continues, cards appear as bubbles)")
                Button(action: { model.onHide?() }) {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                        .frame(width: 20, height: 20).background(Color.white.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain).help("Hide panel (recording continues)")
            }
            HStack(spacing: 8) {
                Text(model.title.isEmpty ? "Meeting" : model.title)
                    .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.white)
                    .lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if Team.personal {
                // Fixed language is ~2× faster than auto (EN 1.1 s vs 2.0 s per chunk); AUTO = detect.
                Segmented(options: [("tr", "🇹🇷 TR"), ("en", "🇬🇧 EN"), ("auto", "AUTO")], selected: model.language,
                          big: true) { model.setLanguage($0) }
                    .fixedSize()
                    .help("Language: fixed TR/EN is faster, AUTO is for mixed-language meetings")
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
    }

    static func elapsed(from a: Date, to b: Date) -> String {
        let s = max(0, Int(b.timeIntervalSince(a)))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%02d:%02d", s / 60, s % 60)
    }
}

/// Minimized: one line (recording + last thing said); a card pops out underneath.
/// Click anywhere to bring the full panel back.
private struct MiniView: View {
    @ObservedObject var model: PanelModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Circle().fill(model.paused ? Color.orange : Theme.rec).frame(width: 8, height: 8)
                    .shadow(color: (model.paused ? Color.orange : Theme.rec).opacity(0.8), radius: 4)
                if model.paused {
                    Text("paused").font(.system(size: 10, weight: .bold)).foregroundStyle(.orange)
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(Color.orange.opacity(0.15), in: Capsule()).fixedSize()
                } else {
                    LevelBars(meter: model.meter)
                }
                SwiftUI.TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    Text(Header.elapsed(from: model.startedAt, to: ctx.date))
                        .font(.system(size: 11, weight: .semibold).monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                }
                if let left = model.endingIn {
                    Text("bitiyor \(left / 60):\(String(format: "%02d", left % 60))")
                        .font(.system(size: 10, weight: .bold).monospacedDigit()).foregroundStyle(.orange)
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(Color.orange.opacity(0.15), in: Capsule()).fixedSize()
                }
                Text(model.lastLine.isEmpty ? "Listening…" : model.lastLine)
                    .font(.system(size: 12)).foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1).truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let st = model.status, !model.paused {   // the pause text read "bakıyor" here
                    let done = st.hasPrefix("✓")
                    let tint: Color = done ? .green : .yellow
                    HStack(spacing: 4) {
                        Image(systemName: done ? "checkmark.circle.fill"
                              : st.hasPrefix("değerlendir") || st.hasPrefix("evaluat") ? "sparkle.magnifyingglass" : "magnifyingglass")
                            .font(.system(size: 11, weight: .bold)).foregroundStyle(tint)
                        Text(done ? "nothing new" : Self.short(st)).font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(tint).lineLimit(1).fixedSize()
                    }
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(tint.opacity(0.15), in: Capsule())
                }
                Button(action: { model.setMinimized(false) }) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20).background(Color.white.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain).help("Open panel")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 12)
        .contentShape(Rectangle())
    }

    /// "bakıyorum: atlassian-acme__searchJiraIssuesUsingJql" → "Jira"
    static func short(_ s: String) -> String {
        let l = s.lowercased()
        if l.hasPrefix("değerlendir") || l.hasPrefix("evaluat") { return "evaluating" }
        for (k, v) in [("jira", "Jira"), ("confluence", "Confluence"), ("qmd", "notes"), ("slack", "Slack"),
                       ("granola", "Granola"), ("gmail", "Gmail"), ("calendar", "Calendar"), ("drive", "Drive"),
                       ("read", "file"), ("opus", "Opus")] where l.contains(k) { return "looking: \(v)" }
        return "looking"
    }
}

/// Card as a speech bubble: tail at the top-right pointing up at the pill. Click → full panel.
private struct SpeechBubble: View {
    let item: PanelModel.Item
    let type: String
    var research: (() -> Void)? = nil
    let open: () -> Void

    var body: some View {
        let (tint, icon, label) = CardView.style(type)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 11, weight: .semibold))
                Text(label).font(.system(size: 9.5, weight: .bold)).tracking(0.6)
            }
            .foregroundStyle(tint)
            if let t = item.title {
                Text(t).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(item.text).font(.system(size: 12)).foregroundStyle(.white.opacity(0.85))
                .lineLimit(5).fixedSize(horizontal: false, vertical: true)
            if let s = item.sources.first {
                Text(CardView.shorten(s)).font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.55)).lineLimit(1).truncationMode(.middle)
            }
            if let research, item.cardID != nil {
                Button(action: research) {
                    Label(item.researching ? "Researching" : "Research with Claude",
                          systemImage: item.researching ? "checkmark.circle" : "sparkle.magnifyingglass")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(Color.accentColor.opacity(item.researching ? 0.15 : 0.85), in: Capsule())
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain).disabled(item.researching).padding(.top, 2)
            }
        }
        .padding(.horizontal, 12).padding(.top, 9 + BubbleShape.tail).padding(.bottom, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BubbleShape().fill(Color(white: 0.13).opacity(0.97)))
        .overlay(BubbleShape().stroke(tint.opacity(0.7), lineWidth: 1))
        .contentShape(BubbleShape())
        .onTapGesture(perform: open)
        .environment(\.colorScheme, .dark)
    }
}

/// Rounded rectangle with a small tail on the top edge, near the right corner.
private struct BubbleShape: Shape {
    static let tail: CGFloat = 8
    func path(in r: CGRect) -> Path {
        let t = Self.tail, rad: CGFloat = 12
        // One continuous outline (so the stroke doesn't cross the tail's base).
        let top = r.minY + t, x = r.maxX - 34
        var p = Path()
        p.move(to: CGPoint(x: r.minX + rad, y: top))
        p.addLine(to: CGPoint(x: x - t, y: top))
        p.addLine(to: CGPoint(x: x, y: r.minY))
        p.addLine(to: CGPoint(x: x + t, y: top))
        p.addArc(tangent1End: CGPoint(x: r.maxX, y: top), tangent2End: CGPoint(x: r.maxX, y: r.maxY), radius: rad)
        p.addArc(tangent1End: CGPoint(x: r.maxX, y: r.maxY), tangent2End: CGPoint(x: r.minX, y: r.maxY), radius: rad)
        p.addArc(tangent1End: CGPoint(x: r.minX, y: r.maxY), tangent2End: CGPoint(x: r.minX, y: top), radius: rad)
        p.addArc(tangent1End: CGPoint(x: r.minX, y: top), tangent2End: CGPoint(x: r.minX + rad, y: top), radius: rad)
        p.closeSubpath()
        return p
    }
}

private struct Segmented: View {
    let options: [(String, String)]
    let selected: String
    var big = false
    let pick: (String) -> Void

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.0) { key, label in
                Button(action: { pick(key) }) {
                    Text(label).font(.system(size: big ? 12 : 10, weight: .semibold))
                        .foregroundStyle(key == selected ? .white : .secondary)
                        .padding(.horizontal, big ? 9 : 7).padding(.vertical, big ? 5 : 3)
                        .background(key == selected ? (big ? Color.accentColor.opacity(0.85) : Color.white.opacity(0.18)) : .clear,
                                    in: RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
    }
}

private struct Row: View {
    let item: PanelModel.Item
    let showLabel: Bool
    let font: CGFloat
    let base: Date                       // recording start: t0_ms + base = local time
    var model: PanelModel? = nil

    var body: some View {
        switch item.kind {
        case .me: bubble(name: "You", bg: Theme.me, trailing: true)
        case .them: bubble(name: model?.otherName ?? "Them", bg: Theme.them, trailing: false)
        case .room: bubble(name: "Room", bg: Theme.them, trailing: false)
        case .card(let type): CardView(item: item, type: type, font: font, model: model).padding(.vertical, 6)
        case .screen: ScreenThumb(item: item, font: font, base: base).padding(.vertical, 4)
        }
    }

    private func bubble(name: String, bg: Color, trailing: Bool) -> some View {
        VStack(alignment: trailing ? .trailing : .leading, spacing: 2) {
            if showLabel {
                HStack(spacing: 4) {
                    Text(name).font(.system(size: font - 3, weight: .semibold)).foregroundStyle(.secondary)
                    Text("\(Self.stamp(item.t)) · \(Self.clock(base, item.t))")
                        .font(.system(size: font - 3).monospacedDigit()).foregroundStyle(.tertiary)
                }
                .padding(.top, 6).padding(.horizontal, 4)
            }
            Text(item.text)
                .font(.system(size: font))
                .foregroundStyle(.white)
                .textSelection(.enabled)
                .padding(.horizontal, 11).padding(.vertical, 7)
                .background(bg, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .frame(maxWidth: .infinity, alignment: trailing ? .trailing : .leading)
        .padding(trailing ? .leading : .trailing, 36)
    }

    static func stamp(_ ms: Int) -> String { String(format: "%02d:%02d", ms / 60000, ms / 1000 % 60) }
    private static let clockFmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()
    static func clock(_ base: Date, _ ms: Int) -> String { clockFmt.string(from: base.addingTimeInterval(Double(ms) / 1000)) }
}

private struct CardView: View {
    let item: PanelModel.Item
    let type: String
    let font: CGFloat
    var model: PanelModel? = nil

    var body: some View {
        let (tint, icon, label) = Self.style(type)
        HStack(alignment: .top, spacing: 0) {
            Rectangle().fill(tint).frame(width: 3)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    Image(systemName: icon).font(.system(size: font - 2, weight: .semibold))
                    Text(label).font(.system(size: font - 4, weight: .bold)).tracking(0.6)
                    Spacer(minLength: 4)
                    Button(action: {   // copy: one click
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString([item.title, item.text].compactMap { $0 }.joined(separator: "\n"), forType: .string)
                    }) {
                        Image(systemName: "doc.on.doc").font(.system(size: font - 3)).foregroundStyle(.white.opacity(0.45))
                    }.buttonStyle(.plain).help("Kopyala")
                }
                .foregroundStyle(tint)
                if item.unverified {
                    Text("UNVERIFIED · looking for a source").font(.system(size: font - 4, weight: .semibold))
                        .foregroundStyle(.orange).padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Color.orange.opacity(0.15), in: Capsule())
                }
                if let t = item.title {
                    Text(t).font(.system(size: font + 0.5, weight: .semibold)).foregroundStyle(.white)
                }
                Text(item.text).font(.system(size: font - 0.5)).foregroundStyle(.white.opacity(0.85))
                    .fixedSize(horizontal: false, vertical: true)
                if !item.sources.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(item.sources.prefix(3), id: \.self) { s in
                            Text(Self.shorten(s))
                                .font(.system(size: font - 3.5, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.6))
                                .lineLimit(1).truncationMode(.middle)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 4))
                        }
                    }
                    .padding(.top, 2)
                }
                if let id = item.cardID, let model {
                    // Feedback drives the quality metric (👍 rate on interrupting cards).
                    HStack(spacing: 8) {
                        Button(action: { model.research(id) }) {
                            Label(item.researching ? (Team.personal ? "Researching — on the tablet / in Claude" : "Researching — opens when ready") : "Research with Claude",
                                  systemImage: item.researching ? "checkmark.circle" : "sparkle.magnifyingglass")
                                .font(.system(size: font - 3, weight: .semibold))
                                .foregroundStyle(item.researching ? Color.white.opacity(0.45) : Color.accentColor)
                        }
                        .buttonStyle(.plain).disabled(item.researching)
                        .help("Research this card's topic with sources in a separate Claude session; you can ask follow-ups there")
                        Spacer()
                        ForEach([true, false], id: \.self) { up in
                            Button(action: { model.giveFeedback(id, up: up) }) {
                                Image(systemName: up ? "hand.thumbsup.fill" : "hand.thumbsdown.fill")
                                    .font(.system(size: font - 3))
                                    .foregroundStyle(item.feedback == up ? (up ? Color.green : Color.red) : Color.white.opacity(0.35))
                            }
                            .buttonStyle(.plain).help(up ? "Helpful" : "Wrong / unnecessary")
                        }
                    }
                }
            }
            .padding(.horizontal, 11).padding(.vertical, 9)
            Spacer(minLength: 0)
        }
        .textSelection(.enabled)
        .background(tint.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(tint.opacity(0.25), lineWidth: 1))
    }

    /// "/Users/alex/Repos/x/y.md:12" → "x/y.md:12"; URLs keep host + tail.
    static func shorten(_ s: String) -> String {
        s.replacingOccurrences(of: Brain.home + "/Repos/", with: "")
            .replacingOccurrences(of: "qmd://", with: "")
            .replacingOccurrences(of: "https://", with: "")
    }

    static func style(_ type: String) -> (Color, String, String) {
        switch type {
        case "sana-soruldu": (.orange, "questionmark.bubble.fill", "ASKED OF YOU")
        case "yanıt": (.green, "checkmark.seal.fill", "ANSWER")
        case "çelişki": (.red, "exclamationmark.triangle.fill", "CONTRADICTION")
        case "risk": (.pink, "flame.fill", "RISK")
        case "önemli": (.yellow, "star.fill", "IMPORTANT")
        case "aksiyon": (.cyan, "checklist", "ACTION")
        case "derin": (.purple, "brain.head.profile", "DEEP ANALYSIS")
        case "sor": (.teal, "bubble.left.and.text.bubble.right.fill", "ASK THIS")
        case "yer-imi": (.indigo, "bookmark.fill", "BOOKMARK")
        default: (.mint, "arrow.turn.down.right", "LOOK HERE")
        }
    }
}

private struct StatusBar: View {
    let text: String
    let font: CGFloat
    var body: some View {
        let done = text.hasPrefix("✓")
        HStack(spacing: 7) {
            if done { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
            else { ProgressView().controlSize(.mini) }
            Text(done ? String(text.dropFirst(2)) : text).font(.system(size: font - 2, weight: .medium))
                .foregroundStyle(done ? Color.green.opacity(0.9) : Color.yellow.opacity(0.9))
            Spacer()
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Color.black.opacity(0.25))
    }
}

private struct EmptyHint: View {
    let font: CGFloat
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Listening", systemImage: "waveform").font(.system(size: font, weight: .semibold))
            Text("I'll look things up when a question comes up. Manually: ⌃⌥⌘ + M (last 60 s).")
                .font(.system(size: font - 1.5)).foregroundStyle(.secondary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// Dark translucent glass behind everything.
private struct VisualEffect: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .hudWindow
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

/// Shared-screen frame: a small thumbnail with its time and first OCR line; click opens the full image.
private struct ScreenThumb: View {
    let item: PanelModel.Item
    let font: CGFloat
    let base: Date

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Group {
                if let image = item.thumb { Image(nsImage: image).resizable().aspectRatio(contentMode: .fit) }
                else { Color.white.opacity(0.06) }
            }
            .frame(width: 150, height: 85)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Color.white.opacity(0.15), lineWidth: 1))
            VStack(alignment: .leading, spacing: 3) {
                Label("Ekran · \(Self.clock.string(from: base.addingTimeInterval(Double(item.t) / 1000)))", systemImage: "rectangle.on.rectangle")
                    .font(.system(size: font - 3, weight: .semibold)).foregroundStyle(.white.opacity(0.6))
                Text(item.text.split(separator: "\n").first.map(String.init) ?? "(frame without text)")
                    .font(.system(size: font - 2)).foregroundStyle(.white.opacity(0.8)).lineLimit(3)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .onTapGesture { if let u = item.image { NSWorkspace.shared.open(u) } }
        .help("Open full size")
    }
    static let clock: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()
}

extension Header {
    /// A call's channel on/off (a second laptop on the same call in the room would be heard twice).
    /// Off: struck through, red.
    func channelToggle(_ ch: String, off: Bool, on: String, offIcon: String, help: String) -> some View {
        Button(action: { model.onMute?(ch) }) {
            Image(systemName: off ? offIcon : on).font(.system(size: 9, weight: .bold))
                .foregroundStyle(off ? Theme.rec : Color.secondary)
                .frame(width: 20, height: 20).background(off ? Theme.rec.opacity(0.15) : Color.white.opacity(0.08), in: Circle())
        }
        .buttonStyle(.plain).help(help)
    }
}
