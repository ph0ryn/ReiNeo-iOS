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
        .alert(
            "Delete all saved communication logs (\(size(mac.stats.bytes))) from this iPhone?",
            isPresented: $deleting
        ) {
            Button("Cancel", role: .cancel) {}
            Button("Delete All Logs", role: .destructive) { Task { await model.runtime.clearAllLogs() } }
        }
        .toolbar {
            Button("Refresh", systemImage: "arrow.clockwise") { Task { await refresh() } }
        }
        .task(id: mac.stats.count == 0) { await measure() }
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
                    usage(area, in: local)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("size-" + area.rawValue.lowercased())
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
            if let issue = mac.logError {
                Text(issue).foregroundStyle(.red)
            }
            LabeledContent("Saved Logs", value: count(mac.stats.count, bytes: mac.stats.bytes))
            if mac.stats.omitted > 0 { LabeledContent("Excluded Ranges", value: mac.stats.omitted.formatted()) }
            if mac.stats.evictedThrough > 0 {
                LabeledContent("Evicted Oldest", value: "Through #\(mac.stats.evictedThrough.formatted())")
            }
            let dropped = mac.missed + mac.stats.dropped
            if dropped > 0 { LabeledContent("Missed Events", value: dropped.formatted()) }
            LabeledContent("Recent Activity", value: model.state.diagnostics.count.formatted())
            Button("Delete All Logs", role: .destructive) { deleting = true }
                .disabled(mac.stats.count == 0 && mac.logError == nil)
        } header: {
            Text("Communication Logs")
        } footer: {
            Text(
                "Logs are kept up to 64 MB on this iPhone, removing the oldest records first. Deleting logs clears all saved records and resets Mac cursors."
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
