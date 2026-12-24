import AVFoundation

/// Any PCM format → 16 kHz mono Float32 samples. Rebuilds its converter when the
/// input format changes (device switch: AirPods ↔ speakers).
final class Resampler {
    static let rate: Double = 16000
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
    private var converter: AVAudioConverter?
    private var inFormat: AVAudioFormat?

    func convert(_ buf: AVAudioPCMBuffer) -> [Float] {
        if inFormat != buf.format {
            inFormat = buf.format
            converter = AVAudioConverter(from: buf.format, to: outFormat)
            // Downmix by averaging channels rather than taking channel 0 only.
            converter?.downmix = true
        }
        guard let converter, buf.frameLength > 0 else { return [] }
        let cap = AVAudioFrameCount(Double(buf.frameLength) * Self.rate / buf.format.sampleRate) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: cap) else { return [] }
        var fed = false
        var err: NSError?
        converter.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buf
        }
        if let err { Log.line("resampler error: \(err.localizedDescription)"); return [] }
        guard let p = out.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: p, count: Int(out.frameLength)))
    }
}
