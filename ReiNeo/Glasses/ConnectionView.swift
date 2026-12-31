import ReiNeoKit
import SwiftUI

struct ConnectionView: View {
    @Environment(GlassesModel.self) private var model

    private var connectionStatus: String {
        switch model.state.connection {
        case .connected: "Verified"
        case .connecting: "Connecting…"
        case .authenticating: "Verifying…"
        case .waiting: "Waiting for glasses"
        case .unlinking: "Unlinking…"
        case .disconnected: "Disconnected"
        case .unpaired: model.state.incompletePairing != nil ? "Pairing incomplete" : "Not paired"
        }
    }

    @ViewBuilder private var systemSetup: some View {
        switch model.state.systemSetup {
        case .managed:
            Section {
                Label("Added to iOS Accessories", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                if let reported = model.state.hasClassicIdentifier {
                    LabeledContent("Bluetooth Classic ID", value: reported ? "Available" : "Not reported")
                }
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
            Text("Choose the same glasses in Find Nearby Glasses to confirm iOS access.")
                .foregroundStyle(.secondary)
        case .verificationRequired(let peer):
            Text("iOS already allows access to \(peer.name). Finish setup to verify your registration.")
                .foregroundStyle(.secondary)
        default: EmptyView()
        }
    }

    var body: some View {
        List {
            Section("Bluetooth Low Energy") {
                LabeledContent("Connection", value: connectionStatus)
                if let allowed = model.state.ancs {
                    LabeledContent("Share Notifications", value: allowed ? "Allowed" : "Not allowed")
                }
                if model.state.unlinkTarget != nil && !model.state.systemSetup.requiresSelection && !model.needsSelection {
                    Button("Reconnect", systemImage: "arrow.clockwise") {
                        Task { await model.runtime.reconnect() }
                    }
                }
                switch model.state.connection {
                case .unpaired, .disconnected, .waiting:
                    SelectGlassesButton()
                        .disabled(model.setup.showing || model.state.systemSetup.waitingForPicker)
                default: EmptyView()
                }
            }
            systemSetup
            Section {
                switch model.state.accessory {
                case .disconnected: LabeledContent("Connection", value: "Not connected")
                case .notFound: LabeledContent("Connection", value: "Not available")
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
                    .disabled(!model.state.canFindAccessory)
                    PairingHelpButton()
                }
            } header: {
                Text("MFi Accessory")
            } footer: {
                if !model.connected, model.state.canFindAccessory {
                    Text("You can look for your registered glasses while Bluetooth LE reconnects. Data transfer waits for verification.")
                } else if model.state.accessory == .notFound {
                    Text(
                        "iOS hasn’t made an MFi accessory available for these glasses. Bluetooth LE remains connected. Use Find Accessory when the glasses are ready to pair."
                    )
                } else {
                    Text(
                        "ReiNeo uses Bluetooth LE for everyday controls. A compatible MFi session adds a second connection for data transfers."
                    )
                }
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
                    if case .reported = details.hardware {
                        NavigationLink("Hardware Details") { HardwareView() }
                            .accessibilityIdentifier("hardware-details")
                    }
                    if details.checking || details.hardware == .querying {
                        ProgressView("Checking glasses…")
                    } else {
                        Button("Read System Status", systemImage: "cpu") {
                            Task { await model.runtime.readMaintenanceInfo() }
                        }
                        .accessibilityIdentifier("system-status")
                    }
                    if details.timedOut { Text("Some details weren’t reported.").foregroundStyle(.secondary) }
                    if details.hardware == .unreported {
                        Text("No hardware details reported.").foregroundStyle(.secondary)
                    }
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
            UnlinkGlassesSection()
        }
        .navigationTitle("Connection")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { RefreshButton() }
        .disabled(model.state.unlinking)
    }
}

private struct UnlinkGlassesSection: View {
    @Environment(GlassesModel.self) private var model
    @State private var proposed: UnlinkTarget?
    @State private var removed: String?

    private let bluetoothHelp =
        "If your glasses still appear in Settings → Bluetooth, tap ⓘ next to their name, then tap Forget This Device."

    var body: some View {
        if model.state.unlinking {
            Section { ProgressView("Unlinking glasses…") }
        } else if let target = model.state.unlinkTarget {
            Section {
                Button("Unlink Glasses", role: .destructive) { proposed = target }
                    .disabled(model.setup.showing)
                    .accessibilityIdentifier("unlink-glasses")
            }
            .alert(
                "Unlink \(proposed?.peer.name ?? target.peer.name)?",
                isPresented: Binding(get: { proposed != nil }, set: { if !$0 { proposed = nil } }),
                presenting: proposed
            ) { pair in
                Button("Cancel", role: .cancel) {}
                Button("Unlink", role: .destructive) {
                    Task {
                        await model.runtime.unlink(pair, removeAccessory: model.setup.removeAccessory)
                        if await model.runtime.state.connection == .unpaired { removed = pair.peer.name }
                    }
                }
            } message: { pair in
                let effect = pair.connected
                    ? "This ends current activities and stops automatic reconnection. You’ll need to pair again."
                    : "Your glasses aren’t connected. Reconnect first to unlink them too. If you continue now, only this iPhone will forget them."
                Text("\(effect)\n\n\(bluetoothHelp)")
            }
        } else if model.state.connection == .unpaired, let incomplete = model.state.incompletePairing {
            Section { DiscardPairingButton(peer: incomplete) }
        } else if let removed, model.state.connection == .unpaired {
            Section {
                Label("Removed \(removed) from ReiNeo", systemImage: "checkmark.circle")
            } footer: {
                Text(bluetoothHelp)
            }
        }
    }
}

struct DiscardPairingButton: View {
    @Environment(GlassesModel.self) private var model
    @State private var confirming = false
    let peer: Peer
    var startOver = false

    var body: some View {
        Button(startOver ? "Start Over" : "Discard Incomplete Pairing", role: startOver ? nil : .destructive) {
            confirming = true
        }
        .disabled(model.setup.showing)
        .alert(startOver ? "Start Over?" : "Discard Incomplete Pairing?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Discard", role: .destructive) {
                Task { await model.runtime.discardIncompletePairing(removeAccessory: model.setup.removeAccessory) }
            }
        } message: {
            Text("This removes the unfinished setup for \(peer.name) from this iPhone. If your glasses appear in Settings → Bluetooth, tap ⓘ next to their name, then tap Forget This Device.")
        }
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
            .alert(
                "Allow \(proposed ?? "")?",
                isPresented: Binding(get: { proposed != nil }, set: { if !$0 { proposed = nil } }),
                presenting: proposed
            ) { site in
                Button("Cancel", role: .cancel) {}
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
