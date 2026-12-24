import Foundation

/// The user's other Mac. A decision made in this Mac's window goes to it as the same control command the
/// tablet would send (same @ms stamp), so it isn't asked again there.
/// The vault itself syncs only a few times a day; the tablet already sends to both hubs.
/// Address: `defaults write com.eliq.meetingteam peer user@host` (ssh, key auth); unset = off.
enum Peer {
    /// Owner decisions on shared stores. Never "delete" (meeting folders are per Mac) or "ledger-review" (an LLM run).
    static let forwarded: Set<String> = ["ledger", "ledger-merge", "ledger-unmerge", "ledger-split", "ledger-reason",
                                         "ledger-review-apply", "ledger-review-undo", "cloud-merge", "cloud-engel"]
    static var address: String? { UserDefaults.standard.string(forKey: "peer").flatMap { $0.isEmpty ? nil : $0 } }
    static var pendingURL: URL { Control.base.appendingPathComponent("peer-pending.jsonl") }
    private static let queue = DispatchQueue(label: "meetingd.peer")
    private struct Pending: Codable { let cmd: String; let arg: String?; let queued: Double }

    /// Main thread, after the command was applied here.
    /// Ağaç: hand edits only — "firma" and "build" start LLM runs, "feedback" is this Mac's own log.
    static let treeOps: Set<String> = ["move", "out", "edge", "node"]
    static func forwards(_ c: Control.Command) -> Bool {
        if c.cmd == "tree" {
            struct T: Decodable { let op: String }
            return (c.arg.flatMap { try? JSONDecoder().decode(T.self, from: Data($0.utf8)) }).map { treeOps.contains($0.op) } ?? false
        }
        return forwarded.contains(c.cmd)
    }
    static func forward(_ c: Control.Command) {
        guard address != nil, forwards(c) else { return }
        queue.async {
            var p = load(); p.append(Pending(cmd: c.cmd, arg: c.arg, queued: Date().timeIntervalSince1970))
            save(p); send()
        }
    }
    /// Retry what didn't go through (the peer asleep / offline); the 30 s tick.
    static func flush() { guard address != nil else { return }; queue.async { if failedAt.map({ -$0.timeIntervalSinceNow > 300 }) ?? true { send() } } }
    private static var failedAt: Date?             // queue: the peer was unreachable (asleep): retry every 5 min, log once

    private static func send() {
        guard let to = address else { return }
        var left = load().filter { Date().timeIntervalSince1970 - $0.queued < 86400 }   // the vault sync covers anything older
        while let p = left.first {
            let cmd = Control.Command(cmd: p.cmd, arg: p.arg, from: "peer")
            guard let data = try? JSONEncoder().encode(cmd), ssh(to, data, name: "\(Int(p.queued * 1000))-peer-\(UUID().uuidString.prefix(6)).json")
            else { failedAt = failedAt ?? Date(); break }
            if failedAt != nil { Log.line("diğer Mac yeniden ulaşılabilir"); failedAt = nil }
            left.removeFirst()
        }
        save(left)
    }
    /// The other Mac's idle seconds, lid and name (the room-recording election); nil = unreachable / off. Blocking ≤ 8 s.
    static func presence() -> Machine.Presence? {
        guard let to = address else { return nil }
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=4", to,
                       #"ioreg -c IOHIDSystem -d 4 | awk '/HIDIdleTime/ {print int($NF/1000000000); exit}'; ioreg -r -k AppleClamshellState -d 1 | grep -c '"AppleClamshellState" = Yes'; scutil --get LocalHostName; grep -cE '"state" : "(recording|candidate)"' "$HOME/Library/Application Support/meetingteam/status.json""#]
        p.standardOutput = out; p.standardError = FileHandle.nullDevice; p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { p.waitUntilExit(); done.signal() }
        if done.wait(timeout: .now() + 8) == .timedOut { p.terminate(); return nil }
        let l = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").map(String.init)
        guard p.terminationStatus == 0, l.count >= 3, let idle = Double(l[0]) else { return nil }
        return Machine.Presence(idle: idle, closed: l[1] != "0",
                                name: l[2].lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined(),
                                recording: l.count > 3 && l[3] != "0")
    }

    /// The JSON on stdin; written as .tmp and renamed (Control.take reads *.json only).
    private static func ssh(_ to: String, _ data: Data, name: String) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        let dir = "\"$HOME/Library/Application Support/meetingteam/control\""
        p.arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "-o", "ServerAliveInterval=5", to,
                       "mkdir -p \(dir) && cat > \(dir)/\(name).tmp && mv \(dir)/\(name).tmp \(dir)/\(name)"]
        let inPipe = Pipe()
        p.standardInput = inPipe; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        let quiet = failedAt != nil              // one line per outage, not one per retry
        do { try p.run() } catch { if !quiet { Log.line("diğer Mac: ssh başlatılamadı") }; return false }
        try? inPipe.fileHandleForWriting.write(contentsOf: data); try? inPipe.fileHandleForWriting.close()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { p.waitUntilExit(); done.signal() }
        if done.wait(timeout: .now() + 20) == .timedOut { p.terminate(); if !quiet { Log.line("diğer Mac: zaman aşımı, sonra denenecek") }; return false }
        if p.terminationStatus != 0 { if !quiet { Log.line("diğer Mac'e gönderilemedi (çıkış \(p.terminationStatus)), sonra denenecek") }; return false }
        Log.line("diğer Mac'e gönderildi: \(name)")
        return true
    }
    private static func load() -> [Pending] {
        ((try? String(contentsOf: pendingURL, encoding: .utf8)) ?? "").split(separator: "\n")
            .compactMap { try? JSONDecoder().decode(Pending.self, from: Data($0.utf8)) }
    }
    private static func save(_ p: [Pending]) {
        if p.isEmpty { try? FileManager.default.removeItem(at: pendingURL); return }
        let lines = p.compactMap { try? String(decoding: JSONEncoder().encode($0), as: UTF8.self) }
        try? (lines.joined(separator: "\n") + "\n").write(to: pendingURL, atomically: true, encoding: .utf8)
    }
}
