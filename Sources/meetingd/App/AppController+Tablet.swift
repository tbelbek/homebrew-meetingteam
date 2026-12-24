import Foundation

/// Tablet live (contract with the tablet app): the tablet records, this Mac transcribes it live,
/// with the brain's cards, into an export the tablet shows as its live page. The Mac's own meeting
/// wins: a candidate/start/in-person here drops the tablet session to batch (`import` at its end).
extension AppController {
    var tabletLiveID: String? { tabletLive?.id }

    @discardableResult
    func startTabletLive(_ id: String) -> String? {
        guard TabletImport.valid(id) else { return "geçersiz kimlik" }
        if tabletLiveID == id { return nil }                                   // the hub retried: already running
        if tabletLive != nil { endTabletLive(why: "yeni tablet toplantısı") }
        guard tabletLive == nil, !recorder.isRecording, inPerson == nil, detector.activeApp == nil, !detector.isCandidate else {
            return "meşgul: bu Mac bir toplantı kaydediyor"
        }
        let src = TabletImport.inbox.appendingPathComponent(id)
        guard let data = try? Data(contentsOf: src.appendingPathComponent("meta.json")),
              let meta = try? JSONDecoder().decode(TabletImport.Meta.self, from: data) else { return "meta.json okunamadı" }
        let start = meta.started_at.date
        let title = meta.title?.isEmpty == false ? meta.title! : "Tablet kaydı"
        resetLive()
        guard recorder.beginTablet(id: id, start: start), let d = recorder.dir else { return "kayıt başlatılamadı" }
        recorder.confirm(title: title, event: nil, signals: ["tablet"])
        if Team.personal, let l = meta.language, ["tr", "en"].contains(l) { recorder.setLanguage(l) }
        export = MeetingExport(id: id, title: title, app: "In person", event: nil, start: start)
        export?.setSource("tablet")
        startBrain(dir: d, app: "In person", title: title, event: nil)
        let w = TabletLive(id: id)
        w.onSamples = { [weak self] s, at in self?.recorder.feedTablet(s, at: at) }
        w.onRealtime = { [weak self] segs in self?.recorder.feedTabletRealtime(segs) }
        tabletLive = w
        w.start()
        Log.line("START app=Tablet title=\"\(title)\" signals=tablet-live")
        render(); writeStatus()
        return nil
    }

    /// Close the live session; the pieces stay in the inbox and `import <id>` makes the final pass.
    func endTabletLive(why: String) {
        guard let w = tabletLive else { return }
        w.stop()
        tabletLive = nil
        Log.line("tablet canlı bitti (\(why)): \(w.id), \(w.fed) parça canlı işlendi")
        recorder.finish()
        stopBrain()
        export?.finish(); export = nil
        resetLive()
        render(); writeStatus()
    }
}
