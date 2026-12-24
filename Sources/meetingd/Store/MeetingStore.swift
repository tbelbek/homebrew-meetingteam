import Foundation

struct MeetingMeta: Codable {
    var id: String
    var started_at: Int64            // unix ms (recording start = timeline 0)
    var ended_at: Int64?
    var app: String
    var window_title: String?
    var detected_by: [String] = []
    var calendar: CalendarMeta?
    var status: String               // recording | done | failed
    var mic_seconds: Double?
    var system_seconds: Double?
    var language: String?            // tr | en once picked or detected (the final pass uses it)
    var language_manual: Bool?
    var export_dir: String?
    var source: String?              // "tablet": imported from the tablet's own recording
    var tablet_live: Bool?
    var prior_captured: [String: Double]?   // audio that really arrived before an app restart (resume), per channel
    var parts: [String]?             // meetings folded into this one (--merge-meetings): their speech joins the final pass
    var merged_into: String?         // this meeting was folded into that one: hidden, never finalized on its own
    var owner_note: String?          // the user's own pre-meeting note (PrepNotes) at START: the summary checks it           // a live tablet session still open: `import` rebuilds it, never skips it          // a test run's export folder: a later catch-up pass must go there, never the vault       // picked by the user: only then does it bind the "room" channel too

    struct CalendarMeta: Codable {
        let event_id: String, calendar: String, title: String
        let attendees: [String]
        let scheduled_start: Int64, scheduled_end: Int64
    }
}

enum MeetingStore {
    static var root: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/meetingteam/meetings", isDirectory: true)
    }

    static func newDir(app: String, at date: Date) throws -> URL {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")   // ids must stay digits under a 12-hour override
        f.dateFormat = "yyyy-MM-dd-HHmmss"
        // ASCII slug ("In person" → "yuz-yuze"): ids travel to the tablet and back as commands.
        let slug = app.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en"))
            .lowercased().replacingOccurrences(of: "ı", with: "i")
            .map { $0.isASCII && ($0.isLetter || $0.isNumber) ? String($0) : "-" }.joined()
            .split(separator: "-").joined(separator: "-")
        var dir = root.appendingPathComponent("\(f.string(from: date))-\(slug)", isDirectory: true)
        var n = 2
        while FileManager.default.fileExists(atPath: dir.path) {     // same second (end + start): never reuse
            dir = root.appendingPathComponent("\(f.string(from: date))-\(slug)-\(n)", isDirectory: true); n += 1
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func write(_ m: MeetingMeta, to dir: URL) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        do { try enc.encode(m).write(to: dir.appendingPathComponent("meeting.json"), options: .atomic) }
        catch { Log.line("meeting.json yazılamadı: \(error.localizedDescription)") }
    }

    /// A crash/kill leaves status "recording" forever, which prune() skips. At launch
    /// (nothing is recording yet) mark those as failed, ended at the folder's last write.
    static func markStale(root: URL = MeetingStore.root) {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for dir in dirs {
            let url = dir.appendingPathComponent("meeting.json")
            guard let data = try? Data(contentsOf: url),
                  var m = try? JSONDecoder().decode(MeetingMeta.self, from: data), m.status == "recording" else { continue }
            let mod = (try? fm.attributesOfItem(atPath: dir.appendingPathComponent("mic.wav").path)[.modificationDate] as? Date)
                ?? (try? fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? Date()
            m.status = m.tablet_live == true ? "done" : "failed"     // a tablet session waits for its import
            m.ended_at = Int64(mod.timeIntervalSince1970 * 1000)
            write(m, to: dir)
            Log.line("yarım kalan kayıt işaretlendi: \(dir.lastPathComponent) → \(m.status)")
        }
    }

    /// Retention (automatic, no confirmation): audio and audio chunks older than `days`
    /// are deleted; meeting.json, text files and the screen frames stay.
    @discardableResult
    static func prune(days: Int = Team.personal ? 30 : 7, root: URL = MeetingStore.root, now: Date = Date()) -> Int {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return 0 }
        let cutoff = now.addingTimeInterval(-Double(days) * 86400)
        var removed = 0
        for dir in dirs {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("meeting.json")),
                  let m = try? JSONDecoder().decode(MeetingMeta.self, from: data),
                  m.status != "recording",
                  Date(timeIntervalSince1970: Double(m.ended_at ?? m.started_at) / 1000) < cutoff else { continue }
            let victims = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])
                .filter { $0.hasSuffix(".wav") || $0 == "chunks" }
            for v in victims {
                do { try fm.removeItem(at: dir.appendingPathComponent(v)); removed += 1 }
                catch { Log.line("saklama: silinemedi \(dir.lastPathComponent)/\(v): \(error.localizedDescription)") }
            }
            if !victims.isEmpty { Log.line("saklama: \(dir.lastPathComponent) → silindi: \(victims.sorted().joined(separator: ", "))") }
        }
        return removed
    }
}
