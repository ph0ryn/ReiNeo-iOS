import Foundation

extension GlassesRuntime {
    /// MFi drains one chunk per stream through OutputStream. BLE shares eight unacknowledged
    /// frames across every stream. A switch waits for the old path to drain first.
    func pumpMuseDownloads() {
        guard let museLink else { return }
        let link = preferredMuseLink
        for pipe in museLink.streams.values where pipe.socket != nil && !pipe.remoteClosed {
            var slots =
                8
                - museLink.streams.values.reduce(0) { count, stream in
                    count + stream.pending.values.filter { $0.link == .ble }.count
                }
            if pipe.incoming?.end == true, pipe.incoming?.bytes.isEmpty == true {
                if pipe.pending.isEmpty {
                    sendMuse(.close(pipe.key.id, 0))
                    closeMuse(pipe)
                }
                continue
            }
            guard !pipe.pending.values.contains(where: { $0.link != link }) else { continue }
            if link == .ble && slots <= 0 || link == .mfi && !pipe.pending.isEmpty { continue }
            let limit = link == .ble ? 969 : 1024
            if var input = pipe.incoming {
                let chunk = Data(input.bytes.prefix(limit))
                guard !chunk.isEmpty, pipe.lastDownload < UInt32.max else {
                    closeMuse(pipe, error: 2)
                    continue
                }
                let packet = Muse.data(pipe.key.id, pipe.lastDownload + 1, chunk)
                guard let number = sendMuse(packet, on: link, tracking: true) else {
                    closeMuse(pipe, error: 2)
                    continue
                }
                input.bytes.removeFirst(chunk.count)
                pipe.incoming = input.bytes.isEmpty && !input.end ? nil : input
                pipe.lastDownload += 1
                let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                pipe.pending[number] = MuseTunnel.Receipt(link: link, deadline: deadline)
                if pipe.pending.count == 1 { setMuseDeadline(pipe, at: deadline) }
                if link == .ble { slots -= 1 }
            }
            if pipe.incoming == nil, link == .ble ? slots > 0 : pipe.pending.isEmpty {
                readMuseSocket(pipe, maximum: limit)
            }
        }
    }

    private func readMuseSocket(_ pipe: MuseTunnel, maximum: Int) {
        guard pipe.download == nil, let socket = pipe.socket else { return }
        pipe.download = Task { [weak self, key = pipe.key] in
            do {
                let input = try await socket.read(maximum: maximum)
                await self?.receivedMuseBytes(input, key: key)
            } catch {
                if !Task.isCancelled { await self?.museSocketFailed(key) }
            }
        }
    }

    private func receivedMuseBytes(_ input: MuseRead, key: MuseTunnel.Key) {
        guard let pipe = musePipe(key) else { return }
        pipe.download = nil
        pipe.incoming = input
        pumpMuseDownloads()
    }

    func completeMuseWrite(_ number: UInt16, on link: Link) {
        guard let pipes = museLink?.streams.values,
            let pipe = pipes.first(where: { $0.pending[number]?.link == link }),
            let receipt = pipe.pending.removeValue(forKey: number)
        else { return }
        if !pipe.remoteClosed, receipt.deadline == pipe.expiry.end {
            let next = pipe.pending.values.lazy.map(\.deadline).min()
            if next != receipt.deadline { setMuseDeadline(pipe, at: next) }
        }
        pumpMuseDownloads()
    }

    func lostMuseAccessory() {
        if pendingMuseReady == .mfi { pendingMuseReady = nil }
        guard let museLink else { return }
        if museLink.refreshLink == .mfi {
            museLink.refreshing.removeAll()
            museLink.refreshLink = nil
        }
        for pipe in museLink.streams.values where pipe.pending.values.contains(where: { $0.link == .mfi }) {
            closeMuse(pipe, error: 2)
        }
        pumpMuseDownloads()
    }
}
