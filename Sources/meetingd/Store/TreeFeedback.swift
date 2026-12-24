import Foundation

/// The user's taps on the tree, tablet first:
/// right / wrong place / wrong sentence / wrong name, on the live tree now and the new tree later.
/// Each record is self-contained — it keeps what the user SAW (project, branch name, sentence, tree version) next to the ids,
/// because branch ids change when the tree is rebuilt and a bare id would then mean nothing.
///   `meetings/tree-feedback-<machine>.jsonl`, append-only; fields beyond the checked ones are kept as sent.
enum TreeFeedback {
    static var fileName: String { "tree-feedback-\(Machine.slug).jsonl" }
    static let verdicts = ["ok", "wrong"], whats = ["place", "gist", "name", "other"]

    /// nil = written; otherwise why not (the tablet shows it).
    static func record(_ json: String, in dir: URL = MeetingExport.dir, now: Date = Date()) -> String? {
        guard var o = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
              let v = o["verdict"] as? String, verdicts.contains(v), let w = o["what"] as? String, whats.contains(w),
              o["entry"] is String || o["node"] is String
        else { return "feedback: verdict ok|wrong, what place|gist|name|other, entry ya da node" }
        o["op"] = nil; o["at"] = nil
        o["ts"] = Control.iso(now); o["m"] = Machine.slug
        guard let d = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) else { return "feedback yazılamadı" }
        let url = dir.appendingPathComponent(fileName), line = Data((String(decoding: d, as: UTF8.self) + "\n").utf8)
        Translations.lock.lock(); defer { Translations.lock.unlock() }   // one append lock is enough
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(line); try? h.close() }
        else if (try? line.write(to: url, options: .atomic)) == nil { return "feedback yazılamadı" }
        return nil
    }
}
