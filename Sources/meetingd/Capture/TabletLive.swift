import Foundation

/// Follows a live tablet meeting's inbox folder and hands each new piece, decoded, to the recorder in
/// seq order at its t0. A missing seq is waited for 2 s, then skipped (live only: the final pass at
/// `import` rebuilds everything from all pieces). Main thread; decoding on its own queue.
final class TabletLive {
    let id: String
    private let src: URL
    private var nextSeq: Int?
    private var waitingSince: Date?
    private var busy = false
    private var timer: Timer?
    private let decodeQueue = DispatchQueue(label: "meetingd.tabletlive", qos: .userInitiated)
    var onSamples: (([Float], Int) -> Void)?       // samples (16 kHz), start sample index
    /// The tablet's own ElevenLabs live segments (inbox/<id>/rt.jsonl), new ones in t0
    /// order — appends may come out of order.
    var onRealtime: (([Realtime.Segment]) -> Void)?
    private var rtSeen = Set<String>()
    private var rtSize = 0
    private(set) var fed = 0

    init(id: String) {
        self.id = id
        src = TabletImport.inbox.appendingPathComponent(id, isDirectory: true)
    }

    func start() {
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.scan() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        scan()
    }

    func stop() { timer?.invalidate(); timer = nil; onSamples = nil }

    private func scanRealtime() {
        let f = src.appendingPathComponent("rt.jsonl")
        let size = ((try? FileManager.default.attributesOfItem(atPath: f.path))?[.size] as? Int) ?? 0
        guard size != rtSize else { return }
        rtSize = size
        let fresh = Realtime.read(f).filter { rtSeen.insert("\($0.t0_ms)|\($0.text)").inserted }.sorted { $0.t0_ms < $1.t0_ms }
        if !fresh.isEmpty { onRealtime?(fresh) }
    }

    private func scan() {
        if timer != nil { scanRealtime() }
        guard !busy, timer != nil else { return }
        let all = TabletImport.pieces(in: src)
        if nextSeq == nil { nextSeq = all.first?.seq }
        guard let want = nextSeq, let first = all.first(where: { $0.seq >= want }) else { return }
        if first.seq != want {
            if waitingSince == nil { waitingSince = Date() }
            // A later piece is already here: the missing one was lost or is being retried. Wait only
            // briefly (10 s held the whole live view back); the final pass has it.
            guard Date().timeIntervalSince(waitingSince!) > 2 else { return }
            Log.line("tablet canlı \(id): parça \(want)…\(first.seq - 1) gelmedi, canlıda atlandı")
        }
        waitingSince = nil
        busy = true
        decodeQueue.async { [weak self] in
            let s = TabletImport.decode(first.url)
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                self.nextSeq = first.seq + 1
                if let s { self.onSamples?(s, first.t0 * 16); self.fed += 1 }
                else { Log.line("tablet canlı \(self.id): parça açılamadı \(first.url.lastPathComponent)") }
                self.scan()
            }
        }
    }
}
