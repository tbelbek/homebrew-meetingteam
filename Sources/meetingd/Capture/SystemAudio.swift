import ScreenCaptureKit
import AVFoundation

/// The other side: audio of the meeting app (and its helper processes) via ScreenCaptureKit.
/// Restarts on stream errors (3 tries, 2 s apart).
final class SystemAudio: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "meetingd.sck.audio")
    private var prefixes: [String] = []
    private var retries = 0
    private var stopped = false
    var onBuffer: ((AVAudioPCMBuffer, Double?) -> Void)?
    /// Microphone through the same stream (macOS 15+): same clock as the other side, and
    /// SCK handles device changes itself — AVAudioEngine hung in CoreAudio on device changes.
    var onMic: ((AVAudioPCMBuffer, Double?) -> Void)?
    var captureMic = false
    var onGiveUp: ((String) -> Void)?        // main thread: the other side isn't being recorded

    // State (stream, retries, stopped) is only touched on the main thread.
    func start(bundlePrefixes: [String]) {
        dispatchPrecondition(condition: .onQueue(.main))
        prefixes = bundlePrefixes
        stopped = false
        Task { await self.open() }
    }

    func stop() {
        dispatchPrecondition(condition: .onQueue(.main))
        stopped = true
        let s = stream
        stream = nil
        Task { try? await s?.stopCapture() }
    }

    @MainActor private func open() async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let display = content.displays.first else { throw err("no display") }
            // Prefix match picks up helpers (com.brave.Browser.helper, teams2.modulehost)
            // if SCK lists them as applications. ⚠️ P1 check: does it?
            // No prefixes (a meeting started by hand, any app): the whole computer's sound, meetingd's own excluded.
            let apps = content.applications.filter { a in prefixes.contains { a.bundleIdentifier.hasPrefix($0) } }
            guard prefixes.isEmpty || !apps.isEmpty else { throw err("app not found: \(prefixes.joined(separator: ","))") }
            Log.line("system audio: \(prefixes.isEmpty ? "bilgisayarın tüm sesi" : apps.map(\.bundleIdentifier).sorted().joined(separator: ", "))")

            let cfg = SCStreamConfiguration()
            cfg.capturesAudio = true
            cfg.captureMicrophone = captureMic
            cfg.excludesCurrentProcessAudio = true
            cfg.sampleRate = 48000
            cfg.channelCount = 2
            cfg.width = 2; cfg.height = 2                          // video unused
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)

            let me = content.applications.filter { $0.bundleIdentifier == Bundle.main.bundleIdentifier }
            let filter = prefixes.isEmpty ? SCContentFilter(display: display, excludingApplications: me, exceptingWindows: [])
                : SCContentFilter(display: display, including: apps, exceptingWindows: [])
            let s = SCStream(filter: filter, configuration: cfg, delegate: self)
            try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)   // no-op; avoids SCK log spam
            if captureMic { try s.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue) }
            try await s.startCapture()
            if stopped { try? await s.stopCapture(); return }
            stream = s
            retries = 0
        } catch {
            Log.line("system audio başlatılamadı: \(error.localizedDescription)")
            retry()
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio || type == .microphone, sb.isValid, let buf = Self.pcm(sb) else { return }
        let pts = sb.presentationTimeStamp
        let t = pts.isValid ? pts.seconds : nil                      // SCK stamps with the host clock
        if type == .audio { onBuffer?(buf, t) } else { onMic?(buf, t) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Log.line("system audio durdu: \(error.localizedDescription)")
        DispatchQueue.main.async { self.stream = nil; self.retry() }
    }

    private func retry() {
        guard !stopped else { return }
        if retries == 3 {
            Log.line("system audio: 3 denemede açılamadı, karşı taraf kaydedilmiyor (10 sn'de bir yeniden denenecek)")
            onGiveUp?("the other side is not being recorded")
        }
        retries += 1
        // After the first 3 quick tries keep trying slowly: a browser relaunched mid-call comes back.
        DispatchQueue.main.asyncAfter(deadline: .now() + (retries <= 3 ? 2 : 10)) { [weak self] in
            guard let self, !self.stopped, self.stream == nil else { return }
            Task { await self.open() }
        }
    }

    private func err(_ m: String) -> NSError { NSError(domain: "meetingd.sck", code: 1, userInfo: [NSLocalizedDescriptionKey: m]) }

    static func pcm(_ sb: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let fd = sb.formatDescription, var asbd = fd.audioStreamBasicDescription,
              let fmt = AVAudioFormat(streamDescription: &asbd) else { return nil }
        let frames = AVAudioFrameCount(sb.numSamples)
        guard frames > 0, let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames) else { return nil }
        buf.frameLength = frames
        let st = CMSampleBufferCopyPCMDataIntoAudioBufferList(sb, at: 0, frameCount: Int32(frames),
                                                              into: buf.mutableAudioBufferList)
        return st == noErr ? buf : nil
    }
}
