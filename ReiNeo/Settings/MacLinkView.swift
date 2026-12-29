import ReiNeoKit
import SwiftUI
import UniformTypeIdentifiers

extension MacState.Status {
    var label: String {
        switch self {
        case .off: "Off"
        case .connecting: "Connecting"
        case .online: "Connected"
        case .waiting: "Reconnecting"
        }
    }
}

struct MacLinkView: View {
    @Environment(GlassesModel.self) private var model
    private var mac: MacState { model.state.mac }
    @State private var importing = false
    @State private var editing = false
    @State private var address = ""
    @State private var port = ""
    @State private var confirmation: Permission?
    @State private var errorText: String?

    private enum Permission { case control, logs, forget }

    var body: some View {
        Form {
            if let address = mac.address, let port = mac.port {
                Section {
                    LabeledContent("Mac Link", value: mac.status.label)
                    LabeledContent("Glasses", value: model.connected ? "Connected" : "Offline")
                    Button {
                        edit(address, port)
                    } label: {
                        LabeledContent("Tailscale", value: "\(address):\(String(port))")
                    }
                    if mac.enabled && mac.status != .online {
                        Button("Reconnect to Mac") { Task { await model.runtime.retryMac() } }
                    }
                } footer: {
                    Text(
                        "Your glasses keep working without a Mac. Tailscale needs to be connected on both devices.")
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
                                    permissions(control: false, logs: mac.logs)
                                }
                            })
                    )
                    .accessibilityIdentifier("mac-control")
                } footer: {
                    Text(
                        "Lets this Mac send commands to your glasses over Bluetooth LE or MFi. Commands expire when the connection closes."
                    )
                }
                Section {
                    Toggle(
                        "Forward Logs",
                        isOn: Binding(
                            get: { mac.logs },
                            set: { value in
                                if value {
                                    confirmation = .logs
                                } else {
                                    permissions(control: mac.control, logs: false)
                                }
                            })
                    )
                    .accessibilityIdentifier("log-forwarding")
                    NavigationLink("Storage & Logs") { StorageView() }
                } footer: {
                    Text(
                        "Includes audio, conversations, device data and your position during walks. Credentials and unrecognized private data are omitted. Unsent records stay on this iPhone."
                    )
                }
                Section {
                    Button("Forget Mac", role: .destructive) { confirmation = .forget }
                }
            } else {
                Section {
                    VStack(spacing: 16) {
                        Image(systemName: "laptopcomputer.and.iphone").font(.largeTitle).foregroundStyle(.blue)
                        Text("Pair a Mac").font(.headline)
                        Text(
                            "Use a Mac on your Tailscale network for development. To start, import its private mac-link.json file."
                        )
                        .multilineTextAlignment(.center).foregroundStyle(.secondary)
                        Button("Import Mac Configuration", systemImage: "doc.badge.plus") { importing = true }
                            .buttonStyle(.glassProminent)
                            .accessibilityIdentifier("import-mac")
                    }
                    .padding(.vertical, 18).frame(maxWidth: .infinity)
                } footer: {
                    Text("Pairing leaves remote control and log forwarding off. You can turn each on separately.")
                }
            }
            if let issue = errorText ?? mac.error {
                Section { Text(issue).font(.callout).foregroundStyle(.red) }
            }
        }
        .navigationTitle("Mac Link")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            Task {
                do {
                    let url = try result.get()
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    try await model.runtime.configureMac(Data(contentsOf: url))
                    errorText = nil
                } catch { errorText = "Couldn’t load Mac Link. Check the pairing file and try again." }
            }
        }
        .confirmationDialog(
            dialogTitle, isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
            titleVisibility: .visible, presenting: confirmation
        ) { action in
            switch action {
            case .control:
                Button("Allow Mac Control") { permissions(control: true, logs: mac.logs) }
            case .logs:
                Button("Forward Logs") { permissions(control: mac.control, logs: true) }
            case .forget:
                Button("Forget Mac", role: .destructive) {
                    Task {
                        do { try await model.runtime.forgetMac() } catch { errorText = error.localizedDescription }
                    }
                }
            }
        } message: { _ in
            Text(dialogMessage)
        }
        .sheet(isPresented: $editing) {
            NavigationStack {
                Form {
                    Section {
                        TextField("Tailscale IPv4", text: $address).keyboardType(.decimalPad)
                        TextField("Port", text: $port).keyboardType(.numberPad)
                    } footer: {
                        Text(
                            "Changing the destination turns off both permissions. The Mac still needs the same pairing key."
                        )
                    }
                    if let errorText { Text(errorText).foregroundStyle(.red) }
                }
                .navigationTitle("Mac Address")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", systemImage: "xmark") { editing = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save", systemImage: "checkmark") {
                            guard let number = UInt16(port) else {
                                errorText = "Enter a valid port."
                                return
                            }
                            Task {
                                do {
                                    try await model.runtime.updateMac(address: address, port: number)
                                    errorText = nil
                                    editing = false
                                } catch { errorText = error.localizedDescription }
                            }
                        }
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
    }

    private var dialogTitle: String {
        switch confirmation {
        case .control: "Allow control from \(mac.address ?? "this Mac")?"
        case .logs: "Send logs to \(mac.address ?? "this Mac")?"
        case .forget: "Forget This Mac?"
        case nil: ""
        }
    }

    private var dialogMessage: String {
        switch confirmation {
        case .control:
            "This Mac can send raw commands, change settings and read replies. Only allow a Mac you trust."
        case .logs:
            "Audio, conversations, walking locations, diagnostics and pending logs will be saved and sent to this Mac, including after reconnecting."
        case .forget: "The pairing key will be removed from this iPhone. Previously saved logs will remain."
        case nil: ""
        }
    }

    private func edit(_ host: String, _ number: UInt16) {
        address = host
        port = String(number)
        errorText = nil
        editing = true
    }

    private func permissions(control: Bool, logs: Bool) {
        Task {
            do {
                try await model.runtime.allowMac(control: control, logs: logs)
                errorText = nil
            } catch { errorText = error.localizedDescription }
        }
    }
}
