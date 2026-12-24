import Foundation

/// Which company a meeting belongs to, so the brain searches the right sources:
/// a Globex meeting must never search Acme Jira/code, and vice versa.
/// The window title counts too: a Teams meeting names its tenant there
/// ("Meeting with X | globex.com | …"), not always in the calendar or attendees.
enum Org: String {
    case acme, globex, unknown

    static func classify(windowTitle: String?, event: CalEvent?) -> Org {
        let hay = ([windowTitle ?? "", event?.calendar ?? "", event?.title ?? ""] + (event?.attendees ?? []))
            .joined(separator: " ").lowercased(with: Locale(identifier: "tr_TR"))
        let cal = (event?.calendar ?? "").lowercased(with: Locale(identifier: "tr_TR"))
        let globex = ["globex", "globex ltd", "globexdesk", "@globex"].contains { hay.contains($0) } || cal == "globex" || cal.hasPrefix("globex ·")
        let acme = ["acme.com", "@acme", "acme.io", "| acme"].contains { hay.contains($0) }
        switch (globex, acme) {
        case (true, false): return .globex
        case (false, true): return .acme
        default: return .unknown          // both or neither
        }
    }
}
