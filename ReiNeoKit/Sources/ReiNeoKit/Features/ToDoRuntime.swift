import Foundation

extension GlassesRuntime {
    public func loadToDos() {
        guard state.connection.ready, toDoSync == nil else { return }
        if scheduleSync != nil {
            deferredList = .toDos
            state.toDos.busy = true
            publish()
            return
        }
        beginToDos(.read)
    }

    public func saveToDo(id: Int64? = nil, title: String, important: Bool, completed: Bool = false) {
        guard canEditToDos else { return }
        do {
            let item: ToDo
            if let id {
                guard let original = state.toDos.items.first(where: { $0.id == id }) else {
                    report("This to-do is no longer on the glasses.")
                    return
                }
                item = try original.updating(title: title, important: important, completed: completed)
            } else {
                item = try .make(title: title, important: important, excluding: Set(state.toDos.items.map(\.id)))
            }
            send(22, try item.save().encoded)
            beginToDos(.save(item))
        } catch { report("Enter a shorter, nonempty title.") }
    }

    public func deleteToDos(_ ids: Set<Int64>) {
        guard canEditToDos, !ids.isEmpty else { return }
        guard ids.isSubset(of: state.toDos.items.map(\.id)) else {
            report("The list changed. Review it before deleting.")
            return
        }
        do {
            let request = try Message(
                type: 7,
                object: [
                    "eventType": 1,
                    "todoTotal": state.toDos.items.count - ids.count, "eventIDList": ids.sorted(),
                ])
            guard request.encoded.count <= 65531 else { throw WireError.tooLarge }
            send(22, request.encoded)
            beginToDos(.delete(ids))
        } catch { report("Unable to send this deletion. Select fewer items.") }
    }

    private var canEditToDos: Bool {
        guard state.connection.ready, state.toDos.loaded, toDoSync == nil, scheduleSync == nil else {
            report("Wait for an up-to-date list from your glasses.")
            return false
        }
        return true
    }

    private func beginToDos(_ operation: ToDoSync.Operation) {
        state.toDos.busy = true
        state.toDos.deletion = nil
        toDoSync = ToDoSync(operation: operation)
        send(22, ToDoReader.query.encoded)
        armToDoDeadline()
        publish()
    }

    private func armToDoDeadline() {
        toDoSync?.deadline?.cancel()
        toDoSync?.deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            await self?.expireToDos()
        }
    }

    private func expireToDos() {
        guard !Task.isCancelled, toDoSync != nil else { return }
        eventQueryInterrupted = true
        cancelToDos()
        startNextList()
        report("Couldn’t confirm the to-do list. Refresh before making more changes.")
    }

    func cancelToDos() {
        if case .delete(let ids) = toDoSync?.operation {
            state.toDos.deletion = .init(deleted: 0, remaining: [], unconfirmed: ids)
        }
        toDoSync?.deadline?.cancel()
        toDoSync = nil
        state.toDos.busy = false
        state.toDos.loaded = false
    }

    func handleToDos(_ message: Message) {
        if [4, 10].contains(message.type), state.toDos.loaded, toDoSync == nil {
            loadToDos()
            return
        }
        guard message.type == 16, let operation = toDoSync?.operation else { return }
        defer { startNextList() }
        do {
            guard let list = try toDoSync?.reader.append(message) else {
                armToDoDeadline()
                return
            }
            guard try !ambiguousEmptyList(list.isEmpty, message: message) else { throw WireError.malformed }
            toDoSync?.deadline?.cancel()
            toDoSync = nil
            state.toDos.busy = false
            state.toDos.loaded = true
            state.toDos.items = list
            switch operation {
            case .read: break
            case .save(let expected):
                if !list.contains(where: {
                    $0.id == expected.id && $0.title == expected.title
                        && $0.completed == expected.completed && $0.important == expected.important
                }) {
                    report("The glasses didn’t confirm this to-do. The list shows their current copy.")
                }
            case .delete(let ids):
                let remaining = ids.intersection(list.map(\.id))
                state.toDos.deletion = .init(
                    deleted: ids.count - remaining.count,
                    remaining: remaining, unconfirmed: [])
            }
            log("To-do list received (\(list.count) items)")
        } catch {
            eventQueryInterrupted = true
            cancelToDos()
            report("The glasses returned an incomplete to-do list. Reconnect if the list is empty.")
        }
    }
}
