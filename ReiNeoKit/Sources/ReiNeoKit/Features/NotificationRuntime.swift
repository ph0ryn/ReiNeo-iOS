import Foundation

extension GlassesRuntime {
    public func checkNotifications() {
        guard let device, device.isReady, state.notifications.pending == nil else { return }
        do {
            let query = try state.notifications.query()
            guard let id = state.notifications.pending else { return }
            let connection = device.id
            send(21, query.encoded)
            notificationCheck?.cancel()
            notificationCheck = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(6)) } catch { return }
                await self?.notificationTimeout(id, connection: connection)
            }
            publish()
        } catch { report("Couldn’t check notification sharing.") }
    }

    private func notificationTimeout(_ id: String, connection: UUID) {
        guard device?.id == connection, state.notifications.pending == id else { return }
        state.notifications.timeout(id)
        log("No notification service response")
        publish()
    }

    public func requestNotificationDisplay(_ enabled: Bool) {
        guard state.connection.ready else { return }
        do {
            let message = try state.notifications.requestDisplay(enabled)
            send(21, message.encoded)
            log("Requested notification display \(enabled ? "on" : "off")")
            publish()
        } catch { report("Couldn’t change notification display.") }
    }

    public func sendTestNotification() {
        guard state.connection.ready else { return }
        do {
            let test = try state.notifications.test()
            send(21, test.encoded)
            log("Sent a test notification")
            publish()
        } catch { report("Couldn’t send the test notification.") }
    }

    func receiveNotification(_ message: Message) throws {
        try state.notifications.accept(message)
        if state.notifications.pending == nil { notificationCheck?.cancel() }
    }
}
