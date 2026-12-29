import EventKit
import Foundation
import ReiNeoKit

/// Use a fresh store for an explicit selection. Do not retain event or calendar identifiers.
enum CalendarEvents {
    enum Failure: Error { case access, interval }

    static var authorized: Bool { EKEventStore.authorizationStatus(for: .event) == .fullAccess }

    @concurrent static func upcoming() async throws -> [Appointment] {
        let store = EKEventStore()
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: break
        case .notDetermined, .writeOnly:
            guard try await store.requestFullAccessToEvents() else { throw Failure.access }
        default: throw Failure.access
        }
        try Task.checkCancellation()
        guard let range = Appointment.interval() else { throw Failure.interval }
        let filter = store.predicateForEvents(withStart: range.start, end: range.end, calendars: nil)
        let selected = store.events(matching: filter).compactMap { event -> Appointment? in
            guard event.status != .canceled, let start = event.startDate, let end = event.endDate,
                start < end, end > range.start, start < range.end
            else { return nil }
            let title = event.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return Appointment(
                title: title.isEmpty ? "Untitled Event" : title, location: event.location ?? "",
                start: start, end: end, allDay: event.isAllDay)
        }
        try Task.checkCancellation()
        return selected.sorted { $0.start == $1.start ? $0.title < $1.title : $0.start < $1.start }
    }
}
