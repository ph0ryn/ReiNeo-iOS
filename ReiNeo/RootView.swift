import ReiNeoKit
import SwiftUI

struct RootView: View {
    let runtime: GlassesRuntime
    @State private var state = GlassesState()

    var body: some View {
        TabView {
            Tab("Glasses", systemImage: "eyeglasses") {
                NavigationStack {
                    List {
                        switch state.connection {
                        case .unpaired: Button("Find Nearby Glasses") { Task { await runtime.findGlasses() } }
                        case .scanning:
                            ProgressView("Searching…")
                            ForEach(state.nearby) { peer in
                                Button(peer.name) { Task { await runtime.pair(peer) } }
                            }
                        case .connecting(let name): LabeledContent(name, value: "Connecting")
                        case .authenticating(let name): LabeledContent(name, value: "Verifying")
                        case .connected(let name):
                            LabeledContent(name, value: "Connected")
                            Button("Refresh") { Task { await runtime.refresh() } }
                            Button("Connect MFi Accessory") { Task { await runtime.pairAccessory() } }
                        case .disconnected(let name):
                            LabeledContent(name, value: "Disconnected")
                            Button("Reconnect") { Task { await runtime.reconnect() } }
                        }
                        if let issue = state.issue { Text(issue).foregroundStyle(.red) }
                        Section("Activity") {
                            ForEach(state.diagnostics.reversed()) { event in
                                Text(event.message).font(.footnote)
                            }
                        }
                    }
                    .navigationTitle("Glasses")
                }
            }
            Tab("Launcher", systemImage: "square.grid.2x2") {
                NavigationStack {
                    ContentUnavailableView("Connect Your Glasses", systemImage: "square.grid.2x2")
                        .navigationTitle("Launcher")
                }
            }
            Tab("Settings", systemImage: "gearshape") {
                NavigationStack {
                    Form { LabeledContent("App", value: "ReiNeo") }
                        .navigationTitle("Settings")
                }
            }
        }
        .task {
            for await update in await runtime.updates() {
                state = update
            }
        }
    }
}
