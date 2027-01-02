import Foundation

extension GlassesRuntime {
    static let notificationDisplayKey = "notifications.display"
    static let notificationDisplayModeKey = "notifications.displayMode"
    static let notificationFixedDurationKey = "notifications.fixedDuration"
    private static let museNotificationsKey = "muse.notifications"

    public func setNotificationDisplayMode(_ mode: NotificationChannel.DisplayMode) {
        guard state.connection.ready, state.notificationDisplayMode != mode else { return }
        defaults.set(mode.rawValue, forKey: Self.notificationDisplayModeKey)
        state.notificationDisplayMode = mode
        syncNotificationSettings()
        publish()
    }

    public func setNotificationFixedDuration(_ duration: NotificationChannel.FixedDuration) {
        guard state.connection.ready, state.notificationFixedDuration != duration else { return }
        defaults.set(duration.rawValue, forKey: Self.notificationFixedDurationKey)
        state.notificationFixedDuration = duration
        syncNotificationSettings()
        publish()
    }

    func syncNotificationSettings() {
        do {
            let message = try NotificationChannel.settings(
                enabled: state.notificationDisplayEnabled, mode: state.notificationDisplayMode,
                duration: state.notificationFixedDuration)
            send(21, message.encoded)
        } catch { report("Couldn’t send notification settings.") }
    }

    public func setMuseNotifications(_ enabled: Bool) {
        guard active, state.connection.ready, state.info.supportsMuse else { return }
        defaults.set(enabled, forKey: Self.museNotificationsKey)
        syncMuseNotifications()
        publish()
    }

    func syncMuseNotifications() {
        guard state.connection.ready, let registeredPeer, registeredPeer == device?.peer.id else { return }
        let preference = defaults.object(forKey: Self.museNotificationsKey) as? Bool ?? true
        let enabled = state.info.supportsMuse && preference
        guard state.notifications.museEnabled != enabled else { return }
        do {
            let message = try Message(type: 0x53, object: ["muse notification": enabled])
            guard send(21, message.encoded) != nil else { return }
            state.notifications.museEnabled = enabled
        } catch { report("Couldn’t change Muse notifications.") }
    }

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

    private func saveNotificationDisplay(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.notificationDisplayKey)
        state.notificationDisplayEnabled = enabled
    }

    public func requestNotificationDisplay(_ enabled: Bool) {
        guard let device, device.isReady else { return }
        do {
            var channel = state.notifications
            let message = try channel.requestDisplay(enabled)
            guard send(21, message.encoded) != nil else { return }
            state.notifications = channel
            saveNotificationDisplay(enabled)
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
        if let enabled = try state.notifications.accept(message) {
            saveNotificationDisplay(enabled)
        }
        guard state.notifications.pending == nil else { return }
        notificationCheck?.cancel()
        if state.notifications.recheckAfterReply { checkNotificationService() }
    }
}
