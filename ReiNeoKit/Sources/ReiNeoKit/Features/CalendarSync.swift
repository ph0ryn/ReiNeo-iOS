import Foundation

struct CalendarSnapshot: Equatable, Sendable {
    let events: [Appointment]
    let nextRefresh: Date
    let timeZone: TimeZone

    init(_ source: [Appointment], settings: CalendarSyncSettings, interval: DateInterval, calendar: Calendar) throws {
        guard let midnight = calendar.dateInterval(of: .day, for: interval.start)?.end else {
            throw CalendarIssue.unavailable
        }
        events = source.filter { $0.overlaps(interval) }
            .map { $0.forGlasses(titles: settings.includeTitles, locations: settings.includeLocations) }
            .sorted { lhs, rhs in
                (lhs.start, lhs.title, lhs.end, lhs.location, lhs.allDay ? 0 : 1)
                    < (rhs.start, rhs.title, rhs.end, rhs.location, rhs.allDay ? 0 : 1)
            }
        nextRefresh = events.reduce(midnight) { min($0, $1.end) }
        timeZone = calendar.timeZone
    }
}

final class CalendarSync {
    var read: Task<Void, Never>?
    let refresh = SessionDeadline()
    var pending: CalendarSnapshot?
    var writing: CalendarSnapshot?
    var confirmed: CalendarSnapshot?

    deinit { read?.cancel() }
}

extension GlassesRuntime {
    private static func calendarKey(_ peer: UUID) -> String { "schedule.calendars." + peer.uuidString }

    func restoreCalendarSync(for peer: UUID) {
        state.schedule.settings = nil
        state.schedule.calendarIssue = nil
        guard let data = defaults.data(forKey: Self.calendarKey(peer)) else { return }
        do {
            let settings = try JSONDecoder().decode(CalendarSyncSettings.self, from: data)
            guard !settings.calendarIDs.isEmpty else { throw CalendarIssue.settings }
            state.schedule.settings = settings
        } catch {
            state.schedule.calendarIssue = .settings
        }
    }

    func forgetCalendarSync(for peer: UUID) {
        defaults.removeObject(forKey: Self.calendarKey(peer))
        state.schedule.settings = nil
        state.schedule.calendarIssue = nil
        calendarSync = CalendarSync()
    }

    public func calendarsForSync() async throws -> [EventCalendar] {
        guard active, state.connection.ready else { throw CalendarIssue.unavailable }
        return try await calendarSource.calendars()
    }

    public func setCalendarSync(_ settings: CalendarSyncSettings?) {
        guard let peer = registeredPeer else { return }
        defer { publish() }
        if let settings {
            guard active, state.connection.ready, device?.peer.id == peer else { return }
            guard !settings.calendarIDs.isEmpty else {
                state.schedule.calendarIssue = .settings
                return
            }
            guard checkCalendarAccess() else { return }
            do {
                defaults.set(try JSONEncoder().encode(settings), forKey: Self.calendarKey(peer))
            } catch {
                state.schedule.calendarIssue = .settings
                return
            }
            state.schedule.settings = settings
            calendarSync = CalendarSync()
        } else {
            forgetCalendarSync(for: peer)
        }
        state.schedule.readingCalendar = false
        state.schedule.confirmed = nil
        state.schedule.issue = nil
        refreshCalendar()
    }

    func refreshCalendar() {
        guard let settings = state.schedule.settings, state.connection.ready else { return }
        calendarSync.read?.cancel()
        calendarSync.pending = nil
        guard checkCalendarAccess() else { return }
        state.schedule.readingCalendar = true
        calendarSync.read = Task { [weak self, calendarSource] in
            do {
                try Task.checkCancellation()
                let calendar = Calendar.current
                guard let interval = Appointment.interval(calendar: calendar) else {
                    throw CalendarIssue.unavailable
                }
                let events = try await calendarSource.events(in: settings.calendarIDs, during: interval)
                try Task.checkCancellation()
                let snapshot = try CalendarSnapshot(events, settings: settings, interval: interval, calendar: calendar)
                await self?.receivedCalendar(snapshot)
            } catch {
                guard !Task.isCancelled else { return }
                await self?.calendarUnavailable(error as? CalendarIssue ?? .unavailable)
            }
        }
        publish()
    }

    func checkCalendarAccess() -> Bool {
        guard calendarSource.authorized else {
            calendarUnavailable(.access)
            return false
        }
        return true
    }

    private func calendarUnavailable(_ issue: CalendarIssue) {
        guard !Task.isCancelled else { return }
        calendarSync = CalendarSync()
        state.schedule.readingCalendar = false
        state.schedule.calendarIssue = issue
        state.schedule.confirmed = nil
        publish()
    }

    private func receivedCalendar(_ snapshot: CalendarSnapshot) {
        guard !Task.isCancelled, state.connection.ready else { return }
        guard checkCalendarAccess() else { return }
        calendarSync.read = nil
        state.schedule.readingCalendar = false
        state.schedule.calendarIssue = nil
        calendarSync.refresh.arm(after: .seconds(snapshot.nextRefresh.timeIntervalSinceNow)) { [weak self] in
            guard !Task.isCancelled else { return }
            await self?.refreshCalendar()
        }
        calendarSync.pending = snapshot
        startNextList()
        publish()
    }
}
