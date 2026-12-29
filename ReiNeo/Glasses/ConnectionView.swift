import ReiNeoKit
import SwiftUI

struct ConnectionView: View {
    @Environment(GlassesModel.self) private var model
    let repair: () -> Void

    var body: some View {
        List {
            Section("Bluetooth Low Energy") {
                LabeledContent("Connection", value: model.connected ? "Verified" : "Not ready")
                if let allowed = model.state.ancs {
                    LabeledContent("Share Notifications", value: allowed ? "Allowed" : "Not allowed")
                }
                Button("Reconnect", systemImage: "arrow.clockwise") {
                    Task { await model.runtime.reconnect() }
                }
                .disabled(model.state.pendingChange != nil)
                if !model.connected {
                    Button("Find Nearby Glasses", systemImage: "magnifyingglass", action: repair)
                }
            }
            Section {
                switch model.state.accessory {
                case .disconnected: LabeledContent("Connection", value: "Not connected")
                case .unavailable(let reason): Text(reason).foregroundStyle(.secondary)
                case .opening: ProgressView("Opening session…")
                case .connected(let name):
                    LabeledContent("Connection", value: model.state.mfiVerified ? "Verified" : "Session open")
                    LabeledContent("Protocol", value: name).font(.subheadline)
                }
                if !model.state.mfiVerified {
                    Button("Find Accessory", systemImage: "magnifyingglass") {
                        Task { await model.runtime.pairAccessory() }
                    }
                    .disabled(!model.connected)
                }
            } header: {
                Text("MFi Accessory")
            } footer: {
                Text(
                    "ReiNeo uses Bluetooth LE for everyday controls. A compatible MFi session adds a second connection for data transfers."
                )
            }
            if model.connected {
                Section {
                    let details = model.state.maintenance
                    if let version = details.version { LabeledContent("System", value: version) }
                    if let power = details.battery { LabeledContent("Battery", value: "\(power)%") }
                    if let idle = details.idle { LabeledContent("Activity", value: idle ? "Idle" : "Busy") }
                    if details.checking {
                        ProgressView("Checking glasses…")
                    } else {
                        Button("Read System Status", systemImage: "cpu") {
                            Task { await model.runtime.readMaintenanceInfo() }
                        }
                    }
                    if details.timedOut { Text("Some details weren’t reported.").foregroundStyle(.secondary) }
                } header: {
                    Text("Glasses System")
                }
                Section("Device") {
                    if let model = model.info.model { LabeledContent("Model", value: model) }
                    if let fw = model.info.firmware { LabeledContent("Firmware", value: fw) }
                    if let fw = model.info.caseFirmware { LabeledContent("Charging Case", value: fw) }
                    if !model.info.capabilities.isEmpty {
                        NavigationLink("Capabilities") {
                            List(model.info.capabilities.keys.sorted(), id: \.self) { name in
                                LabeledContent(name, value: model.info.capabilities[name] ?? "")
                                    .font(.subheadline)
                            }
                            .navigationTitle("Capabilities")
                        }
                    }
                }
            }
            Section {
                NavigationLink("Connection Activity") { ActivityView() }
            }
        }
        .navigationTitle("Connection")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { RefreshButton() }
    }
}

struct ActivityView: View {
    @Environment(GlassesModel.self) private var model

    var body: some View {
        List(model.state.diagnostics.reversed()) { event in
            VStack(alignment: .leading, spacing: 5) {
                Text(event.message).font(.subheadline)
                Text(event.date, format: .dateTime.hour().minute().second())
                    .monospacedDigit()
                    .font(.caption).foregroundStyle(.secondary)
            }
            .textSelection(.enabled)
        }
        .overlay {
            if model.state.diagnostics.isEmpty {
                ContentUnavailableView("No Recent Activity", systemImage: "clock")
            }
        }
        .navigationTitle("Activity")
    }
}

struct StorageView: View {
    @Environment(GlassesModel.self) private var model
    @State private var deleting = false
    private var mac: MacState { model.state.mac }
    var body: some View {
        List {
            Section("Glasses") {
                if let storage = model.info.storage {
                    ProgressView(value: Double(storage.used), total: Double(storage.total)) {
                        Text("Used")
                    }
                    LabeledContent(
                        "Used", value: ByteCountFormatter.string(fromByteCount: storage.used, countStyle: .file))
                    LabeledContent(
                        "Capacity",
                        value: ByteCountFormatter.string(fromByteCount: storage.total, countStyle: .file))
                } else {
                    LabeledContent("Capacity", value: model.connected ? "Not reported" : "Offline")
                }
            }
            DeviceLogControls()
            Section("This iPhone") {
                LabeledContent(
                    "Communication Logs",
                    value: ByteCountFormatter.string(fromByteCount: mac.stats.bytes, countStyle: .file))
                LabeledContent("Waiting for Mac", value: "\(mac.stats.pending)")
                LabeledContent("Sent to Mac", value: "\(mac.stats.sent)")
                if mac.stats.omitted > 0 { LabeledContent("Excluded Ranges", value: "\(mac.stats.omitted)") }
                if mac.missed > 0 { LabeledContent("Missed Events", value: "\(mac.missed)") }
                NavigationLink {
                    ActivityView()
                } label: {
                    LabeledContent("Recent Activity", value: "\(model.state.diagnostics.count)")
                }
            }
            Section {
                Button("Delete Sent Logs", role: .destructive) { deleting = true }
                    .disabled(mac.stats.sent == 0)
            } footer: {
                Text(
                    "Only logs acknowledged by your Mac are removed. This keeps pending records, the Mac archive and the glasses unchanged."
                )
            }
            if let issue = mac.error { Text(issue).foregroundStyle(.red) }
        }
        .navigationTitle("Storage & Logs")
        .confirmationDialog(
            "Delete \(mac.stats.sent) sent records from this iPhone?", isPresented: $deleting,
            titleVisibility: .visible
        ) {
            Button("Delete Sent Logs", role: .destructive) { Task { await model.runtime.clearSentLogs() } }
        }
        .toolbar { RefreshButton() }
    }
}
