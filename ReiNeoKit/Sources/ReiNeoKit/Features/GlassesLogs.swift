import Foundation

public enum GlassesLogs: Sendable, Equatable {
    case idle, preparing, inspecting
    case receiving(Int, Int)
    case verified(bytes: Int, included: Int, excluded: Int)
    case failed(String)

    public var isBusy: Bool {
        switch self {
        case .preparing, .receiving, .inspecting: true
        case .idle, .verified, .failed: false
        }
    }
}

/// Owned solely by GlassesRuntime. The two setup messages can cross in transit.
final class GlassesLogJob {
    let id = UUID()
    private(set) var forwarding: Bool
    var transferID: String?
    var offer: Transfer.Info?
    var link: Link = .ble
    var receiver: FileReceiver?
    var expires = ContinuousClock.now.advanced(by: .seconds(180))
    var retryAt: ContinuousClock.Instant?
    var retries = 0
    var nextCheck: ContinuousClock.Instant { min(retryAt ?? expires, expires) }
    let timeout = SessionDeadline()
    var inspection: Task<Void, Never>?

    init(forwarding: Bool) { self.forwarding = forwarding }

    // Re-enabling logs only applies to future downloads.
    func revokeForwarding() { forwarding = false }

    deinit { inspection?.cancel() }
}

extension GlassesRuntime {
    public func collectGlassesLogs() {
        guard logJob == nil else { return }
        guard state.connection.ready else {
            state.glassesLogs = .failed("Connect your glasses first.")
            publish()
            return
        }
        do {
            let start = try Message.command(16, "start_log_task")
            let job = GlassesLogJob(forwarding: state.mac.logs)
            logJob = job
            state.glassesLogs = .preparing
            log("Requested glasses diagnostics")
            guard send(11, start.encoded) != nil else { throw WireError.unsupported }
            scheduleLogCheck(job)
            publish()
        } catch {
            finishGlassesLogs(.failed("Couldn’t request a diagnostic file."))
        }
    }

    public func cancelGlassesLogs() {
        guard logJob != nil else { return }
        stopLogTransfer()
        finishGlassesLogs(.idle)
    }

    func disconnectGlassesLogs() {
        if logJob != nil {
            finishGlassesLogs(.failed("The connection closed before the download finished."))
        }
    }

    private func stopLogTransfer() {
        guard let job = logJob, let id = job.receiver?.file.id else { return }
        if !sendTransfer(.cancel(id, "cancelled"), on: job.link) {
            log("Couldn’t cancel the glasses transfer")
        }
    }

    func resumeLogDownloadOnBLE() {
        guard let job = logJob, job.link == .mfi else { return }
        job.link = .ble
        guard let receiver = job.receiver else { return }
        // Request the same unreceived range. Never start a second compression job.
        guard sendTransfer(receiver.next, on: .ble) else {
            finishGlassesLogs(.failed("Couldn’t continue the download over Bluetooth LE."))
            return
        }
        if job.retryAt != nil {
            job.retryAt = .now.advanced(by: .seconds(5))
            scheduleLogCheck(job)
        }
        log("Requested the remaining diagnostic data over BLE")
    }

    private func waitForLogRange(_ job: GlassesLogJob) {
        let now = ContinuousClock.now
        job.expires = now.advanced(by: .seconds(120))
        job.retries = 0
        job.retryAt = now.advanced(by: .seconds(5))
        scheduleLogCheck(job)
    }

    private func scheduleLogCheck(_ job: GlassesLogJob) {
        let id = job.id
        job.timeout.arm(at: job.nextCheck) { [weak self] in
            await self?.checkLogProgress(id, at: .now)
        }
    }

    func checkLogProgress(_ id: UUID, at now: ContinuousClock.Instant) {
        guard !Task.isCancelled, let job = logJob, job.id == id,
            state.glassesLogs != .inspecting, now >= job.nextCheck
        else { return }
        guard now < job.expires, let receiver = job.receiver else {
            stopLogTransfer()
            finishGlassesLogs(.failed("The glasses didn’t finish sending diagnostics in time."))
            return
        }
        // Retry only the outstanding read. A wake after a long suspension must not replay missed timers.
        guard sendTransfer(receiver.next, on: job.link) else {
            finishGlassesLogs(.failed("Couldn’t request the missing diagnostic data."))
            return
        }
        job.retries += 1
        job.retryAt = job.retries < 3 ? now.advanced(by: .seconds(30)) : nil
        scheduleLogCheck(job)
        log("Requested missing diagnostic range (retry \(job.retries) of 3)")
    }

    func acceptLogStatus(_ message: Message) {
        guard let job = logJob, state.glassesLogs == .preparing, message.type == 17 else { return }
        do {
            let object = try message.object()
            guard object["cmd"] as? String == "start_log_task_ack" else { return }
            guard let payload = try object.nested("payload"), let result = payload["value"] as? Int
            else { throw WireError.malformed }
            switch result {
            case 0:
                guard let id = (payload["data"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                    !id.isEmpty
                else { throw WireError.malformed }
                job.transferID = id
                log("Glasses finished compressing diagnostics")
                try startDownloadIfReady(job)
            case 1: log("Glasses are compressing diagnostics")
            case 2: finishGlassesLogs(.failed("There isn’t enough storage on the glasses."))
            case 3: finishGlassesLogs(.failed("The glasses couldn’t compress the logs."))
            default: finishGlassesLogs(.failed("The glasses couldn’t prepare logs (code \(result))."))
            }
        } catch {
            finishGlassesLogs(.failed("The glasses sent an invalid diagnostic file description."))
        }
    }

    private func startDownloadIfReady(_ job: GlassesLogJob) throws {
        guard let offer = job.offer, offer.id == job.transferID, job.receiver == nil else { return }
        let receiver = try FileReceiver(offer)
        job.receiver = receiver
        state.glassesLogs = .receiving(0, Int(offer.size))
        guard sendTransfer(.ack(offer.id), on: job.link), sendTransfer(receiver.next, on: job.link) else {
            finishGlassesLogs(.failed("Couldn’t start the diagnostic download."))
            return
        }
        waitForLogRange(job)
        log("Started downloading \(offer.size) bytes of glasses diagnostics")
    }

    func acceptLogTransfer(_ packet: Transfer, on link: Link) {
        guard let job = logJob else { return }
        do {
            switch packet {
            case .offer(let offer) where offer.bus == 11 && state.glassesLogs == .preparing:
                guard job.transferID == nil || job.transferID == offer.id else { return }
                job.offer = offer
                job.link = link
                log("Received diagnostic file offer")
                try startDownloadIfReady(job)
            case .cancel(let id, _), .done(let id, .some):
                guard job.transferID == id else { return }
                finishGlassesLogs(.failed("The glasses stopped sending diagnostics."))
            case .data(let part, let bytes) where job.transferID == part.id:
                let previous = job.receiver?.count
                guard let reply = try job.receiver?.receive(part, bytes: bytes), let receiver = job.receiver,
                    receiver.count != previous
                else { return }
                job.link = link
                guard sendTransfer(reply, on: link) else {
                    finishGlassesLogs(.failed("Couldn’t send the diagnostic transfer reply."))
                    return
                }
                if receiver.completion != nil {
                    guard let data = receiver.verified else {
                        finishGlassesLogs(.failed("Diagnostic file checksum mismatch."))
                        return
                    }
                    job.timeout.cancel()
                    job.receiver = nil
                    state.glassesLogs = .inspecting
                    inspectLogFile(data, job: job)
                } else {
                    state.glassesLogs = .receiving(receiver.count, Int(receiver.file.size))
                    waitForLogRange(job)
                }
            default: break
            }
        } catch {
            stopLogTransfer()
            finishGlassesLogs(.failed("The glasses sent an invalid diagnostic file or byte range."))
        }
    }

    private func inspectLogFile(_ data: Data, job: GlassesLogJob) {
        guard let connection = device?.id else {
            disconnectGlassesLogs()
            return
        }
        let id = job.id
        job.inspection = Task.detached(priority: .utility) { [weak self] in
            let records: [TraceRecord]
            do { records = try LogArchive.inspect(data, connection: connection) } catch {
                guard !Task.isCancelled else { return }
                records = [
                    TraceRecord(
                        id: UUID(), time: .now, connection: connection, kind: .omitted,
                        text: "Unsupported or invalid diagnostic archive", size: data.count)
                ]
            }
            await self?.completeInspection(id, connection: connection, count: data.count, records: records)
        }
    }

    private func completeInspection(_ id: UUID, connection: UUID, count: Int, records: [TraceRecord]) {
        guard let job = logJob, job.id == id, device?.id == connection else { return }
        if state.mac.logs, job.forwarding { record(.deviceLogs(records)) }
        let included = records.filter { $0.kind == .deviceLog }.count
        finishGlassesLogs(.verified(bytes: count, included: included, excluded: records.count - included))
    }

    private func finishGlassesLogs(_ outcome: GlassesLogs) {
        logJob = nil
        state.glassesLogs = outcome
        switch outcome {
        case .verified(let bytes, _, _): log("Verified \(bytes) bytes of glasses diagnostics")
        case .failed(let message): log(message)
        case .idle: log("Cancelled glasses diagnostics")
        default: break
        }
        publish()
    }
}
