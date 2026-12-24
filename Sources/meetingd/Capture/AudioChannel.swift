import AVFoundation
import QuartzCore

/// One recorded channel (mic or system): resample → pad gaps → WAV + live chunks.
/// Timeline: sample 0 = recording start (shared by both channels), so offsets in
/// both files line up. Gaps (sleep, SCK delivering nothing in silence) are padded
/// with zeros so position stays tied to wall time.
final class AudioChannel {
    let name: String
    private let queue: DispatchQueue
    private let resampler = Resampler()
    private let writer: WavWriter
    private var chunker = Chunker()
    private let chunkDir: URL
    private let startTime: CFTimeInterval
    private let onChunk: (ChunkRecord) -> Void
    private var written = 0
    private var closed = false               // guarded by queue
    var padToWallClock = true                // false for a tablet channel (set before audio arrives)
    var emitChunks = true                    // false for a tablet channel: each piece is chunked on its own

    init(name: String, dir: URL, startTime: CFTimeInterval, append: Bool = false, onChunk: @escaping (ChunkRecord) -> Void) throws {
        self.name = name
        self.queue = DispatchQueue(label: "meetingd.channel.\(name)")
        self.writer = try WavWriter(url: dir.appendingPathComponent("\(name).wav"), append: append)
        written = writer.frames                  // resumed: the gap up to now is zero-padded as usual
        chunker.startAt(written)
        self.chunkDir = dir.appendingPathComponent("chunks")
        try FileManager.default.createDirectory(at: chunkDir, withIntermediateDirectories: true)
        self.startTime = startTime
        self.onChunk = onChunk
        if name == "room" { chunker.rmsGate = Chunker.roomGate }
    }

    /// Called on the audio thread with the buffer's capture time (host-clock seconds,
    /// same base as CACurrentMediaTime). Resample there (the buffer may be reused after
    /// we return), then hand plain samples to our queue.
    /// Pause: buffers are dropped; on resume the gap is zero-padded as usual, so
    /// the timeline stays wall-clock aligned and nothing said meanwhile exists anywhere.
    private let pauseLock = NSLock()
    private var _paused = false
    var paused: Bool {
        get { pauseLock.lock(); defer { pauseLock.unlock() }; return _paused }
        set { pauseLock.lock(); _paused = newValue; pauseLock.unlock() }
    }

    func append(_ buf: AVAudioPCMBuffer, at hostSeconds: Double?) {
        if paused {
            // Measured, never written: "muted but you're talking".
            let x = resampler.convert(buf)           // any device format; the samples are thrown away
            let r = x.isEmpty ? 0 : (x.reduce(0) { $0 + $1 * $1 } / Float(x.count)).squareRoot()
            levelLock.lock(); zeroSince = 0; pausedLevel = r; pausedLevelAt = CACurrentMediaTime(); levelLock.unlock()
            return
        }
        let now = CACurrentMediaTime()
        let samples = resampler.convert(buf)
        guard !samples.isEmpty else { return }
        let rms = (samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count)).squareRoot()
        levelLock.lock(); lastLevel = rms; lastLevelAt = now
        if rms > 0 { zeroSince = 0 } else if zeroSince == 0 { zeroSince = now }
        levelLock.unlock()
        // Prefer the buffer's own timestamp; fall back to callback time if it's missing or
        // implausible (another clock base).
        let fallback = now - Double(buf.frameLength) / buf.format.sampleRate
        let t = hostSeconds.flatMap { abs($0 - now) < 5 ? $0 : nil } ?? fallback
        let startSec = t - startTime
        queue.async { [self] in
            guard !closed else { return }                          // late callback after finish/discard
            var gap = Int(max(0, startSec) * Resampler.rate) - written
            if gap > 1600 {                                        // > 100 ms behind wall time
                while gap > 0 {                                    // 1 s blocks: a wake after hours mustn't allocate GBs
                    let n = min(gap, 16000)
                    consume([Float](repeating: 0, count: n))
                    gap -= n
                }
            }
            consume(samples)
            captured += samples.count
            onSamples?(samples, written - samples.count)
        }
    }

    /// Tablet live (no audio device): 16 kHz samples placed at their own timeline position. A gap
    /// becomes silence, an overlap with what is already written is dropped (the final pass rebuilds
    /// the whole recording from the pieces anyway).
    func appendAt(_ samples: [Float], sample at: Int) {
        if paused || samples.isEmpty { return }
        let rms = (samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count)).squareRoot()
        levelLock.lock(); lastLevel = rms; lastLevelAt = CACurrentMediaTime(); levelLock.unlock()
        queue.async { [self] in
            guard !closed else { return }
            var gap = at - written
            while gap > 0 { let n = min(gap, 16000); consume([Float](repeating: 0, count: n)); gap -= n }
            let fresh = gap < 0 ? Array(samples.dropFirst(min(-gap, samples.count))) : samples
            guard !fresh.isEmpty else { return }
            consume(fresh)
            captured += fresh.count
            onSamples?(fresh, written - fresh.count)
        }
    }

    func close() {
        queue.sync {
            guard !closed else { return }
            closed = true
            if let c = chunker.flush() { emit(c) }
            // Pad to the end of the recording, so a channel that went quiet (SCK delivers
            // nothing for silence) still ends with the meeting. Capped at 2 h of padding.
            // The tablet's t0 is its only clock (CACurrentMediaTime stops during sleep): no padding there.
            var gap = padToWallClock ? min(Int((CACurrentMediaTime() - startTime) * Resampler.rate) - written, 7200 * 16000) : 0
            while gap > 1600 { let n = min(gap, 16000); writer.write([Float](repeating: 0, count: n)); written += n; gap -= n }
            writer.close()
        }
    }

    /// Every 16 kHz block as written, with its sample index on the timeline (ElevenLabs live). Channel queue.
    var onSamples: (([Float], Int) -> Void)?

    var seconds: Double { queue.sync { Double(written) / Resampler.rate } }
    /// Audio that really arrived (the WAV is zero-padded to wall time, so `seconds` is always the
    /// meeting's length — "partial" never triggered).
    var capturedSeconds: Double { queue.sync { Double(captured) / Resampler.rate } }
    private var captured = 0

    private let levelLock = NSLock()
    private var lastLevel: Float = 0
    private var lastLevelAt: CFTimeInterval = 0
    private var zeroSince: CFTimeInterval = 0
    /// Seconds buffers have kept arriving as exact digital zeros. A real mic never gives that (its
    /// noise floor isn't 0): another app holds it exclusively — Safari's Meet does.
    /// 0 once sound arrives or nothing arrives (SCK sends nothing for silence).
    var zeroSeconds: Double {
        levelLock.lock(); defer { levelLock.unlock() }
        let now = CACurrentMediaTime()
        return zeroSince > 0 && now - lastLevelAt < 2 ? now - zeroSince : 0
    }
    private var pausedLevel: Float = 0
    private var pausedLevelAt: CFTimeInterval = 0
    /// While paused/muted: the dropped input's loudness on the same 0…1 scale as `level`.
    var mutedLevel: Float {
        levelLock.lock(); defer { levelLock.unlock() }
        guard CACurrentMediaTime() - pausedLevelAt < 0.4, pausedLevel > 0 else { return 0 }
        return min(1, max(0, (20 * log10(pausedLevel) + 50) / 40))
    }
    /// Last buffer's loudness, 0…1 over −50…−10 dBFS; 0 once nothing arrived for 0.4 s (SCK sends
    /// nothing for silence). For the menu bar meter only.
    var level: Float {
        levelLock.lock(); defer { levelLock.unlock() }
        guard CACurrentMediaTime() - lastLevelAt < 0.4, lastLevel > 0 else { return 0 }
        return min(1, max(0, (20 * log10(lastLevel) + 50) / 40))
    }

    private func consume(_ s: [Float]) {
        writer.write(s)
        written += s.count
        if emitChunks { for c in chunker.feed(s) { emit(c) } }
    }

    private func emit(_ c: Chunk) {
        let t0 = c.startSample * 1000 / 16000, t1 = (c.startSample + c.samples.count) * 1000 / 16000
        let url = chunkDir.appendingPathComponent("\(name)-\(String(format: "%08d", t0)).wav")
        do {
            try WavWriter.write(c.samples, to: url)
            onChunk(ChunkRecord(channel: name, t0_ms: t0, t1_ms: t1, file: "chunks/\(url.lastPathComponent)"))
        } catch {
            Log.line("chunk write failed \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }
}

struct ChunkRecord: Codable {
    let channel: String
    let t0_ms: Int
    let t1_ms: Int
    let file: String
}

/// "Mikrofon kapalı ama konuşuyorsun": ~2 s of loud muted mic while the other side is quiet (their
/// voice from the speakers must not count), decaying in between. Fires once, again after 2 min if still muted.
struct MutedSpeech {
    private var loud = 0.0
    private var lastFired = -Double.infinity
    private var clock = 0.0
    mutating func reset() { loud = 0; lastFired = -.infinity }
    /// mic / other: 0…1 (−50…−10 dBFS); 0.45 ≈ −32 dBFS, 0.25 ≈ −40 dBFS.
    mutating func step(mic: Float, other: Float, dt: Double) -> Bool {
        clock += dt
        loud = mic > 0.45 && other < 0.25 ? loud + dt : max(0, loud - dt / 2)
        guard loud >= 2, clock - lastFired >= 120 else { return false }
        lastFired = clock; loud = 0
        return true
    }
}
