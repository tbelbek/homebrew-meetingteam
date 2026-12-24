import Foundation

/// A recording suspended because the app quit mid-meeting (restart, update).
/// The next launch continues the same folder if the same meeting is seen
/// again within `window`; otherwise it is ended like a finished recording and gets its final pass.
enum Resume {
    struct State: Codable { let id: String; let app: String; let key: String?; let title: String?; let at: Double }
    struct Back { let dir: URL; let meta: MeetingMeta; let state: State; let seconds: Double }
    static let window: TimeInterval = 600

    static var url: URL { MeetingStore.root.deletingLastPathComponent().appendingPathComponent("resume.json") }
    static func load() -> State? { (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(State.self, from: $0) } }
    static func clear() { try? FileManager.default.removeItem(at: url) }
    static func fresh(_ s: State, now: Date = Date()) -> Bool { now.timeIntervalSince1970 - s.at < window }

    static func save(_ s: State) {
        if let d = try? JSONEncoder().encode(s) { try? d.write(to: url, options: .atomic) }
        schedule(s)
    }

    /// In this process: the window runs out with nobody resuming it → end it. (A quitting process never fires this.)
    static func schedule(_ s: State) {
        let left = max(1, window - (Date().timeIntervalSince1970 - s.at) + 1)
        DispatchQueue.main.asyncAfter(deadline: .now() + left) {
            guard load()?.at == s.at, let d = expire() else { return }
            FinalTranscript.run(dir: d)
        }
    }

    private static func meta(_ d: URL) -> MeetingMeta? {
        (try? Data(contentsOf: d.appendingPathComponent("meeting.json"))).flatMap { try? JSONDecoder().decode(MeetingMeta.self, from: $0) }
    }

    /// Longest channel WAV in seconds (16 kHz mono PCM16, 44-byte header): where the timeline stopped.
    static func wavSeconds(_ d: URL) -> Double {
        ["mic", "room", "system"].compactMap { n -> Int? in
            (try? FileManager.default.attributesOfItem(atPath: d.appendingPathComponent("\(n).wav").path))?[.size] as? Int
        }.map { Double(max(0, $0 - 44) / 2) / 16000 }.max() ?? 0
    }

    /// The suspended recording a new begin continues: same app, same call (when both sides know it), in the window.
    static func take(app: String, key: String?, now: Date = Date()) -> Back? {
        guard let s = load(), s.app == app, s.key == nil || key == nil || s.key == key, fresh(s, now: now) else { return nil }
        let d = MeetingStore.root.appendingPathComponent(s.id, isDirectory: true)
        guard let m = meta(d), m.status == "suspended" else { clear(); return nil }
        clear()
        return Back(dir: d, meta: m, state: s, seconds: wavSeconds(d))
    }

    /// Not coming back (window over, or another meeting began): mark it finished. Returns it for the final pass.
    static func expire() -> URL? {
        guard let s = load() else { return nil }
        clear()
        let d = MeetingStore.root.appendingPathComponent(s.id, isDirectory: true)
        guard var m = meta(d), m.status == "suspended" else { return nil }
        let mic = m.prior_captured?["mic"] ?? 0, sys = m.prior_captured?["system"] ?? 0
        m.status = mic < 1 || (m.app != "In person" && sys < 1) ? "partial" : "done"
        MeetingStore.write(m, to: d)
        Log.line("REC \(m.status) \(s.id) (askıdaki kayıt geri gelmedi)")
        return d
    }
}
