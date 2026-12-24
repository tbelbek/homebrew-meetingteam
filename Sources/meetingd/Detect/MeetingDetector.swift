import Foundation

struct MeetingApp {
    let name: String
    let bundlePrefixes: [String]      // matched as prefix: mic is usually held by a helper process
    let mainBundleIDs: [String]       // the process whose AX tree we walk
    let ownerNames: Set<String>       // kCGWindowOwnerName
    let titlePattern: String          // regex on kCGWindowName
    let leaveLabels: Set<String>      // AX: "in a call" proof (lowercased)
    let chromium: Bool
    let calendarHints: Set<String>    // CalendarProbe.hint values this app serves
    /// AX: "not in the call (yet / any more)" — the lobby's join button, the "You left" page's rejoin.
    /// No bare "join"/"katıl": Teams' chat list shows those for other meetings during a call.
    var joinLabels: Set<String> = ["join now", "ask to join", "şimdi katıl", "katılma isteği gönder", "katılmak için sor",
                                   "rejoin", "yeniden katıl", "return to home screen", "ana ekrana dön"]

    func owns(bundleID: String) -> Bool { bundlePrefixes.contains { bundleID.hasPrefix($0) } }
    func titleMatches(_ t: String) -> Bool {
        t.range(of: titlePattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
}

/// Share labels are only logged in P0 (to learn the real strings); P3 acts on them.
/// Labels that only appear while *the user* presents (the button to stop it).
let ownShareLabels: Set<String> = ["stop sharing", "paylaşımı durdur", "stop presenting", "sunumu durdur",
                                   "you're presenting", "sunuyorsunuz", "stop screen share", "ekran paylaşımını durdur"]
let shareLabels: Set<String> = ["stop screen share", "ekran paylaşımını durdur", "stop sharing", "paylaşımı durdur", "stop presenting",
                                "sunumu durdur", "you're presenting", "sunuyorsunuz"]

let meetingApps: [MeetingApp] = {
    // A browser window counts only with a meeting in it: a Meet code, a Teams meeting title, a Zoom call.
    // "Google Meet" (the home page) and "teams.microsoft.com" alone don't.
    let browserTitle = AXProbe.callPattern
    let webLeave: Set<String> = ["leave call", "aramadan ayrıl", "görüşmeden ayrıl", "leave", "ayrıl"]
    return [
        MeetingApp(name: "Teams", bundlePrefixes: ["com.microsoft.teams"],
                   mainBundleIDs: ["com.microsoft.teams2", "com.microsoft.teams"],
                   ownerNames: ["Microsoft Teams", "MSTeams", "Microsoft Teams (work or school)"],
                   titlePattern: #"Meeting|\bCall\b|Toplantı|Görüşme|\bArama\b"# + "|" + ScreenCapture.teamsCallTitle,   // calendar meetings carry their own name
                   leaveLabels: ["leave", "hang up", "ayrıl"], chromium: false,
                   calendarHints: ["Teams"]),
        MeetingApp(name: "Slack", bundlePrefixes: ["com.tinyspeck.slackmacgap"],
                   mainBundleIDs: ["com.tinyspeck.slackmacgap"], ownerNames: ["Slack"],
                   titlePattern: #"huddle"#,
                   leaveLabels: ["leave huddle", "leave", "huddle'dan ayrıl", "ayrıl"], chromium: true,
                   calendarHints: ["Slack"]),
        MeetingApp(name: "Chrome", bundlePrefixes: ["com.google.Chrome"],
                   mainBundleIDs: ["com.google.Chrome"], ownerNames: ["Google Chrome"],
                   titlePattern: browserTitle, leaveLabels: webLeave, chromium: true,
                   calendarHints: ["Meet", "Zoom", "Teams"]),
        MeetingApp(name: "Brave", bundlePrefixes: ["com.brave.Browser"],
                   mainBundleIDs: ["com.brave.Browser"], ownerNames: ["Brave Browser"],
                   titlePattern: browserTitle, leaveLabels: webLeave, chromium: true,
                   calendarHints: ["Meet", "Zoom", "Teams"]),
        // Zoom and Webex desktop apps (untested with a real call: bundle ids/titles from their apps).
        MeetingApp(name: "Zoom", bundlePrefixes: ["us.zoom"],
                   mainBundleIDs: ["us.zoom.xos"], ownerNames: ["zoom.us"],
                   titlePattern: #"Zoom Meeting|Zoom Webinar|Toplantı"#,
                   leaveLabels: ["leave", "end", "leave meeting", "ayrıl", "toplantıdan ayrıl"], chromium: false,
                   calendarHints: ["Zoom"]),
        MeetingApp(name: "Webex", bundlePrefixes: ["Cisco-Systems.Spark", "com.cisco.webexmeetingsapp", "com.webex"],
                   mainBundleIDs: ["Cisco-Systems.Spark", "com.cisco.webexmeetingsapp"], ownerNames: ["Webex", "Cisco Webex Meetings"],
                   titlePattern: #"Meeting|Toplantı|Webex"#,
                   leaveLabels: ["leave", "leave meeting", "end meeting", "ayrıl"], chromium: false,
                   calendarHints: ["Webex"]),
        // shortcut: com.apple.WebKit.* is also used by other apps' web views; P0 logs
        // what really holds the mic so this can be tightened.
        MeetingApp(name: "Safari", bundlePrefixes: ["com.apple.Safari", "com.apple.WebKit"],
                   mainBundleIDs: ["com.apple.Safari"], ownerNames: ["Safari"],
                   titlePattern: browserTitle, leaveLabels: webLeave, chromium: false,
                   calendarHints: ["Meet", "Zoom", "Teams"]),
    ]
}()

/// One tick's worth of signals, already mapped to MeetingApp names.
struct Observation {
    var micApps: Set<String> = []
    var windowTitles: [String: String] = [:]   // app → matching window title
    var axApps: Set<String> = []
    var calendar: [CalEvent] = []
    var audioApps: Set<String> = []
    var sharingApps: Set<String> = []          // AX shows "Stop sharing" etc.: the user is presenting
    var joinApps: Set<String> = []             // AX shows a join/rejoin control: lobby or "You left", not a call
    var joinIDs: [String: Set<String>] = [:]   // app → meeting ids of the windows showing it ("?" = unknown title)
}

enum DetectorEvent: Equatable {
    case candidate(app: String)
    case abandoned(app: String)
    case start(app: String, title: String?, event: CalEvent?, signals: [String])
    case end(app: String, duration: TimeInterval)
    case moved(from: String, to: String)       // the same meeting (Meet code) went on in another app
}

/// Pure state machine (evidence per call, not per app).
///   IN CALL (per app; a join/rejoin control in AX vetoes — lobby, "You left"):
///     browser: a meeting code/title in a window or tab AND a leave control seen once for that
///              meeting (latched: the call tab may go to the background) AND mic or audio;
///              without the leave control (AX blind in the background): tab + mic, START after 60 s
///     native:  mic AND (leave control OR call window), or audio AND leave control (muted)
///   The calendar never qualifies anything: it shortens the debounce and supplies metadata.
///   CANDIDATE (recording begins) on in-call proof → START after 20 s, 5 s with a leave
///   control or a calendar event. A lobby or the Meet home page never records.
///   ALIVE: native mic, or audio + leave; browser: the same meeting's tab + mic or audio.
///   MOVED: the active app lost it but another app is in the same meeting (Meet code).
///   END: not alive for `endGrace`. Cooldown after "bitir"/"at" is per meeting, not per app.
struct MeetingDetector {
    var debounce: TimeInterval = 20
    var calendarDebounce: TimeInterval = 5
    var blindDebounce: TimeInterval = 60 // browser call tab + mic, AX can't see in (background)
    var endGrace: TimeInterval = 20      // 60 s after leaving was too long

    static let browsers: Set<String> = ["Chrome", "Brave", "Safari"]
    var axTrusted = true                 // set by the controller (AXProbe.trusted)

    private(set) var activeApp: String?
    private(set) var activeID: String?
    private var activeSince = Date()
    private var lastPositive = Date()
    private var candidateApp: String?
    private var candidateSince = Date()
    private var leaveSeen: [String: Date] = [:]   // meeting id → last time its leave control was in AX

    var isCandidate: Bool { candidateApp != nil }
    /// After "Toplantıyı bitir"/"At": ignore this meeting until no app shows it with mic/audio,
    /// so a still-open call doesn't start a new recording right away.
    private var cooldownID: String?
    private var cooldownSince = Date.distantPast

    /// "meet - abc-defg-hij", a Teams web meeting title, "zoom meeting": the same in every browser.
    static func meetingID(_ title: String?) -> String? { title.flatMap(AXProbe.callTab)?.lowercased() }

    /// Meeting identity: browsers by what's in the tab; native apps hold one call at a time.
    func id(_ app: String, _ o: Observation) -> String {
        Self.browsers.contains(app) ? (Self.meetingID(o.windowTitles[app]) ?? app) : app
    }

    /// Seconds left before END while the signals are gone (nil = meeting fully on, or none).
    func endingIn(now: Date) -> TimeInterval? {
        guard activeApp != nil else { return nil }
        let quiet = now.timeIntervalSince(lastPositive)
        return quiet >= 3 ? max(0, endGrace - quiet) : nil
    }

    /// "At" during a candidate: drop it, and don't let the same meeting START again right away.
    mutating func cancelCandidate(now: Date, cooldown: Bool = true) {
        guard let c = candidateApp else { return }
        candidateApp = nil
        if cooldown { cooldownID = candidateID ?? c; cooldownSince = now }
    }
    private(set) var candidateID: String?
    private var candidateSeen = Date()
    var candidateGrace: TimeInterval = 5

    /// "Kaydet" again after "Kaydetme" (tablet, mid-call): the skip's cooldown must not block it.
    mutating func clearCooldown() { cooldownID = nil }

    mutating func forceEnd(now: Date, cooldown: Bool = true) -> DetectorEvent? {
        guard let app = activeApp else { return nil }
        cooldownID = cooldown ? (activeID ?? app) : nil
        cooldownSince = now
        if let m = activeID { leaveSeen[m] = nil }
        activeApp = nil; activeID = nil
        candidateApp = nil
        return .end(app: app, duration: now.timeIntervalSince(activeSince))
    }

    /// In-call proof for one app (see the type comment). Latches the leave control per meeting.
    /// A join/rejoin control vetoes only when no leave control is visible: another meeting's lobby
    /// in a second window of the same app must not end the call that is on.
    /// Known window ids: only the lobby of THIS meeting vetoes it (a second window's lobby doesn't).
    static func vetoed(_ app: String, _ o: Observation) -> Bool {
        guard o.joinApps.contains(app), !o.axApps.contains(app) else { return false }
        if let ids = o.joinIDs[app], !ids.isEmpty, !ids.contains("?"), let m = meetingID(o.windowTitles[app]) { return ids.contains(m) }
        return true
    }

    mutating func inCall(_ app: String, _ o: Observation, now: Date) -> Bool {
        if Self.vetoed(app, o) {
            if let m = Self.meetingID(o.windowTitles[app]) { leaveSeen[m] = nil }   // "Rejoin": that meeting is over
            return false
        }
        let mic = o.micApps.contains(app), audio = o.audioApps.contains(app), leave = o.axApps.contains(app)
        if Self.browsers.contains(app) {
            guard let m = Self.meetingID(o.windowTitles[app]) else { return false }
            if !axTrusted { return mic }          // no Accessibility: no leave/join proof, the old mic + tab rule
            if leave { leaveSeen[m] = now }
            // Chromium shows web content to AX only while it's the front app: a call
            // joined and then left in the background has the tab + mic but no leave/join to read.
            // It becomes a candidate (silent recording) and STARTs after `blindDebounce`; a lobby
            // brought to the front shows "Join now" and is discarded.
            return (leaveSeen[m] != nil && (mic || audio)) || mic
        }
        return (mic && (leave || o.windowTitles[app] != nil)) || (audio && leave)
    }

    /// Keeps the active meeting on. AX alone never does (generic "Leave" buttons), nor a
    /// browser's audio without the meeting's tab (YouTube after hang-up).
    private var activeMic = false        // the active app held the mic in this meeting
    func alive(_ app: String, _ o: Observation) -> Bool {
        if Self.vetoed(app, o) { return false }
        let mic = o.micApps.contains(app), audio = o.audioApps.contains(app)
        if Self.browsers.contains(app) {
            let id = Self.meetingID(o.windowTitles[app])
            // An AX pass that ran out of budget can miss the tab strip for a tick: mic held = still on.
            guard id == activeID || (id == nil && mic) else { return false }
            // Meet keeps the mic while muted, so once it was held, losing it means "left" (the tab's
            // audio lingers ~20 s; END took 44 s). Teams/Zoom web may drop the mic on mute.
            let micLeaves = activeMic && (activeID?.hasPrefix("meet - ") ?? false)
            return mic || (audio && !micLeaves)
        }
        return mic || (audio && o.axApps.contains(app))
    }

    mutating func step(_ o: Observation, now: Date) -> DetectorEvent? {
        leaveSeen = leaveSeen.filter { now.timeIntervalSince($0.value) < 4 * 3600 }
        if let app = activeApp {
            if alive(app, o) {
                lastPositive = now
                if o.micApps.contains(app) { activeMic = true }
            } else if let other = meetingApps.map(\.name).first(where: { $0 != app && id($0, o) == activeID && inCall($0, o, now: now) }) {
                activeApp = other                 // same Meet code in another browser: one recording
                lastPositive = now
                activeMic = o.micApps.contains(other)
                return .moved(from: app, to: other)
            } else if now.timeIntervalSince(lastPositive) >= endGrace {
                if let m = activeID { leaveSeen[m] = nil }   // a finished meeting's tab + audio must not restart it
                activeApp = nil; activeID = nil
                return .end(app: app, duration: lastPositive.timeIntervalSince(activeSince))
            }
            return nil
        }

        // Cooldown lasts ≥ 30 s and until no app shows that meeting with mic or audio.
        if let c = cooldownID, now.timeIntervalSince(cooldownSince) > 30,
           !meetingApps.contains(where: { id($0.name, o) == c && (o.micApps.contains($0.name) ||
                                          (o.audioApps.contains($0.name) && o.windowTitles[$0.name] != nil)) }) {
            cooldownID = nil
        }
        // Rank by evidence, not by name: window/AX and a calendar link that names the app
        // beat a bare mic (Chrome holding the mic must not win over the Teams call).
        func score(_ app: String) -> Int {
            var s = 0
            if o.windowTitles[app] != nil { s += 2 }
            if o.axApps.contains(app) { s += 2 }
            let hints = meetingApps.first { $0.name == app }?.calendarHints ?? []
            if o.calendar.contains(where: { $0.appHint.map(hints.contains) ?? false }) { s += 1 }
            return s
        }
        var calls: [String] = []
        for a in meetingApps.map(\.name) where id(a, o) != cooldownID && inCall(a, o, now: now) { calls.append(a) }
        guard let app = calls.sorted(by: { (score($0), $1) > (score($1), $0) }).first else {
            // A one-tick miss (AX budget, tab strip) mustn't throw the recording away and start a new one.
            if let c = candidateApp, now.timeIntervalSince(candidateSeen) >= candidateGrace { candidateApp = nil; return .abandoned(app: c) }
            return nil
        }
        candidateSeen = now
        if candidateApp != app {
            if let c = candidateApp, candidateID == id(app, o) {   // same meeting, other app: keep the clock
                candidateApp = app
                return .moved(from: c, to: app)
            }
            candidateApp = app
            candidateID = id(app, o)
            candidateSince = now
            return .candidate(app: app)
        }
        // A leave control (now, or latched for this meeting) is proof enough for the short debounce.
        let leave = o.axApps.contains(app) || (Self.browsers.contains(app) && leaveSeen[id(app, o)] != nil)
        var need = o.calendar.isEmpty && !leave ? debounce : calendarDebounce
        if Self.browsers.contains(app), !leave, axTrusted { need = max(need, blindDebounce) }   // no in-call proof yet
        guard now.timeIntervalSince(candidateSince) >= need else { return nil }

        candidateApp = nil
        activeApp = app
        activeID = id(app, o)
        activeMic = o.micApps.contains(app)
        activeSince = candidateSince
        lastPositive = now
        var signals: [String] = o.micApps.contains(app) ? ["mic"] : ["audio"]
        if o.windowTitles[app] != nil { signals.append("window") }
        if o.axApps.contains(app) { signals.append("ax") }
        if !o.calendar.isEmpty { signals.append("calendar") }
        return .start(app: app, title: o.windowTitles[app], event: Self.pickEvent(o.calendar, app: app, now: now, title: o.windowTitles[app]),
                      signals: signals)
    }

    static func meetCode(_ title: String?) -> String? {
        title.flatMap { t in t.range(of: #"[a-z]{3}-[a-z]{4}-[a-z]{3}"#, options: .regularExpression).map { String(t[$0]) } }
    }

    /// The event whose call link carries the tab's Meet code, else the one whose link matches
    /// the app, else the one starting closest to now. A Meet event with a DIFFERENT code is never
    /// this call (an ad-hoc Meet during a long skipped event was discarded as that event).
    static func pickEvent(_ events: [CalEvent], app: String, now: Date, title: String? = nil) -> CalEvent? {
        var events = events
        if let code = meetCode(title) {
            if let e = events.first(where: { $0.joinURL?.absoluteString.contains(code) ?? false }) { return e }
            events = events.filter { !($0.joinURL?.host == "meet.google.com") }
        }
        let hints = meetingApps.first { $0.name == app }?.calendarHints ?? []
        let byDistance = events.sorted { abs($0.start.timeIntervalSince(now)) < abs($1.start.timeIntervalSince(now)) }
        // Never an event whose link names another app (a skipped Teams event must not claim a huddle).
        return byDistance.first { $0.appHint.map(hints.contains) ?? false } ?? byDistance.first { $0.appHint == nil }
    }

    /// Joined early (the event starts in > 2 min, so it isn't "current"): only an event that
    /// clearly is this call — its link has the tab's Meet code, or (no code) its link names the app.
    static func earlyEvent(_ soon: [CalEvent], app: String, title: String?) -> CalEvent? {
        if let code = meetCode(title) { return soon.first { $0.joinURL?.absoluteString.contains(code) ?? false } }
        let hints = meetingApps.first { $0.name == app }?.calendarHints ?? []
        return soon.sorted { $0.start < $1.start }.first { $0.appHint.map(hints.contains) ?? false }
    }
}
