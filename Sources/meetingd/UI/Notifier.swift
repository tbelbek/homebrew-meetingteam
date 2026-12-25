import UserNotifications
import AppKit

/// "Kaydediliyor: Weekly sync (Teams)" with At / Bitir buttons, and the in-person prompt
/// ("Yüz yüze toplantı mı? — Kaydet"). Notifications are the safety net for a wrong
/// START and the visible sign that recording is on.
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    var onDiscard: (() -> Void)?
    var onEnd: (() -> Void)?
    var onLanguage: ((String) -> Void)?
    var onRecordInPerson: ((String) -> Void)?     // event title
    var onBuildPage: ((String) -> Void)?          // meeting dir path
    var onOpenMeeting: ((String) -> Void)?        // meeting id: its summary in the History window
    var onAuthorized: (() -> Void)?               // the answer arrives after launch: refresh the menu
    var onSkip: ((String) -> Void)?               // Prep.key of the event: don't record it
    /// Shown in the menu's permission line: off means none of the prompts reach the user.
    static var authorized = false
    static var answered = false                   // the async answer arrived (before it: "…", not ✗)

    private var center: UNUserNotificationCenter? {
        Bundle.main.bundleIdentifier == nil ? nil : UNUserNotificationCenter.current()   // unbundled runs crash here
    }

    func setUp() {
        guard let c = center else { return }
        c.delegate = self
        func act(_ id: String, _ t: String, _ sym: String, _ o: UNNotificationActionOptions = []) -> UNNotificationAction {
            UNNotificationAction(identifier: id, title: t, options: o, icon: UNNotificationActionIcon(systemImageName: sym))
        }
        let discard = act("discard", "Discard", Sym.discard, [.destructive])
        let end = act("end", "End", Sym.end)
        let record = act("record", "Record", Sym.record)
        let page = act("page", "Prepare", Sym.page)
        let skip = act("skip", "Don't record", Sym.skip)
        let join = act("join", "Join", Sym.join, [.foreground])
        c.setNotificationCategories([
            UNNotificationCategory(identifier: "recording", actions: [end, discard], intentIdentifiers: []),
            UNNotificationCategory(identifier: "inperson", actions: [record], intentIdentifiers: []),
            UNNotificationCategory(identifier: "page", actions: [page], intentIdentifiers: []),
            UNNotificationCategory(identifier: "starting", actions: [join, skip], intentIdentifiers: []),
        ])
        c.requestAuthorization(options: [.alert, .sound]) { ok, err in
            Notifier.authorized = ok; Notifier.answered = true
            DispatchQueue.main.async { self.onAuthorized?() }
            Log.line("bildirim izni: \(ok)\(err.map { " (\($0.localizedDescription))" } ?? "")")
        }
    }

    /// The user may have changed it in System Settings since launch.
    static func refreshAuthorized() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().getNotificationSettings { s in
            DispatchQueue.main.async { authorized = s.authorizationStatus == .authorized; answered = true }
        }
    }

    // Layout: title = the meeting, subtitle = time · app · state,
    // body = one short sentence. Buttons carry the action; no prose about them.

    /// Start prompt with the meeting's language: a fixed language is faster and
    /// doesn't mix; no answer → detected from the first sentences. `suggest` (calendar) is the primary.
    func recording(title: String, app: String, suggest: String?, language: String) {
        if !Team.personal {
            post(id: "recording", category: "recording", title: title, subtitle: "● Recording · \(app)",
                 body: "Recording this meeting in \(Team.languageName(language))", seconds: 12, forceToast: true,
                 actions: [.init(title: "Discard", symbol: Sym.discard, style: .destructive) { [weak self] in self?.onDiscard?() }])
            return
        }
        post(id: "recording", category: "recording", title: title, subtitle: "● Recording · \(app)",
             body: "Language? If you don't pick, I'll detect it from the first sentences", seconds: 20, forceToast: true,
             actions: [.init(title: "Turkish", symbol: "character.bubble", style: suggest == "tr" ? .primary : .normal) { [weak self] in self?.onLanguage?("tr") },
                       .init(title: "English", symbol: "globe", style: suggest == "en" ? .primary : .normal) { [weak self] in self?.onLanguage?("en") },
                       .init(title: "Discard", symbol: Sym.discard, style: .destructive) { [weak self] in self?.onDiscard?() }])
    }

    /// The menu's meeting language: its model is downloading, ready, or not available.
    func language(_ title: String, _ body: String) { post(id: "language", category: nil, title: title, body: body, seconds: 12) }

    /// End of a meeting, one prompt instead of two notifications: the
    /// meeting, "Bitti ✓ · 23 dk · 12 slayt", what's ready, and Sayfa hazırla / Özeti aç on the right.
    func finished(title: String, dir: String, transcript: URL?, minutes: Int, slides: Int, offerPage: Bool) {
        center?.removeDeliveredNotifications(withIdentifiers: ["recording"]); toast.hide(id: "recording")
        let sub = (["Done ✓", "\(max(minutes, 1)) min"] + (slides > 0 ? ["\(slides) slides"] : [])).joined(separator: " · ")
        var actions: [Toast.Action] = []
        if offerPage { actions.append(.init(title: "Prepare page", symbol: Sym.page, style: .primary) { [weak self] in self?.onBuildPage?(dir) }) }
        if let transcript {
            // In the app's own History window, not the .md in an editor; the file if that's unset.
            actions.append(.init(title: "Open summary", symbol: "doc.text.magnifyingglass", style: offerPage ? .normal : .primary) { [weak self] in
                if let open = self?.onOpenMeeting { open(URL(fileURLWithPath: dir).lastPathComponent) } else { NSWorkspace.shared.open(transcript) }
            })
        }
        post(id: "finished-\(dir.hashValue)", category: offerPage ? "page" : nil, title: title, subtitle: sub,
             body: transcript != nil ? "Summary and clean transcript ready" : "Preparing transcript…",
             info: ["dir": dir], seconds: 120, forceToast: !actions.isEmpty, actions: actions)
    }

    /// A meeting started and no call: the room is recorded when the countdown ends, unless "Kaydetme".
    func autoRoom(title: String, seconds: Int, cancel: @escaping () -> Void) {
        let until = Date().addingTimeInterval(Double(seconds))
        post(id: "autoroom", category: nil, title: title, subtitle: "Started, no call",
             body: "Recording the room in \(seconds) s", seconds: Double(seconds),
             live: { "Recording the room in \(max(0, Int(until.timeIntervalSinceNow.rounded()))) s" }, forceToast: true,
             actions: [.init(title: "Don't record", symbol: Sym.skip, run: cancel)])
    }


    /// "1 dk kaldı" / "40 sn kaldı" / "Başladı".
    static func remaining(_ start: Date, now: Date = Date()) -> String {
        let s = start.timeIntervalSince(now)
        if s <= 0 { return "Started" }
        if s < 60 { return "\(Int(s / 5) * 5 + 5) s left" }
        return "\(Int((s / 60).rounded())) min left"
    }

    /// ~1–2 min before a calendar meeting: subtitle "09:00 · Google Meet · Hazırlık ✓", the body
    /// counts down; "Katıl" (and a click on the notification) opens the call in the right app/account.
    func starting(title: String, start: Date, prepReady: Bool, key: String, join: URL? = nil, calendar: String = "") {
        var info = ["key": key, "calendar": calendar]
        if let join { info["join"] = join.absoluteString }
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        let sub = ([f.string(from: start)] + (join.map { [Join.app($0)] } ?? []) + [prepReady ? "Prep ready ✓" : "No prep"])
            .joined(separator: " · ")
        post(id: "starting-\(key)", category: "starting", title: title, subtitle: sub, body: Self.remaining(start),
             info: info, seconds: 150, live: { Self.remaining(start) }, forceToast: true,
             actions: (join.map { u in [Toast.Action(title: "Join", symbol: Sym.join, style: .primary) { Join.open(u, calendar: calendar) }] } ?? [])
                + [.init(title: "Don't record", symbol: Sym.skip) { [weak self] in self?.onSkip?(key) }])
    }

    /// Meetingd's own mic mute is on and the user is talking: say so, or their words are lost.
    func mutedTalking(unmute: @escaping () -> Void) {
        post(id: "muted-talking", category: nil, title: "Mic is muted", subtitle: "meetingd isn't capturing your voice",
             body: "You're talking but it isn't being recorded", seconds: 30, forceToast: true,
             actions: [.init(title: "Unmute mic", symbol: "mic", style: .primary, run: unmute)])
    }

    /// The call window left the screen / came back: slides must not be lost silently.
    func screenLost(_ message: String?) {
        if let message {
            post(id: "screen-lost", category: nil, title: "Screen recording stopped", body: message, seconds: 20, forceToast: true)
        } else { toast.hide(id: "screen-lost") }
    }

    func clearRecording() { center?.removeDeliveredNotifications(withIdentifiers: ["recording"]); toast.hide(id: "recording") }

    private let toast = Toast()

    /// `--notify-demo`: one of each prompt, marked ÖRNEK; their buttons only log.
    func demo(join: URL?, calendar: String) {
        let d = ["demo": "1"]
        let n: () -> Void = { Log.line("örnek bildirim: düğme") }
        let meet = join.map { Join.app($0) } ?? "Google Meet"
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        let start = Date().addingTimeInterval(75)
        let items: [(String, String?, String, String, String, [Toast.Action])] = [
            ("demo-starting", "starting", "SAMPLE · Weekly sync", "\(f.string(from: start)) · \(meet) · Prep ready ✓", Self.remaining(start),
             [.init(title: "Join", symbol: Sym.join, style: .primary, run: n), .init(title: "Don't record", symbol: Sym.skip, run: n)]),
            ("demo-recording", "recording", "SAMPLE · Weekly sync", "● Recording · \(meet)", "Live assistant is listening",
             [.init(title: "End", symbol: Sym.end, run: n), .init(title: "Discard", symbol: Sym.discard, style: .destructive, run: n)]),
            ("demo-inperson", "inperson", "SAMPLE · Alex / Jordan 1:1", "Started, no call", "Recording the room in 30 s",
             [.init(title: "Don't record", symbol: Sym.skip, run: n)]),
            ("demo-finished", "page", "SAMPLE · Weekly sync", "Done ✓ · 28 min · 12 slides", "Summary and clean transcript ready",
             [.init(title: "Prepare page", symbol: Sym.page, style: .primary, run: n),
              .init(title: "Open summary", symbol: "doc.text.magnifyingglass", run: n)]),
        ]
        for (i, it) in items.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 2.5) {
                self.post(id: it.0, category: it.1, title: it.2, subtitle: it.3, body: it.4, info: d, seconds: 20,
                          live: it.0 == "demo-starting" ? { Self.remaining(start) } : nil,
                          forceToast: ["demo-starting", "demo-inperson", "demo-finished"].contains(it.0), actions: it.5)
            }
        }
    }

    /// System notification when allowed; otherwise meetingd's own toast (see Toast.swift: a
    /// self-signed app is never allowed to ask, on either Mac).
    private func post(id: String, category: String?, title: String, subtitle: String = "", body: String, info: [String: String] = [:],
                      seconds: TimeInterval = 10, live: (() -> String)? = nil, forceToast: Bool = false, actions: [Toast.Action] = []) {
        // Prompts with a question go to meetingd's own panel even when notifications are on: macOS
        // hides their buttons until hover and can't show the countdown or styled buttons.
        guard Notifier.authorized, !forceToast, let c = center else {
            DispatchQueue.main.async { self.toast.show(id: id, title: title, subtitle: subtitle, body: body, actions: actions, seconds: seconds, live: live) }
            return
        }
        let n = UNMutableNotificationContent()
        n.title = title
        n.subtitle = subtitle
        n.body = body
        n.threadIdentifier = "meetingteam"
        n.userInfo = info
        if let category { n.categoryIdentifier = category }
        c.add(UNNotificationRequest(identifier: id, content: n, trigger: nil))
    }

    // Show even while our (accessory) app is "active".
    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .list])
    }

    func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        let event = r.notification.request.content.userInfo["event"] as? String
        if r.notification.request.content.userInfo["demo"] != nil {     // --notify-demo: buttons only log
            Log.line("örnek bildirim: \(r.notification.request.identifier) → \(r.actionIdentifier)")
            done(); return
        }
        DispatchQueue.main.async {
            switch r.actionIdentifier {
            case "discard": self.onDiscard?()
            case "end": self.onEnd?()
            case "record": self.onRecordInPerson?(event ?? "In-person meeting")
            case "join", UNNotificationDefaultActionIdentifier:
                let info = r.notification.request.content.userInfo
                if let j = (info["join"] as? String).flatMap(URL.init(string:)) { Join.open(j, calendar: info["calendar"] as? String ?? "") }
            case "skip": if let k = r.notification.request.content.userInfo["key"] as? String { self.onSkip?(k) }
            case "page": if let d = r.notification.request.content.userInfo["dir"] as? String { self.onBuildPage?(d) }
            default: break
            }
        }
        done()
    }
}

/// SF Symbols for the prompt buttons (system notification actions and the toast).
enum Sym {
    static let join = "video.fill"
    static let skip = "mic.slash.fill"
    static let record = "record.circle.fill"
    static let end = "stop.fill"
    static let discard = "trash.fill"
    static let page = "doc.richtext.fill"
}
