import Foundation

extension GlassesRuntime {
    public func checkNotifications() {
        guard let device, device.isReady else { return }
        request(.readANCS(device.id))
        checkNotificationService()
        publish()
    }

    func checkNotificationService() {
        guard let device, device.isReady else { return }
        // Some glasses omit requestId. Finish the outstanding read before starting another.
        guard state.notifications.pending == nil else {
            state.notifications.recheckAfterReply = true
            return
        }
        do {
            let query = try state.notifications.query()
            guard let id = state.notifications.pending else { return }
            let connection = device.id
            guard send(21, query.encoded) != nil else {
                state.notifications.timeout(id)
                return
            }
            notificationCheck = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(6)) } catch { return }
                await self?.notificationTimeout(id, connection: connection)
            }
        } catch { report("Couldn’t check notification sharing.") }
    }

    private func notificationTimeout(_ id: String, connection: UUID) {
        guard device?.id == connection, state.notifications.pending == id else { return }
        state.notifications.timeout(id)
        log("No notification service response")
        if state.notifications.recheckAfterReply { checkNotificationService() }
        publish()
    }

    public func requestNotificationDisplay(_ enabled: Bool) {
        guard let device, device.isReady else { return }
        do {
            var channel = state.notifications
            let message = try channel.requestDisplay(enabled)
            guard send(21, message.encoded) != nil else { return }
            state.notifications = channel
            log("Requested notification display \(enabled ? "on" : "off")")
            if enabled, state.ancs != true { request(.requestANCS(device.id)) }
            checkNotifications()
        } catch { report("Couldn’t change notification display.") }
    }

    public func sendTestNotification() {
        guard state.connection.ready else { return }
        do {
            var channel = state.notifications
            let test = try channel.test()
            guard let receipt = send(21, test.encoded) else { return }
            channel.testReceipt = receipt
            state.notifications = channel
            log("Sent a test notification")
            publish()
        } catch { report("Couldn’t send the test notification.") }
    }

    func checkTestDelivery(_ device: DeviceSession) {
        if let number = state.notifications.testReceipt, !device.awaitsAcknowledgment(number) {
            state.notifications.finishTestDelivery(number, confirmed: false)
        }
    }

    func receiveNotification(_ message: Message) throws {
        try state.notifications.accept(message)
        guard state.notifications.pending == nil else { return }
        notificationCheck?.cancel()
        if state.notifications.recheckAfterReply { checkNotificationService() }
    }
}
