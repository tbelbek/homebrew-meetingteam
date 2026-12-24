import Foundation
import SystemConfiguration
import CoreGraphics
import IOKit

/// meetingd may run on two Macs of one user with the vault git-synced between them,
/// so a file both write becomes a merge conflict. Shared state is per machine
/// (ledger-<machine>.jsonl) or local-only (upcoming.*, gitignored), and calendar-driven
/// work (prep, the "starting" prompt) runs only on the Mac the user is actually using.
enum Machine {
    /// "alex-macbook-air" / "alex-macbook-pro".
    static let slug: String = {
        let n = (SCDynamicStoreCopyLocalHostName(nil) as String?) ?? Host.current().localizedName ?? "mac"
        return n.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined()
    }()

    /// "air" / "pro" for the two MacBooks (tablet badges, export recorded_on); else the slug.
    static let short: String = slug.contains("air") ? "air" : slug.contains("pro") ? "pro" : slug

    /// Seconds since the last keyboard/mouse/trackpad input (no permission needed).
    static var idleSeconds: Double {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    /// In use in the last 20 minutes: this is where the next meeting will happen.
    static var inUse: Bool { idleSeconds < 20 * 60 }

    /// The built-in display's lid is shut (clamshell: on a desk with an external display, or in a bag).
    static var lidClosed: Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        defer { IOObjectRelease(root) }
        return (IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Bool) ?? false
    }
    struct Presence { let idle: Double; let closed: Bool; let name: String; var recording = false }
    static var presence: Presence { Presence(idle: idleSeconds, closed: lidClosed, name: slug) }

    /// The automatic room recording runs on one Mac: lid open, touched in the last 3 min, and touched more
    /// recently than the other one (ties: the name). The other Mac unreachable (asleep, away) → this one:
    /// a double recording costs less than a missed one.
    static func roomMac(_ me: Presence, peer: Presence?) -> Bool {
        guard !me.closed, me.idle < 180 else { return false }
        if peer?.recording == true { return false }   // the other Mac is on the call (or recording): never a second one
        guard let p = peer, !p.closed, p.idle < 180 else { return true }
        return Int(me.idle) != Int(p.idle) ? me.idle < p.idle : me.name < p.name
    }
}
