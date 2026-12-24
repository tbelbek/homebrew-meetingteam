import AppKit

/// Collects one Observation from the probes. AX is only walked for apps holding the mic,
/// playing audio with a call window, or the active meeting app, off the main thread every 3 s;
/// ticks read the last cached result.
final class Observer {
    let calendar = CalendarProbe()
    private var lastMicUsers: Set<String> = []
    private var lastNoID = ""

    private let axQueue = DispatchQueue(label: "meetingd.ax", qos: .utility)
    private let axLock = NSLock()
    private var axHits: [String: Set<String>] = [:]   // guarded by axLock
    private var axBusy = false                        // guarded by axLock
    private var axLastRun = Date.distantPast

    func observe(activeApp: String?, activeID: String? = nil) -> Observation {
        var o = Observation()

        let me = getpid()
        let procs = MicProcessProbe.all().filter { $0.pid != me }
        let ids = Set(procs.filter(\.input).map(\.bundleID))
        if ids != lastMicUsers {
            Log.line("mic users: \(ids.isEmpty ? "-" : ids.sorted().joined(separator: ", "))")
            lastMicUsers = ids
        }
        for app in meetingApps {
            if procs.contains(where: { $0.input && app.owns(bundleID: $0.bundleID) }) { o.micApps.insert(app.name) }
            if procs.contains(where: { $0.output && app.owns(bundleID: $0.bundleID) }) { o.audioApps.insert(app.name) }
        }

        let wins = WindowProbe.windows()
        for w in wins {
            guard let title = w.title,
                  let app = meetingApps.first(where: { $0.ownerNames.contains(w.owner) }),
                  app.titleMatches(title) else { continue }
            // Several call windows (the next meeting's lobby): the active meeting's wins, else the first.
            if o.windowTitles[app.name] == nil || (activeID != nil && MeetingDetector.meetingID(title) == activeID) {
                o.windowTitles[app.name] = title
            }
        }

        if AXProbe.trusted {
            // + apps playing audio with a call window: a muted / listen-only call needs its leave control too.
            let targets = o.micApps.union(activeApp.map { [$0] } ?? []).union(o.audioApps.filter { o.windowTitles[$0] != nil })
            scheduleAX(targets)
            axLock.lock(); let hits = axHits; axLock.unlock()
            for app in meetingApps where targets.contains(app.name) {
                if hits[app.name, default: []].contains(where: { app.leaveLabels.contains($0.lowercased()) }) {
                    o.axApps.insert(app.name)
                }
                if hits[app.name, default: []].contains(where: { app.joinLabels.contains($0.lowercased()) }) {
                    o.joinApps.insert(app.name)
                    o.joinIDs[app.name] = Set(hits[app.name, default: []].filter { $0.hasPrefix("joinid:") }.map { String($0.dropFirst(7)) })
                }
                if hits[app.name, default: []].contains(where: { ownShareLabels.contains($0.lowercased()) }) {
                    o.sharingApps.insert(app.name)
                }
                // The call's tab isn't the front one: its tab-strip title stands in for the window title.
                let tabs = hits[app.name, default: []].filter { $0.hasPrefix("tab:") }.map { String($0.dropFirst(4)) }.sorted()
                if let t = tabs.first(where: { activeID != nil && MeetingDetector.meetingID($0) == activeID }) {
                    if MeetingDetector.meetingID(o.windowTitles[app.name]) != activeID { o.windowTitles[app.name] = t }
                } else if o.windowTitles[app.name] == nil, let t = tabs.first {
                    o.windowTitles[app.name] = t
                }
            }
        }

        // In a call (mic + leave control) but no meeting id → no START. Log what the windows say,
        // once per change (a call in Safari was once not detected; cause unknown).
        for a in MeetingDetector.browsers where o.micApps.contains(a) && o.axApps.contains(a) && MeetingDetector.meetingID(o.windowTitles[a]) == nil {
            let owners = meetingApps.first { $0.name == a }?.ownerNames ?? []
            let s = "\(a): " + wins.filter { owners.contains($0.owner) }.map { $0.title ?? "(no title)" }.joined(separator: " | ")
            if s != lastNoID { lastNoID = s; Log.line("tarayıcıda görüşme var ama Meet kodu yok → \(s)") }
        }
        o.calendar = calendar.current()
        return o
    }

    private func scheduleAX(_ targets: Set<String>) {
        let now = Date()
        axLock.lock()
        defer { axLock.unlock() }
        guard !axBusy, now.timeIntervalSince(axLastRun) >= 3 else { return }
        if targets.isEmpty { axHits = [:]; return }
        axBusy = true
        axLastRun = now
        let jobs = meetingApps.filter { targets.contains($0.name) }.compactMap { app in mainPID(app).map { (app, $0) } }
        axQueue.async { [weak self] in
            var result: [String: Set<String>] = [:]
            for (app, pid) in jobs {
                result[app.name] = AXProbe.findLabels(pid: pid, labels: app.leaveLabels.union(shareLabels).union(app.joinLabels), join: app.joinLabels,
                                                      chromium: app.chromium)
            }
            guard let self else { return }
            self.axLock.lock()
            let old = self.axHits
            self.axHits = result
            self.axBusy = false
            self.axLock.unlock()
            for (name, hits) in result where hits != old[name, default: []] {
                Log.line("ax \(name): \(hits.isEmpty ? "-" : hits.sorted().joined(separator: ", "))")
            }
        }
    }

    private func mainPID(_ app: MeetingApp) -> pid_t? {
        for id in app.mainBundleIDs {
            if let r = NSRunningApplication.runningApplications(withBundleIdentifier: id).first {
                return r.processIdentifier
            }
        }
        return nil
    }
}
