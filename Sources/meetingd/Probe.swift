import UserNotifications
import AppKit
import ServiceManagement
import AVFoundation
import Carbon.HIToolbox

enum Permissions {
    static func summary() -> String {
        func m(_ b: Bool) -> String { b ? "✓" : "✗" }
        let mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        return "Microphone \(m(mic)) · Screen Recording \(m(WindowProbe.canReadTitles)) · Accessibility \(m(AXProbe.trusted)) · Calendar \(m(CalendarProbe.authorized)) · Notifications \(Notifier.answered ? m(Notifier.authorized) : "…")"
    }
}

/// `meetingd --probe`: one-shot dump of what each probe sees right now.
/// `meetingd --ax <bundle-id>`: every AXTitle/AXDescription in that app's windows, to learn real labels.
enum Probe {
    /// `meetingd --two-stage-test "<transcript>" ["<context pack>"]`: quick (Haiku, no tools) +
    /// main (Sonnet, tools) on one question; prints when each card lands. No audio.
    /// `meetingd --soak <turns> [pack.md]`: one main brain, many evaluation turns (every 4th a
    /// question), printing per-turn latency, context size and cost — how a long meeting ages
    /// the session. No audio; temp dir.
    static func soak(turns: Int, pack: String?) -> Never {
        Log.toFile = false
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("meetingd-soak-\(getpid())")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let b = Brain(dir: dir, org: .acme)
        var ctx = "Uygulama: Teams\nPencere: Northwind order import sync | acme.com"
        if let pack, let t = try? String(contentsOfFile: pack, encoding: .utf8) { ctx += "\nHAZIRLIK PAKETİ (toplantı öncesi toplandı; önce buna bak):\n\(t.prefix(16000))" }
        let lines = [
            "Them: Let's go through the import flow again, step by step.",
            "Them: The new API returns the order list in pages of one hundred.",
            "You: Tamam, biz de her on beş dakikada bir poll ediyoruz.",
            "Them: We plan to open the beta in spring, the full release right after.",
            "Them: Who is handling the export if the vendor is late?",
            "You: Bunu ekip içinde konuşup dönerim.",
            "Them: The order ID can be fetched again from the API if we lose it, right?",
            "Them: Invoices will use the price from the contract, fixed for now.",
            "You: Peki bakım modunda bildirim gönderiyor muyuz?",
            "Them: For the beta we need twenty testers by the end of the month.",
            "Them: Our architects want a message queue between our systems.",
            "You: Bizde şu an yok, araştırmamız lazım.",
        ]
        var i = 0, rows: [(Double, Int, Double)] = []
        let started = Date()
        b.onCard = { c in print("    kart [\(c.type)] \(c.title)") }
        b.start(context: ctx)
        func next() {
            if b.isBusy { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { next() }; return }
            guard i < turns else {
                rows.append((b.lastTurnSeconds, b.contextTokens / 1000, b.lastCostUSD))
                b.stop()
                print(String(format: "bitti: %d tur, %.0f dk, son bağlam %dk token (maliyet oturum başına birikimli; tazelemede sıfırlanır)", rows.count, Date().timeIntervalSince(started) / 60, rows.last?.1 ?? 0))
                exit(0)
            }
            if b.isBusy { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { next() }; return }
            if i > 0 { rows.append((b.lastTurnSeconds, b.contextTokens / 1000, b.lastCostUSD))
                print(String(format: "tur %2d: %5.1f s · bağlam %3dk · $%.3f", i, b.lastTurnSeconds, b.contextTokens / 1000, b.lastCostUSD)) }
            let chunk = (0..<4).map { lines[(i * 4 + $0) % lines.count] }.joined(separator: "\n")
            if i % 4 == 3 { b.ask(transcript: chunk, why: "Otomatik: transkriptte soru algılandı (karşı taraf sordu): \"\(lines[(i * 4 + 3) % lines.count])\"") }
            else { b.ask(transcript: chunk, why: "DEĞERLENDİRME (periyodik): son konuşulanları değerlendir.", status: "evaluating…") }
            i += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { next() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { next() }   // MCP startup
        RunLoop.main.run()
        exit(0)
    }

    static func twoStageTest(_ transcript: String, context: String) -> Never {
        Log.toFile = false
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("meetingd-2stage-\(getpid())")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let main = Brain(dir: dir, org: .acme), quick = Brain(dir: dir, org: .acme, model: "haiku", quick: true)
        var asked = Date()
        var landed = 0
        for (name, b) in [("hızlı", quick), ("kaynaklı", main)] {
            b.onCard = { c in
                landed += 1
                print(String(format: "  [%5.1f s] %@ KART id=%@ [%@]%@ %@ — %@ %@", Date().timeIntervalSince(asked), name,
                             c.id ?? "-", c.type, c.unverified == true ? " (doğrulanmadı)" : "", c.title, c.body,
                             (c.sources ?? []).joined(separator: ", ")))
            }
            b.start(context: "Uygulama: Teams\n" + context)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) {
            asked = Date()
            print("soru soruldu")
            let id = "qtest01"
            quick.ask(transcript: transcript, why: "Otomatik: soru algılandı", upgradeID: id)
            main.ask(transcript: transcript, why: "Otomatik: soru algılandı", upgradeID: id)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 145) { quick.stop(); main.stop(); print("bitti (\(landed) kart)"); exit(0) }
        RunLoop.main.run()
        exit(0)
    }

    /// `meetingd --brain-test "<transcript>"`: one long-lived brain in a temp dir, ask twice
    /// (to prove the child stays alive between questions), print cards and timings. No audio.
    static func brainTest(_ transcript: String) -> Never {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("meetingd-brain-\(getpid())")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let b = Brain(dir: dir, org: .acme)
        var asked = 0
        var t = Date()
        let started = Date()
        b.onStatus = { s in if let s { print(String(format: "  [%5.1f s] %@", Date().timeIntervalSince(t), s)) } }
        b.onCard = { c in
            print(String(format: "  [%5.1f s] KART [%@] %@ — %@ %@", Date().timeIntervalSince(t), c.type, c.title, c.body,
                         (c.sources ?? []).joined(separator: ", ")))
        }
        b.start(context: "Uygulama: Teams\nTakvim: meetingd deneme toplantısı")
        func ask() {
            asked += 1
            t = Date()
            print("soru \(asked) (açılıştan \(Int(Date().timeIntervalSince(started))) s sonra)")
            b.ask(transcript: transcript)
        }
        // First question after MCP warm-up, the second one 100 s later on the same process.
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) { ask() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 125) { ask() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 230) {
            b.stop(); print("dizin: \(dir.path)"); exit(0)
        }
        RunLoop.main.run()
        exit(0)
    }

    static func ax(bundleID: String) {
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.processIdentifier
        else { print("çalışmıyor: \(bundleID)"); return }
        let chromium = meetingApps.first { $0.mainBundleIDs.contains(bundleID) }?.chromium ?? false
        let labels = AXProbe.allLabels(pid: pid, chromium: chromium)
        print("\(labels.count) etiket (trusted=\(AXProbe.trusted))")
        let t0 = Date()
        let quick = AXProbe.findLabels(pid: pid, labels: [], chromium: chromium).filter { $0.hasPrefix("tab:") }
        let chrome = AXProbe.collect(pid: pid, chromium: chromium, maxDepth: 20, maxNodes: 1500, skipWeb: true).flatMap(\.labels)
        print("sayfa içeriği atlanınca \(chrome.count) etiket: \(chrome)")
        print("sekme şeridi (sayfa içeriği atlanarak, \(Int(Date().timeIntervalSince(t0) * 1000)) ms): \(quick.sorted())")
        for l in labels { print("  \(l)") }
    }

    static func dump() {
        print("izinler:", Permissions.summary())
        print("mikrofon kullananlar:")
        for u in MicProcessProbe.users() {
            let name = NSRunningApplication(processIdentifier: u.pid)?.localizedName ?? "?"
            let app = meetingApps.first { $0.owns(bundleID: u.bundleID) }?.name ?? "-"
            print("  pid=\(u.pid) \(u.bundleID) (\(name)) → \(app)")
        }
        let all = MicProcessProbe.all()
        print("ses süreçleri: \(all.count) (giriş: \(all.filter(\.input).count), çıkış: \(all.filter(\.output).count))")
        for p in all where p.input || p.output { print("  \(p.bundleID) pid=\(p.pid) in=\(p.input) out=\(p.output)") }
        print("toplantı uygulaması pencereleri:")
        for w in WindowProbe.windows() {
            guard let app = meetingApps.first(where: { $0.ownerNames.contains(w.owner) }) else { continue }
            let t = w.title ?? "<başlık yok>"
            print("  \(w.owner): \"\(t)\" match=\(w.title.map(app.titleMatches) ?? false)")
        }
        let cal = CalendarProbe()
        print("takvim (şu an ±2 dk):")
        for e in cal.current() {
            print("  \(e.title) [\(e.calendar)] \(e.start)–\(e.end) hint=\(e.appHint ?? "-") attendees=\(e.attendees.count)")
        }
    }
}
