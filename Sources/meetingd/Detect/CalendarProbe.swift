import EventKit

struct CalEvent: Equatable {
    let id: String
    let title: String
    let calendar: String
    let start: Date
    let end: Date
    let appHint: String?   // "Teams" | "Meet" | "Zoom" | "Slack" from the event's link
    let attendees: [String]
    var location: String? = nil
    var joinURL: URL? = nil   // the call link from url/location/notes (Join.open opens it right)
    var occurrence: Date? = nil   // EKEvent.occurrenceDate: the slot's original start, unchanged when moved
}

/// Calendar is a hint, never a gate: an event overlapping now (±2 min) shortens the
/// debounce and supplies title/attendees. All-day, free, cancelled and solo (no link,
/// no attendees) events are ignored.
final class CalendarProbe {
    private let store = EKEventStore()
    private var cache: [CalEvent] = []
    private var cachedAt = Date.distantPast

    static var authorized: Bool { EKEventStore.authorizationStatus(for: .event) == .fullAccess }

    init() {
        NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: store, queue: .main) { [weak self] _ in
            self?.cachedAt = .distantPast; self?.weekAt = .distantPast
        }
    }

    /// Which calendars macOS gives us (only accounts added in Internet Accounts) and how many
    /// events each has this week; logged at launch so a missing work calendar is visible.
    func logCalendars(now: Date = Date()) {
        guard Self.authorized else { return }
        let cals = store.calendars(for: .event)
        let evs = store.events(matching: store.predicateForEvents(withStart: now, end: now.addingTimeInterval(7 * 86400), calendars: cals))
        let rows = cals.map { c in "\(c.title) [\(c.source.title)] \(evs.filter { $0.calendar == c }.count)" }
        Log.line("takvimler (7 gün): " + rows.joined(separator: " · "))
    }

    func requestAccess() {
        guard EKEventStore.authorizationStatus(for: .event) == .notDetermined else { return }
        store.requestFullAccessToEvents { [weak self] ok, err in
            DispatchQueue.main.async { self?.store.reset(); self?.cachedAt = .distantPast }
            Log.line("calendar access granted=\(ok)\(err.map { " err=\($0.localizedDescription)" } ?? "")")
        }
    }

    func current(now: Date = Date()) -> [CalEvent] {
        guard Self.authorized else { return [] }
        if now.timeIntervalSince(cachedAt) > 30 { refresh(now) }
        let lo = now.addingTimeInterval(-120), hi = now.addingTimeInterval(120)
        return cache.filter { $0.start <= hi && $0.end >= lo }
    }

    /// Meeting-like events starting in the next `within` seconds (for pre-meeting prep).
    func upcoming(within: TimeInterval = 900, now: Date = Date()) -> [CalEvent] {
        guard Self.authorized else { return [] }
        if now.timeIntervalSince(cachedAt) > 30 { refresh(now) }
        return cache.filter { $0.start > now && $0.start.timeIntervalSince(now) < within }
    }

    /// Starting now-ish (–5 min … +2 min), from the 30 s cache: an event moved to "now" still
    /// gets its prompt (the week list is cached 5 min).
    func starting(now: Date = Date()) -> [CalEvent] {
        guard Self.authorized else { return [] }
        if now.timeIntervalSince(cachedAt) > 30 { refresh(now) }
        return cache.filter { Prep.startingSoon($0.start.timeIntervalSince(now)) }
    }

    private func refresh(_ now: Date) {
        cachedAt = now
        let pred = store.predicateForEvents(withStart: now.addingTimeInterval(-6 * 3600),
                                            end: now.addingTimeInterval(1200), calendars: nil)
        cache = Self.dedupe(store.events(matching: pred).compactMap(Self.map))
    }

    /// Meeting-like events of the next 7 days (upcoming.json, "starting" prompt); 5-min cache.
    func week(now: Date = Date()) -> [CalEvent] {
        guard Self.authorized else { return [] }
        if now.timeIntervalSince(weekAt) > 300 {
            weekAt = now
            let pred = store.predicateForEvents(withStart: now.addingTimeInterval(-3600), end: now.addingTimeInterval(7 * 86400), calendars: nil)
            weekCache = Self.dedupe(store.events(matching: pred).compactMap(Self.map))
        }
        return weekCache.filter { $0.end > now }
    }
    private var weekCache: [CalEvent] = []
    private var weekAt = Date.distantPast

    private static func map(_ e: EKEvent) -> CalEvent? {
        guard !e.isAllDay, e.availability != .free, e.status != .canceled else { return nil }
        // Declined: no prep, no prompt, never the automatic room recording.
        if e.attendees?.first(where: \.isCurrentUser)?.participantStatus == .declined { return nil }
        let blob = [e.url?.absoluteString, e.location, e.notes].compactMap { $0 }.joined(separator: " ")
        // Only meeting-like events: a call link or other people. "Focus time" blocks don't count.
        guard hint(blob) != nil || !(e.attendees ?? []).isEmpty else { return nil }
        return CalEvent(id: e.calendarItemExternalIdentifier ?? e.eventIdentifier ?? UUID().uuidString,
                        title: e.title ?? "(untitled)",
                        // + account: a work account's calendar can be named just "Calendar"; Org.classify needs the account.
                        calendar: [e.calendar?.title, e.calendar?.source?.title].compactMap { $0 }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }.joined(separator: " · "),
                        start: e.startDate, end: e.endDate,
                        appHint: hint(blob),
                        attendees: (e.attendees ?? []).compactMap { $0.name ?? $0.url.absoluteString },
                        location: e.location.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 },
                        joinURL: Join.url(in: blob), occurrence: e.occurrenceDate)
    }

    /// The same meeting in two calendars (a shared + an own copy, different ids) once, and always
    /// the same copy (first by start, then id): the toast, the tablet and START must agree on the
    /// key, or "Kaydetme" covers one copy and the other records.
    static func dedupe(_ evs: [CalEvent]) -> [CalEvent] {
        var seen = Set<String>()
        return evs.sorted { ($0.start, $0.id) < ($1.start, $1.id) }.filter { seen.insert(Prep.legacyKey($0)).inserted }
    }

    static func hint(_ s: String) -> String? {
        let l = s.lowercased()
        if l.contains("teams.microsoft.com") || l.contains("teams.live.com") { return "Teams" }
        if l.contains("meet.google.com") { return "Meet" }
        if l.contains("zoom.us") { return "Zoom" }
        if l.contains("slack.com") { return "Slack" }
        if l.contains("webex.com") { return "Webex" }
        return nil
    }
}
