import Foundation

/// Channel → who. "mic" = the user, "system" = the other side (call audio), "room" = everyone
/// in an in-person meeting (one mic, no speaker split — it used to be labelled "You").
/// `other`: in a 1:1 (one attendee besides the user) the other side has a name (speaker plan, step 0).
enum Speaker {
    static func label(_ channel: String, other: String? = nil) -> String {
        switch channel { case "mic": "You"; case "room": "Room"; default: other ?? "Them" }
    }
    /// Short prefix for the brain and the console.
    static func prefix(_ channel: String, other: String? = nil) -> String {
        switch channel { case "mic": "You: "; case "room": "Room: "; default: other.map { "\($0): " } ?? "Them: " }
    }
    /// Tablet export kind (schema 1 knows me/them; the room shows as the left side).
    static func exportKind(_ channel: String) -> String { channel == "mic" ? "me" : "them" }

    /// This Mac's user, as a calendar may spell them (name parts, account name).
    static let me: [String] = (NSFullUserName().split(separator: " ").map(String.init) + [NSUserName()])
        .map { $0.lowercased(with: Locale(identifier: "tr_TR")) }.filter { $0.count > 2 }
    static let firstName = NSFullUserName().split(separator: " ").first.map(String.init) ?? NSUserName()

    /// Exactly one attendee besides the user (and no room/resource) → their first name; else nil.
    static func otherName(_ attendees: [String], me: [String] = Speaker.me) -> String? {
        let tr = Locale(identifier: "tr_TR")
        let others = attendees.filter { a in
            let l = a.lowercased(with: tr)
            return !(me.contains { l.contains($0) } || l.contains("resource.calendar") || l.contains("group.calendar"))
        }
        guard others.count == 1, let o = others.first else { return nil }
        let base = o.contains("@") ? String(o.split(separator: "@").first ?? "") : o   // "@" alone has no parts
        guard let first = base.split(whereSeparator: { " ._-".contains($0) }).first.map(String.init), first.count > 1 else { return nil }
        return first.prefix(1).uppercased(with: tr) + first.dropFirst()
    }
}
