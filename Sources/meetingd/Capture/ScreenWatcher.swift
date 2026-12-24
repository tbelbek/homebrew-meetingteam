import Foundation
import AppKit
import CoreMedia
import CoreImage
import Vision
import ImageIO
import UniformTypeIdentifiers
import ScreenCaptureKit

struct ScreenSnap: Codable {
    let t_ms: Int
    let file: String
    let text: String
}

/// Shared content, frame by frame (see process()). Kept frames go to frames/NNNN.jpg +
/// screen.jsonl (local; audio-retention rules apply; the final pass copies them next to the
/// exported transcript); their OCR text feeds the brain's next evaluation.
final class ScreenWatcher {
    private let dir: URL
    private let startTime: CFTimeInterval
    private let queue = DispatchQueue(label: "meetingd.screen", qos: .utility)
    private let busyLock = NSLock()
    private var busy = false                 // guarded by busyLock: drop frames while one is processed
    private var lastThumb: [UInt8] = []      // queue only
    private var lastWords: Set<String> = []  // queue only
    private var count = 0                    // queue only
    private var lastOCR = Int.min / 2        // queue only; frame time (ms), not wall clock
    private var lastKept = Int.min / 2       // queue only; frame time (ms)
    private var forced = false               // queue only: the user is presenting (AX)
    static let softCap = 900                 // after this, at most one frame per 10 s
    static let hardCap = 1500                // ~150 KB each
    private var lastPictureOnly = Int.min / 2  // queue only: frame time of the last text-less "big change" keep
    private var pending: (px: CVPixelBuffer, thumb: [UInt8], t: Int, d: Double)?   // queue only: a new view waiting to settle
    private var lastMoving = Int.min / 2       // queue only: last frame that changed (a view still moving)
    private let ctx = CIContext()
    var onSnap: ((ScreenSnap) -> Void)?      // main thread

    init(dir: URL, startTime: CFTimeInterval) {
        self.dir = dir
        self.startTime = startTime
        try? FileManager.default.createDirectory(at: dir.appendingPathComponent("frames"), withIntermediateDirectories: true)
        // A resumed recording: frame numbers continue (0001.jpg… must not be overwritten).
        count = ((try? String(contentsOf: dir.appendingPathComponent("screen.jsonl"), encoding: .utf8)) ?? "")
            .split(separator: "\n").count
    }

    /// From the SCK queue. Drops the frame if the previous one is still being processed.
    private let pauseLock = NSLock()
    private var _paused = false
    var paused: Bool {
        get { pauseLock.lock(); defer { pauseLock.unlock() }; return _paused }
        set { pauseLock.lock(); _paused = newValue; pauseLock.unlock() }
    }

    func frame(_ sb: CMSampleBuffer) {
        if paused { return }
        guard let px = sb.imageBuffer else { return }
        let pts = sb.presentationTimeStamp
        let t = Int(((pts.isValid ? pts.seconds : CACurrentMediaTime()) - startTime) * 1000)
        busyLock.lock()
        if busy { busyLock.unlock(); return }        // drop, don't queue pixel buffers
        busy = true
        busyLock.unlock()
        queue.async { [self] in
            process(px, t: max(0, t))
            busyLock.lock(); busy = false; busyLock.unlock()
        }
    }

    /// Goal: nothing shared may be lost — every distinct frame of the
    /// shared content, so the talk around it makes sense later. Not a screen recording.
    /// No OCR here: Vision's text recognizer can hang in a semaphore wait, and with this queue inside
    /// it every later frame is dropped without a log line. Every visibly
    /// different frame is saved; its text is read afterwards. Measured on a Meet
    /// gallery: camera tiles alone move ≤ 15 % of the cells, a slide coming up 87 %.
    private func process(_ px: CVPixelBuffer, t: Int) {
        guard count < Self.hardCap else { return }
        let thumb = Self.thumbnail(px)
        // A blank frame (a tab closing/switching, the window redrawing) is never shared content.
        if let lo = thumb.min(), let hi = thumb.max(), Int(hi) - Int(lo) < 10 { return }
        // A new view is kept once it settles (a board panned for minutes gave
        // a frame every 2 s). Frames come at 1 fps: the next one within 6 % = it held still ≥ 1 s.
        // Settled views ≥ 5 s apart unless the change is big (a camera strip that holds still isn't a slide).
        func due(_ p: (px: CVPixelBuffer, thumb: [UInt8], t: Int, d: Double)) -> Bool { t - lastKept >= 5000 || p.d > 15 }
        if let p = pending {
            if Self.diff(thumb, p.thumb) < 6 {
                if t - p.t >= 1000, due(p) { pending = nil; keep(px, t: t, text: "", words: [], thumb: thumb) }
                return
            }
            // Moved on. A static screen sends no frames: if this view was up ≥ 1.5 s it settled unseen.
            pending = nil
            lastMoving = t
            if t - p.t >= 1500, due(p) { keep(p.px, t: p.t, text: "", words: [], thumb: p.thumb) }
        }
        let d = lastThumb.isEmpty ? 100 : Self.diff(thumb, lastThumb)     // % of cells changed since the last kept frame
        // 6 %: two text slides of one template differ by ~7 % (selftest); camera tiles are left to the settle rule.
        guard d > 6 else { return }
        // Never settles (panning, zooming, a video): one frame per 15 s (past the soft cap, per 60 s).
        if t - lastKept >= (count < Self.softCap ? 15_000 : 60_000), t - lastMoving < 1500 {
            lastMoving = t; keep(px, t: t, text: "", words: [], thumb: thumb); return
        }
        lastMoving = t
        pending = (px, thumb, t, d)
    }

    /// Recording ends: the view on screen at the end is kept too.
    func flush() {
        queue.sync {
            guard let p = pending else { return }
            pending = nil
            keep(p.px, t: p.t, text: "", words: [], thumb: p.thumb)
        }
    }

    /// Tests: run one frame synchronously; returns how many frames are kept so far.
    func feedForTest(_ px: CVPixelBuffer, t: Int) -> Int { queue.sync { process(px, t: t); return count } }

    /// The user started/stopped presenting: a session regardless of text.
    func setPresenting(_ on: Bool) { queue.async { self.forced = on } }

    static func jaccard(_ a: Set<String>, _ b: Set<String>) -> Double {
        if a.isEmpty && b.isEmpty { return 1 }
        return Double(a.intersection(b).count) / Double(a.union(b).count)
    }

    private func keep(_ px: CVPixelBuffer, t: Int, text: String, words: Set<String>, thumb: [UInt8]) {
        lastThumb = thumb
        lastWords = words
        lastKept = t
        count += 1
        let name = String(format: "frames/%04d.jpg", count)
        save(px, to: dir.appendingPathComponent(name))
        let snap = ScreenSnap(t_ms: t, file: name, text: text)
        if var d = try? JSONEncoder().encode(snap) {
            d.append(0x0A)
            let url = dir.appendingPathComponent("screen.jsonl")
            if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(d); try? h.close() }
            else { try? d.write(to: url) }
        }
        if count == 1 || count % 20 == 0 { Log.line("ekran: \(count) kare (son: \(words.count) kelime)") }
        DispatchQueue.main.async { self.onSnap?(snap) }
    }

    /// 64×36 grid of *average* luminance per cell (every 4th pixel of the cell): a single
    /// sample per cell missed thin text strokes, so text appearing on a white slide looked
    /// like no change at all (caught by the selftest).
    static func thumbnail(_ px: CVPixelBuffer) -> [UInt8] {
        CVPixelBufferLockBaseAddress(px, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(px, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(px) else { return [] }
        let w = CVPixelBufferGetWidth(px), h = CVPixelBufferGetHeight(px), row = CVPixelBufferGetBytesPerRow(px)
        let p = base.assumingMemoryBound(to: UInt8.self)
        var out = [UInt8](repeating: 0, count: 64 * 36)
        for gy in 0..<36 {
            let y0 = gy * h / 36, y1 = max(y0 + 1, (gy + 1) * h / 36)
            for gx in 0..<64 {
                let x0 = gx * w / 64, x1 = max(x0 + 1, (gx + 1) * w / 64)
                var sum = 0, n = 0
                var y = y0
                while y < y1 {
                    var x = x0
                    while x < x1 {
                        let o = y * row + x * 4                       // BGRA
                        sum += (Int(p[o]) + Int(p[o + 1]) * 2 + Int(p[o + 2])) / 4
                        n += 1
                        x += 4
                    }
                    y += 4
                }
                out[gy * 64 + gx] = UInt8(sum / max(n, 1))
            }
        }
        return out
    }

    /// Percentage of grid cells whose average luminance moved by more than 6 (0–100).
    static func diff(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 100 }
        let changed = zip(a, b).filter { abs(Int($0.0) - Int($0.1)) > 6 }.count
        return Double(changed) * 100 / Double(a.count)
    }

    static func ocr(_ px: CVPixelBuffer) -> String {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.recognitionLanguages = ["tr-TR", "en-US"]
        req.usesLanguageCorrection = true
        try? VNImageRequestHandler(cvPixelBuffer: px, options: [:]).perform([req])
        return (req.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }

    private func save(_ px: CVPixelBuffer, to url: URL, maxSide: CGFloat = 0) {
        var img = CIImage(cvPixelBuffer: px)
        if maxSide > 0 {
            let s = maxSide / max(img.extent.width, img.extent.height)
            if s < 1 { img = img.transformed(by: CGAffineTransform(scaleX: s, y: s)) }
        }
        guard let cg = ctx.createCGImage(img, from: img.extent),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
        CGImageDestinationFinalize(dest)
    }
}


/// Its own SCStream (frames only, 1 fps, 1280 px long edge), so switching what's captured
/// never touches the audio stream. Target: the meeting app's windows (others' shares show
/// there), or the whole screen minus meetingd while the user shares (Teams shrinks to a bar
/// and the shared content isn't in its window).
final class ScreenCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "meetingd.sck.screen")
    private var prefixes: [String] = []
    /// Browser calls: only the window whose title is the call (its tab in front) is captured,
    /// and frames are dropped while another tab is in front. With the whole
    /// browser as the target, unrelated private windows would be OCR'd and sent to the brain.
    static let browserPrefixes = ["com.google.Chrome", "com.brave.Browser", "com.apple.Safari", "com.apple.WebKit"]
    /// The same pattern detection uses (a Teams web calendar meeting titled by its own name was
    /// detected but never captured when the two patterns had drifted apart).
    static let callTitle = AXProbe.callPattern
    private var isBrowser: Bool { prefixes.contains { p in Self.browserPrefixes.contains(where: p.hasPrefix) } }
    /// Teams desktop: the call has its own window ("Meeting with X | tenant | mail", "Meet now");
    /// the main window holds chats, which must not be OCR'd either.
    /// + a calendar meeting's window titled by its own name, "<name> | <tenant domain> | <account>"
    /// ("Search Page - Login Akışı | globex.com | …"), Teams' own sections excluded.
    static let teamsCallTitle = #"^(Meeting|Meet now|Call with|Toplantı|Görüşme|Arama)|^(?!(?:Chat|Sohbet|Activity|Etkinlik|Calendar|Takvim|Calls|Aramalar|Teams|Ekipler|Files|Dosyalar|OneDrive|Apps|Uygulamalar|Home|Ana Sayfa|Search|Settings|Ayarlar|People|Kişiler|Copilot|Notifications|Bildirimler|Microsoft Teams)\b)[^|]{2,120} \| [\w.-]+\.[a-z]{2,}( \||$)"#
    private var isTeams: Bool { prefixes.contains { $0.hasPrefix("com.microsoft.teams") } }
    /// Zoom desktop: the call is "Zoom Meeting"/"Zoom Webinar"; the home window has chats.
    private var isZoom: Bool { prefixes.contains { $0.hasPrefix("us.zoom") } }
    /// Slack huddle (a share in a huddle has to be captured too): only a window titled "…huddle…";
    /// the main window (channels, DMs) is never captured, even though it can show "Leave huddle" too.
    private var isSlack: Bool { prefixes.contains { $0.hasPrefix("com.tinyspeck.slackmacgap") } }
    static let slackCallTitle = #"(?i)huddle"#
    private var callPattern: String { isTeams ? Self.teamsCallTitle : isZoom ? #"Zoom Meeting|Zoom Webinar"# : isSlack ? Self.slackCallTitle : Self.callTitle }
    /// Window-only mode (browser calls, sharing or not): written on main, read on the capture queue.
    private let gateLock = NSLock()
    private var windowOnly = false
    private var callWindowID: CGWindowID?
    private var axWindowID: CGWindowID?       // guarded by gateLock: the call window found by its leave control (title unreadable)
    private var meetingID: String?            // guarded by gateLock: "meet - abc-defg-hij"; only that window

    /// Browser meetings: only the window whose title carries this meeting (another meeting's lobby
    /// in a second window was captured, with the camera preview).
    func setMeeting(_ id: String?) {
        let changed = gateLock.withLock { () -> Bool in let c = meetingID != id; meetingID = id; return c }
        if changed, stream != nil { Task { await self.retarget() } }
    }

    private func isOurs(_ title: String) -> Bool {
        guard isCall(title) else { return false }
        guard let id = gateLock.withLock({ meetingID }) else { return true }
        return title.lowercased().contains(id)
    }
    private var lookTimer: Timer?
    private var cursorTimer: Timer?
    /// Main: a message to show (nil = hide it). Slides must not be lost without a word.
    var onLost: ((String?) -> Void)?
    private var lostAt: Date?                      // main: the call window went off screen (empty filter)
    private var lostShown = false                  // main: told once per meeting
    private var lastFrameAt = Date()               // guarded by gateLock: last complete frame from SCK
    private var staleLogged = false                // main
    private var sidebarOpen = false                // guarded by gateLock: Brave's vertical tab sidebar is likely expanded
    private var stripTicks = 0                     // main: consecutive cursor samples over the collapsed strip
    private var callFrame: CGRect?                 // main: the captured call window's frame (points)
    private var lastMismatch = Date()              // capture queue: last frame whose window wasn't the call
    private(set) var wholeScreen = false
    private var stopped = false                  // main thread
    let watcher: ScreenWatcher

    init(watcher: ScreenWatcher) { self.watcher = watcher }

    func start(bundlePrefixes: [String]) {
        prefixes = bundlePrefixes
        stopped = false
        Task { await self.open() }
    }

    func stop() {
        stopped = true
        if let o = activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(o); activationObserver = nil }
        lookTimer?.invalidate(); lookTimer = nil
        cursorTimer?.invalidate(); cursorTimer = nil
        let s = stream
        stream = nil
        Task { try? await s?.stopCapture() }
        watcher.flush()
    }

    /// The user started/stopped sharing (AX "Stop sharing" / "Paylaşımı durdur").
    func setWholeScreen(_ on: Bool) {
        guard on != wholeScreen else { return }
        wholeScreen = on
        watcher.setPresenting(on)
        Log.line("ekran: hedef \(on ? "tüm ekran (sen paylaşıyorsun)" : "toplantı uygulaması")")
        Task { await self.retarget() }
        // While presenting, what's shown follows the app in front: retarget on every app switch.
        if on {
            activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
                Task { await self?.retarget() }
            }
        } else if let o = activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(o); activationObserver = nil
        }
    }
    private var activationObserver: NSObjectProtocol?
    private var openFailures = 0

    @MainActor private func filter() async throws -> (SCContentFilter, SCDisplay) {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        // The display that shows the meeting app's largest window (multi-monitor setups).
        let meetingWindows = content.windows.filter { w in
            w.isOnScreen && prefixes.contains { (w.owningApplication?.bundleIdentifier ?? "").hasPrefix($0) } }
        let main = meetingWindows.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
        guard let display = main.flatMap({ w in content.displays.first { $0.frame.intersects(w.frame) } }) ?? content.displays.first
        else { throw NSError(domain: "meetingd.screen", code: 1) }
        if wholeScreen {
            // The user presents: capture the app in front (what is being shown), not the whole
            // screen — a window-only share must not send the other windows' text to Claude.
            let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            let meeting = prefixes
            let shown = content.applications.filter { a in
                a.bundleIdentifier == front && !meeting.contains { a.bundleIdentifier.hasPrefix($0) }
                    && a.bundleIdentifier != Bundle.main.bundleIdentifier
            }
            if !shown.isEmpty {
                // Not the call window any more: drop its gate and crop (a stale sourceRect cropped the share).
                gateLock.withLock { windowOnly = false; callWindowID = nil }
                callFrame = nil
                lostAt = nil                       // presenting another app: capture works, no "window gone" notice
                return (SCContentFilter(display: display, including: shown, exceptingWindows: []), display)
            }
            // The front app is the meeting app (or unknown): keep to the meeting app rather than
            // falling back to the whole screen and its unrelated windows.
        }
        // Browsers: only the call's window, also while the user shares (the browser is then usually
        // in front and `shown` is empty — the whole-app fallback would OCR every tab again).
        if isBrowser || isTeams || isZoom || isSlack {
            let pattern = callPattern
            var call = content.windows.filter { w in
                prefixes.contains { (w.owningApplication?.bundleIdentifier ?? "").hasPrefix($0) }
                    && (w.title ?? "").range(of: pattern, options: .regularExpression) != nil && isOurs(w.title ?? "") }
                .max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
            var viaAX: CGWindowID?
            // Teams/Zoom desktop: the call window's title can be unreadable ("Window", empty):
            // the window whose accessibility tree has the leave control, matched by its frame.
            if call == nil, isTeams || isZoom || isSlack, let w = await Self.axCallWindow(content, prefixes: prefixes, titled: isSlack ? Self.slackCallTitle : nil) { call = w; viaAX = w.windowID }
            if call == nil, isSlack, !slackLogged {
                slackLogged = true   // learn the real huddle/share window title from the next huddle
                let titles = content.windows.filter { w in prefixes.contains { (w.owningApplication?.bundleIdentifier ?? "").hasPrefix($0) } }.map { $0.title ?? "-" }
                Log.line("ekran: Slack huddle penceresi bulunamadı; pencereler: \(titles.joined(separator: " | "))")
            }
            gateLock.withLock { windowOnly = true; callWindowID = call?.windowID; axWindowID = viaAX }
            if let c = call, c.windowID != lastLogged {
                lastLogged = c.windowID
                Log.line("ekran: pencere \(viaAX != nil ? "(AX) " : "")\"\(c.title ?? "-")\" \(Int(c.frame.width))×\(Int(c.frame.height))")
            }
            queue.async { self.lastMismatch = Date() }   // a (re)targeted window: let it settle first
            callFrame = call?.frame
            if call == nil, lostAt == nil {
                lostAt = Date(); Log.line("ekran: toplantı penceresi önde değil (başka sekme/pencere), kare alınmıyor")
            } else if call != nil, let t = lostAt {
                lostAt = nil; Log.line("ekran: toplantı penceresi geri geldi (\(Int(-t.timeIntervalSinceNow)) sn sonra)")
                if lostShown { onLost?(nil) }
            }
            if let call { return (SCContentFilter(desktopIndependentWindow: call), display) }
            // The call's tab isn't in front anywhere: capture nothing (frames are dropped) and look again later.
            return (SCContentFilter(display: display, including: [], exceptingWindows: []), display)
        }
        // Slack / Webex: no known call-window title, and the whole app means DMs and channels get
        // OCR'd (private content leaks). Nothing unless the user presents.
        gateLock.withLock { windowOnly = true; callWindowID = nil }
        callFrame = nil
        return (SCContentFilter(display: display, including: [], exceptingWindows: []), display)
    }

    @MainActor private var lastLogged: CGWindowID?
    @MainActor private var slackLogged = false

    /// The meeting app's window holding a leave control (AX, off the main thread), matched to an SCWindow by frame.
    /// `titled`: the AX window title must match too (Slack: the huddle window, never the main one).
    @MainActor static func axCallWindow(_ content: SCShareableContent, prefixes: [String], titled: String? = nil) async -> SCWindow? {
        let apps = content.applications.filter { a in prefixes.contains { a.bundleIdentifier.hasPrefix($0) } }
        for a in apps {
            guard let m = meetingApps.first(where: { $0.owns(bundleID: a.bundleIdentifier) }),
                  m.mainBundleIDs.contains(a.bundleIdentifier) else { continue }
            let pid = a.processID, leave = m.leaveLabels, chromium = m.chromium
            guard let hit = await Task.detached(priority: .utility, operation: { AXProbe.callWindow(pid: pid, leave: leave, chromium: chromium) }).value
            else { continue }
            if let t = titled, (hit.title ?? "").range(of: t, options: .regularExpression) == nil { continue }
            let near = content.windows.filter { $0.owningApplication?.processID == pid }.min { a, b in
                abs(a.frame.minX - hit.frame.minX) + abs(a.frame.minY - hit.frame.minY) + abs(a.frame.width - hit.frame.width)
                    < abs(b.frame.minX - hit.frame.minX) + abs(b.frame.minY - hit.frame.minY) + abs(b.frame.width - hit.frame.width)
            }
            if let w = near, abs(w.frame.width - hit.frame.width) < 12, abs(w.frame.height - hit.frame.height) < 12 { return w }
        }
        return nil
    }

    /// "Ekran yakalamayı test et": which window a call would be captured from, and one frame of it (PNG).
    @MainActor static func test(to url: URL) async -> String {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else { return "could not list screens (permission?)" }
        for m in meetingApps {
            let pattern = m.name == "Teams" ? teamsCallTitle : m.name == "Zoom" ? #"Zoom Meeting|Zoom Webinar"# : m.name == "Slack" ? slackCallTitle : callTitle
            var w = content.windows.filter { w in m.bundlePrefixes.contains { (w.owningApplication?.bundleIdentifier ?? "").hasPrefix($0) }
                && (w.title ?? "").range(of: pattern, options: .regularExpression) != nil }.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
            var how = "by title"
            if w == nil, !MeetingDetector.browsers.contains(m.name),
               let a = await axCallWindow(content, prefixes: m.bundlePrefixes, titled: m.name == "Slack" ? slackCallTitle : nil) { w = a; how = "via accessibility (Leave button)" }
            guard let w else { continue }
            let cfg = SCStreamConfiguration()
            cfg.width = Int(w.frame.width * 2); cfg.height = Int(w.frame.height * 2); cfg.showsCursor = false
            guard let img = try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: w), configuration: cfg),
                  let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
                return "\(m.name): window found (\(how)) but no frame could be captured"
            }
            CGImageDestinationAddImage(dest, img, nil); CGImageDestinationFinalize(dest)
            return "\(m.name): \"\(w.title ?? "-")\" \(Int(w.frame.width))×\(Int(w.frame.height)), \(how) bulundu"
        }
        return "no open meeting window found (Teams/Meet/Zoom)"
    }

    @MainActor private func open() async {
        do {
            let (f, display) = try await filter()
            let cfg = config(display)
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)       // 1 fps: every distinct shared frame is a candidate
            cfg.pixelFormat = kCVPixelFormatType_32BGRA
            cfg.showsCursor = false
            cfg.capturesAudio = false
            let s = SCStream(filter: f, configuration: cfg, delegate: self)
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try await s.startCapture()
            if stopped { try? await s.stopCapture(); return }   // stopped while opening (abandoned candidate)
            stream = s
            startLookTimer()
            // Healthy for 30 s: a later stop gets its own 3 retries (they never reset: the 4th stop
            // in one meeting ended screen capture for good — a closed tab does it).
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in if self?.stream === s { self?.retries = 0 } }
        } catch {
            Log.line("ekran yakalama başlatılamadı: \(error.localizedDescription)")
            // No retry used to mean no screen for the whole meeting: try again a few times.
            openFailures += 1
            if !stopped, openFailures <= 5 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                    guard let self, !self.stopped, self.stream == nil else { return }
                    Task { await self.open() }
                }
            }
        }
    }

    /// Frame size: the call window's own size (a display-sized frame left half of it blank),
    /// browsers without their tab strip + toolbar (other tabs' titles were OCR'd). Else the display.
    @MainActor private func config(_ display: SCDisplay) -> SCStreamConfiguration {
        let cfg = SCStreamConfiguration()
        if let fr = callFrame, fr.width > 100, fr.height > 100 {
            let chrome: CGFloat = isBrowser ? min(100, fr.height * 0.2) : 0
            // Brave with vertical tabs: a ~40 pt strip of tab icons/titles on the left.
            let side: CGFloat = prefixes.contains { $0.hasPrefix("com.brave") } ? min(44, fr.width * 0.05) : 0
            let content = CGRect(x: side, y: chrome, width: fr.width - side, height: fr.height - chrome)
            cfg.sourceRect = content
            let scale = min(2, 1280.0 / Double(max(content.width, content.height)))   // retina pixels, ≤ 1280 long side
            cfg.width = Int(Double(content.width) * scale)
            cfg.height = Int(Double(content.height) * scale)
        } else {
            let scale = 1280.0 / Double(max(display.width, display.height))
            cfg.width = Int(Double(display.width) * min(1, scale))
            cfg.height = Int(Double(display.height) * min(1, scale))
        }
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.showsCursor = false
        cfg.capturesAudio = false
        return cfg
    }

    @MainActor private func retarget() async {
        guard let s = stream else { return }
        do {
            let (f, display) = try await filter()
            try await s.updateContentFilter(f)
            try await s.updateConfiguration(config(display))      // the window (and its size) may differ now
        }
        catch { Log.line("ekran hedefi değiştirilemedi: \(error.localizedDescription)") }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid,
              let att = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = att[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete else { return }
        let (only, id) = gateLock.withLock { (windowOnly, callWindowID) }
        // Another tab (or no call window) in front: never OCR it. The look timer retargets.
        // After a tab switch the title changes before the page is redrawn: a frame right then still
        // showed the old tab (e.g. a chat) — skip 2 s after any mismatch.
        if only {
            let ax = gateLock.withLock { axWindowID }
            // A window found by its leave control has no readable title: it is the call by construction.
            guard (id != nil && id == ax) || (id.flatMap(Self.title(of:)).map(isOurs) ?? false) else { lastMismatch = Date(); return }
            if Date().timeIntervalSince(lastMismatch) < 2 { return }
            // Brave's vertical tab sidebar opens over the page with the call's title unchanged: the user's
            // own tab titles would be OCR'd.
            if gateLock.withLock({ sidebarOpen }) { lastMismatch = Date(); return }
        }
        gateLock.withLock { lastFrameAt = Date() }
        watcher.frame(sb)
    }

    private var retries = 0

    func isCall(_ title: String) -> Bool { title.range(of: callPattern, options: .regularExpression) != nil }

    /// Every 10 s while the call window is missing or shows another tab: look again. Frames alone
    /// can't drive this (an empty filter or a static page may deliver none).
    @MainActor private func startLookTimer() {
        lookTimer?.invalidate()
        let t = Timer(timeInterval: 10, repeats: true) { [weak self] _ in
            guard let self else { return }
            let (only, id) = self.gateLock.withLock { (self.windowOnly, self.callWindowID) }
            let ax = self.gateLock.withLock { self.axWindowID }
            self.checkLost()
            if only, !(id != nil && id == ax), !(id.flatMap(Self.title(of:)).map(self.isOurs) ?? false) { Task { await self.retarget() } }
            // The call window was resized: the crop (sourceRect) was computed for the old size.
            else if only, let id, let now = Self.bounds(of: id), let was = self.callFrame,
                    abs(now.width - was.width) > 20 || abs(now.height - was.height) > 20 { Task { await self.retarget() } }
        }
        RunLoop.main.add(t, forMode: .common)
        lookTimer = t
        if prefixes.contains(where: { $0.hasPrefix("com.brave") }), cursorTimer == nil {
            let c = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in self?.trackSidebar() }
            RunLoop.main.add(c, forMode: .common)
            cursorTimer = c
        }
    }

    /// Every 10 s (look timer): tell once per meeting when the call window has been gone for 3 min
    /// (a quick look at another tab is normal and stays a log line); log when frames stopped on the right window.
    @MainActor private func checkLost() {
        if let t = lostAt, !lostShown, -t.timeIntervalSinceNow > 180 {
            lostShown = true
            Log.line("uyarı: ekran kaydı 3 dk'dır durdu (toplantı penceresi önde değil)")
            onLost?("Meeting window is not in front · resumes when you switch back to its tab")
        }
        // Log only: a static page delivers no frames either.
        let quiet = -gateLock.withLock { lastFrameAt }.timeIntervalSinceNow
        if lostAt == nil, quiet > 120, !staleLogged { staleLogged = true; Log.line("ekran: pencere hedefte ama 2 dk'dır kare gelmiyor") }
        else if quiet < 5 { staleLogged = false }
    }

    /// Hysteresis: the sidebar expands once the cursor rests on the collapsed strip (≥ 0.4 s, Brave's hover
    /// delay; a cursor just crossing it doesn't count) and stays open while the cursor is over it.
    /// shortcut: assumes tabs on the left, ~300 pt wide; right-side tabs aren't covered.
    @MainActor private func trackSidebar() {
        let id = gateLock.withLock { callWindowID }
        let was = gateLock.withLock { sidebarOpen }
        var open = was
        if let id, let fr = Self.bounds(of: id), let p = CGEvent(source: nil)?.location, fr.contains(p) {
            let x = p.x - fr.minX
            stripTicks = x < 48 ? stripTicks + 1 : 0
            if stripTicks >= 2 { open = true } else if x > 320 { open = false }
        } else { open = false; stripTicks = 0 }
        gateLock.withLock { sidebarOpen = open }
        if was, !open { queue.async { self.lastMismatch = Date() } }   // skip the closing animation's frames too
    }

    static func bounds(of id: CGWindowID) -> CGRect? {
        guard let d = ((CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?.first)?[kCGWindowBounds as String]
        else { return nil }
        return CGRect(dictionaryRepresentation: d as! CFDictionary)
    }

    /// A window's current title (its front tab, for a browser).
    static func title(of id: CGWindowID) -> String? {
        ((CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?.first)?[kCGWindowName as String] as? String
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Log.line("ekran yakalama durdu: \(error.localizedDescription)")
        DispatchQueue.main.async {
            guard !self.stopped else { return }
            guard self.retries < 3 else {
                Log.line("uyarı: ekran yakalama 4. kez durdu, bu toplantıda yeniden denenmiyor")
                self.stream = nil
                self.lookTimer?.invalidate(); self.lookTimer = nil       // no retarget/lost notices about a dead capture
                self.cursorTimer?.invalidate(); self.cursorTimer = nil
                self.onLost?("Screen capture stopped · will not be retried in this meeting")
                return
            }
            self.retries += 1
            self.stream = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { Task { await self.open() } }
        }
    }
}
