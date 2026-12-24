import CoreGraphics

struct WinInfo {
    let owner: String
    let title: String?
    let pid: pid_t
}

enum WindowProbe {
    /// Titles are nil without Screen Recording permission.
    static var canReadTitles: Bool { CGPreflightScreenCaptureAccess() }

    /// All normal-layer windows, including other Spaces and minimised ones
    /// (a meeting window on another Space is still a meeting).
    static func windows() -> [WinInfo] {
        guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return [] }
        return list.compactMap { d in
            guard (d[kCGWindowLayer as String] as? Int) == 0,
                  let owner = d[kCGWindowOwnerName as String] as? String,
                  let pid = d[kCGWindowOwnerPID as String] as? Int32 else { return nil }
            let title = (d[kCGWindowName as String] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return WinInfo(owner: owner, title: title, pid: pid)
        }
    }
}
