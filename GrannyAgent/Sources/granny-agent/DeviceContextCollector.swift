import AppKit
import EventKit
import Foundation
import GrannyCore

/// Collects the native macOS read-only context behind `device.context`:
/// frontmost application (`NSWorkspace`), open browser tabs (`BrowserJanitor`),
/// and today's authorized Calendar events (`EventKit`), with a deterministic
/// `GRANNY_DEVICE_CONTEXT` seam for the e2e suites.
enum DeviceContextCollector {
    struct CalendarSource: Identifiable, Equatable {
        let id: String
        let title: String
        let source: String

        var displayLabel: String {
            source.isEmpty || source == title ? title : "\(title) (\(source))"
        }
    }

    /// Short TTL so proactive `wait.probe` polls do not turn into a continuous
    /// `osascript` + `EKEventStore` loop.
    private static let cacheTTL: TimeInterval = 5
    private static let calendarCacheTTL: TimeInterval = 30
    private static let cacheLock = NSLock()
    private static var cached: (value: EngineDeviceContext, ignored: Set<String>, at: Date)?
    private static var cachedEvents: (value: [EngineDeviceContext.CalendarEvent], ignored: Set<String>, at: Date)?

    static var calendarAccessStatus: EKAuthorizationStatus {
        if envOverrideSnapshot() != nil { return .fullAccess }
        return EKEventStore.authorizationStatus(for: .event)
    }

    static var hasCalendarAccess: Bool {
        calendarAccessStatus == .fullAccess
    }

    static func invalidateCache() {
        cacheLock.lock()
        cached = nil
        cachedEvents = nil
        cacheLock.unlock()
    }

    static func invalidateEventsCache() {
        cacheLock.lock()
        cachedEvents = nil
        cacheLock.unlock()
    }

    @discardableResult
    static func requestCalendarAccess() async -> Bool {
        if envOverrideSnapshot() != nil { return true }
        let store = EKEventStore()
        let granted = (try? await store.requestFullAccessToEvents()) ?? false
        if granted { invalidateCache() }
        return granted
    }

    static func openCalendarPrivacySettings() {
        let target = "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars"
        let openTool = ProcessInfo.processInfo.environment[GrannyEnv.openTool] ?? "/usr/bin/open"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: openTool)
        process.arguments = [target]
        try? process.run()
    }

    static func availableCalendars() -> [CalendarSource] {
        guard envOverrideSnapshot() == nil, hasCalendarAccess else { return [] }
        let store = EKEventStore()
        return store.calendars(for: .event)
            .map { cal in
                CalendarSource(
                    id: cal.calendarIdentifier,
                    title: cal.title,
                    source: cal.source?.title ?? "")
            }
            .sorted { lhs, rhs in
                if lhs.source != rhs.source { return lhs.source.localizedCaseInsensitiveCompare(rhs.source) == .orderedAscending }
                return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            }
    }

    private static func envOverrideSnapshot() -> EngineDeviceContext? {
        guard let raw = ProcessInfo.processInfo.environment[GrannyEnv.deviceContext], !raw.isEmpty else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let data: Data?
        if trimmed.hasPrefix("{") {
            data = Data(trimmed.utf8)
        } else {
            data = try? Data(contentsOf: URL(fileURLWithPath: raw))
        }
        if let data, let decoded = try? JSONDecoder().decode(EngineDeviceContext.self, from: data) {
            return decoded
        }
        return .empty
    }

    static func snapshot(
        now: Date = Date(),
        calendar: Calendar = .current,
        ignoredCalendars: [String] = []
    ) -> EngineDeviceContext {
        if let override = envOverrideSnapshot() {
            return override
        }

        let ignoredSet = Set(ignoredCalendars)
        cacheLock.lock()
        if let hit = cached,
           hit.ignored == ignoredSet,
           abs(now.timeIntervalSince(hit.at)) < cacheTTL
        {
            let value = hit.value
            cacheLock.unlock()
            return value
        }
        cacheLock.unlock()

        let frontmost: EngineDeviceContext.FrontmostApp? = onMain {
            guard let app = NSWorkspace.shared.frontmostApplication,
                  let bundleID = app.bundleIdentifier
            else { return nil }
            let name = app.localizedName ?? bundleID
            return EngineDeviceContext.FrontmostApp(name: name, bundleID: bundleID)
        }
        let tabs = BrowserJanitor.snapshotOpenTabs()
        let events = todayCalendarEvents(
            now: now, calendar: calendar, ignoredCalendars: ignoredCalendars)
        let built = EngineDeviceContext(
            frontmostApp: frontmost,
            openTabs: tabs,
            calendarEvents: events)

        cacheLock.lock()
        cached = (built, ignoredSet, now)
        cacheLock.unlock()
        return built
    }

    static func todayCalendarEvents(
        now: Date = Date(),
        calendar: Calendar = .current,
        ignoredCalendars: [String] = []
    ) -> [EngineDeviceContext.CalendarEvent] {
        if let override = envOverrideSnapshot() {
            return override.calendarEvents
        }
        guard hasCalendarAccess else {
            return []
        }
        let ignored = Set(ignoredCalendars)
        cacheLock.lock()
        if let hit = cachedEvents,
           hit.ignored == ignored,
           abs(now.timeIntervalSince(hit.at)) < calendarCacheTTL
        {
            let value = hit.value
            cacheLock.unlock()
            return value
        }
        cacheLock.unlock()

        let start = calendar.startOfDay(for: now)
        guard let end = calendar.date(byAdding: .day, value: 1, to: start) else {
            return []
        }
        let store = EKEventStore()
        let calendars: [EKCalendar]? = ignored.isEmpty
            ? nil
            : store.calendars(for: .event).filter { cal in
                !ignored.contains(cal.calendarIdentifier) && !ignored.contains(cal.title)
            }
        if let calendars, calendars.isEmpty {
            cacheLock.lock()
            cachedEvents = ([], ignored, now)
            cacheLock.unlock()
            return []
        }
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: calendars)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        let events = store.events(matching: predicate)
            .filter { event in
                let declined = event.attendees?.contains {
                    $0.isCurrentUser && $0.participantStatus == .declined
                } ?? false
                return EngineDeviceContext.CalendarEvent.shouldInclude(
                    canceled: event.status == .canceled,
                    selfDeclined: declined,
                    calendarID: event.calendar?.calendarIdentifier,
                    calendarTitle: event.calendar?.title,
                    ignoredCalendars: ignored)
            }
            .sorted { $0.startDate < $1.startDate }
            .map { event in
                EngineDeviceContext.CalendarEvent(
                    id: event.eventIdentifier,
                    title: event.title ?? "",
                    startAt: formatter.string(from: event.startDate),
                    endAt: formatter.string(from: event.endDate),
                    allDay: event.isAllDay,
                    calendar: event.calendar?.title)
            }
        cacheLock.lock()
        cachedEvents = (events, ignored, now)
        cacheLock.unlock()
        return events
    }
}
