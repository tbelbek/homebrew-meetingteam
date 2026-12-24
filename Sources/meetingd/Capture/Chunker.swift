import Foundation

struct Chunk {
    let startSample: Int     // channel timeline, 16 kHz
    let samples: [Float]
}

/// Cuts a 16 kHz stream into live-transcription chunks: closes at ≥ 0.3 s silence once
/// the chunk is ≥ 2 s, or hard at 8 s. (Was 8–15 s, too slow — the wait
/// for a chunk to close is most of the live delay, STT itself is ~1–2 s.)
/// Voice = energy well above an adaptive noise floor (fan/AC hum), sustained for
/// ≥ 4 hops (~130 ms): keyboard clicks and table taps are < 30 ms and used to pass as
/// speech, then Whisper wrote nonsense for them. Chunks with < 0.4 s of
/// voice are dropped (Whisper hallucinates on silence/noise). No VAD model.
struct Chunker {
    static let hop = 512                     // 32 ms
    static let prerollHops = 9               // ≈ 0.3 s
    var minSeconds = 2.0                     // was 3: words reach the screen ~0.5 s sooner
    var maxSeconds = 8.0
    var silenceToClose = 0.3
    var minVoiceSeconds = 0.3                // "Evet", "ok" (~0.3 s) are answers, not noise
    var rmsGate: Float = 0.012               // absolute floor ≈ −38 dBFS
    /// A laptop mic across a table (in-person, speakers) sits at −40…−47 dBFS: under the call gate
    /// nothing was ever chunked. The adaptive floor still rejects hum.
    static let roomGate: Float = 0.003       // ≈ −50 dBFS
    var floorFactor: Float = 3               // voice must be this many × the noise floor
    static let minRun = 4                    // consecutive loud hops (~130 ms) to count as voice

    private var buf: [Float] = []
    private var bufStart = 0
    private var pending: [Float] = []
    private var consumed = 0                 // samples moved from pending into buf
    private var voicedHops = 0
    private var silentRun = 0
    private var loudRun = 0
    private var noiseFloor: Float = 0.003
    private var recent: [Float] = []         // last 8 hop RMS values (~0.25 s)

    private func hops(_ s: Double) -> Int { Int(s * 16000 / Double(Self.hop)) }

    /// A resumed recording: positions continue from the samples already on the timeline.
    mutating func startAt(_ sample: Int) { consumed = sample }

    mutating func feed(_ samples: [Float]) -> [Chunk] {
        pending += samples
        var out: [Chunk] = []
        var i = 0
        while pending.count - i >= Self.hop {
            let h = pending[i ..< i + Self.hop]
            i += Self.hop
            if buf.isEmpty { bufStart = consumed }
            buf += h
            consumed += Self.hop
            let rms = (h.reduce(0) { $0 + $1 * $1 } / Float(Self.hop)).squareRoot()
            // Stationary sound (fan, AC, hum: level flat within ±30 % for ~0.25 s) is noise,
            // whatever its level; speech rises and falls with every syllable.
            recent.append(rms)
            if recent.count > 8 { recent.removeFirst() }
            if recent.count == 8, let lo = recent.min(), let hi = recent.max(), lo > 0, hi / lo < 1.3 {
                noiseFloor = min(0.05, max(noiseFloor, lo))
            }
            let loud = rms > max(rmsGate, noiseFloor * floorFactor)
            if loud {
                loudRun += 1
                silentRun = 0
                // A run only counts once it's long enough; then all of it counts.
                if loudRun == Self.minRun { voicedHops += Self.minRun } else if loudRun > Self.minRun { voicedHops += 1 }
            } else {
                loudRun = 0
                silentRun += 1
                // Track the room's steady noise: drop fast, rise slowly, never above −26 dBFS.
                noiseFloor = rms < noiseFloor ? rms : min(0.05, noiseFloor * 0.98 + rms * 0.02)
                noiseFloor = max(noiseFloor, 0.0005)
            }
            // Nothing said yet: keep only ~0.3 s of pre-roll so a chunk starts at speech,
            // not 14 s of silence followed by a mid-word hard cut.
            if voicedHops == 0 && buf.count > Self.prerollHops * Self.hop {
                buf.removeFirst(Self.hop)
                bufStart += Self.hop
            }

            let len = buf.count / Self.hop
            if len >= hops(maxSeconds) || (len >= hops(minSeconds) && silentRun >= hops(silenceToClose)) {
                if let c = close() { out.append(c) }
            }
        }
        pending.removeFirst(i)
        return out
    }

    /// Emit whatever is buffered (end of recording).
    mutating func flush() -> Chunk? { close() }

    private mutating func close() -> Chunk? {
        defer { buf = []; voicedHops = 0; silentRun = 0; loudRun = 0 }
        guard voicedHops >= hops(minVoiceSeconds) else { return nil }
        return Chunk(startSample: bufStart, samples: buf)
    }
}
