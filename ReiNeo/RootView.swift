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
                        case .unpaired: Text("Not paired")
                        case .connecting(let name): LabeledContent(name, value: "Connecting")
                        case .connected(let name): LabeledContent(name, value: "Connected")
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
