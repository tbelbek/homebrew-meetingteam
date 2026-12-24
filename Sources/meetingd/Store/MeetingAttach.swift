import Foundation

/// Files attached to a meeting by hand: the deck, a screenshot, the contract talked about.
/// They live next to the exported note (`<export>/<id>/attachments/`) and, where the recording is on this Mac,
/// also in `<recording>/attachments/`. The note gets an "## Attachments" section before the transcript; every
/// final-pass rerun puts it back (`refresh`), so nothing attached is lost on a rebuild.
/// The export JSON lists the names (`attachments`) for the tablet.
/// Notes written by hand and removed files are records in `<export>/<id>/attachments-<mac>.jsonl`
/// (one file per Mac, like the Defter: several Macs can write without conflicts).
/// A note: the latest record of its id wins, empty text = deleted. A removed file stays removed on both Macs
/// (its tombstone keeps the other Mac's recording copy from putting it back).
enum MeetingAttach {
    struct Rec: Codable { var type: String; var id: String?; var text: String?; var name: String?; var at: Double; var by: String? }
    struct Note: Equatable { let id: String; let text: String; let at: Date }
    static let maxBytes = 25 << 20   // the vault is a git repo: a video would bloat every clone
    static let folder = "attachments"
    /// The hub drops tablet uploads in `inbox-ek/<token>/` and sends `attach {"meeting","dir":"<token>"}` (the hub's folder name).
    static var inbox: URL { MeetingStore.root.deletingLastPathComponent().appendingPathComponent("inbox-ek", isDirectory: true) }

    /// nil = attached, else why not (nothing is copied when one file fails the checks).
    static func add(_ files: [URL], to id: String, root: URL = MeetingStore.root, exportDir: URL = MeetingExport.dir) -> String? {
        guard Deletion.valid(id) else { return "invalid meeting id" }
        let fm = FileManager.default
        guard fm.fileExists(atPath: exportDir.appendingPathComponent("\(id).md").path)
                || fm.fileExists(atPath: exportDir.appendingPathComponent("\(id).json").path) else { return "\(id): no meeting note" }
        guard !files.isEmpty else { return "no files" }
        for f in files {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: f.path, isDirectory: &isDir), !isDir.boolValue else { return "\(f.lastPathComponent): not a file" }
            let size = (try? fm.attributesOfItem(atPath: f.path)[.size] as? Int) ?? 0
            guard size <= maxBytes else { return "\(f.lastPathComponent): \(size >> 20) MB, limit \(maxBytes >> 20) MB" }
        }
        let vault = exportDir.appendingPathComponent("\(id)/\(folder)", isDirectory: true)
        try? fm.createDirectory(at: vault, withIntermediateDirectories: true)
        let gone = removed(id, exportDir: exportDir)
        for f in files {
            let dest = vault.appendingPathComponent(unique(clean(f.lastPathComponent), in: vault, taken: gone))
            do { try fm.copyItem(at: f, to: dest) } catch { return "\(f.lastPathComponent): could not copy (\(error.localizedDescription))" }
        }
        refresh(id, root: root, exportDir: exportDir)
        Log.line("attach: \(id) ← \(files.count) file(s)")
        return nil
    }

    /// Both copies in step, the "## Attachments" and "## Notes" sections in both notes, the names in the export JSON.
    static func refresh(_ id: String, root: URL = MeetingStore.root, exportDir: URL = MeetingExport.dir) {
        let fm = FileManager.default
        let vault = exportDir.appendingPathComponent("\(id)/\(folder)", isDirectory: true)
        let rec = root.appendingPathComponent(id, isDirectory: true)
        let local: URL? = fm.fileExists(atPath: rec.appendingPathComponent("meeting.json").path) ? rec.appendingPathComponent(folder, isDirectory: true) : nil
        func names(_ d: URL?) -> Set<String> {
            Set(((d.flatMap { try? fm.contentsOfDirectory(atPath: $0.path) }) ?? []).filter { !$0.hasPrefix(".") })
        }
        let gone = removed(id, exportDir: exportDir)
        for n in gone {   // removed on either Mac: out of both copies here
            try? fm.removeItem(at: vault.appendingPathComponent(n))
            if let local { try? fm.removeItem(at: local.appendingPathComponent(n)) }
        }
        var v = names(vault), l = names(local)
        if let local {   // whichever side is missing a file gets a copy
            for n in l.subtracting(v) { try? fm.createDirectory(at: vault, withIntermediateDirectories: true); try? fm.copyItem(at: local.appendingPathComponent(n), to: vault.appendingPathComponent(n)) }
            for n in v.subtracting(l) { try? fm.createDirectory(at: local, withIntermediateDirectories: true); try? fm.copyItem(at: vault.appendingPathComponent(n), to: local.appendingPathComponent(n)) }
            v = names(vault); l = names(local)
        }
        let all = v.union(l).sorted()
        let ns = notes(id, exportDir: exportDir)
        func put(_ md: URL, prefix: String) {
            guard let s = try? String(contentsOf: md, encoding: .utf8) else { return }
            let out = splice(splice(s, section(all, prefix: prefix), head: "Attachments"), noteSection(ns), head: "Notes")
            if out != s { try? out.write(to: md, atomically: true, encoding: .utf8) }
        }
        put(exportDir.appendingPathComponent("\(id).md"), prefix: "\(id)/")
        if local != nil { put(rec.appendingPathComponent("transcript.md"), prefix: "") }
        let j = exportDir.appendingPathComponent("\(id).json")
        let iso = ISO8601DateFormatter()
        let jn = ns.map { MeetingExport.Doc.HandNote(id: $0.id, text: $0.text, at: iso.string(from: $0.at)) }
        if var doc = MeetingExport.read(j), doc.attachments ?? [] != all || doc.notes ?? [] != jn {
            doc.attachments = all.isEmpty ? nil : all
            doc.notes = jn.isEmpty ? nil : jn
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try? enc.encode(doc).write(to: j, options: .atomic)
        }
    }

    static func section(_ names: [String], prefix: String) -> String {
        guard !names.isEmpty else { return "" }
        let img: Set<String> = ["png", "jpg", "jpeg", "gif", "heic", "webp"]
        return "## Attachments\n\n" + names.map { n in
            "- \(img.contains((n as NSString).pathExtension.lowercased()) ? "!" : "")[\(n)](<\(prefix)\(folder)/\(n)>)"
        }.joined(separator: "\n") + "\n\n"
    }

    static func noteSection(_ ns: [Note]) -> String {
        guard !ns.isEmpty else { return "" }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "MMM d HH:mm"
        return "## Notes\n\n" + ns.map { n in
            let lines = n.text.split(separator: "\n", omittingEmptySubsequences: false)
            return "- **\(f.string(from: n.at))** " + lines.joined(separator: "\n  ")
        }.joined(separator: "\n") + "\n\n"
    }

    /// The old "## <head>" section out, the new one in before "## Transcript" (or at the end).
    static func splice(_ md: String, _ sec: String, head: String = "Attachments") -> String {
        var s = md
        if let a = s.range(of: "\n## \(head)\n") {
            let end = s.range(of: "\n## ", range: a.upperBound..<s.endIndex)?.lowerBound ?? s.endIndex
            s.removeSubrange(s.index(after: a.lowerBound)..<(end == s.endIndex ? end : s.index(after: end)))
        }
        guard !sec.isEmpty else { return s }
        if let t = s.range(of: "\n## Transcript\n") { s.insert(contentsOf: sec, at: s.index(after: t.lowerBound)) }
        else { s += (s.hasSuffix("\n\n") ? "" : s.hasSuffix("\n") ? "\n" : "\n\n") + sec }
        return s
    }

    // MARK: records (notes, removed files)

    static func recordsFile(_ id: String, exportDir: URL, mac: String = Machine.short) -> URL {
        exportDir.appendingPathComponent("\(id)/\(folder)-\(mac).jsonl")
    }

    static func records(_ id: String, exportDir: URL) -> [Rec] {
        let d = exportDir.appendingPathComponent(id, isDirectory: true)
        return ((try? FileManager.default.contentsOfDirectory(atPath: d.path)) ?? [])
            .filter { $0.hasPrefix("\(folder)-") && $0.hasSuffix(".jsonl") }
            .flatMap { ((try? String(contentsOf: d.appendingPathComponent($0), encoding: .utf8)) ?? "").split(separator: "\n") }
            .compactMap { try? JSONDecoder().decode(Rec.self, from: Data($0.utf8)) }
            .sorted { $0.at < $1.at }
    }

    static func removed(_ id: String, exportDir: URL = MeetingExport.dir) -> Set<String> {
        Set(records(id, exportDir: exportDir).filter { $0.type == "remove" }.compactMap(\.name))
    }

    /// Live notes, oldest first (by when each was first written).
    static func notes(_ id: String, exportDir: URL = MeetingExport.dir) -> [Note] {
        var first: [String: Double] = [:], last: [String: Rec] = [:], deleted = Set<String>()
        for r in records(id, exportDir: exportDir) where r.type == "note" {
            guard let i = r.id else { continue }
            if first[i] == nil { first[i] = r.at }
            if (r.text ?? "").isEmpty { deleted.insert(i) }   // a delete is final, whatever clock stamped it
            last[i] = r
        }
        return last.compactMap { i, r in
            guard !deleted.contains(i), let t = r.text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
            return Note(id: i, text: t, at: Date(timeIntervalSince1970: first[i]! / 1000))
        }.sorted { $0.at < $1.at }
    }

    private static func append(_ r: Rec, _ id: String, exportDir: URL) -> Bool {
        let u = recordsFile(id, exportDir: exportDir)
        try? FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let d = try? JSONEncoder().encode(r), let line = String(data: d, encoding: .utf8) else { return false }
        let old = (try? String(contentsOf: u, encoding: .utf8)) ?? ""
        return (try? (old + line + "\n").write(to: u, atomically: true, encoding: .utf8)) != nil
    }

    /// A new note (noteID nil), an edit, or a delete (empty text). Returns the note's id, or nil + why.
    @discardableResult
    static func note(_ id: String, text: String, noteID: String? = nil, at: Date = Date(),
                     root: URL = MeetingStore.root, exportDir: URL = MeetingExport.dir) -> (id: String?, error: String?) {
        guard Deletion.valid(id) else { return (nil, "invalid meeting id") }
        let fm = FileManager.default
        guard fm.fileExists(atPath: exportDir.appendingPathComponent("\(id).md").path)
                || fm.fileExists(atPath: exportDir.appendingPathComponent("\(id).json").path) else { return (nil, "\(id): no meeting note") }
        let t = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(20_000))
        if let n = noteID, !notes(id, exportDir: exportDir).contains(where: { $0.id == n }) { return (nil, "note not found") }
        if noteID == nil, t.isEmpty { return (nil, "empty note") }
        let nid = noteID ?? String(UUID().uuidString.prefix(8)).lowercased()
        guard append(Rec(type: "note", id: nid, text: t, name: nil, at: at.timeIntervalSince1970 * 1000, by: Machine.short), id, exportDir: exportDir)
        else { return (nil, "could not write") }
        refresh(id, root: root, exportDir: exportDir)
        Log.line("note: \(id) \(t.isEmpty ? "deleted" : noteID == nil ? "added" : "edited")")
        return (nid, nil)
    }

    /// A file out of the meeting: to the trash (30 days) from here, and a tombstone so the other Mac drops its copy.
    static func remove(_ id: String, name: String, at: Date = Date(), root: URL = MeetingStore.root,
                       exportDir: URL = MeetingExport.dir, bin: URL = Deletion.trash) -> String? {
        guard Deletion.valid(id), clean(name) == name else { return "invalid name" }
        let fm = FileManager.default
        let v = exportDir.appendingPathComponent("\(id)/\(folder)/\(name)")
        let l = root.appendingPathComponent("\(id)/\(folder)/\(name)")
        guard fm.fileExists(atPath: v.path) || fm.fileExists(atPath: l.path) else { return "attachment not found" }
        let stamp = Control.iso(at).replacingOccurrences(of: ":", with: "")
        let dest = bin.appendingPathComponent("\(id)-attachment-\(stamp)", isDirectory: true)
        try? fm.createDirectory(at: dest, withIntermediateDirectories: true)
        if fm.fileExists(atPath: v.path) { try? fm.moveItem(at: v, to: dest.appendingPathComponent(name)) }
        else { try? fm.moveItem(at: l, to: dest.appendingPathComponent(name)) }
        guard append(Rec(type: "remove", id: nil, text: nil, name: name, at: at.timeIntervalSince1970 * 1000, by: Machine.short), id, exportDir: exportDir)
        else { return "could not write" }
        refresh(id, root: root, exportDir: exportDir)
        Log.line("attachment removed: \(id) \(name) (in the trash)")
        return nil
    }

    static func clean(_ name: String) -> String {
        let n = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: ">", with: "-").replacingOccurrences(of: "<", with: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return n.isEmpty ? "attachment" : String(n.prefix(120))
    }

    static func unique(_ name: String, in dir: URL, taken: Set<String> = []) -> String {
        let fm = FileManager.default
        func free(_ n: String) -> Bool { !taken.contains(n) && !fm.fileExists(atPath: dir.appendingPathComponent(n).path) }
        guard !free(name) else { return name }
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        for i in 2... {
            let n = ext.isEmpty ? "\(base)-\(i)" : "\(base)-\(i).\(ext)"
            if free(n) { return n }
        }
        return name
    }

    /// `attach {"meeting","dir"}` from the hub: the files in inbox-ek/<dir>, then the folder goes.
    static func fromInbox(meeting: String, token: String, inbox: URL = inbox, root: URL = MeetingStore.root, exportDir: URL = MeetingExport.dir) -> String? {
        guard token.range(of: #"^[A-Za-z0-9_-]{1,64}$"#, options: .regularExpression) != nil else { return "invalid folder" }
        let d = inbox.appendingPathComponent(token, isDirectory: true)
        let files = ((try? FileManager.default.contentsOfDirectory(at: d, includingPropertiesForKeys: nil)) ?? [])
            .filter { !$0.lastPathComponent.hasPrefix(".") }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !files.isEmpty else { return "inbox-ek/\(token) is empty" }
        let r = add(files, to: meeting, root: root, exportDir: exportDir)
        if r == nil { try? FileManager.default.removeItem(at: d) }
        return r
    }
}
