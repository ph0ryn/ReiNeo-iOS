import Foundation

public struct FirmwareUpdate: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case idle, readingModel, readingVersion, checking, current, available
        case downloading, confirmingVersion, checkingBattery, checkingStorage, checkingIdle, starting
        case transferring(Int?)
        case installing, verifying, installed
        case failed(String)
    }

    public internal(set) var phase = Phase.idle
    public internal(set) var currentVersion: String?
    public internal(set) var release: FirmwareRelease?

    public var busy: Bool {
        switch phase {
        case .idle, .current, .available, .installed, .failed: false
        default: true
        }
    }

    public var protectsConnection: Bool {
        switch phase {
        case .readingModel, .readingVersion, .checking: false
        default: busy
        }
    }
}

extension GlassesInfo {
    var supportsFirmwareUpdate: Bool {
        // S3 is the international iO catalog. Never infer the model from a Bluetooth display name.
        let codes = ["RayNeoS3", "S3", "VENUSINTL"]
        guard let model, model == "RayNeo iO" || codes.contains(model) else { return false }
        guard let productCode, !productCode.isEmpty else { return true }
        return codes.contains(productCode)
    }
}

/// An update can span two authenticated connections. The second can only read the installed version.
final class FirmwareJob {
    static func verificationKey(_ peer: UUID) -> String { "firmware.verify." + peer.uuidString }

    let id = UUID()
    let peer: UUID
    var connection: UUID?
    var requestedAt = ContinuousClock.now
    let timeout = SessionDeadline()
    var work: Task<Void, Never>?
    var package: FirmwarePackage?
    var versionPrefix = ""
    var sentVersion = false
    var sentManifest = false
    var expectedVersion: StrixVersion?

    init(_ session: DeviceSession) {
        peer = session.peer.id
        connection = session.id
    }

    deinit { work?.cancel() }
}

extension GlassesRuntime {
    public func checkFirmwareUpdate() {
        guard let device, device.isReady, state.connection.ready, device.peer.id == registeredPeer,
            !state.firmwareUpdate.busy, !state.maintenance.busy
        else { return }
        state.firmwareUpdate = FirmwareUpdate()
        firmwareJob = FirmwareJob(device)
        state.firmwareUpdate.phase = .readingModel
        if state.info.model == nil {
            requestGeneralSettings()
            armFirmwareTimeout(.seconds(8))
        } else {
            checkFirmwareModel()
        }
        publish()
    }

    func checkFirmwareModel() {
        guard state.firmwareUpdate.phase == .readingModel else { return }
        guard state.info.supportsFirmwareUpdate else {
            failFirmware("Couldn’t confirm the RayNeo iO model. Refresh the glasses and try again.")
            return
        }
        requestFirmware(.readingVersion, Message(type: 1))
    }

    public func installFirmware(_ release: FirmwareRelease) {
        guard active, state.connection.ready, !state.maintenance.busy, state.firmwareUpdate.phase == .available,
            state.firmwareUpdate.release == release, let job = firmwareJob, job.connection == device?.id
        else { return }
        guard state.info.supportsFirmwareUpdate else {
            failFirmware("The glasses model changed. Check for updates again.")
            return
        }
        state.firmwareUpdate.phase = .downloading
        armFirmwareTimeout(.seconds(180))
        job.work = Task.detached(priority: .userInitiated) { [weak self, cloud, id = job.id] in
            do {
                let data = try await cloud.firmwareArchive(release)
                let package = try FirmwarePackage(data, release: release)
                await self?.receivedPackage(package, id: id)
            } catch {
                let reason = error is CloudError ? error.localizedDescription : "The firmware package didn’t pass verification."
                await self?.firmwareRequestFailed(id, reason: reason)
            }
        }
        publish()
    }

    private func checkRelease(_ version: StrixVersion, job: FirmwareJob) {
        state.firmwareUpdate.currentVersion = version.display
        state.firmwareUpdate.phase = .checking
        armFirmwareTimeout(.seconds(30))
        job.work = Task { [weak self, cloud, id = job.id] in
            do {
                let release = try await cloud.firmwareRelease(for: version)
                await self?.receivedRelease(release, id: id)
            } catch {
                await self?.firmwareRequestFailed(id, reason: error.localizedDescription)
            }
        }
    }

    private func firmwareRequestFailed(_ id: UUID, reason: String) {
        guard firmwareJob?.id == id else { return }
        failFirmware(reason)
    }

    private func receivedRelease(_ release: FirmwareRelease?, id: UUID) {
        guard let job = firmwareJob, job.id == id, state.firmwareUpdate.phase == .checking else { return }
        job.timeout.cancel()
        job.work = nil
        state.firmwareUpdate.release = release
        state.firmwareUpdate.phase = release == nil ? .current : .available
        if release == nil { firmwareJob = nil }
        publish()
    }

    private func receivedPackage(_ package: FirmwarePackage, id: UUID) {
        guard let job = firmwareJob, job.id == id, state.firmwareUpdate.phase == .downloading else { return }
        job.work = nil
        job.package = package
        requestFirmware(.confirmingVersion, Message(type: 1))
        publish()
    }

    func receiveFirmware(_ event: FirmwareEvent, on link: Link, receivedAt: ContinuousClock.Instant) {
        guard let job = firmwareJob, let device, job.connection == device.id, job.peer == device.peer.id,
            receivedAt >= job.requestedAt
        else { return }
        if let end = job.timeout.end, ContinuousClock.now >= end {
            expireFirmware(job.id)
            return
        }
        let update = state.firmwareUpdate
        switch (update.phase, event) {
        case (.readingVersion, .version(_, false)), (.confirmingVersion, .version(_, false)):
            failFirmware("The glasses are still validating the installed firmware. Check again later.")
        case (.readingVersion, .version(let raw, _)):
            guard let version = StrixVersion(raw) else {
                failFirmware("The glasses reported an unrecognized system version.")
                return
            }
            checkRelease(version, job: job)
        case (.confirmingVersion, .version(let raw, _)):
            guard let version = StrixVersion(raw), version.display == update.currentVersion else {
                failFirmware("The system version changed. Check for updates again.")
                return
            }
            job.versionPrefix = raw.trimmingCharacters(in: .whitespaces).hasPrefix("Strix OS") ? "Strix OS " : ""
            requestFirmware(.checkingBattery, Message(type: 2))
        case (.checkingBattery, .battery(let percent)):
            guard percent >= 50 else {
                failFirmware("Charge the glasses to at least 50% before updating.")
                return
            }
            guard let release = update.release else { return }
            requestFirmware(.checkingStorage, Message(type: 3, text: #"{"OtaSize":\#(release.size)}"#))
        case (.checkingStorage, .storage(let enough)):
            guard enough else {
                failFirmware("There isn’t enough storage on the glasses for this update.")
                return
            }
            requestFirmware(.checkingIdle, Message(type: 11))
        case (.checkingIdle, .idle(let idle)):
            guard idle else {
                failFirmware("The glasses are busy. Finish the current activity and try again.")
                return
            }
            guard active, state.info.supportsFirmwareUpdate else {
                failFirmware("Keep ReiNeo open with the same glasses connected and try again.")
                return
            }
            requestFirmware(.starting, Message(type: 4, text: #"{"Mode":2}"#))
        case (.starting, .started(true)):
            state.firmwareUpdate.phase = .transferring(nil)
            armFirmwareTimeout(.seconds(120))
        case (.starting, .started(false)):
            failFirmware("The glasses declined the firmware transfer.")
        case (.starting, .failed(let code)), (.transferring, .failed(let code)), (.installing, .failed(let code)):
            let detail = code.map { " (code \($0))" } ?? ""
            failFirmware("The glasses couldn’t process the update\(detail).")
        case (.transferring, _):
            transferFirmware(event, on: link, job: job)
        case (.verifying, .version(let raw, let confirmed)):
            let version = StrixVersion(raw)
            state.firmwareUpdate.currentVersion = version?.display
            guard confirmed != false else {
                failFirmware("The glasses haven’t finished validating the firmware. Check again later.")
                return
            }
            guard let version, version == job.expectedVersion else {
                failFirmware("The glasses didn’t report the expected version after restarting. Check the system status.")
                return
            }
            defaults.removeObject(forKey: FirmwareJob.verificationKey(job.peer))
            state.firmwareUpdate.phase = .installed
            firmwareJob = nil
            log("Confirmed the new firmware after reconnecting")
        default: break
        }
    }

    private func transferFirmware(_ event: FirmwareEvent, on link: Link, job: FirmwareJob) {
        guard let package = job.package, let release = state.firmwareUpdate.release else { return }
        let reply: Message
        var route = link
        do {
            switch event {
            case .requestVersion:
                reply = try Message(type: 5, object: ["OtaVersion": job.versionPrefix + release.version])
                job.sentVersion = true
            case .requestPackage(let version) where job.sentVersion:
                guard StrixVersion(version) == release.target else {
                    failFirmware("The glasses requested a different firmware version.")
                    return
                }
                reply = Message(type: 6, text: package.manifest)
                job.sentManifest = true
            case .slice(let name, let start, let size) where job.sentManifest:
                let data = try package.slice(name: name, start: start, size: size)
                // Size echoes the request, including when the last slice is shorter.
                reply = try Message(type: 7, object: ["Name": name, "Start": start, "Size": size], data: data)
                route = state.mfiVerified || link == .mfi ? .mfi : .ble
            case .progress(let percent) where job.sentManifest:
                if case .transferring(let previous?) = state.firmwareUpdate.phase, percent <= previous { return }
                state.firmwareUpdate.phase = .transferring(percent)
                armFirmwareTimeout(.seconds(120))
                return
            case .installing where job.sentManifest:
                defaults.set(release.version, forKey: FirmwareJob.verificationKey(job.peer))
                job.package = nil
                state.firmwareUpdate.phase = .installing
                armFirmwareTimeout(.seconds(600))
                log("Waiting for the glasses to restart after the firmware transfer")
                return
            default: return
            }
        } catch {
            failFirmware("The glasses requested invalid firmware data.")
            return
        }
        guard send(9, reply.encoded, on: route) != nil else {
            failFirmware("Couldn’t send firmware data to the glasses.")
            return
        }
        armFirmwareTimeout(.seconds(120))
    }

    private func requestFirmware(_ phase: FirmwareUpdate.Phase, _ message: Message) {
        state.firmwareUpdate.phase = phase
        firmwareJob?.requestedAt = .now
        guard send(9, message.encoded) != nil else {
            failFirmware("Couldn’t send the firmware request.")
            return
        }
        armFirmwareTimeout(.seconds(8))
    }

    private func armFirmwareTimeout(_ duration: Duration) {
        guard let job = firmwareJob else { return }
        job.timeout.arm(after: duration) { [weak self, id = job.id] in
            await self?.expireFirmware(id)
        }
    }

    func expireFirmware(_ id: UUID) {
        guard !Task.isCancelled, firmwareJob?.id == id else { return }
        switch state.firmwareUpdate.phase {
        case .installing, .verifying:
            failFirmware("Couldn’t confirm installation. Reconnect and check the system version.")
        default: failFirmware("The firmware request timed out. Check the connection and try again.")
        }
    }

    func disconnectFirmware() {
        state.firmwareUpdate.currentVersion = nil
        switch state.firmwareUpdate.phase {
        case .installing, .verifying:
            firmwareJob?.connection = nil
            state.firmwareUpdate.phase = .installing
        case .idle, .current, .available, .installed:
            firmwareJob = nil
            state.firmwareUpdate = FirmwareUpdate()
        case .failed: break
        default:
            failFirmware("The connection closed before the update finished. Reconnect and check for updates.")
        }
    }

    func verifyFirmwareAfterRestart(_ device: DeviceSession) {
        if let active = firmwareJob, active.peer != device.peer.id {
            failFirmware("Reconnect the same glasses to check the installed version.")
            return
        }
        let key = FirmwareJob.verificationKey(device.peer.id)
        guard let raw = defaults.string(forKey: key) else { return }
        guard let expected = StrixVersion(raw) else {
            defaults.removeObject(forKey: key)
            failFirmware("The saved firmware version is invalid. Check the system status.")
            return
        }
        let job = FirmwareJob(device)
        job.expectedVersion = expected
        firmwareJob = job
        requestFirmware(.verifying, Message(type: 1))
    }

    private func failFirmware(_ reason: String) {
        if let job = firmwareJob { defaults.removeObject(forKey: FirmwareJob.verificationKey(job.peer)) }
        firmwareJob = nil
        state.firmwareUpdate.phase = .failed(reason)
        state.firmwareUpdate.release = nil
        log(reason)
        publish()
    }
}
