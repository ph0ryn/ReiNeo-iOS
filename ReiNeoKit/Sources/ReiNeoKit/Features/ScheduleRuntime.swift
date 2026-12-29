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
        case checking(ScheduleShare)
        case sending(ScheduleShare, index: Int, number: UInt16)
        case verifying(ScheduleShare)
    }
    var step: Step
    var reader = ScheduleReader()
    var deadline: Task<Void, Never>?

    init(_ step: Step) { self.step = step }
    deinit { deadline?.cancel() }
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
        if [3, 10].contains(message.type), state.schedule.loaded, scheduleSync == nil {
            loadSchedule()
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

    public func loadSchedule() {
        guard state.connection.ready, scheduleSync == nil else { return }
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
        do {
            let ids = Set(current.map(\.id)).union(state.toDos.items.map(\.id))
            let share = try ScheduleShare(events, excluding: ids)
            state.schedule.busy = true
            state.schedule.issue = nil
            querySchedule(.checking(share))
        } catch WireError.tooLarge {
            state.schedule.issue = "This selection is too large. Select fewer events or omit locations."
        } catch {
            state.schedule.issue = "Select current events for today or tomorrow."
        }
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
            switch sync.step {
            case .reading:
                finishSchedule()
            case .checking(let share):
                guard items == previous else {
                    finishSchedule("The schedule on your glasses changed. Review the latest list before sending.")
                    return
                }
                sendScheduleBatch(share, index: 0, sync: sync)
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
        sync.deadline?.cancel()
        sync.deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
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
        scheduleSync = nil
        state.schedule.busy = false
        state.schedule.issue = issue
        startNextList()
    }

    func disconnectSchedule() {
        scheduleSync = nil
        deferredList = nil
        eventQueryInterrupted = false
        state.schedule = GlassesSchedule()
    }
}
