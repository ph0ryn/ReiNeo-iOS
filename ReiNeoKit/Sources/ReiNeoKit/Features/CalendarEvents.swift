import EventKit
import Foundation

public struct EventCalendar: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let account: String
}

public struct CalendarSyncSettings: Codable, Equatable, Sendable {
    public var calendarIDs: Set<String>
    public var includeTitles = true
    public var includeLocations = false

    public init(calendarIDs: Set<String> = []) { self.calendarIDs = calendarIDs }
}

public enum CalendarIssue: LocalizedError, Sendable {
    case access, missing, unavailable, settings

    public var errorDescription: String? {
        switch self {
        case .access: "Allow full calendar access in Settings to sync events."
        case .missing: "A selected calendar is unavailable. Check your accounts or choose calendars again."
        case .unavailable: "Couldn’t read your calendars. Try again."
        case .settings: "Couldn’t load or save your calendar selection. Choose calendars again."
        }
    }
}

protocol CalendarSource: Sendable {
    var authorized: Bool { get }
    func calendars() async throws -> [EventCalendar]
    func events(in ids: Set<String>, during interval: DateInterval) async throws -> [Appointment]
}

actor CalendarEvents: CalendarSource {
    private lazy var store = EKEventStore()

    nonisolated var authorized: Bool { EKEventStore.authorizationStatus(for: .event) == .fullAccess }

    func calendars() async throws -> [EventCalendar] {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: break
        case .notDetermined, .writeOnly:
            guard try await store.requestFullAccessToEvents() else { throw CalendarIssue.access }
        default: throw CalendarIssue.access
        }
        try Task.checkCancellation()
        guard authorized else { throw CalendarIssue.access }
        return store.calendars(for: .event).map {
            EventCalendar(id: $0.calendarIdentifier, title: $0.title, account: $0.source.title)
        }.sorted { ($0.account, $0.title) < ($1.account, $1.title) }
    }

    func events(in ids: Set<String>, during interval: DateInterval) throws -> [Appointment] {
        guard authorized else { throw CalendarIssue.access }
        let calendars = store.calendars(for: .event).filter { ids.contains($0.calendarIdentifier) }
        guard !ids.isEmpty, calendars.count == ids.count else { throw CalendarIssue.missing }
        let filter = store.predicateForEvents(withStart: interval.start, end: interval.end, calendars: calendars)
        let events = try store.events(matching: filter).compactMap { event -> Appointment? in
            guard event.status != .canceled else { return nil }
            guard let start = event.startDate, let end = event.endDate else { throw CalendarIssue.unavailable }
            let title = event.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return Appointment(
                title: title.isEmpty ? "Untitled Event" : title, location: event.location ?? "",
                start: start, end: end, allDay: event.isAllDay)
        }
        guard authorized else { throw CalendarIssue.access }
        return events
    }
}
