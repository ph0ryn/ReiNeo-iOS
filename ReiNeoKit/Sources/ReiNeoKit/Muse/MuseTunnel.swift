import Foundation

/// The glasses can reuse a stream number. Socket callbacks are identified by the full key.
final class MuseTunnel {
    struct Key: Sendable, Equatable {
        let id: UInt32
        let generation = UUID()
    }

    struct Receipt {
        let link: Link
        let deadline: ContinuousClock.Instant
    }

    let key: Key
    let destination: MuseDestination
    var socket: (any MuseStream)?
    var opening: Task<Void, Never>?
    var expiry: Task<Void, Never>?
    var upload: Task<Void, Never>?
    var download: Task<Void, Never>?
    var outgoing: [Data] = []
    var incoming: MuseRead?
    var lastUpload: UInt32 = 0
    var lastDownload: UInt32 = 0
    var pending: [UInt16: Receipt] = [:]
    var remoteClosed = false

    init(id: UInt32, destination: MuseDestination) {
        key = Key(id: id)
        self.destination = destination
    }

    func stop() {
        expiry?.cancel()
        opening?.cancel()
        upload?.cancel()
        download?.cancel()
        socket?.cancel()
    }
}

extension GlassesRuntime {
    func handleMuseStream(_ message: Muse, on link: Link) {
        guard let museLink else { return }
        switch message {
        case .open(let id, _, let host, let port):
            // After an iPhone app restart, the glasses can reopen a stream without repeating ready.
            guard museLink.accepting, state.muse.online != false,
                let destination = MuseDestination(host, port: port)
            else {
                rejectMuseOpen(id, code: 1, on: link)
                return
            }
            if let current = museLink.streams[id] {
                guard current.destination == destination, !current.remoteClosed else {
                    closeMuse(current, error: 2)
                    return
                }
                if current.socket != nil { sendMuse(.opened(id, true), on: link) }
                return
            }
            guard museLink.streams.count < 4 else {
                rejectMuseOpen(id, code: 1, on: link)
                return
            }
            let pipe = MuseTunnel(id: id, destination: destination)
            museLink.streams[id] = pipe
            startMuseSocket(pipe)
        case .data(let id, let number, let data):
            guard let pipe = museLink.streams[id], !pipe.remoteClosed else { return }
            guard number > pipe.lastUpload else { return }
            // A gap corrupts the opaque TCP stream. End just this connection instead of splicing it.
            guard number == pipe.lastUpload + 1, pipe.socket != nil, pipe.outgoing.count < 64 else {
                closeMuse(pipe, error: 2)
                return
            }
            pipe.lastUpload = number
            pipe.outgoing.append(data)
            writeMuseSocket(pipe)
        case .close(let id, _):
            guard let pipe = museLink.streams[id] else { return }
            pipe.remoteClosed = true
            if pipe.outgoing.isEmpty {
                closeMuse(pipe)
            } else {
                setMuseDeadline(pipe, at: .now.advanced(by: .seconds(5)))
            }
        case .error(let id, _):
            if let pipe = museLink.streams[id] { closeMuse(pipe) }
        default: break
        }
    }

    func musePipe(_ key: MuseTunnel.Key) -> MuseTunnel? {
        guard let pipe = museLink?.streams[key.id], pipe.key == key else { return nil }
        return pipe
    }

    private func startMuseSocket(_ pipe: MuseTunnel) {
        setMuseDeadline(pipe, at: .now.advanced(by: .seconds(10)))
        pipe.opening = Task { [weak self, key = pipe.key, service = pipe.destination, museConnector] in
            do {
                let socket = try await museConnector.open(service)
                guard !Task.isCancelled, let self else {
                    socket.cancel()
                    return
                }
                await self.museConnected(socket, key: key)
            } catch {
                if !Task.isCancelled { await self?.museSocketFailed(key) }
            }
        }
    }

    private func museConnected(_ socket: any MuseStream, key: MuseTunnel.Key) {
        guard let pipe = musePipe(key) else {
            socket.cancel()
            return
        }
        pipe.opening = nil
        pipe.expiry?.cancel()
        pipe.socket = socket
        state.muse.openStreams += 1
        guard sendMuse(.opened(key.id, true)) != nil else {
            closeMuse(pipe)
            return
        }
        pumpMuseDownloads()
        publish()
    }

    private func rejectMuseOpen(_ id: UInt32, code: UInt16, on link: Link) {
        sendMuse(.opened(id, false), on: link)
        sendMuse(.error(id, code), on: link)
    }

    private func writeMuseSocket(_ pipe: MuseTunnel) {
        guard pipe.upload == nil, let socket = pipe.socket, let bytes = pipe.outgoing.first else { return }
        pipe.upload = Task { [weak self, key = pipe.key] in
            do {
                try await socket.send(bytes)
                await self?.uploadedMusePacket(key)
            } catch {
                if !Task.isCancelled { await self?.museSocketFailed(key) }
            }
        }
    }

    private func uploadedMusePacket(_ key: MuseTunnel.Key) {
        guard let pipe = musePipe(key) else { return }
        pipe.upload = nil
        pipe.outgoing.removeFirst()
        if pipe.remoteClosed && pipe.outgoing.isEmpty { closeMuse(pipe) } else { writeMuseSocket(pipe) }
    }

    func museSocketFailed(_ key: MuseTunnel.Key) {
        guard let pipe = musePipe(key) else { return }
        if pipe.socket == nil {
            rejectMuseOpen(key.id, code: 2, on: preferredMuseLink)
            closeMuse(pipe)
        } else {
            closeMuse(pipe, error: pipe.remoteClosed ? nil : 2)
        }
    }

    func setMuseDeadline(_ pipe: MuseTunnel, at instant: ContinuousClock.Instant?) {
        pipe.expiry?.cancel()
        guard let instant else { return }
        pipe.expiry = Task { [weak self, key = pipe.key] in
            do { try await Task.sleep(until: instant, clock: .continuous) } catch { return }
            await self?.expireMuseStream(key)
        }
    }

    private func expireMuseStream(_ key: MuseTunnel.Key) {
        if !Task.isCancelled { museSocketFailed(key) }
    }

    func closeMuse(_ pipe: MuseTunnel, error: UInt16? = nil) {
        guard musePipe(pipe.key) != nil else { return }
        museLink?.streams[pipe.key.id] = nil
        pipe.stop()
        if pipe.socket != nil { state.muse.openStreams -= 1 }
        if let error { sendMuse(.error(pipe.key.id, error)) }
        if pipe.pending.values.contains(where: { $0.link == .ble }) {
            // This stream no longer owns any slots. A sibling may be waiting without
            // an outstanding read or receipt of its own to restart it.
            pumpMuseDownloads()
        }
        publish()
    }

    func closeMuseStreams() {
        guard let museLink else { return }
        for pipe in museLink.streams.values { pipe.stop() }
        museLink.streams.removeAll()
        state.muse.openStreams = 0
    }
}
