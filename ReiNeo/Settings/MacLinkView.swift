import ReiNeoKit
import SwiftUI
import UniformTypeIdentifiers

extension MacState.Status {
    var label: String {
        switch self {
        case .off: "Off"
        case .relaying: "Relaying"
        case .unavailable: "Unavailable"
        }
    }
}

private struct PairingFileTransfer: Transferable {
    let export: @Sendable () async throws -> Data

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { item in
            try await item.export()
        }
        .suggestedFileName("mac-link.json")
    }
}

struct MacLinkView: View {
    @Environment(GlassesModel.self) private var model
    @Environment(\.scenePhase) private var scene
    private var mac: MacState { model.state.mac }
    @State private var confirmation: Action?
    @State private var errorText: String?

    private enum Action { case control, logs, reset }

    var body: some View {
        Form {
            if mac.resetting {
                ProgressView("Resetting Mac Link…")
            } else if let keyError = mac.keyError {
                Section {
                    Text(keyError).foregroundStyle(.red)
                    Button("Retry") { Task { await model.runtime.refreshMacLink() } }
                    Button("Reset Mac Link", role: .destructive) { confirmation = .reset }
                }
            } else if mac.paired {
                Section {
                    LabeledContent("Mac Link", value: mac.status.label)
                    LabeledContent(
                        "Tailscale",
                        value: mac.address.map { "\($0):\(String(mac.port))" } ?? "Not Connected")
                    if mac.address != nil {
                        ShareLink(
                            item: PairingFileTransfer { try await model.runtime.pairingFileData() },
                            preview: SharePreview("mac-link.json", image: Image(systemName: "doc.text"))
                        ) {
                            Label("Share Pairing File", systemImage: "square.and.arrow.up")
                        }
                        .accessibilityIdentifier("share-mac-pairing")
                    }
                    if mac.status == .unavailable || mac.address == nil {
                        Button("Refresh") { Task { await model.runtime.refreshMacLink() } }
                    }
                } footer: {
                    if mac.address == nil {
                        Text("Connect Tailscale on this iPhone to share mac-link.json and accept Mac requests.")
                    } else {
                        Text("Paired Macs on your Tailscale network connect directly to this iPhone.")
                    }
                }
                Section {
                    Toggle(
                        "Allow Mac Control",
                        isOn: Binding(
                            get: { mac.control },
                            set: { value in
                                if value {
                                    confirmation = .control
                                } else {
                                    permissions(.control, false)
                                }
                            })
                    )
                    .accessibilityIdentifier("mac-control")
                } footer: {
                    Text(
                        "Lets a paired Mac send raw bytes to your glasses over Bluetooth LE or MFi."
                    )
                }
                Section {
                    Toggle(
                        "Share Logs",
                        isOn: Binding(
                            get: { mac.logs },
                            set: { value in
                                if value {
                                    confirmation = .logs
                                } else {
                                    permissions(.logs, false)
                                }
                            })
                    )
                    .accessibilityIdentifier("log-forwarding")
                } footer: {
                    Text(
                        "Records communication logs on this iPhone and lets a paired Mac fetch them. Logs can include credentials, audio, conversations, device data and your position during walks."
                    )
                }
                Section {
                    Button("Reset Mac Link", role: .destructive) { confirmation = .reset }
                }
            } else {
                Section {
                    VStack(spacing: 16) {
                        Image(systemName: "laptopcomputer.and.iphone").font(.largeTitle).foregroundStyle(.blue)
                        Text("Mac Link").font(.headline)
                        Text(
                            "Create a private pairing key on this iPhone, then share mac-link.json to your Mac over Tailscale."
                        )
                        .multilineTextAlignment(.center).foregroundStyle(.secondary)
                        Button("Create Pairing Key", systemImage: "key.fill") {
                            Task {
                                do {
                                    try await model.runtime.createMacPairing()
                                    errorText = nil
                                } catch {
                                    errorText = error.localizedDescription
                                }
                            }
                        }
                        .buttonStyle(.glassProminent)
                        .accessibilityIdentifier("create-mac-pairing")
                    }
                    .padding(.vertical, 18).frame(maxWidth: .infinity)
                } footer: {
                    Text("Creating a key leaves control and log sharing off. You can turn each on separately.")
                }
            }
            if let issue = errorText ?? mac.serverError {
                Section { Text(issue).font(.callout).foregroundStyle(.red) }
            }
            if let logIssue = mac.logError {
                Section { Text(logIssue).font(.callout).foregroundStyle(.red) }
            }
        }
        .navigationTitle("Mac Link")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: scene == .background, initial: true) { _, background in
            Task { await model.runtime.showMacLink(!background) }
        }
        .onDisappear { Task { await model.runtime.showMacLink(false) } }
        .alert(
            dialogTitle,
            isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
            presenting: confirmation
        ) { action in
            Button("Cancel", role: .cancel) {}
            switch action {
            case .control:
                Button("Allow Mac Control") { permissions(.control, true) }
            case .logs:
                Button("Share Logs") { permissions(.logs, true) }
            case .reset:
                Button("Reset Mac Link", role: .destructive) {
                    Task {
                        do {
                            try await model.runtime.resetMacLink()
                            errorText = nil
                        } catch {
                            errorText = error.localizedDescription
                        }
                    }
                }
            }
        } message: { _ in
            Text(dialogMessage)
        }
    }

    private var dialogTitle: String {
        switch confirmation {
        case .control: "Allow Mac Control?"
        case .logs: "Record and Share Logs?"
        case .reset: "Reset Mac Link?"
        case nil: ""
        }
    }

    private var dialogMessage: String {
        switch confirmation {
        case .control:
            "Any Mac with your pairing key on Tailscale can send raw bytes to your glasses over Bluetooth LE or MFi."
        case .logs:
            "This iPhone records communication logs and lets paired Macs fetch them. Logs can include credentials, audio, conversations and walking locations."
        case .reset:
            "This removes the pairing key and deletes all saved communication logs on this iPhone."
        case nil: ""
        }
    }

    private func permissions(_ permission: MacPermission, _ enabled: Bool) {
        Task {
            do {
                try await model.runtime.allowMac(permission, enabled)
                errorText = nil
            } catch { errorText = error.localizedDescription }
        }
    }
}
