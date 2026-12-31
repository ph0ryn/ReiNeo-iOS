import SwiftUI

struct PairingHelpButton: View {
    @State private var showing = false

    var body: some View {
        Button("Pairing Help", systemImage: "questionmark.circle") { showing = true }
            .accessibilityIdentifier("pairing-help")
            .sheet(isPresented: $showing) {
                NavigationStack {
                    List {
                        Section("First Pairing") {
                            Text("If your glasses are brand new, connect the charging clip to power to wake them.")
                            Text(
                                "Fold both temples. Hold the crown on top of the right temple for about 5 seconds, until the blue light pulses."
                            )
                            Text(
                                "If you have a charging case, place the glasses inside. Hold the button on the back for about 5 seconds until the case light pulses blue."
                            )
                            Text(
                                "Turn on Bluetooth, tap Find Nearby Glasses and select your RayNeo iO. Approve the pairing request if prompted."
                            )
                        }
                        Section("Reconnecting") {
                            Text(
                                "Unfold the temples and bring your glasses near this iPhone. If needed, tap Reconnect in Connection Details."
                            )
                            Text("If iOS asks you to allow access again, choose the same glasses.")
                        }
                        Section("MFi Accessory") {
                            Text(
                                "Bluetooth LE handles everyday controls. For a second connection, tap Find Accessory in Connection Details and select your glasses if iOS lists them."
                            )
                        }
                    }
                    .navigationTitle("Pairing Help")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close", systemImage: "xmark") { showing = false }
                        }
                    }
                }
            }
    }
}
