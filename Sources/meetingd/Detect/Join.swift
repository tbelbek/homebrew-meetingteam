import AppKit

/// "Katıl" on the starting prompt: the event's call link, opened where it
/// belongs — Teams in the Teams app, Google Meet with the calendar's own account (authuser),
/// Slack and Zoom through their https links (their apps take those over).
enum Join {
    private static let patterns = [
        #"https://teams\.microsoft\.com/(l/meetup-join|meet)/[^\s<>"]+"#,
        #"https://teams\.live\.com/meet/[^\s<>"]+"#,
        #"https://meet\.google\.com/[a-z]{3}-[a-z]{4}-[a-z]{3}[^\s<>"]*"#,
        #"https://[a-z0-9.-]*zoom\.us/j/[^\s<>"]+"#,
        #"https://app\.slack\.com/huddle/[^\s<>"]+"#,
        #"https://[a-z0-9.-]*webex\.com/(meet|join|[a-z0-9.-]+/j\.php)[^\s<>"]*"#,
    ]

    /// First call link in the event's url/location/notes.
    static func url(in blob: String) -> URL? {
        for p in patterns {
            if let r = blob.range(of: p, options: .regularExpression) {
                // Outlook wraps links in <…> or ends them with ")" / "." in prose.
                let s = String(blob[r]).trimmingCharacters(in: CharacterSet(charactersIn: ">).,;"))
                if let u = URL(string: s) { return u }
            }
        }
        return nil
    }

    /// The URL to actually open: Teams → msteams: (the app, no browser hop); Meet → with
    /// ?authuser=<calendar account> so the right Google account joins.
    static func target(_ u: URL, calendar: String) -> URL {
        let s = u.absoluteString
        if u.host == "teams.microsoft.com", let r = s.range(of: "https://teams.microsoft.com") {
            return URL(string: "msteams:" + s[r.upperBound...]) ?? u
        }
        if u.host == "meet.google.com", let acct = account(calendar), !s.contains("authuser=") {
            return URL(string: s + (s.contains("?") ? "&" : "?") + "authuser=" + acct) ?? u
        }
        return u
    }

    /// "alex@acme.com" from a calendar label like "alex@acme.com" or "Personal · alex@example.com (…)".
    static func account(_ calendar: String) -> String? {
        calendar.range(of: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#, options: .regularExpression).map { String(calendar[$0]) }
    }

    static func open(_ u: URL, calendar: String) {
        let t = target(u, calendar: calendar)
        Log.line("katıl: \(t.scheme ?? "") \(t.host ?? "")")
        // Safari's Meet locks the mic: everyone else (meetingd) gets digital zeros.
        if t.host == "meet.google.com", let b = meetBrowsers.lazy.compactMap({ NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }).first {
            NSWorkspace.shared.open([t], withApplicationAt: b, configuration: NSWorkspace.OpenConfiguration())
            return
        }
        if !NSWorkspace.shared.open(t), t != u { NSWorkspace.shared.open(u) }   // no Teams app: the web link
    }

    static let meetBrowsers = ["com.brave.Browser", "com.google.Chrome"]

    /// "Google Meet" / "Teams" / "Zoom" / "Slack".
    static func app(_ u: URL) -> String {
        let h = u.host ?? ""
        return h.contains("teams") ? "Teams" : h.contains("meet.google") ? "Google Meet" : h.contains("zoom") ? "Zoom"
            : h.contains("slack") ? "Slack" : h.contains("webex") ? "Webex" : h
    }
}
