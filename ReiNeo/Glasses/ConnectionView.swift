import ReiNeoKit
import SwiftUI

struct ConnectionView: View {
    @Environment(GlassesModel.self) private var model
    let repair: () -> Void

    @ViewBuilder private var systemSetup: some View {
        switch model.state.systemSetup {
        case .managed:
            Section {
                Label("Added to iOS Accessories", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } footer: {
                Text("Keep Bluetooth on. After restarting iPhone, unlock it once to allow background reconnection.")
            }
        case .scheduled:
            Section {
                Label("Ready for iOS Setup", systemImage: "clock.arrow.circlepath")
                Button("Cancel Setup Request", role: .cancel) {
                    Task { await model.runtime.scheduleAccessoryMigration(false) }
                }
            } footer: {
                Text(
                    "After finishing any activities, close ReiNeo in the App Switcher and reopen it. iOS will offer to add your existing glasses before Bluetooth reconnects."
                )
            }
        case .available where model.setup.canBrowseAuthorized:
            Section {
                Button("Use iOS Accessory Setup", systemImage: "iphone.radiowaves.left.and.right") {
                    Task { await model.runtime.scheduleAccessoryMigration(true) }
                }
            } footer: {
                Text(
                    "Add this pair to iOS Accessories on the next launch to support background reconnection. This keeps your glasses registered and limits Bluetooth access to accessories you approve."
                )
            }
        case .presenting:
            ProgressView("Waiting for iOS setup…")
        case .authorizationRequired:
            Text("iOS removed access. Choose the same glasses in Find Nearby Glasses to allow access again.")
                .foregroundStyle(.secondary)
        default: EmptyView()
        }
    }

    var body: some View {
        List {
            Section("Bluetooth Low Energy") {
                LabeledContent("Connection", value: model.connected ? "Verified" : "Not ready")
                if let allowed = model.state.ancs {
                    LabeledContent("Share Notifications", value: allowed ? "Allowed" : "Not allowed")
                }
                if !model.needsSelection {
                    Button("Reconnect", systemImage: "arrow.clockwise") {
                        Task { await model.runtime.reconnect() }
                    }
                    .disabled(model.state.pendingChange != nil)
                }
                if !model.connected {
                    Button("Find Nearby Glasses", systemImage: "magnifyingglass", action: repair)
                }
            }
            systemSetup
            Section {
                switch model.state.accessory {
                case .disconnected: LabeledContent("Connection", value: "Not connected")
                case .authenticating: ProgressView("Waiting for iOS authentication…")
                case .unavailable(let reason): Text(reason).foregroundStyle(.secondary)
                case .opening: ProgressView("Opening session…")
                case .connected(let name):
                    LabeledContent("Connection", value: model.state.mfiVerified ? "Verified" : "Session open")
                    LabeledContent("Protocol", value: name).font(.subheadline)
                }
                if model.state.accessory.canPair {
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
                GlassesNetworkControls()
                Section {
                    let report = model.state.delivery
                    LabeledContent("Acknowledged", value: report.confirmed.formatted())
                    LabeledContent("Pending", value: report.pending.formatted())
                    LabeledContent("Unconfirmed", value: report.unconfirmed.formatted())
                    if let ms = report.lastMilliseconds {
                        LabeledContent("Last Round Trip", value: "\(ms) ms")
                    }
                } header: {
                    Text("Message Delivery")
                } footer: {
                    Text(
                        "Acknowledgments confirm receipt. Changes are checked separately against the glasses’ reported settings."
                    )
                }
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
                    if model.info.chargingCase.reported {
                        NavigationLink {
                            ChargingCaseView()
                        } label: {
                            LabeledContent("Charging Case", value: model.info.caseFirmware ?? "")
                        }
                        .accessibilityIdentifier("charging-case")
                    }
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

private struct GlassesNetworkControls: View {
    @Environment(GlassesModel.self) private var model
    @State private var proposed: String?
    private var network: GlassesNetwork { model.state.network }

    var body: some View {
        if network.allowed != nil || network.requested != nil {
            Section {
                if let allowed = network.allowed {
                    LabeledContent("Allowed", value: allowed)
                    LabeledContent("Active Requests", value: network.active.formatted())
                    Button("Stop Sharing", role: .destructive) { Task { await model.runtime.revokeSite() } }
                }
                if let site = network.requested {
                    LabeledContent("Blocked", value: site)
                    Button("Review Access") { proposed = site }
                }
            } header: {
                Text("Glasses Internet Access")
            } footer: {
                Text(
                    "You can allow new requests to one RayNeo site until the glasses disconnect. Blocked requests won’t be repeated."
                )
            }
            .confirmationDialog(
                "Allow \(proposed ?? "")?",
                isPresented: Binding(
                    get: { proposed != nil }, set: { if !$0 { proposed = nil } }), titleVisibility: .visible,
                presenting: proposed
            ) { site in
                Button("Allow Until Disconnect") { Task { await model.runtime.allowSite(site) } }
            } message: { _ in
                Text(
                    "Your glasses will be able to send and receive data through this iPhone. This replaces any previously allowed site."
                )
            }
        }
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
