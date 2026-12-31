import ReiNeoKit
import SwiftUI

struct ToDoView: View {
    @Environment(GlassesModel.self) private var model
    @State private var editor: ToDoDraft?
    @State private var selecting = false
    @State private var selection: Set<Int64> = []
    @State private var deletion: [ToDo] = []
    private var list: ToDoList { model.state.toDos }
    private var enabled: Bool { model.connected && list.loaded && !list.busy && !model.state.schedule.busy }
    private var completed: [ToDo] { list.items.filter(\.completed) }

    var body: some View {
        List {
            if let result = list.deletion {
                Section {
                    if !result.unconfirmed.isEmpty {
                        Label(
                            "Couldn’t confirm \(result.unconfirmed.count) deletions. Refresh to check.",
                            systemImage: "exclamationmark.circle")
                    } else if !result.remaining.isEmpty {
                        Text("\(result.deleted) deleted. \(result.remaining.count) still on the glasses.")
                    } else {
                        Label("Deleted \(result.deleted) from the glasses.", systemImage: "checkmark.circle")
                    }
                }
                .font(.callout)
            }
            if list.items.isEmpty {
                if list.busy {
                    ProgressView("Reading to-dos…")
                } else if list.loaded {
                    ContentUnavailableView(
                        "No To-Dos", systemImage: "checklist",
                        description: Text("Tap + to add one to your glasses."))
                } else {
                    Button("Reload To-Dos") { Task { await model.runtime.loadToDos() } }
                        .disabled(!model.connected)
                }
            } else {
                rows("Open", items: list.items.filter { !$0.completed })
                rows("Completed", items: completed)
            }
        }
        .navigationTitle("To-Dos")
        .toolbar(selecting ? .hidden : .automatic, for: .tabBar)
        .refreshable { await model.runtime.loadToDos() }
        .onChange(of: list) {
            finishSelecting()
            deletion.removeAll()
        }
        .task(id: model.connected) {
            await model.runtime.showToDos(model.connected)
        }
        .onDisappear { Task { await model.runtime.showToDos(false) } }
        .toolbar {
            if list.busy {
                ToolbarItem(placement: .topBarTrailing) {
                    ProgressView().accessibilityLabel("Syncing to-dos")
                }
            }
            if selecting {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { finishSelecting() }
                }
                ToolbarItem(placement: .bottomBar) {
                    Button("Delete (\(selection.count))", role: .destructive) {
                        deletion = list.items.filter { selection.contains($0.id) }
                    }
                    .disabled(!enabled || selection.isEmpty)
                }
            } else {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Add To-Do", systemImage: "plus") { editor = ToDoDraft() }
                        .disabled(!enabled)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu("More", systemImage: "ellipsis") {
                        Button("Select", systemImage: "checkmark.circle") { selecting = true }
                            .disabled(!enabled || list.items.isEmpty)
                        Button("Delete Completed", systemImage: "trash", role: .destructive) {
                            deletion = completed
                        }
                        .disabled(!enabled || completed.isEmpty)
                        Button("Refresh", systemImage: "arrow.clockwise") {
                            Task { await model.runtime.loadToDos() }
                        }
                        .disabled(!model.connected || list.busy)
                    }
                }
            }
        }
        .sheet(item: $editor) { draft in Editor(draft: draft) }
        .alert(
            "Delete \(deletion.count) from your glasses?",
            isPresented: Binding(get: { !deletion.isEmpty }, set: { if !$0 { deletion = [] } }),
            presenting: deletion
        ) { items in
            Button("Cancel", role: .cancel) {}
            Button("Delete \(items.count)", role: .destructive) {
                Task { await model.runtime.deleteToDos(items) }
                finishSelecting()
            }
            .disabled(!enabled)
        } message: { items in
            Text(
                items.prefix(5).map(\.title).joined(separator: "\n")
                    + (items.count > 5 ? "\nAnd \(items.count - 5) more" : ""))
        }
    }

    private func finishSelecting() {
        selection.removeAll()
        selecting = false
    }

    @ViewBuilder private func rows(_ title: String, items: [ToDo]) -> some View {
        if !items.isEmpty {
            Section(title) {
                ForEach(items) { item in
                    HStack(spacing: 14) {
                        let marked = selecting ? selection.contains(item.id) : item.completed
                        Button {
                            if selecting {
                                toggle(item.id)
                            } else {
                                Task {
                                    _ = await model.runtime.saveToDo(
                                        ToDoDraft(item: item), title: item.title,
                                        important: item.important, completed: !item.completed)
                                }
                            }
                        } label: {
                            Image(systemName: marked ? "checkmark.circle.fill" : "circle")
                                .font(.title2).foregroundStyle(marked ? Color.accentColor : .secondary)
                                .frame(minWidth: 30, minHeight: 41)
                        }
                        .accessibilityLabel(
                            selecting
                                ? "Select \(item.title)"
                                : (marked ? "Reopen \(item.title)" : "Complete \(item.title)"))
                        Button {
                            if selecting { toggle(item.id) } else { editor = ToDoDraft(item: item) }
                        } label: {
                            HStack {
                                Text(item.title)
                                    .strikethrough(item.completed)
                                    .foregroundStyle(item.completed ? .secondary : .primary)
                                    .multilineTextAlignment(.leading)
                                Spacer()
                                if item.important { Image(systemName: "star.fill").foregroundStyle(.orange) }
                            }
                            .contentShape(Rectangle())
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(!enabled)
                    .swipeActions(allowsFullSwipe: false) {
                        if enabled && !selecting {
                            Button("Delete", systemImage: "trash", role: .destructive) { deletion = [item] }
                        }
                    }
                }
            }
        }
    }

    private func toggle(_ id: Int64) {
        if !selection.insert(id).inserted { selection.remove(id) }
    }

    struct Editor: View {
        @Environment(GlassesModel.self) private var model
        @Environment(\.dismiss) private var dismiss
        @State private var draft: ToDoDraft
        @State private var title: String
        @State private var important: Bool
        @State private var saving = false
        @State private var failure: String?
        @FocusState private var typing: Bool

        init(draft: ToDoDraft) {
            _draft = State(initialValue: draft)
            _title = State(initialValue: draft.item?.title ?? "")
            _important = State(initialValue: draft.item?.important ?? false)
        }

        var body: some View {
            NavigationStack {
                Form {
                    Section {
                        TextField("Title", text: $title, axis: .vertical).focused($typing)
                            .accessibilityIdentifier("todo-title")
                        Toggle("Important", systemImage: "star", isOn: $important)
                    }
                    .disabled(saving)
                    if saving || model.state.toDos.busy {
                        ProgressView("Checking your glasses…")
                    } else {
                        if let failure { Text(failure).foregroundStyle(.red) }
                        if !model.connected {
                            Text("Reconnect your glasses to save this to-do.")
                        } else if !model.state.toDos.loaded {
                            Button("Reload To-Dos") { Task { await model.runtime.loadToDos() } }
                        }
                    }
                }
                .navigationTitle(draft.item == nil ? "New To-Do" : "Edit To-Do")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", systemImage: "xmark") { dismiss() }
                            .disabled(saving)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save", systemImage: "checkmark") {
                            saving = true
                            failure = nil
                            typing = false
                            Task {
                                let result = await model.runtime.saveToDo(
                                    draft, title: title, important: important, completed: draft.item?.completed ?? false)
                                saving = false
                                switch result {
                                case .confirmed: dismiss()
                                case .unconfirmed(let retry, let reason):
                                    draft = retry
                                    failure = reason
                                }
                            }
                        }
                        .disabled(
                            title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !model.connected
                                || saving || model.state.toDos.busy || model.state.schedule.busy
                                || !model.state.toDos.loaded)
                    }
                }
                .onAppear { typing = true }
                .task(id: model.connected) {
                    if model.connected && !model.state.toDos.loaded && !model.state.toDos.busy {
                        await model.runtime.loadToDos()
                    }
                }
            }
            .presentationDetents([.medium, .large])
            .interactiveDismissDisabled(saving)
        }
    }
}
