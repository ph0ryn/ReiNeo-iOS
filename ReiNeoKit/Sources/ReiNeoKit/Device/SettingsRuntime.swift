import Foundation

extension GlassesRuntime {
    public func showApps(_ packages: Set<String>, replacing expected: [String]) {
        let installed = state.info.apps
        guard installed == expected else {
            report("The app list changed. Reopen Customize to review the new list.")
            return
        }
        guard state.connection.ready, !packages.isEmpty, packages.isSubset(of: installed) else {
            report("Choose at least one installed app.")
            return
        }
        do {
            let selection = installed.filter(packages.contains)
            let request = try Message.apps(visible: selection)
            guard request.encoded.count <= 65531 else { throw WireError.tooLarge }
            send(15, request.encoded)
            // An inventory report includes hidden apps, so it cannot confirm visibility.
            state.lastLauncherRequest = selection
            log("Requested \(selection.count) visible apps")
            publish()
        } catch { report("Couldn’t update the apps shown on your glasses.") }
    }

    var appCapabilities: [String: String] {
        var capabilities = speechCapabilities
        capabilities["app.navigation.main"] = "1.0.0.0"
        capabilities["app.muse.main"] = "1.0.0.0"
        return capabilities
    }

    func announceCapabilities() {
        guard state.connection.ready else { return }
        do { send(6, try CapabilityPacket.update(appCapabilities).encoded()) } catch {
            log("Couldn’t send app capabilities.")
        }
    }

    func scheduleCapabilityAnnouncement(_ id: UUID) {
        capabilityAnnouncement?.cancel()
        capabilityAnnouncement = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(2500)) } catch { return }
            await self?.announceIfRegistered(id)
        }
    }

    private func announceIfRegistered(_ id: UUID) {
        guard device?.id == id else { return }
        announceCapabilities()
    }

    func handleCapabilities(_ packet: CapabilityPacket, on link: Link) throws {
        switch packet {
        case .query:
            send(6, try CapabilityPacket.response("OK", appCapabilities).encoded(), on: link)
        case .update(let values):
            state.info.capabilities.merge(values) { _, new in new }
            if values[GlassesInfo.museCapability] != nil { syncMuseNotifications() }
        case .response("OK", let values):
            state.info.capabilities = values
            state.info.hasCapabilities = true
            syncMuseNotifications()
            log("Received \(values.count) capabilities over \(link.rawValue)")
        case .response:
            state.info.hasCapabilities = true
            log("The glasses declined the capability request")
        }
        try checkCaptionSetup()
        updateMuseLink()
        resumeVerifiedAnswers()
        drainWakes()
    }

    func updateClock(_ date: Date = .now, zone: TimeZone = .current, replyingOn link: Link? = nil) {
        guard state.connection.ready else { return }
        do {
            let clock = try Message.clock(date, zone: zone)
            // UIKit and Foundation can describe the same change. Always answer a device request.
            guard link != nil || clock != lastClockUpdate else { return }
            if send(15, clock.encoded, on: link ?? .ble) != nil { lastClockUpdate = clock }
        } catch { report("Couldn’t prepare a time update for your glasses.") }
    }

    func handleSettings(_ message: Message, on link: Link) throws {
        if message.type == 19 {
            try receiveDashboard(message, on: link)
            return
        }
        if message.type == 6, try message.object()["cmd"] as? String == "sync_time" {
            updateClock(replyingOn: link)
            return
        }
        var updated = state.info
        try updated.apply(message)
        state.info = updated
        if message.type == 21 { try receiveLifeLogSetting(message) }
        if updated.microphone == false {
            stopCloudSpeech()
            stopRecording()
        } else if updated.assistantEnabled == false {
            endAssistant(reason: 1)
        }
        resumeVerifiedAnswers()
        if message.type == 4 { drainWakes() }
        if let change = state.pendingChange {
            if change.confirmed(by: message, values: updated) {
                finishVerification()
                log("Setting confirmed by glasses")
            } else if awaitingCurrentSettings, message.type == change.query, let id = device?.id {
                awaitingCurrentSettings = false
                do {
                    let request = try change.message(for: updated)
                    send(15, request.encoded)
                    checkChange(change, on: id)
                } catch {
                    finishVerification()
                    report(error.localizedDescription)
                }
            }
        }
        switch message.type {
        case 1: log("Received glasses status")
        case 4: log("Received glasses settings")
        case 100:
            state.companionApps = CompanionApp.catalog(including: updated.apps)
            log("Received \(updated.apps.count) installed apps")
        default: break
        }
    }

    public func refresh() {
        guard state.connection.ready else { return }
        checkAccessory()
        send(6, CapabilityPacket.queryBytes)
        query(1)
        query(4)
        query(99)
    }

    private func query(_ type: UInt32) {
        do {
            let message: Message =
                switch type {
                case 1: try .command(1, "request_general_status")
                case 4: try .command(4, "request_general_settings")
                case 99: try .apps()
                default: throw WireError.unsupported
                }
            send(15, message.encoded)
        } catch { report("Unable to request settings.") }
    }

    func retryMissingReports(_ id: UUID) {
        initialSync?.cancel()
        initialSync = Task { [weak self] in
            for _ in 0..<2 {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard let self, await self.requestMissing(id) else { return }
            }
        }
    }

    private func requestMissing(_ id: UUID) -> Bool {
        guard device?.id == id else { return false }
        let info = state.info
        if !info.hasStatus { query(1) }
        if !info.hasSettings { query(4) }
        if !info.hasCapabilities { send(6, CapabilityPacket.queryBytes) }
        if info.apps.isEmpty { query(99) }
        return !info.hasStatus || !info.hasSettings || !info.hasCapabilities || info.apps.isEmpty
    }

    public func change(_ change: DeviceChange) {
        guard state.connection.ready, let id = device?.id else {
            report("Connect your glasses before changing settings.")
            return
        }
        guard state.pendingChange == nil else {
            report("Wait for the glasses to confirm your last change.")
            return
        }
        do {
            let info = state.info
            guard change.query == 1 ? info.hasStatus : info.hasSettings else { throw DeviceChange.Issue.missing }
            let message = try change.message(for: info)
            state.issue = nil
            state.pendingChange = change
            awaitingCurrentSettings = change.needsFreshValues
            if awaitingCurrentSettings {
                query(change.query)
            } else {
                send(15, message.encoded)
            }
            checkChange(change, on: id)
            publish()
        } catch {
            report(error.localizedDescription)
        }
    }

    private func checkChange(_ change: DeviceChange, on id: UUID) {
        // Writes are never retried. A transport ACK says nothing about the applied value.
        verification?.cancel()
        verification = Task { [weak self] in
            for delay in [300, 1200, 3000, 4000] {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard !Task.isCancelled else { return }
                await self?.verify(id, change: change, expired: delay == 4000)
            }
        }
    }

    private func verify(_ id: UUID, change: DeviceChange, expired: Bool) {
        guard !Task.isCancelled, device?.id == id, state.pendingChange == change else { return }
        if expired {
            let missingStatus = awaitingCurrentSettings
            finishVerification()
            report(
                missingStatus
                    ? "Couldn’t read the current settings. No changes were sent."
                    : "The glasses didn’t confirm this change. Refresh to check the current value.")
        } else {
            query(change.query)
        }
    }

    func finishVerification() {
        awaitingCurrentSettings = false
        verification?.cancel()
        verification = nil
        state.pendingChange = nil
    }
}
