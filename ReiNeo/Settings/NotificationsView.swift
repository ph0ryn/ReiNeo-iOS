import ReiNeoKit
import SwiftUI

struct NotificationsView: View {
    @Environment(GlassesModel.self) private var model
    @State private var confirming = false
    private var channel: NotificationChannel { model.state.notifications }

    var body: some View {
        Form {
            Section {
                LabeledContent("iPhone Permission", value: label(model.state.ancs))
                LabeledContent("Glasses Service") {
                    if channel.pending != nil { ProgressView() } else { Text(availability) }
                }
                Button("Check Availability", systemImage: "arrow.clockwise") {
                    Task { await model.runtime.checkNotifications() }
                }
                .disabled(!model.connected || channel.pending != nil)
            } header: {
                Text("Notification Sharing")
            } footer: {
                Text(
                    "To share iPhone alerts, open Settings › Bluetooth and select the info button next to your glasses. Turn on Share System Notifications if available."
                )
            }

            Section {
                if let requested = channel.requested {
                    LabeledContent("Last Request", value: requested ? "Enable" : "Disable")
                } else if let enabled = channel.reportedSwitch {
                    LabeledContent("Glasses Request", value: enabled ? "Enabled" : "Disabled")
                }
                Button("Enable on Glasses") { confirming = true }
                Button("Disable on Glasses") { Task { await model.runtime.requestNotificationDisplay(false) } }
            } header: {
                Text("Display Notifications")
            } footer: {
                Text(
                    "Your glasses may not report whether a change was applied. Use a test notification to check the display."
                )
            }
            .disabled(!model.connected)

            Section {
                Button("Send Test Notification", systemImage: "paperplane") {
                    Task { await model.runtime.sendTestNotification() }
                }
                .disabled(!model.connected)
                if let delivery = channel.delivery { Text(status(delivery)).foregroundStyle(.secondary) }
            }
        }
        .navigationTitle("Notifications")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            "Display Notifications on Glasses?", isPresented: $confirming, titleVisibility: .visible
        ) {
            Button("Enable on Glasses") { Task { await model.runtime.requestNotificationDisplay(true) } }
        } message: {
            Text("If iPhone sharing is allowed, alerts may appear on your glasses while the phone is locked.")
        }
    }

    private func label(_ allowed: Bool?) -> String {
        guard let allowed else { return "Unknown" }
        return allowed ? "Allowed" : "Not allowed"
    }

    private var availability: String {
        guard let available = channel.availability else { return "Unknown" }
        return available ? "Available" : "Unavailable"
    }

    private func status(_ delivery: NotificationChannel.Delivery) -> String {
        switch delivery {
        case .idle: "The display is idle."
        case .showing: "The glasses are showing a notification or waiting between alerts."
        case .notWorn: "Put on your glasses and try again."
        case .focus: "Focus is limiting notifications."
        case .appBusy: "A glasses app is blocking notifications."
        case .sent: "Test sent. Look for “Test notification” on your glasses."
        }
    }
}
