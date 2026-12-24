import Foundation

/// On speakers, the mic also hears the other side, so their sentence shows up twice:
/// once as "Them" (system) and once as "You" (mic). Keep the system line, drop the mic
/// copy: a mic line whose words are ≥ 70 % present in system lines overlapping it in
/// time (±2 s) is an echo. Headphones never trigger this.
///
/// Live: mic lines are held up to `hold` seconds so the system line (transcribed in the
/// same queue, sometimes a bit later) has a chance to arrive; system lines pass at once.
final class EchoFilter {
    var hold: TimeInterval = 8               // wall-clock cap; normally released earlier (below)
    private var pendingMic: [(LiveLine, Date)] = []
    private var recentSystem: [LiveLine] = []
    private(set) var dropped = 0

    /// Returns the lines that can be shown now.
    func add(_ l: LiveLine, now: Date = Date()) -> [LiveLine] {
        if l.channel == "mic" {
            pendingMic.append((l, now))
            return []
        }
        recentSystem.append(l)
        if recentSystem.count > 40 { recentSystem.removeFirst(recentSystem.count - 40) }
        // A system line may resolve held mic lines right away.
        var out = [l]
        pendingMic.removeAll { m, _ in
            if Self.isEcho(m, of: recentSystem) { dropped += 1; return true }
            // System transcription has moved past this mic line: no echo can still come.
            if l.t0_ms > m.t1_ms + 2000 { out.append(m); return true }
            return false
        }
        out += release(now: now, force: false)
        return out
    }

    /// Called every second: mic lines whose hold expired are released (or dropped as echo).
    func tick(now: Date = Date()) -> [LiveLine] { release(now: now, force: false) }

    /// End of meeting: release everything left.
    func flush() -> [LiveLine] { release(now: .distantFuture, force: true) }

    private func release(now: Date, force: Bool) -> [LiveLine] {
        var out: [LiveLine] = []
        pendingMic.removeAll { m, at in
            guard force || now.timeIntervalSince(at) >= hold else { return false }
            if Self.isEcho(m, of: recentSystem) { dropped += 1 } else { out.append(m) }
            return true
        }
        return out
    }

    // MARK: pure

    static func words(_ s: String) -> [String] {
        s.lowercased(with: Locale(identifier: "tr_TR")).split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// Echo = the same words in the same order: ≥ 70 % of the mic words as a subsequence of
    /// the overlapping system text (LCS) AND a contiguous run of ≥ 3 words. A bag-of-words test
    /// dropped short real replies against a long system line.
    static func isEcho(_ mic: LiveLine, of system: [LiveLine]) -> Bool {
        let mw = words(mic.text)
        guard mw.count >= 3 else { return false }            // "evet", "tamam" are real replies
        let sw = system.filter { $0.t0_ms <= mic.t1_ms + 2000 && $0.t1_ms >= mic.t0_ms - 2000 }
            .sorted { $0.t0_ms < $1.t0_ms }.flatMap { words($0.text) }
        guard !sw.isEmpty else { return false }
        let (lcs, run) = Self.match(mw, sw)
        return Double(lcs) / Double(mw.count) >= 0.7 && run >= 3
    }

    /// Longest common subsequence length and longest common contiguous run (word level).
    static func match(_ a: [String], _ b: [String]) -> (lcs: Int, run: Int) {
        var lcs = [Int](repeating: 0, count: b.count + 1), run = [Int](repeating: 0, count: b.count + 1)
        var best = 0
        for i in 1...a.count {
            var prevLCS = 0, prevRun = 0
            for j in 1...b.count {
                let keepLCS = lcs[j], keepRun = run[j]
                if a[i - 1] == b[j - 1] {
                    lcs[j] = prevLCS + 1
                    run[j] = prevRun + 1
                    best = max(best, run[j])
                } else {
                    lcs[j] = max(lcs[j], lcs[j - 1])
                    run[j] = 0
                }
                prevLCS = keepLCS; prevRun = keepRun
            }
        }
        return (lcs[b.count], best)
    }

    /// Whole-meeting pass (final transcript).
    static func dedupe(_ lines: [LiveLine]) -> [LiveLine] {
        let sys = lines.filter { $0.channel != "mic" }
        return lines.filter { $0.channel != "mic" || !isEcho($0, of: sys) }
    }
}
