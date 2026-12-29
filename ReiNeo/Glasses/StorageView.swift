import ReiNeoKit
import SwiftUI

struct StorageView: View {
    @Environment(GlassesModel.self) private var model
    @State private var deleting = false
    @State private var local: LocalStorage?
    @State private var unavailable = false
    private var mac: MacState { model.state.mac }

    var body: some View {
        List {
            Section("Glasses") {
                if let storage = model.info.storage {
                    ProgressView(value: Double(storage.used), total: Double(storage.total)) {
                        Text("Used")
                    } currentValueLabel: {
                        Text(size(storage.used))
                    }
                    LabeledContent("Available", value: size(storage.total - storage.used))
                    LabeledContent("Capacity", value: size(storage.total))
                } else {
                    LabeledContent("Capacity", value: model.connected ? "Not reported" : "Offline")
                }
            }
            phone
            DeviceLogControls()
            logs
        }
        .navigationTitle("Storage & Logs")
        .confirmationDialog(
            "Delete \(mac.stats.sent.formatted()) sent records (\(size(mac.stats.sentBytes))) from this iPhone?",
            isPresented: $deleting, titleVisibility: .visible
        ) {
            Button("Delete Sent Logs", role: .destructive) { Task { await model.runtime.clearSentLogs() } }
        }
        .toolbar {
            Button("Refresh", systemImage: "arrow.clockwise") { Task { await refresh() } }
        }
        .task(id: mac.stats.sent == 0) { await measure() }
        .refreshable { await refresh() }
    }

    private var phone: some View {
        Section {
            if let local {
                VStack(alignment: .leading, spacing: 12) {
                    LabeledContent("Stored Data", value: size(local.total)).font(.headline)
                    if let total = local.total, total > 0 {
                        GeometryReader { bounds in
                            HStack(spacing: 0) {
                                ForEach(LocalStorage.Category.allCases, id: \.self) { area in
                                    if let amount = local[area], amount > 0 {
                                        area.color.frame(width: bounds.size.width * Double(amount) / Double(total))
                                    }
                                }
                            }
                            .clipShape(.capsule)
                        }
                        .frame(height: 12)
                        .accessibilityHidden(true)
                    }
                }
                .padding(.vertical, 6)
                ForEach(LocalStorage.Category.allCases, id: \.self) { area in
                    if area == .logs {
                        usage(area, in: local)
                    } else {
                        NavigationLink {
                            switch area {
                            case .recordings: RecordingsView()
                            case .history: HistoryView()
                            case .scripts: ScriptsView()
                            case .walks: WalksView()
                            case .logs: EmptyView()
                            }
                        } label: {
                            usage(area, in: local)
                        }
                        .accessibilityIdentifier("size-" + area.rawValue.lowercased())
                    }
                }
            } else if unavailable {
                Text("Couldn’t read local storage. Refresh to try again.").foregroundStyle(.secondary)
            } else {
                ProgressView("Checking local storage…")
            }
        } header: {
            Text("This iPhone")
        } footer: {
            Text(
                "File sizes include saved data, recordings in progress and database files. Refresh for the latest sizes."
            )
        }
    }

    private func usage(_ area: LocalStorage.Category, in data: LocalStorage) -> some View {
        LabeledContent {
            Text(size(data[area])).monospacedDigit()
        } label: {
            Label {
                Text(area.title)
            } icon: {
                Circle().fill(area.color).frame(width: 11, height: 11)
            }
        }
    }

    @ViewBuilder private var logs: some View {
        Section {
            if let issue = mac.error {
                Text(issue).foregroundStyle(.red)
            } else {
                LabeledContent("Waiting for Mac", value: count(mac.stats.pending, bytes: mac.stats.pendingBytes))
                LabeledContent("Sent to Mac", value: count(mac.stats.sent, bytes: mac.stats.sentBytes))
                if mac.stats.omitted > 0 { LabeledContent("Excluded Ranges", value: mac.stats.omitted.formatted()) }
            }
            if mac.missed > 0 { LabeledContent("Missed Events", value: mac.missed.formatted()) }
            NavigationLink {
                ActivityView()
            } label: {
                LabeledContent("Recent Activity", value: model.state.diagnostics.count.formatted())
            }
            Button("Delete Sent Logs", role: .destructive) { deleting = true }
                .disabled(mac.stats.sent == 0 || mac.error != nil)
        } header: {
            Text("Communication Logs")
        } footer: {
            Text(
                "These sizes count log records only. Deleting sent logs keeps pending records, the Mac archive and your glasses unchanged."
            )
        }
    }

    private func size(_ value: Int64?) -> String {
        guard let value else { return "Unknown" }
        return value == 0 ? "0 KB" : ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    private func count(_ value: Int, bytes: Int64) -> String {
        "\(value.formatted()) · \(size(bytes))"
    }

    private func measure() async {
        do {
            let snapshot = try await LocalStorage.measure()
            try Task.checkCancellation()
            local = snapshot
            unavailable = false
        } catch is CancellationError {
            return
        } catch {
            local = nil
            unavailable = true
        }
    }

    private func refresh() async {
        if model.canEdit { await model.runtime.refresh() }
        await measure()
    }
}

extension LocalStorage.Category {
    fileprivate var title: String {
        switch self {
        case .recordings: "Recordings"
        case .history: "History"
        case .scripts: "Scripts"
        case .walks: "Walking Routes"
        case .logs: "Log Database"
        }
    }

    fileprivate var color: Color {
        switch self {
        case .recordings: .red
        case .history: .indigo
        case .scripts: .orange
        case .walks: .green
        case .logs: .teal
        }
    }
}
