import Foundation

public struct FirmwareUpdate: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case idle, readingModel, readingVersion, checking, current, available
        case downloading, confirmingVersion, checkingBattery, checkingStorage, checkingIdle, starting
        case transferring(Int?)
        case recovering, installing, verifying, installed, unconfirmed
        case failed(String)
    }

    public internal(set) var phase = Phase.idle
    public internal(set) var currentVersion: String?
    public internal(set) var release: FirmwareRelease?
    public internal(set) var sentBytes = 0
    public internal(set) var totalBytes = 0

    public var busy: Bool {
        switch phase {
        case .idle, .current, .available, .installed, .unconfirmed, .failed: false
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

/// The same glasses can reconnect during a transfer or restart into a new OS.
final class FirmwareJob {
    static func verificationKey(_ peer: UUID) -> String { "firmware.verify." + peer.uuidString }

    let id = UUID()
    let peer: UUID
    var connection: UUID?
    var requestedAt = ContinuousClock.now
    let timeout = SessionDeadline()
    var work: Task<Void, Never>?
    var package: FirmwarePackage?
    var inDisconnectGrace = false
    var sentVersion = false
    var sentManifest = false
    private var sentRanges: [String: RangeSet<Int>] = [:]
    var pendingSlices: Set<UInt16> = []
    var sliceFailures = 0

    let probeTimer = SessionDeadline()
    var probe: FirmwareProbe?
    var readDeadline = ContinuousClock.now
    var recoveryRetries = 0
    var expectedVersion: StrixVersion?
    var lastMismatch: StrixVersion?
    var mismatchCount = 0

    init(_ session: DeviceSession) {
        peer = session.peer.id
        connection = session.id
    }

    // The glasses can repeat or overlap requests, including after a reconnect.
    func recordSlice(_ range: Range<Int>, in name: String) -> Int {
        sentRanges[name, default: RangeSet()].insert(contentsOf: range)
        return sentRanges.values.lazy.flatMap(\.ranges).reduce(0) { $0 + $1.count }
    }

    func cancelProbe() {
        probeTimer.cancel()
        probe = nil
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
        state.firmwareUpdate.totalBytes = package.payloadSize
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
        case (.readingVersion, .version(let raw)):
            guard let version = StrixVersion(raw) else {
                failFirmware("The glasses reported an unrecognized system version.")
                return
            }
            checkRelease(version, job: job)
        case (.confirmingVersion, .version(let raw)):
            guard let version = StrixVersion(raw), version.display == update.currentVersion else {
                failFirmware("The system version changed. Check for updates again.")
                return
            }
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
        case (.starting, .started(true)), (.recovering, .started(true)):
            transferActive(job)
        case (.starting, .started(false)), (.recovering, .started(false)):
            failFirmware("The glasses declined the firmware transfer.")
        case (.starting, .failed(let code)), (.transferring, .failed(let code)),
            (.recovering, .failed(let code)), (.installing, .failed(let code)):
            let detail = code.map { " (code \($0))" } ?? ""
            failFirmware("The glasses couldn’t process the update\(detail).")
        case (.recovering, .idle), (.recovering, .version), (.verifying, .version):
            receiveFirmwareProbe(event, job: job)
        case (.starting, .requestVersion), (.transferring, _), (.recovering, _):
            transferFirmware(event, on: link, job: job)
        default: break
        }
    }

    private func transferActive(_ job: FirmwareJob) {
        job.inDisconnectGrace = false
        if state.firmwareUpdate.phase == .starting || state.firmwareUpdate.phase == .recovering {
            job.cancelProbe()
            state.firmwareUpdate.phase = .transferring(nil)
        }
        armFirmwareTimeout(.seconds(120))
    }

    private func transferFirmware(_ event: FirmwareEvent, on link: Link, job: FirmwareJob) {
        guard let package = job.package, let release = state.firmwareUpdate.release else { return }
        let reply: Message
        var route = link
        do {
            switch event {
            case .requestVersion:
                reply = try Message(type: 5, object: ["OtaVersion": "Strix OS " + release.version])
                job.sentVersion = true
            case .requestPackage(let version) where job.sentVersion:
                guard (StrixVersion(version) ?? StrixVersion(versionName: version)) == release.target else {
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
                if case .transferring(let previous?) = state.firmwareUpdate.phase, percent <= previous {
                    if job.inDisconnectGrace { transferActive(job) }
                    return
                }
                job.pendingSlices.removeAll()
                job.sliceFailures = 0
                transferActive(job)
                state.firmwareUpdate.phase = .transferring(percent)
                return
            case .installing:
                beginFirmwareVerification(job, target: release.target, waitForRestart: true)
                return
            default: return
            }
        } catch {
            failFirmware("The glasses requested invalid firmware data.")
            return
        }
        transferActive(job)
        let slice = reply.type == 7
        guard let number = send(9, reply.encoded, on: route, trackAccessoryWrite: slice) else {
            if slice { failedFirmwareSlices(1, job: job) } else { recoverFirmwareTransfer(job) }
            return
        }
        if case .slice(let name, let start, _) = event {
            job.pendingSlices.insert(number)
            state.firmwareUpdate.sentBytes = job.recordSlice(start..<(start + reply.data.count), in: name)
        }
    }

    func confirmFirmwareSlice(_ number: UInt16) {
        guard let job = firmwareJob, job.pendingSlices.remove(number) != nil else { return }
        job.sliceFailures = 0
    }

    func checkFirmwareDelivery(_ session: DeviceSession) {
        guard let job = firmwareJob, job.connection == session.id, !job.pendingSlices.isEmpty else { return }
        // Receipts were removed as they arrived. Only expired or dropped writes are missing now.
        let count = job.pendingSlices.count
        job.pendingSlices = job.pendingSlices.filter(session.awaitsAcknowledgment)
        if count > job.pendingSlices.count {
            failedFirmwareSlices(count - job.pendingSlices.count, job: job)
        }
    }

    private func failedFirmwareSlices(_ count: Int, job: FirmwareJob) {
        job.sliceFailures += count
        if job.sliceFailures >= 3 { recoverFirmwareTransfer(job) }
    }

    private func requestFirmware(_ phase: FirmwareUpdate.Phase, _ message: Message) {
        state.firmwareUpdate.phase = phase
        firmwareJob?.requestedAt = .now
        guard send(9, message.encoded) != nil else {
            if phase == .starting, let job = firmwareJob {
                recoverFirmwareTransfer(job)
            } else {
                failFirmware("Couldn’t send the firmware request.")
            }
            return
        }
        armFirmwareTimeout(phase == .starting ? .seconds(10) : .seconds(8))
    }

    func armFirmwareTimeout(_ duration: Duration) {
        guard let job = firmwareJob else { return }
        job.timeout.arm(after: duration) { [weak self, id = job.id] in
            await self?.expireFirmware(id)
        }
    }

    func expireFirmware(_ id: UUID) {
        guard !Task.isCancelled, let job = firmwareJob, job.id == id else { return }
        if job.inDisconnectGrace {
            failFirmware("The connection closed before the update finished. Reconnect and check for updates.")
            return
        }
        switch state.firmwareUpdate.phase {
        case .starting:
            recoverFirmwareTransfer(job)
            publish()
        case .verifying where job.lastMismatch == nil:
            finishFirmware(.unconfirmed, "The glasses didn’t report their installed firmware version")
        case .installing, .verifying:
            failFirmware("Couldn’t confirm installation. Reconnect and check the system version.")
        case .recovering:
            finishFirmware(.unconfirmed, "Couldn’t confirm the outcome of the transfer")
        default: failFirmware("The firmware request timed out. Check the connection and try again.")
        }
    }

    // Authentication releases queued transfer events before the new session starts its own queries.
    func reconnectFirmwareTransfer(_ session: DeviceSession) {
        guard let job = firmwareJob, job.peer == session.peer.id,
            job.inDisconnectGrace || state.firmwareUpdate.phase == .recovering
        else { return }
        job.connection = session.id
    }

    func disconnectFirmware() {
        state.firmwareUpdate.currentVersion = nil
        if let job = firmwareJob {
            job.connection = nil
            job.requestedAt = .now
            job.pendingSlices.removeAll()
            job.cancelProbe()
        }
        switch state.firmwareUpdate.phase {
        case .starting, .transferring:
            guard let job = firmwareJob, !job.inDisconnectGrace else { return }
            job.inDisconnectGrace = true
            armFirmwareTimeout(.seconds(5))
        case .installing, .verifying:
            state.firmwareUpdate.phase = .installing
        case .idle, .current, .available, .installed, .unconfirmed:
            firmwareJob = nil
            state.firmwareUpdate = FirmwareUpdate()
        case .recovering, .failed: break
        default:
            failFirmware("The connection closed before the update finished. Reconnect and check for updates.")
        }
    }

    func failFirmware(_ reason: String) {
        finishFirmware(.failed(reason), reason)
    }

    func finishFirmware(_ phase: FirmwareUpdate.Phase, _ reason: String) {
        if let job = firmwareJob { defaults.removeObject(forKey: FirmwareJob.verificationKey(job.peer)) }
        firmwareJob = nil
        state.firmwareUpdate.phase = phase
        if phase != .installed { state.firmwareUpdate.release = nil }
        log(reason)
        publish()
    }
}
