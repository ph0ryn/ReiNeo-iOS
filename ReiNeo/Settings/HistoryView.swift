import ReiNeoKit
import SwiftUI

struct ConversationHistory: DynamicProperty {
    @Environment(GlassesModel.self) private var model
    @State private(set) var sessions: [Conversation]?
    @State private(set) var error: String?
    private let kind: Conversation.Kind?

    init(kind: Conversation.Kind? = nil) {
        self.kind = kind
    }

    func load() async {
        do {
            let next = try await model.runtime.conversations()
            if Task.isCancelled { return }
            sessions = if let kind { next.filter { $0.kind == kind } } else { next }
            error = nil
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}

struct HistoryView: View {
    @Environment(GlassesModel.self) private var model
    @State private var search = ""
    private var history = ConversationHistory()

    private func results(in sessions: [Conversation]) -> [Conversation] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return sessions }
        return sessions.filter { conversation in
            conversation.entries.contains {
                $0.input.localizedStandardContains(query) || $0.output.localizedStandardContains(query)
            }
        }
    }

    var body: some View {
        Group {
            if let error = history.error {
                ContentUnavailableView {
                    Label("History Unavailable", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { Task { await history.load() } }.buttonStyle(.glass)
                }
            } else if let sessions = history.sessions {
                if sessions.isEmpty {
                    ContentUnavailableView(
                        "No Conversations", systemImage: "text.bubble",
                        description: Text(
                            "Completed captions, translations and AI answers will appear here on this iPhone."))
                } else {
                    let visible = results(in: sessions)
                    List(visible) { session in
                        NavigationLink {
                            ConversationView(session: session)
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                Label(session.title, systemImage: session.icon)
                                    .font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                                Text(session.entries.first?.input ?? "").font(.headline).lineLimit(2)
                                Text(session.startedAt, format: .dateTime.month().day().hour().minute())
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                    .overlay { if visible.isEmpty { ContentUnavailableView.search(text: search) } }
                    .searchable(text: $search, prompt: "Search conversations")
                    .refreshable { await history.load() }
                }
            } else {
                ProgressView("Opening history…")
            }
        }
        .navigationTitle("History")
        .task(id: model.state.historyRevision) { await history.load() }
    }
}

extension Conversation {
    fileprivate var title: String {
        if kind == .lifeLog { return "Life Log" }
        if kind == .captions { return source.map { "Captions · \(languageName($0))" } ?? "Live Captions" }
        if let source, let target { return "\(languageName(source)) → \(languageName(target))" }
        return "AI Assistant"
    }
    fileprivate var icon: String {
        switch kind {
        case .assistant: "sparkles"
        case .translation: "translate"
        case .captions: "captions.bubble.fill"
        case .lifeLog: "clock.arrow.circlepath"
        }
    }
    fileprivate var transcript: String {
        entries.map { $0.output.isEmpty ? $0.input : "\($0.input)\n\($0.output)" }.joined(separator: "\n\n")
    }
}

struct ConversationView: View {
    @Environment(GlassesModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let session: Conversation
    @State private var confirming = false
    @State private var error: String?

    var body: some View {
        List {
            Section {
                ForEach(session.entries) { entry in
                    VStack(alignment: .leading, spacing: 10) {
                        Text(entry.date, format: .dateTime.hour().minute().second()).monospacedDigit()
                            .font(.caption).foregroundStyle(.secondary)
                        if entry.output.isEmpty {
                            Text(entry.input)
                        } else {
                            Text(entry.input).foregroundStyle(.secondary)
                            Text(entry.output).fontWeight(.medium)
                        }
                    }.padding(.vertical, 8)
                }
            } header: {
                Text(session.startedAt, format: .dateTime.year().month(.wide).day())
            }
            if let error { Text(error).foregroundStyle(.red) }
        }
        .textSelection(.enabled)
        .navigationTitle(session.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                ShareLink(item: session.transcript)
                Menu {
                    Button("Delete Conversation", systemImage: "trash", role: .destructive) { confirming = true }
                } label: {
                    Label("More", systemImage: "ellipsis")
                }
            }
        }
        .alert("Delete this conversation from your iPhone?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Delete Conversation", role: .destructive) {
                Task {
                    do {
                        try await model.runtime.deleteConversation(session.id)
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }
            }
        }
    }
}
