import ReiNeoKit
import SwiftUI

struct NotificationsView: View {
    @Environment(GlassesModel.self) private var model
    @Environment(\.scenePhase) private var scene
    @State private var confirming = false
    private var channel: NotificationChannel { model.state.notifications }
    private var canCheck: Bool { model.connected && scene == .active }

    var body: some View {
        Form {
            Section {
                Toggle(
                    "Display Notifications on Glasses",
                    isOn: Binding(
                        get: { model.state.notificationDisplayEnabled },
                        set: { enabled in
                            if enabled {
                                confirming = true
                            } else {
                                Task { await model.runtime.requestNotificationDisplay(false) }
                            }
                        })
                )
            } footer: {
                Text("Disabling alerts on your glasses keeps your iPhone sharing permission unchanged.")
            }
            .disabled(!model.connected)

            Section {
                Picker(
                    "Display Mode",
                    selection: Binding(
                        get: { model.state.notificationDisplayMode },
                        set: { mode in Task { await model.runtime.setNotificationDisplayMode(mode) } })
                ) {
                    Text("Fixed").tag(NotificationChannel.DisplayMode.fixed)
                    Text("Dynamic").tag(NotificationChannel.DisplayMode.dynamic)
                }
                if model.state.notificationDisplayMode == .fixed {
                    Picker(
                        "Fixed Duration",
                        selection: Binding(
                            get: { model.state.notificationFixedDuration },
                            set: { duration in Task { await model.runtime.setNotificationFixedDuration(duration) } })
                    ) {
                        ForEach(NotificationChannel.FixedDuration.allCases, id: \.self) { duration in
                            Text("\(duration.rawValue)s").tag(duration)
                        }
                    }
                }
            } header: {
                Text("Notification Display Duration")
            } footer: {
                if model.state.notificationDisplayMode == .fixed {
                    Text("All notifications stay on the display for the same amount of time.")
                } else {
                    Text("Your glasses adjust the display time based on the length of each notification.")
                }
            }
            .pickerStyle(.segmented)
            .disabled(!model.connected)

            Section {
                LabeledContent("iPhone Permission", value: label(model.state.ancs))
                LabeledContent("iPhone Alert Forwarding") {
                    if channel.pending != nil { ProgressView() } else { Text(availability) }
                }
                Button("Check Availability", systemImage: "arrow.clockwise") {
                    Task { await model.runtime.checkNotifications() }
                }
                .disabled(!model.connected || channel.pending != nil)
            } header: {
                Text("Notification Sharing")
            } footer: {
                if model.connected {
                    if model.state.ancs != true {
                        Text(
                            "If iPhone doesn’t ask when you enable alerts, open Settings › Bluetooth, tap the info button next to your glasses, and turn on Share System Notifications."
                        )
                    } else if channel.availability == false {
                        Text("Sharing is allowed, but your glasses haven’t connected to the iPhone notification service.")
                    }
                }
            }

            Section {
                Button("Send Test to Glasses", systemImage: "paperplane") {
                    Task { await model.runtime.sendTestNotification() }
                }
                .disabled(!model.connected)
                if let delivery = channel.delivery { Text(status(delivery)).foregroundStyle(.secondary) }
            } footer: {
                Text("This test goes directly to your glasses, even if iPhone alert forwarding is unavailable.")
            }
        }
        .navigationTitle("Notifications")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: canCheck) {
            if canCheck { await model.runtime.checkNotifications() }
        }
        .onChange(of: model.connected) { _, connected in
            if !connected { confirming = false }
        }
        .alert("Display Notifications on Glasses?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Enable on Glasses") { Task { await model.runtime.requestNotificationDisplay(true) } }
        } message: {
            if model.state.ancs == true {
                Text("Alerts may appear on your glasses while your iPhone is locked.")
            } else {
                Text("ReiNeo will ask iPhone to share notifications with your glasses. Alerts may appear even when your iPhone is locked.")
            }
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
        case .sent: "Waiting for your glasses to confirm receipt…"
        case .received: "Your glasses received the test. Look for “Test notification” on the display."
        case .unconfirmed: "Your glasses didn’t confirm receipt. Check the display or try again."
        }
    }
}
