import Foundation

extension GlassesRuntime {
    public func showToDos(_ visible: Bool) {
        toDosVisible = visible
        if visible { loadToDos() }
    }

    public func loadToDos() {
        guard state.connection.ready, toDoSync == nil else { return }
        if case .beforeToDo = scheduleSync?.step { return }
        if scheduleSync != nil {
            deferredList = .toDos
            state.toDos.busy = true
            publish()
            return
        }
        if let pending = state.toDos.deletion?.unconfirmed, !pending.isEmpty {
            beginToDos(.verifyDeletion(pending))
        } else {
            beginToDos(.read)
        }
    }

    public func saveToDo(
        _ input: ToDoDraft, title: String, important: Bool, completed: Bool = false
    ) async -> ToDoSaveResult {
        var draft = input
        func reject(_ reason: String) -> ToDoSaveResult {
            report(reason)
            return .unconfirmed(draft, reason)
        }
        guard canEditToDos, let peer = device?.peer.id else {
            return .unconfirmed(draft, "Wait for an up-to-date list from your glasses.")
        }
        if let sent = draft.sent, sent.peer != peer {
            return reject("Reconnect the glasses you were editing.")
        }
        draft.reconcile(with: state.toDos.items)
        if let original = draft.item, !state.toDos.items.contains(original) {
            return reject("This to-do changed. Review the latest version before editing.")
        }
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return reject("Enter a shorter, nonempty title.")
        }
        return await withCheckedContinuation { reply in
            let change = ToDoChange(
                draft: draft, peer: peer, title: title, important: important, completed: completed, reply: reply)
            if draft.item == nil && scheduleStale {
                state.toDos.busy = true
                checkScheduleIDs(for: change)
            } else {
                beginToDos(.checkEdit(change))
            }
        }
    }

    public func deleteToDos(_ selected: [ToDo]) {
        guard canEditToDos, !selected.isEmpty else { return }
        guard Set(selected.map(\.id)).count == selected.count, unchanged(selected) else {
            report("The list changed. Review it before deleting.")
            return
        }
        beginToDos(.checkDeletion(selected))
    }

    private func unchanged(_ selected: [ToDo]) -> Bool {
        let current = Dictionary(uniqueKeysWithValues: state.toDos.items.map { ($0.id, $0) })
        return selected.allSatisfy { current[$0.id] == $0 }
    }

    private func writeToDo(_ edit: ToDoEdit) {
        func reject(_ reason: String) {
            report(reason)
            edit.reject(reason)
        }
        switch edit.check(state.toDos.items, schedule: state.schedule.items) {
        case .confirmed:
            edit.reply.resume(returning: .confirmed)
            return
        case .conflict:
            reject("The glasses changed this to-do. Your edit wasn’t sent.")
            return
        case .write: break
        }
        do {
            guard send(22, try edit.item.save()) != nil else {
                reject("Couldn’t send this to-do to your glasses.")
                return
            }
            beginToDos(.save(edit.submitted))
        } catch { reject("This title is too long for your glasses.") }
    }

    private func removeToDos(_ selected: [ToDo]) {
        guard unchanged(selected) else {
            report("The list changed. Review it before deleting.")
            return
        }
        let ids = Set(selected.map(\.id))
        do {
            let request = try Message(
                type: 7,
                object: [
                    "eventType": 1,
                    "todoTotal": ids.count, "eventIDList": ids.sorted(),
                ])
            let bytes = request.encoded
            guard bytes.count <= 65531 else { throw WireError.tooLarge }
            guard send(22, bytes) != nil else { return }
            beginToDos(.verifyDeletion(ids))
        } catch { report("Unable to send this deletion. Select fewer items.") }
    }

    private var canEditToDos: Bool {
        guard state.connection.ready, state.toDos.loaded, toDoSync == nil, scheduleSync == nil else {
            report("Wait for an up-to-date list from your glasses.")
            return false
        }
        return true
    }

    func beginToDos(_ operation: ToDoSync.Operation) {
        state.toDos.busy = true
        if state.toDos.deletion?.unconfirmed.isEmpty == true { state.toDos.deletion = nil }
        toDoSync = ToDoSync(operation: operation)
        guard send(22, ToDoReader.query.encoded) != nil else {
            let reason = "Couldn’t request the to-do list from your glasses."
            cancelToDos(reason)
            report(reason)
            return
        }
        toDoSync?.armDeadline(in: self)
        publish()
    }

    func expireToDos() {
        guard !Task.isCancelled, toDoSync != nil else { return }
        eventQueryInterrupted = true
        let reason = "Couldn’t confirm the to-do list. Refresh before making more changes."
        cancelToDos(reason)
        startNextList()
        report(reason)
    }

    func cancelToDos(_ reason: String = "Disconnected before confirmation. Reconnect and reload your to-dos.") {
        switch toDoSync?.operation {
        case .verifyDeletion(let ids):
            state.toDos.deletion = .init(deleted: 0, remaining: [], unconfirmed: ids)
        case .beforeSchedule:
            state.schedule.issue = reason
            state.schedule.busy = false
        case .checkEdit(let change): change.reject(reason)
        case .save(let edit): edit.reject(reason)
        default: break
        }
        toDoSync = nil
        state.toDos.busy = false
        state.toDos.loaded = false
    }

    func handleToDos(_ message: Message) {
        if [4, 10].contains(message.type), toDoSync == nil {
            state.toDos.stale = true
            if !state.toDos.busy, (active && toDosVisible) || state.toDos.deletion?.unconfirmed.isEmpty == false {
                loadToDos()
            }
            return
        }
        guard message.type == 16, let operation = toDoSync?.operation else { return }
        defer { startNextList() }
        do {
            guard let list = try toDoSync?.reader.append(message) else {
                toDoSync?.armDeadline(in: self)
                return
            }
            guard try !ambiguousEmptyList(list.isEmpty, message: message) else { throw WireError.malformed }
            toDoSync = nil
            state.toDos.busy = false
            state.toDos.loaded = true
            state.toDos.stale = false
            state.toDos.items = list
            switch operation {
            case .read: break
            case .beforeSchedule(let events, let current):
                state.schedule.busy = false
                continueReplacingSchedule(events, replacing: current)
            case .checkEdit(let change):
                if change.draft.item == nil && scheduleStale {
                    change.reject("The schedule changed. Check the latest list before saving.")
                } else {
                    do { writeToDo(try change.resolve(list, schedule: state.schedule.items)) } catch {
                        change.reject("Enter a shorter, nonempty title.")
                    }
                }
            case .checkDeletion(let selected): removeToDos(selected)
            case .save(let edit):
                if list.contains(where: edit.item.matchesSavedFields) {
                    edit.reply.resume(returning: .confirmed)
                } else {
                    let reason = "The glasses didn’t confirm this to-do. The list shows their current copy."
                    edit.reject(reason)
                    report(reason)
                }
            case .verifyDeletion(let ids):
                let remaining = ids.intersection(list.map(\.id))
                state.toDos.deletion = .init(
                    deleted: ids.count - remaining.count,
                    remaining: remaining, unconfirmed: [])
            }
            log("To-do list received (\(list.count) items)")
        } catch {
            eventQueryInterrupted = true
            let reason = "The glasses returned an incomplete to-do list. Reconnect if the list is empty."
            cancelToDos(reason)
            report(reason)
        }
    }
}
