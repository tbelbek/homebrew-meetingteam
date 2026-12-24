import Foundation

/// Streaming 16 kHz mono 16-bit PCM WAV. The header is patched every 5 s, so a crash
/// leaves at most 5 s unaccounted and the file still opens.
final class WavWriter {
    let url: URL
    private let handle: FileHandle
    private(set) var frames = 0
    private var lastPatch = Date()
    private var failed = false

    /// `append`: continue an existing file (a recording resumed after the app restarted).
    init(url: URL, append: Bool = false) throws {
        self.url = url
        let size = append ? (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? nil : nil
        if let size, size >= 44 { frames = (size - 44) / 2 }
        else { FileManager.default.createFile(atPath: url.path, contents: Self.header(dataBytes: 0)) }
        handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(44 + frames * 2))    // a half-written last sample is dropped
        handle.seekToEndOfFile()
    }

    func write(_ samples: [Float]) {
        guard !samples.isEmpty, !failed else { return }
        do { try handle.write(contentsOf: Self.pcm16(samples)) } catch {
            failed = true                                            // disk full etc.: stop writing, keep what we have
            Log.line("wav yazılamadı \(url.lastPathComponent): \(error.localizedDescription)")
            return
        }
        frames += samples.count
        if Date().timeIntervalSince(lastPatch) >= 5 { patchHeader() }
    }

    func close() {
        patchHeader()
        try? handle.close()
    }

    private func patchHeader() {
        lastPatch = Date()
        let bytes = UInt32(min(frames * 2, Int(UInt32.max) - 36))   // WAV is 32-bit: ~37 h cap
        do {
            try handle.seek(toOffset: 4); try handle.write(contentsOf: Self.le32(36 + bytes))
            try handle.seek(toOffset: 40); try handle.write(contentsOf: Self.le32(bytes))
            try handle.seekToEnd()
            try handle.synchronize()
        } catch {
            Log.line("wav başlığı güncellenemedi \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    /// One-shot write (live chunks).
    static func write(_ samples: [Float], to url: URL) throws {
        var d = header(dataBytes: UInt32(samples.count * 2))
        d.append(pcm16(samples))
        try d.write(to: url)
    }

    static func header(dataBytes: UInt32) -> Data {
        var d = Data("RIFF".utf8)
        d.append(le32(36 + dataBytes))
        d.append(Data("WAVEfmt ".utf8))
        d.append(le32(16)); d.append(le16(1)); d.append(le16(1))           // PCM, mono
        d.append(le32(16000)); d.append(le32(32000))                         // rate, byte rate
        d.append(le16(2)); d.append(le16(16))                                // block align, bits
        d.append(Data("data".utf8)); d.append(le32(dataBytes))
        return d
    }

    static func pcm16(_ s: [Float]) -> Data {
        var out = Data(count: s.count * 2)
        out.withUnsafeMutableBytes { raw in
            let p = raw.bindMemory(to: Int16.self)
            for i in s.indices { p[i] = Int16(max(-1, min(1, s[i])) * 32767).littleEndian }
        }
        return out
    }

    private static func le32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
    private static func le16(_ v: UInt16) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
}
