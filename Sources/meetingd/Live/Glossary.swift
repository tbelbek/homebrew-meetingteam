import AppKit

/// Domain terms as a Whisper initial_prompt (names, ticket prefixes, services, partner
/// acronyms get spelled right). Sources, merged and capped (~600 chars):
///   1. sozluk.md in the export folder — the user edits it (one term per line or comma-separated)
///   2. the meeting's attendees (calendar)
///   3. the pre-meeting prep's "TERİMLER:" line
/// Whisper can echo prompt words on near-silence; `isLeak` drops such lines.
enum Glossary {
    static var url: URL { MeetingExport.dir.appendingPathComponent("sozluk.md") }

    static let seed = """
    ---
    type: glossary
    tags: [meetingd]
    ---
    # Words the speech recognition should know: names and terms, one per line or separated by commas.
    # About 600 characters are used. Lines starting with # are ignored.

    Teams, Jira, Confluence, Slack
    GitHub, Azure, Kafka, Kubernetes, Docker, PostgreSQL
    SSO, OAuth, API, MCP, PR, sprint, backlog, deploy
    """

    static func ensureSeed() {
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? seed.write(to: url, atomically: true, encoding: .utf8)
    }

    /// Built-in terms for Turkish meetings, after the user's own. English gets them right unaided, and there the
    /// list turned "Hannah" into "HANA". "SAP CPI" as a pair: "CPI" alone came out as "SPI".
    static let common = ["SAP", "ABAP", "SAP CPI", "CPI", "BTP", "S/4HANA", "Fiori", "OData", "IDoc", "BAPI", "RFC"]

    /// Append the user's words to the list. Rejected = what `fileTerms` could not read back. nil = nothing written:
    /// the file is there but can't be read (iCloud moved it out, not UTF-8) or saved. Never rewritten, only appended to.
    static func add(_ raw: String, to url: URL = Glossary.url) -> (added: [String], known: [String], rejected: [String])? {
        var seen = Set(fileTerms(url).map { $0.lowercased() }), out = (added: [String](), known: [String](), rejected: [String]())
        for t in raw.split(whereSeparator: { $0 == "," || $0.isNewline }).map({ $0.trimmingCharacters(in: .whitespaces) }) where !t.isEmpty {
            if t.count < 2 || t.count > 39 || t.contains(":") || t.hasPrefix("#") || !t.contains(where: { $0.isLetter || $0.isNumber }) { out.rejected.append(t) }
            else if seen.insert(t.lowercased()).inserted { out.added.append(t) } else { out.known.append(t) }
        }
        guard !out.added.isEmpty else { return out }
        do {
            if !FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try seed.write(to: url, atomically: true, encoding: .utf8)
            }
            let old = try String(contentsOf: url, encoding: .utf8), h = try FileHandle(forWritingTo: url)
            defer { try? h.close() }
            try h.seekToEnd()
            try h.write(contentsOf: Data(((old.hasSuffix("\n") ? "" : "\n") + out.added.joined(separator: ", ") + "\n").utf8))
        } catch { Log.line("word list not saved: \(error.localizedDescription)"); return nil }
        return out
    }
    /// In TextEdit: a .md file may have no app, or open in a code editor.
    static func open() {
        NSWorkspace.shared.open([url], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"), configuration: NSWorkspace.OpenConfiguration())
    }

    static func baseTerms(_ lang: String) -> [String] { fileTerms(url) + (lang == "tr" ? common : []) }
    private static func fileTerms(_ url: URL) -> [String] {
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let body = text.components(separatedBy: "\n---\n").last ?? text
        return body.split(separator: "\n")
            .filter { !$0.hasPrefix("#") && !$0.hasPrefix("Toplantılarda") && !$0.hasPrefix("liste.") && !$0.contains(":") }
            .flatMap { $0.split(separator: ",") }
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.count > 1 && $0.count < 40 }
    }

    /// "TERİMLER: a, b, c" from a prep pack.
    static func prepTerms(_ pack: String?) -> [String] {
        guard let pack, let r = pack.range(of: "TERİMLER:", options: .caseInsensitive)
                ?? pack.range(of: "\nTERMS:", options: .caseInsensitive) else { return [] }   // team prep writes English
        let line = pack[r.upperBound...].prefix { $0 != "\n" }
        return line.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.count > 1 && $0.count < 40 }
    }

    static func prompt(attendees: [String], pack: String?, me: String = Speaker.firstName, lang: String?) -> String {
        var seen = Set<String>(), out: [String] = []
        // Meeting-specific first (more likely to be said), then the standing list.
        for t in [me] + prepTerms(pack) + attendees.map { $0.components(separatedBy: "@").first ?? $0 } + baseTerms(lang ?? "")
        where seen.insert(t.lowercased()).inserted {
            out.append(t)
            if out.joined(separator: ", ").count > 600 { out.removeLast(); break }
        }
        // No label: Whisper copied "Terimler:" into the transcript.
        return out.isEmpty ? "" : out.joined(separator: ", ") + "."
    }

    /// ElevenLabs keyterms (Scribe v3 batch + v3 live): names and short product terms are misheard without them. Their limits: ≤ 100 terms
    /// (more → a 20 s minimum per request), ≤ 50 chars and ≤ 5 words each, none of <>{}[]\, live ≤ 1000 chars in all.
    static func keyterms(attendees: [String], pack: String? = nil, me: String = Speaker.firstName, lang: String?) -> [String] {
        // Rooms and resources ("Room 1 (6)", c_…@resource.calendar.google.com) are not words anyone says.
        let people = attendees.filter { !$0.contains("resource.calendar") && $0.rangeOfCharacter(from: .decimalDigits) == nil }
            .map { a in a.contains("@") ? String(a.split(separator: "@")[0]).replacingOccurrences(of: ".", with: " ").capitalized : a }
        var seen = Set<String>(), out: [String] = [], chars = 0
        for raw in [me] + prepTerms(pack) + people + baseTerms(lang ?? "") {
            let t = raw.trimmingCharacters(in: .whitespaces)
            guard t.count > 1, t.count <= 50, t.split(separator: " ").count <= 5, chars + t.count <= 1000,
                  t.rangeOfCharacter(from: CharacterSet(charactersIn: "<>{}[]\\")) == nil,
                  seen.insert(t.lowercased()).inserted else { continue }
            out.append(t); chars += t.count
            if out.count == 100 { break }
        }
        return out
    }

    /// The meeting's own terms (prep pack + invite), saved when the event is known; the final Scribe pass reads them.
    static func termsURL(_ dir: URL) -> URL { dir.appendingPathComponent("keyterms.txt") }
    static func saveTerms(_ dir: URL, attendees: [String], pack: String?, lang: String?) {
        try? keyterms(attendees: attendees, pack: pack, lang: lang).joined(separator: "\n").write(to: termsURL(dir), atomically: true, encoding: .utf8)
    }
    static func savedTerms(_ dir: URL) -> [String]? {
        (try? String(contentsOf: termsURL(dir), encoding: .utf8)).map { $0.split(separator: "\n").map(String.init) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// A short output made only of prompt words is Whisper echoing the prompt, not speech.
    static func isLeak(_ text: String, prompt: String) -> Bool {
        guard !prompt.isEmpty else { return false }
        let w = EchoFilter.words(text)
        // ≥ 3 words: "the user?" alone (someone addressing him) or "Jira, Confluence" are real speech.
        guard w.count >= 3, w.count <= 8 else { return false }
        let p = Set(EchoFilter.words(prompt))
        return w.allSatisfy { p.contains($0) || $0 == "terimler" }
    }

    /// Strip a leaked label at the start of a line ("Terimler, Hello…" → "Hello…").
    static func stripLeadingLeak(_ s: String) -> String {
        s.replacingOccurrences(of: #"^\s*(Terimler|Terms)\s*[:,.]?\s*"#, with: "", options: [.regularExpression, .caseInsensitive])
    }
}
