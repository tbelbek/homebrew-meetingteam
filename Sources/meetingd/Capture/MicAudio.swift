import AVFoundation

/// The user's channel. Voice processing stays OFF (the engine default): AEC/NS/AGC
/// damage transcription.
///
/// Every AVAudioEngine call runs on `queue`, never on main: a device change
/// can make `engine.inputNode` block forever inside CoreAudio (HAL GetHWFormat → mach_msg)
/// and, on main, freeze the whole app (no UI, SIGTERM ignored). Now a hang costs only the
/// mic channel; a watchdog reports it.
/// Device changes (headphones, AirPods → HFP): reinstalling the tap on the same engine
/// failed with -10868, so drop the engine, wait, build a new one, retry.
/// shortcut: follows the system default input; if Teams uses a different mic, read it
/// via kAudioProcessPropertyDevices and set the engine's device (plan, P1 risk).
final class MicAudio {
    private let queue = DispatchQueue(label: "meetingd.mic")
    private var engine = AVAudioEngine()          // queue only
    private var observer: NSObjectProtocol?       // queue only
    private var stopped = false                   // queue only
    private var generation = 0                    // queue only
    var onBuffer: ((AVAudioPCMBuffer, Double?) -> Void)?
    var onGiveUp: ((String) -> Void)?             // main thread
    var onStarted: (() -> Void)?                  // main thread

    static func requestAccess(_ done: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: done(true)
        case .notDetermined: AVCaptureDevice.requestAccess(for: .audio) { ok in DispatchQueue.main.async { done(ok) } }
        default: done(false)
        }
    }

    func start() {
        let gen = queue.sync { () -> Int in stopped = false; generation += 1; return generation }
        watch(gen, what: "start")
        queue.async { [self] in
            do {
                try install()
                done(gen)
            } catch {
                Log.line("mic başlatılamadı: \(error.localizedDescription) — yeniden denenecek")
                rebuild(attempt: 2, gen: gen)
            }
        }
    }

    func stop() {
        queue.async { [self] in
            stopped = true
            generation += 1
            teardown()
        }
    }

    // MARK: queue only

    private var completed = Set<Int>()                // queue only

    private func done(_ gen: Int) {
        completed.insert(gen)
        DispatchQueue.main.async { self.onStarted?() }
    }

    private func install() throws {
        let input = engine.inputNode
        let fmt = input.inputFormat(forBus: 0)
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else {
            throw NSError(domain: "meetingd.mic", code: 1, userInfo: [NSLocalizedDescriptionKey: "input device not ready"])
        }
        // format nil: the Resampler adapts to whatever arrives.
        input.installTap(onBus: 0, bufferSize: 4096, format: nil) { [weak self] buf, when in
            self?.onBuffer?(buf, when.isHostTimeValid ? AVAudioTime.seconds(forHostTime: when.hostTime) : nil)
        }
        engine.prepare()
        try engine.start()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                          object: engine, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.queue.async {
                guard !self.stopped else { return }
                Log.line("mic: aygıt değişti, motor yeniden kuruluyor")
                self.generation += 1
                let gen = self.generation
                self.teardown()
                self.watch(gen, what: "yeniden kurma")
                self.rebuild(attempt: 1, gen: gen)
            }
        }
    }

    /// New engine; up to 5 tries, 0.5 s → 2.5 s apart.
    private func rebuild(attempt: Int, gen: Int) {
        queue.asyncAfter(deadline: .now() + 0.5 * Double(attempt)) { [self] in
            guard !stopped, gen == generation else { return }
            engine = AVAudioEngine()
            do {
                try install()
                Log.line("mic: kuruldu (deneme \(attempt))")
                done(gen)
            } catch {
                engine.inputNode.removeTap(onBus: 0)
                if attempt < 5 {
                    rebuild(attempt: attempt + 1, gen: gen)
                } else {
                    Log.line("mic: kurulamadı: \(error.localizedDescription)")
                    DispatchQueue.main.async { self.onGiveUp?("microphone channel stopped") }
                }
            }
        }
    }

    private func teardown() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    /// From any thread: if this (re)start hasn't completed in 12 s, CoreAudio is probably
    /// stuck — say so (the call can't be cancelled; the rest of the app keeps going).
    private func watch(_ gen: Int, what: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
            guard let self else { return }
            // Probe the queue without blocking main: if it's hung, this block never runs.
            var answered = false
            self.queue.async { answered = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                let hung = !answered
                self.queue.async {
                    guard !self.stopped, gen == self.generation, !self.completed.contains(gen) else { return }
                    DispatchQueue.main.async { self.onGiveUp?("microphone device not responding (\(what))") }
                }
                if hung {
                    Log.line("mic: \(what) 12 sn'de bitmedi, CoreAudio takıldı; mikrofon kanalı duruyor")
                    self.onGiveUp?("microphone device not responding (\(what))")
                }
            }
        }
    }
}
