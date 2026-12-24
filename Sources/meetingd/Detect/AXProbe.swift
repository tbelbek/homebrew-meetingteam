import ApplicationServices
import Foundation

enum AXProbe {
    static var trusted: Bool { AXIsProcessTrusted() }

    static func prompt() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    private static let enabledLock = NSLock()
    private static var enabledPIDs = Set<pid_t>()

    /// Exact (case-insensitive) matches of `labels` against AXTitle/AXDescription,
    /// walking the app's windows only. Chromium/Electron apps (Chrome, Brave, Slack)
    /// expose web content only after AXManualAccessibility is set — once per pid.
    /// AXEnhancedUserInterface is avoided on purpose: it breaks window animations.
    /// Call off the main thread.
    /// Also "joinid:<meeting id or ?>" for each window showing a join control: the lobby/"You left"
    /// belongs to the meeting in THAT window's title, not to every call of the app
    /// (another meeting's lobby in a second browser window ended the running call).
    static func findLabels(pid: pid_t, labels: Set<String>, join: Set<String> = [], chromium: Bool,
                           maxDepth: Int = 20, maxNodes: Int = 4000) -> Set<String> {
        var hits = Set<String>()
        for w in collect(pid: pid, chromium: chromium, maxDepth: maxDepth, maxNodes: maxNodes) {
            let found = w.labels.filter { labels.contains($0.lowercased()) }
            hits.formUnion(found)
            if found.contains(where: { join.contains($0.lowercased()) }) {
                hits.insert("joinid:" + (w.title.flatMap(MeetingDetector.meetingID) ?? "?"))
            }
        }
        // A call in a background tab: the window title is the front tab's, but the tab strip names
        // every tab. Walked first and without page contents: a heavy front page (Teams chat) used up
        // the node budget before the tab strip, and the call was never seen.
        if chromium {
            for w in collect(pid: pid, chromium: chromium, maxDepth: maxDepth, maxNodes: 1500, skipWeb: true) {
                for t in w.labels.compactMap(callTab) { hits.insert("tab:" + t) }
            }
        }
        return hits
    }

    /// Teams web also titles a calendar meeting with its own name ("Search Page Review … | Microsoft
    /// Teams"): any "<title> | Microsoft Teams" counts, except Teams' own sections.
    /// Meet does the same for a calendar meeting ("Meet - Login Page Review").
    static let callPattern = #"Meet - [a-z]{3}-[a-z]{4}-[a-z]{3}|^Meet [–-] (?!Inactive tab|Etkin olmayan sekme)[^|•]{2,80}|Zoom Meeting|\b(Meeting|Meet now|Call|Toplantı)\b[^•,|]{0,80}\| Microsoft Teams|^(?!(?:Chat|Sohbet|Activity|Etkinlik|Calendar|Takvim|Calls|Aramalar|Teams|Ekipler|Files|Dosyalar|OneDrive|Apps|Uygulamalar|Home|Ana Sayfa|Search|Arama|Settings|Ayarlar|People|Kişiler|Copilot|Notifications|Bildirimler)\b)[^|•]{2,120}\| Microsoft Teams"#

    /// "Meet - abc-defg-hij" (a live Meet tab carries its code; a discarded one doesn't) or a Zoom web call.
    static func callTab(_ label: String) -> String? {
        // Teams web: only a meeting tab. Not 🔊: a logged-in Teams tab keeps audio open all day. "Chat | … | Microsoft Teams" alone
        // plus the browser's mic for anything else (dictation) was a false START.
        label.range(of: callPattern, options: .regularExpression)
            .map { String(label[$0]).trimmingCharacters(in: .whitespaces) }
    }

    /// Debug: every distinct label, in tree order.
    /// The window whose tree holds a leave control (the call), with its frame in global screen points
    /// (top-left origin, like SCWindow.frame). For apps whose window titles can't be read (new Teams).
    static func callWindow(pid: pid_t, leave: Set<String>, chromium: Bool) -> (title: String?, frame: CGRect)? {
        for w in collect(pid: pid, chromium: chromium, maxDepth: 25, maxNodes: 4000) {
            if let f = w.frame, w.labels.contains(where: { leave.contains($0.lowercased()) }) { return (w.title, f) }
        }
        return nil
    }

    static func allLabels(pid: pid_t, chromium: Bool) -> [String] {
        var seen = Set<String>()
        return collect(pid: pid, chromium: chromium, maxDepth: 60, maxNodes: 20000).flatMap(\.labels).filter { seen.insert($0).inserted }
    }

    /// Per window: its title and every AXTitle/AXDescription inside. `skipWeb`: don't descend into
    /// page contents (AXWebArea) — the browser's own chrome (tab strip) only.
    static func collect(pid: pid_t, chromium: Bool, maxDepth: Int, maxNodes: Int,
                                skipWeb: Bool = false) -> [(title: String?, labels: [String], frame: CGRect?)] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        if chromium {
            enabledLock.lock()
            let first = enabledPIDs.insert(pid).inserted
            enabledLock.unlock()
            if first { AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue) }
        }
        var found: [String] = []
        var out: [(title: String?, labels: [String], frame: CGRect?)] = []
        var budget = maxNodes
        var aborted = false

        func copy(_ e: AXUIElement, _ attr: String) -> CFTypeRef? {
            var v: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(e, attr as CFString, &v)
            if err == .cannotComplete { aborted = true }   // app hung / timed out: give up this pass
            return err == .success ? v : nil
        }

        func walk(_ e: AXUIElement, _ depth: Int) {
            guard !aborted, depth <= maxDepth, budget > 0 else { return }
            budget -= 1
            for attr in [kAXTitleAttribute, kAXDescriptionAttribute] {
                if let s = copy(e, attr) as? String, !s.isEmpty { found.append(s) }
            }
            if skipWeb, (copy(e, kAXRoleAttribute) as? String) == "AXWebArea" { return }
            for k in (copy(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { walk(k, depth + 1) }
        }

        for w in (copy(app, kAXWindowsAttribute) as? [AXUIElement]) ?? [] {
            guard !aborted else { break }
            found = []
            walk(w, 0)
            var pos = CGPoint.zero, size = CGSize.zero
            let frame: CGRect? = {
                guard let p = copy(w, kAXPositionAttribute), let s = copy(w, kAXSizeAttribute),
                      AXValueGetValue(p as! AXValue, .cgPoint, &pos), AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
                return CGRect(origin: pos, size: size)
            }()
            out.append((copy(w, kAXTitleAttribute) as? String, found, frame))
        }
        return out
    }
}
