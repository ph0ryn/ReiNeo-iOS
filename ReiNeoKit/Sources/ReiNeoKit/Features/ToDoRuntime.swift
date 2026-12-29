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
        if let pending = state.toDos.deletion?.unconfirmed, !pending.isEmpty {
            beginToDos(.verifyDeletion(pending))
        } else {
            beginToDos(.read)
        }
    }

    @discardableResult public func saveToDo(
        replacing original: ToDo? = nil, title: String, important: Bool, completed: Bool = false
    ) async -> Bool {
        guard canEditToDos else { return false }
        do {
            let item: ToDo
            if let original {
                guard state.toDos.items.contains(original) else {
                    report("This to-do changed. Review the latest version before editing.")
                    return false
                }
                item = try original.updating(title: title, important: important, completed: completed)
            } else {
                let used = Set(state.toDos.items.map(\.id)).union(state.schedule.items.map(\.id))
                item = try .make(title: title, important: important, excluding: used)
            }
            beginToDos(.checkEdit(item, original: original))
            for await next in updates() where !next.toDos.busy {
                return next.toDos.loaded && next.toDos.items.contains(where: item.matchesSavedFields)
            }
            return false
        } catch {
            report("Enter a shorter, nonempty title.")
            return false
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

    private func writeToDo(_ item: ToDo, replacing original: ToDo?) {
        guard state.toDos.items.first(where: { $0.id == item.id }) == original else {
            report("The glasses changed this to-do. Your edit wasn’t sent.")
            return
        }
        do {
            guard send(22, try item.save().encoded) != nil else { return }
            beginToDos(.save(item))
        } catch { report("This title is too long for your glasses.") }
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
                    "todoTotal": state.toDos.items.count - ids.count, "eventIDList": ids.sorted(),
                ])
            guard request.encoded.count <= 65531 else { throw WireError.tooLarge }
            guard send(22, request.encoded) != nil else { return }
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

    private func beginToDos(_ operation: ToDoSync.Operation) {
        state.toDos.busy = true
        if state.toDos.deletion?.unconfirmed.isEmpty == true { state.toDos.deletion = nil }
        toDoSync = ToDoSync(operation: operation)
        guard send(22, ToDoReader.query.encoded) != nil else {
            cancelToDos()
            report("Couldn’t request the to-do list from your glasses.")
            return
        }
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
        if case .verifyDeletion(let ids) = toDoSync?.operation {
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
            case .checkEdit(let item, let original): writeToDo(item, replacing: original)
            case .checkDeletion(let selected): removeToDos(selected)
            case .save(let expected):
                if !list.contains(where: expected.matchesSavedFields) {
                    report("The glasses didn’t confirm this to-do. The list shows their current copy.")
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
            cancelToDos()
            report("The glasses returned an incomplete to-do list. Reconnect if the list is empty.")
        }
    }
}
