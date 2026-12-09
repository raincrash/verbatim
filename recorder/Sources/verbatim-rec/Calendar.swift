import EventKit
import Foundation

struct CalendarMatch {
    let title: String
    let attendees: [String]
}

/// The calendar event happening now (or starting within 10 minutes). Nil if access is denied or none matches.
func currentCalendarEvent() -> CalendarMatch? {
    let store = EKEventStore()
    let sem = DispatchSemaphore(value: 0)
    var granted = false
    store.requestFullAccessToEvents { ok, err in
        granted = ok
        if let err { warn("calendar access error: \(err.localizedDescription)") }
        sem.signal()
    }
    if sem.wait(timeout: .now() + 120) == .timedOut {
        warn("calendar access prompt timed out; continuing without calendar info")
        return nil
    }
    guard granted else {
        warn("calendar access denied; continuing without calendar info "
            + "(System Settings → Privacy & Security → Calendars to allow it)")
        return nil
    }
    let now = Date()
    let pred = store.predicateForEvents(withStart: now.addingTimeInterval(-6 * 3600),
                                        end: now.addingTimeInterval(600), calendars: nil)
    let events = store.events(matching: pred).filter { !$0.isAllDay }
    let running = events.filter { $0.startDate <= now && $0.endDate > now }
    let upcoming = events.filter { $0.startDate > now && $0.startDate <= now.addingTimeInterval(600) }
    // Prefer the most recently started running event, else the soonest upcoming one.
    guard let ev = running.max(by: { $0.startDate < $1.startDate }) ?? upcoming.min(by: { $0.startDate < $1.startDate })
    else { return nil }

    var names: [String] = []
    for p in ev.attendees ?? [] where !p.isCurrentUser {
        if let n = p.name, !n.isEmpty, !n.contains("@") {
            names.append(n)
        } else {
            // fall back to the email's local part, e.g. "alice.smith@acme.com" -> "alice.smith"
            let s = p.url.absoluteString.replacingOccurrences(of: "mailto:", with: "")
            if let local = s.split(separator: "@").first, !local.isEmpty { names.append(String(local)) }
        }
    }
    return CalendarMatch(title: ev.title ?? "", attendees: names)
}
