import ReiNeoKit
import SwiftUI

struct FirmwareUpdateView: View {
    @Environment(GlassesModel.self) private var model
    @State private var proposed: FirmwareRelease?

    private var update: FirmwareUpdate { model.state.firmwareUpdate }
    private var installedVersion: String {
        update.currentVersion ?? model.state.maintenance.version ?? model.info.firmware ?? "—"
    }
    private var canCheck: Bool { model.connected && !model.state.maintenance.busy && !update.busy }

    var body: some View {
        List {
            Section("Strix OS") {
                LabeledContent("Glasses", value: model.state.connection.name ?? "—")
                LabeledContent("Installed", value: installedVersion)
            }
            Section {
                status
                Button("Check for Updates", systemImage: "arrow.clockwise") {
                    Task { await model.runtime.checkFirmwareUpdate() }
                }
                .disabled(!canCheck || !model.state.account.configured)
                .accessibilityIdentifier("check-firmware")
                Button("Download & Install", systemImage: "arrow.down.circle") { proposed = update.release }
                    .disabled(!canCheck || update.phase != .available || update.release == nil)
                    .accessibilityIdentifier("install-firmware")
            } footer: {
                if update.protectsConnection {
                    Text("Keep ReiNeo open and your glasses near this iPhone. Leave Bluetooth on until the update finishes.")
                } else if !model.connected {
                    Text("Connect your glasses to check for updates.")
                } else if !model.state.account.configured {
                    Text("This build needs the RayNeo cloud configuration to check for updates.")
                } else if update.phase == .available {
                    Text("Charge your glasses to at least 50% and finish any activities before updating.")
                }
            }
            if let notes = update.release?.notes, !notes.isEmpty, update.phase != .installed {
                Section("What’s New") { Text(notes) }
            }
        }
        .navigationTitle("Firmware Update")
        .navigationBarTitleDisplayMode(.inline)
        .alert(
            "Install Strix OS \(proposed?.version ?? "")?",
            isPresented: Binding(get: { proposed != nil }, set: { if !$0 { proposed = nil } }),
            presenting: proposed
        ) { release in
            Button("Cancel", role: .cancel) {}
            Button("Install") { Task { await model.runtime.installFirmware(release) } }
        } message: { _ in
            Text("Your glasses will restart. Keep them near this iPhone and leave ReiNeo open. Don’t turn off your glasses or Bluetooth during the update.")
        }
        .onChange(of: update.release) { proposed = nil }
        .onDisappear { proposed = nil }
    }

    private func loading(_ title: String) -> some View {
        Label {
            Text(title).lineLimit(1).minimumScaleFactor(0.85)
        } icon: {
            ProgressView().controlSize(.small)
        }
    }

    @ViewBuilder private var status: some View {
        switch update.phase {
        case .idle: Label("Not checked yet", systemImage: "clock")
        case .readingModel: loading("Checking glasses model…")
        case .readingVersion: loading("Reading system version…")
        case .checking: loading("Checking for updates…")
        case .current: Label("No update available", systemImage: "checkmark.circle")
        case .available:
            LabeledContent("Update available") {
                if let release = update.release {
                    let size = ByteCountFormatter.string(fromByteCount: Int64(release.size), countStyle: .file)
                    Text("\(release.version) · \(size)")
                }
            }
        case .downloading: loading("Downloading and verifying…")
        case .confirmingVersion: loading("Confirming version…")
        case .checkingBattery: loading("Checking battery…")
        case .checkingStorage: loading("Checking storage…")
        case .checkingIdle: loading("Checking glasses activity…")
        case .starting: loading(model.connected ? "Starting update…" : "Reconnecting to glasses…")
        case .transferring(let percent):
            if !model.connected {
                loading("Reconnecting to glasses…")
            } else if let percent {
                HStack {
                    Text("Transferring")
                    ProgressView(value: Double(percent), total: 100)
                        .accessibilityLabel("Transferring to glasses")
                    Text("\(percent)%").monospacedDigit()
                }
                .lineLimit(1)
            } else {
                loading("Transferring to glasses…")
            }
        case .recovering: loading("Checking update status…")
        case .installing: loading("Waiting for restart…")
        case .verifying: loading("Verifying installed version…")
        case .installed: Label("Update installed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .unconfirmed:
            Label("Couldn’t confirm installation. Check the system version.", systemImage: "questionmark.circle")
        case .failed(let reason):
            Label(reason, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
        }
    }
}
