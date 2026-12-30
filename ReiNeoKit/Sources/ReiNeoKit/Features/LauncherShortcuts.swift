import Foundation

public enum LauncherShortcuts: Equatable, Sendable {
    case idle, reading
    case available([LauncherShortcut])
    case failed(String)
}

/// This exchange is scoped to one listing. No app session, drawing scope or keepalive is needed.
final class ShortcutRead {
    enum Stage: UInt16 {
        case hello = 1
        case ready = 2
        case list = 0x0805
    }

    var stage = Stage.hello
    var limit = SLPLauncher.bootstrapLimit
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

    private func sendShortcutRequest(_ stage: ShortcutRead.Stage, read: ShortcutRead) {
        shortcutSequence = shortcutSequence == .max ? 1 : shortcutSequence + 1
        let request = SLPRecord(
            kind: .request, lane: .control, opcode: stage.rawValue, request: shortcutSequence,
            body: stage == .hello ? SLPLauncher.hello : Data())
        read.stage = stage
        read.assembly = SLPAssembly()
        do {
            guard request.encodedSize <= read.limit, send(26, try request.encoded()) != nil else {
                finishShortcutRead(.failed("Couldn’t request shortcuts from your glasses."))
                return
            }
        } catch {
            finishShortcutRead(.failed("Couldn’t prepare the request for shortcuts."))
            return
        }
        read.timeout?.cancel()
        read.timeout = Task { [weak self, sequence = shortcutSequence] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            await self?.expireShortcutRead(sequence)
        }
    }

    func expireShortcutRead(_ sequence: UInt32) {
        guard shortcutRead != nil, sequence == shortcutSequence else { return }
        finishShortcutRead(.failed("Your glasses didn’t respond in time."))
        publish()
    }

    func receiveShortcutRecord(_ record: SLPRecord) {
        guard let read = shortcutRead, record.request == shortcutSequence,
            record.opcode == read.stage.rawValue, record.session == 0, record.scope == 0, record.lane == .control
        else { return }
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
            guard record.encodedSize <= read.limit,
                (record.fragment?.total ?? 0) <= 131_072
            else { throw WireError.tooLarge }
            guard let response = try read.assembly.receive(record) else { return }
            switch read.stage {
            case .hello:
                read.limit = try SLPLauncher.recordLimit(response.body)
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
