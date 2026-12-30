import Foundation

public enum LauncherShortcuts: Equatable, Sendable {
    case idle, reading
    case available([LauncherShortcut])
    case failed(String)
}

/// This exchange ends with one listing. It never opens an app session or drawing scope.
final class ShortcutRead {
    enum Stage: UInt16 {
        case hello = 1
        case ready = 2
        case list = 0x0805
    }

    var stage = Stage.hello
    var request: UInt32 = 0
    var limits: SLPLauncher.Limits?
    var recordLimit: Int { limits?.recordSize ?? SLPLauncher.bootstrapLimit }
    var assembly = SLPAssembly()
    var timeout: Task<Void, Never>?
}

extension GlassesRuntime {
    public func readLauncherShortcuts() {
        guard device?.isReady == true, shortcutRead == nil else { return }
        let read = ShortcutRead()
        shortcutRead = read
        state.launcherShortcuts = .reading
        sendShortcutRequest(.hello, read: read)
        publish()
    }

    private func nextShortcutRequest() -> UInt32 {
        shortcutSequence = shortcutSequence == .max ? 1 : shortcutSequence + 1
        return shortcutSequence
    }

    private func sendShortcutRequest(_ stage: ShortcutRead.Stage, read: ShortcutRead) {
        let request = SLPRecord(
            kind: .request, lane: .control, opcode: stage.rawValue, request: nextShortcutRequest(),
            body: stage == .hello ? SLPLauncher.hello : Data())
        read.stage = stage
        read.request = request.request
        read.assembly = SLPAssembly()
        do {
            guard request.encodedSize <= read.recordLimit, send(26, try request.encoded()) != nil else {
                finishShortcutRead(.failed("Couldn’t request shortcuts from your glasses."))
                return
            }
        } catch {
            finishShortcutRead(.failed("Couldn’t prepare the request for shortcuts."))
            return
        }
        read.timeout?.cancel()
        let deadline = ContinuousClock.now.advanced(by: read.limits?.timeout ?? SLPLauncher.timeout)
        let interval = stage == .list ? read.limits?.pingInterval : nil
        read.timeout = Task { [weak self, sequence = request.request] in
            do {
                while let interval, ContinuousClock.now.advanced(by: interval) < deadline {
                    try await Task.sleep(for: interval)
                    guard !Task.isCancelled, ContinuousClock.now < deadline else { break }
                    await self?.pingDuringRead(sequence)
                }
                try await Task.sleep(until: deadline, clock: .continuous)
                await self?.expireShortcutRead(sequence)
            } catch { return }
        }
    }

    private func pingDuringRead(_ sequence: UInt32) {
        guard shortcutRead?.request == sequence, !Task.isCancelled else { return }
        let ping = SLPRecord(kind: .request, lane: .control, opcode: 4, request: nextShortcutRequest())
        do {
            send(26, try ping.encoded())
        } catch {
            log("Couldn’t prepare a shortcut ping")
        }
    }

    func expireShortcutRead(_ sequence: UInt32) {
        guard shortcutRead?.request == sequence else { return }
        finishShortcutRead(.failed("Your glasses didn’t respond in time."))
        publish()
    }

    func receiveShortcutRecord(_ record: SLPRecord, on link: Link) throws {
        guard let read = shortcutRead, record.session == 0, record.scope == 0, record.lane == .control
        else { return }
        if record.kind == .request, record.opcode == 4 {
            guard read.stage == .list, record.request != 0, record.status == 0,
                record.fragment == nil, record.body.isEmpty
            else { return }
            let reply = SLPRecord(kind: .response, lane: .control, opcode: 4, request: record.request)
            send(26, try reply.encoded(), on: link)
            return
        }
        guard record.request == read.request, record.opcode == read.stage.rawValue else { return }
        if record.kind == .cancel {
            finishShortcutRead(.failed("Your glasses canceled the request."))
            return
        }
        guard record.kind == .response else { return }
        if read.stage == .hello, record.status == 13 {
            finishShortcutRead(.failed("The glasses and iPhone couldn’t agree on a shortcut format."))
            return
        }
        guard record.status == 0 else {
            finishShortcutRead(.failed("Your glasses declined the request (code \(record.status))."))
            return
        }
        do {
            guard record.encodedSize <= read.recordLimit,
                (record.fragment?.total ?? 0) <= 131_072
            else { throw WireError.tooLarge }
            guard let response = try read.assembly.receive(record) else { return }
            switch read.stage {
            case .hello:
                read.limits = try SLPLauncher.limits(response.body)
                sendShortcutRequest(.ready, read: read)
            case .ready:
                guard response.body.isEmpty else { throw WireError.malformed }
                sendShortcutRequest(.list, read: read)
            case .list:
                let entries = try SLPLauncher.shortcuts(response.body)
                finishShortcutRead(.available(entries))
                log("Read \(entries.count) launcher shortcuts")
            }
        } catch WireError.unsupported {
            finishShortcutRead(.failed("These glasses don’t support reading shortcuts."))
        } catch {
            finishShortcutRead(.failed("Your glasses sent an invalid response."))
        }
    }

    func finishShortcutRead(_ result: LauncherShortcuts) {
        shortcutRead?.timeout?.cancel()
        shortcutRead = nil
        state.launcherShortcuts = result
        if case .failed(let reason) = result { log(reason) }
    }
}
