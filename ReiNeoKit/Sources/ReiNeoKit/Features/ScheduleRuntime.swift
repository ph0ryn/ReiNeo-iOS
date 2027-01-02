import Foundation

public struct GlassesSchedule: Sendable, Equatable {
    public internal(set) var settings: CalendarSyncSettings?
    public internal(set) var readingCalendar = false
    public internal(set) var calendarIssue: CalendarIssue?
    public internal(set) var items: [ScheduledItem] = []
    public internal(set) var loaded = false
    public internal(set) var busy = false
    public internal(set) var confirmed: Int?
    public internal(set) var issue: String?
}

enum GlassesList { case schedule, toDos }

final class ScheduleSync {
    enum Step {
        case reading
        case beforeToDo(ToDoChange)
        case checking(rechecking: Bool)
        case sending(ScheduleShare, index: Int, number: UInt16)
        case verifying(ScheduleShare)
    }
    var step: Step
    var reader = ScheduleReader()
    let deadline = SessionDeadline()

    init(_ step: Step) { self.step = step }
}

extension GlassesRuntime {
    // Types 14 and 16 are different: an operation receipt does not contain the saved list.
    func handleEvents(_ message: Message) {
        if message.type == 14, case .sending(let share, _, _) = scheduleSync?.step,
            let receipt = try? message.object(), receipt.integer("sourceType") == 5,
            let failures = receipt["failList"] as? [[String: Any]], !failures.isEmpty
        {
            let failed = failures.compactMap { $0["eventID"] as? Int64 }
            if !share.ids.isDisjoint(with: failed) { querySchedule(.verifying(share)) }
            return
        }
        if [3, 10].contains(message.type), scheduleSync == nil {
            scheduleStale = true
            if active && scheduleVisible && !state.schedule.busy { loadSchedule() }
        }
        if message.type == 16, let sync = scheduleSync {
            handleSchedule(message, sync: sync)
        } else {
            handleToDos(message)
        }
    }

    func startNextList() {
        guard state.connection.ready, scheduleSync == nil, toDoSync == nil else { return }
        if let request = deferredList {
            deferredList = nil
            switch request {
            case .schedule: loadSchedule()
            case .toDos: loadToDos()
            }
            return
        }
        guard let pending = calendarSync.pending else { return }
        if pending == calendarSync.confirmed && !scheduleStale {
            calendarSync.pending = nil
            state.schedule.confirmed = state.schedule.items.count
            return
        }
        state.schedule.busy = true
        state.schedule.issue = nil
        state.schedule.confirmed = nil
        if needsToDoIDs(for: pending) {
            beginToDos(.beforeSchedule)
        } else {
            querySchedule(.checking(rechecking: false))
        }
    }

    private func needsToDoIDs(for snapshot: CalendarSnapshot) -> Bool {
        !snapshot.events.isEmpty && (!state.toDos.loaded || state.toDos.stale)
    }

    func ambiguousEmptyList(_ empty: Bool, message: Message) throws -> Bool {
        guard empty, eventQueryInterrupted else { return false }
        return try message.object()["eventType"] == nil
    }

    public func showSchedule(_ visible: Bool) {
        scheduleVisible = visible
        if visible { loadSchedule() }
    }

    func loadSchedule() {
        guard state.connection.ready, scheduleSync == nil else { return }
        if case .beforeSchedule = toDoSync?.operation { return }
        state.schedule.busy = true
        state.schedule.issue = nil
        if toDoSync != nil {
            deferredList = .schedule
        } else {
            querySchedule(.reading)
        }
        publish()
    }

    public func refreshSchedule() {
        refreshCalendar()
        loadSchedule()
    }

    func checkScheduleIDs(for change: ToDoChange) {
        state.schedule.busy = true
        querySchedule(.beforeToDo(change))
        publish()
    }

    private func querySchedule(_ step: ScheduleSync.Step) {
        let sync = ScheduleSync(step)
        scheduleSync = sync
        guard send(22, ScheduleReader.query.encoded) != nil else {
            finishSchedule("Couldn’t request the schedule from your glasses.")
            return
        }
        armScheduleDeadline(sync)
    }

    private func handleSchedule(_ message: Message, sync: ScheduleSync) {
        if case .sending = sync.step { return }
        do {
            guard let items = try sync.reader.append(message) else {
                armScheduleDeadline(sync)
                return
            }
            guard try !ambiguousEmptyList(items.isEmpty, message: message) else {
                state.schedule.loaded = false
                finishSchedule("Reconnect your glasses to confirm the empty schedule.")
                return
            }
            let changed = state.schedule.loaded && state.schedule.items != items
            if changed {
                state.schedule.confirmed = nil
                calendarSync.confirmed = nil
            }
            state.schedule.items = items
            state.schedule.loaded = true
            scheduleStale = false
            switch sync.step {
            case .reading:
                finishSchedule()
            case .beforeToDo(let change):
                scheduleSync = nil
                state.schedule.busy = false
                beginToDos(.checkEdit(change))
            case .checking(let rechecking):
                syncCalendar(sync, changed: changed, rechecking: rechecking)
            case .sending: return
            case .verifying(let share):
                try confirmCalendar(share, items: items)
            }
        } catch {
            eventQueryInterrupted = true
            state.schedule.loaded = false
            finishSchedule("Your glasses returned an incomplete schedule. Refresh before making changes.")
        }
    }

    private func syncCalendar(_ sync: ScheduleSync, changed: Bool, rechecking: Bool) {
        guard let pending = calendarSync.pending, !needsToDoIDs(for: pending) else {
            finishSchedule()
            return
        }
        guard checkCalendarAccess() else {
            finishSchedule()
            return
        }
        // The glasses may have expired an event since the last sync. Require a stable list before writing.
        if changed {
            if rechecking {
                finishSchedule("The schedule changed during sync. Refresh to try again.")
            } else {
                querySchedule(.checking(rechecking: true))
            }
            return
        }
        calendarSync.pending = nil
        let items = state.schedule.items
        if pending == calendarSync.confirmed {
            state.schedule.confirmed = items.count
            finishSchedule()
            return
        }
        do {
            let ids = Set(items.map(\.id)).union(state.toDos.items.map(\.id))
            let share = try ScheduleShare(pending.events, excluding: ids)
            calendarSync.writing = pending
            if items.isEmpty && pending.events.isEmpty {
                try confirmCalendar(share, items: items)
            } else {
                sendScheduleBatch(share, index: 0, sync: sync)
            }
        } catch WireError.tooLarge {
            finishSchedule("Some events are too large to sync. Check the selected calendars and locations.")
        } catch {
            finishSchedule("Couldn’t prepare the current calendar events. Refresh to try again.")
        }
    }

    private func confirmCalendar(_ share: ScheduleShare, items: [ScheduledItem]) throws {
        guard let snapshot = calendarSync.writing else {
            finishSchedule()
            return
        }
        guard checkCalendarAccess() else {
            finishSchedule()
            return
        }
        guard share.matches(items) else {
            finishSchedule("Couldn’t verify all events. The list shows what the glasses returned.")
            return
        }
        guard send(22, try ScheduleShare.authorization.encoded) != nil else {
            finishSchedule("Events were saved, but the Schedule widget couldn’t be updated.")
            return
        }
        calendarSync.confirmed = snapshot
        state.schedule.confirmed = items.count
        finishSchedule()
    }

    private func sendScheduleBatch(_ share: ScheduleShare, index: Int, sync: ScheduleSync) {
        guard calendarSync.writing != nil, checkCalendarAccess() else {
            querySchedule(.reading)
            return
        }
        guard index < share.packets.count else {
            querySchedule(.verifying(share))
            return
        }
        guard let number = send(22, share.packets[index].encoded) else {
            state.schedule.loaded = false
            finishSchedule("Couldn’t send all events. Refresh to check the schedule.")
            return
        }
        sync.step = .sending(share, index: index, number: number)
        armScheduleDeadline(sync)
    }

    func acknowledgeSchedule(_ number: UInt16) {
        guard let sync = scheduleSync, case .sending(let share, let index, number) = sync.step else { return }
        sendScheduleBatch(share, index: index + 1, sync: sync)
    }

    private func armScheduleDeadline(_ sync: ScheduleSync) {
        sync.deadline.arm(after: .seconds(6)) { [weak self] in
            await self?.scheduleExpired()
        }
    }

    private func scheduleExpired() {
        guard !Task.isCancelled, let sync = scheduleSync else { return }
        if case .sending(let share, _, _) = sync.step {
            // An unacknowledged write may still have reached the device.
            querySchedule(.verifying(share))
        } else {
            state.schedule.loaded = false
            eventQueryInterrupted = true
            finishSchedule("Your glasses didn’t return the schedule. Refresh before making changes.")
        }
        publish()
    }

    private func finishSchedule(_ issue: String? = nil) {
        if case .beforeToDo(let change) = scheduleSync?.step, let issue {
            change.reject(issue)
            state.toDos.busy = false
        }
        if issue != nil {
            if case .checking = scheduleSync?.step { calendarSync.pending = nil }
            calendarSync.confirmed = nil
            state.schedule.confirmed = nil
        }
        calendarSync.writing = nil
        scheduleSync = nil
        state.schedule.busy = false
        state.schedule.issue = issue
        startNextList()
    }

    func disconnectSchedule() {
        if case .beforeToDo(let change) = scheduleSync?.step {
            change.reject("Disconnected before checking the schedule.")
        }
        scheduleStale = false
        state.toDos.stale = false
        scheduleSync = nil
        deferredList = nil
        eventQueryInterrupted = false
        calendarSync = CalendarSync()
        state.schedule = GlassesSchedule(settings: state.schedule.settings)
    }
}
