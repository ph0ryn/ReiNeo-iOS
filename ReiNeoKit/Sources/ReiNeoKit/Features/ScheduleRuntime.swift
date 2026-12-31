import Foundation

public struct GlassesSchedule: Sendable, Equatable {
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
        case checking([Appointment])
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
        guard scheduleSync == nil, toDoSync == nil, let request = deferredList else { return }
        deferredList = nil
        switch request {
        case .schedule: loadSchedule()
        case .toDos: loadToDos()
        }
    }

    func ambiguousEmptyList(_ empty: Bool, message: Message) throws -> Bool {
        guard empty, eventQueryInterrupted else { return false }
        return try message.object()["eventType"] == nil
    }

    public func showSchedule(_ visible: Bool) {
        scheduleVisible = visible
        if visible { loadSchedule() }
    }

    public func loadSchedule() {
        guard state.connection.ready, scheduleSync == nil else { return }
        if case .beforeSchedule = toDoSync?.operation { return }
        state.schedule.busy = true
        state.schedule.issue = nil
        state.schedule.confirmed = nil
        if toDoSync != nil {
            deferredList = .schedule
        } else {
            querySchedule(.reading)
        }
        publish()
    }

    public func replaceSchedule(_ events: [Appointment], replacing current: [ScheduledItem]) {
        guard active, state.connection.ready, scheduleSync == nil else { return }
        defer { publish() }
        state.schedule.confirmed = nil
        guard toDoSync == nil, state.schedule.loaded, state.schedule.items == current else {
            state.schedule.issue = "Review the current schedule on your glasses before replacing it."
            return
        }
        state.schedule.busy = true
        state.schedule.issue = nil
        if state.toDos.stale {
            beginToDos(.beforeSchedule(events, current))
        } else {
            querySchedule(.checking(events))
        }
    }

    func continueReplacingSchedule(_ events: [Appointment], replacing current: [ScheduledItem]) {
        guard state.connection.ready, scheduleSync == nil else { return }
        defer { publish() }
        guard toDoSync == nil, state.schedule.loaded, state.schedule.items == current else {
            state.schedule.busy = false
            state.schedule.issue = "Review the current schedule on your glasses before replacing it."
            return
        }
        state.schedule.busy = true
        querySchedule(.checking(events))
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
            let previous = state.schedule.items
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
            case .checking(let events):
                guard items == previous, !state.toDos.stale else {
                    finishSchedule("The schedule on your glasses changed. Review the latest list before sending.")
                    return
                }
                do {
                    let ids = Set(items.map(\.id)).union(state.toDos.items.map(\.id))
                    let share = try ScheduleShare(events, excluding: ids)
                    sendScheduleBatch(share, index: 0, sync: sync)
                } catch WireError.tooLarge {
                    finishSchedule("This selection is too large. Select fewer events or omit locations.")
                } catch {
                    finishSchedule("Select current events for today or tomorrow.")
                }
            case .sending: return
            case .verifying(let share):
                guard share.matches(items) else {
                    finishSchedule("Couldn’t verify all events. The list shows what the glasses returned.")
                    return
                }
                state.schedule.confirmed = items.count
                guard send(22, try ScheduleShare.authorization.encoded) != nil else {
                    finishSchedule("Events were saved, but the Schedule widget couldn’t be updated.")
                    return
                }
                finishSchedule()
            }
        } catch {
            eventQueryInterrupted = true
            state.schedule.loaded = false
            finishSchedule("Your glasses returned an incomplete schedule. Refresh before making changes.")
        }
    }

    private func sendScheduleBatch(_ share: ScheduleShare, index: Int, sync: ScheduleSync) {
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
        state.schedule = GlassesSchedule()
    }
}
