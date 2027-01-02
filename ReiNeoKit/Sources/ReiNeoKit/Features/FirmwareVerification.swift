import Foundation

/// Only an outstanding query can consume a reply. Duplicates during a delay do not count as new observations.
enum FirmwareProbe: Sendable {
    case idle, confirmIdle
    case version, confirmVersion(StrixVersion)
    case installed

    var isIdleQuery: Bool {
        switch self {
        case .idle, .confirmIdle: true
        default: false
        }
    }
}

extension GlassesRuntime {
    // A missing start reply or repeated send failures leave the result of the transfer unknown.
    // Keep serving explicit requests, but never replay the start command or the last slice.
    func recoverFirmwareTransfer(_ job: FirmwareJob) {
        job.pendingSlices.removeAll()
        job.recoveryRetries = 0
        state.firmwareUpdate.phase = .recovering
        armFirmwareTimeout(.seconds(120))
        queryFirmware(.idle, job: job)
    }

    private func retryFirmwareRecovery(_ job: FirmwareJob) {
        let delays: [Duration] = [.seconds(5), .seconds(15), .seconds(30)]
        scheduleFirmwareProbe(.idle, job: job, after: delays[min(job.recoveryRetries, delays.count - 1)])
        job.recoveryRetries += 1
    }

    func beginFirmwareVerification(_ job: FirmwareJob, target: StrixVersion, waitForRestart: Bool) {
        let seconds: TimeInterval = 300
        defaults.set(
            ["version": target.display, "deadline": Date.now.addingTimeInterval(seconds)],
            forKey: FirmwareJob.verificationKey(job.peer))
        job.expectedVersion = target
        job.package = nil
        job.pendingSlices.removeAll()
        job.inDisconnectGrace = false
        job.cancelProbe()
        armFirmwareTimeout(.seconds(seconds))
        state.firmwareUpdate.phase = waitForRestart ? .installing : .verifying
        if waitForRestart {
            log("Waiting for the glasses to restart after the firmware transfer")
        } else {
            queryFirmware(.installed, job: job)
        }
    }

    func verifyFirmwareAfterRestart(_ device: DeviceSession) {
        if let job = firmwareJob {
            guard job.peer == device.peer.id else {
                failFirmware("Reconnect the same glasses to check the installed version.")
                return
            }
            if state.firmwareUpdate.phase == .recovering {
                queryFirmware(.idle, job: job)
                return
            }
            guard job.connection == nil, job.expectedVersion != nil else { return }
            job.connection = device.id
            state.firmwareUpdate.phase = .verifying
            queryFirmware(.installed, job: job)
            return
        }

        let key = FirmwareJob.verificationKey(device.peer.id)
        guard let saved = defaults.object(forKey: key) else { return }
        let job = FirmwareJob(device)
        firmwareJob = job
        // Previous builds kept only the target. Give that record a deadline once, on first use.
        if let raw = saved as? String, let target = StrixVersion(raw) {
            beginFirmwareVerification(job, target: target, waitForRestart: false)
            return
        }
        guard let record = saved as? [String: Any], let raw = record["version"] as? String,
            let target = StrixVersion(raw), let deadline = record["deadline"] as? Date
        else {
            failFirmware("The saved firmware check is invalid. Check the system status.")
            return
        }
        job.expectedVersion = target
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else {
            failFirmware("The time to reconnect and check the installed version has expired.")
            return
        }
        state.firmwareUpdate.phase = .verifying
        armFirmwareTimeout(.seconds(remaining))
        queryFirmware(.installed, job: job)
    }

    private func scheduleFirmwareProbe(
        _ probe: FirmwareProbe, job: FirmwareJob, after delay: Duration, attempt: Int = 1
    ) {
        job.probe = nil
        job.probeTimer.arm(after: delay) { [weak self, id = job.id] in
            await self?.retryFirmwareProbe(probe, id: id, attempt: attempt)
        }
    }

    private func retryFirmwareProbe(_ probe: FirmwareProbe, id: UUID, attempt: Int) {
        guard !Task.isCancelled, let job = firmwareJob, job.id == id else { return }
        queryFirmware(probe, job: job, attempt: attempt)
    }

    private func queryFirmware(_ probe: FirmwareProbe, job: FirmwareJob, attempt: Int = 1) {
        guard let device, device.isReady, job.connection == device.id, job.peer == device.peer.id,
            let end = job.timeout.end
        else { return }
        let now = ContinuousClock.now
        if end <= now {
            expireFirmware(job.id)
            return
        }
        if attempt == 1 {
            // Each recovery version read shares a 35-second window across all its attempts.
            job.readDeadline = job.expectedVersion == nil ? min(end, now + .seconds(35)) : end
        } else if now >= job.readDeadline {
            retryFirmwareRecovery(job)
            return
        }
        job.probe = probe
        job.requestedAt = now
        guard send(9, Message(type: probe.isIdleQuery ? 11 : 1).encoded) != nil else {
            retryFirmwareRead(job, probe: probe, attempt: attempt)
            return
        }
        let responseEnd = min(job.readDeadline, now + .seconds(probe.isIdleQuery ? 10 : 30))
        job.probeTimer.arm(at: responseEnd) { [weak self, id = job.id] in
            await self?.firmwareReadTimedOut(id, attempt: attempt)
        }
    }

    private func firmwareReadTimedOut(_ id: UUID, attempt: Int) {
        guard !Task.isCancelled, let job = firmwareJob, job.id == id, let probe = job.probe else { return }
        retryFirmwareRead(job, probe: probe, attempt: attempt)
    }

    private func retryFirmwareRead(_ job: FirmwareJob, probe: FirmwareProbe, attempt: Int) {
        job.probe = nil
        let limit = job.expectedVersion == nil ? 3 : 5
        let remaining = ContinuousClock.now.duration(to: job.readDeadline)
        if !probe.isIdleQuery, remaining > .zero, attempt < limit {
            let delay = Duration.seconds([2, 5, 3, 3][attempt - 1])
            scheduleFirmwareProbe(probe, job: job, after: min(remaining, delay), attempt: attempt + 1)
        } else if job.expectedVersion == nil {
            retryFirmwareRecovery(job)
        } else if job.lastMismatch == nil {
            expireFirmware(job.id)
        }
    }

    func receiveFirmwareProbe(_ event: FirmwareEvent, job: FirmwareJob) {
        guard let probe = job.probe, ContinuousClock.now < job.readDeadline else { return }
        switch (probe, event) {
        case (.idle, .idle(true)):
            scheduleFirmwareProbe(.confirmIdle, job: job, after: .seconds(1))
        case (.confirmIdle, .idle(true)):
            queryFirmware(.version, job: job)
        case (.idle, .idle(false)), (.confirmIdle, .idle(false)):
            retryFirmwareRecovery(job)
        case (.version, .version(let raw)), (.confirmVersion, .version(let raw)), (.installed, .version(let raw)):
            job.cancelProbe()
            guard let version = StrixVersion(raw) else {
                finishFirmware(.unconfirmed, "The glasses reported an unrecognized system version")
                return
            }
            state.firmwareUpdate.currentVersion = version.display
            switch probe {
            case .version:
                scheduleFirmwareProbe(.confirmVersion(version), job: job, after: .seconds(1))
            case .confirmVersion(let first):
                guard version == first else {
                    retryFirmwareRecovery(job)
                    return
                }
                guard version == state.firmwareUpdate.release?.target else {
                    failFirmware("The glasses didn’t install the update. Check for updates again.")
                    return
                }
                beginFirmwareVerification(job, target: version, waitForRestart: false)
            case .installed:
                if version == job.expectedVersion {
                    finishFirmware(.installed, "Confirmed the installed firmware version")
                } else if version == job.lastMismatch {
                    failFirmware("The glasses didn’t report the expected version after restarting. Check the system status.")
                } else {
                    job.lastMismatch = version
                    job.mismatchCount += 1
                    if job.mismatchCount < 3 {
                        scheduleFirmwareProbe(.installed, job: job, after: .seconds(3))
                    }
                }
            default: break
            }
        default: break
        }
    }
}
