import Foundation

public struct GlassesNetwork: Equatable, Sendable {
    public internal(set) var allowed: String?
    public internal(set) var requested: String?
    public internal(set) var active = 0
}

struct ForwardedRequest {
    let token: UUID
    let link: Link
    let task: Task<Void, Never>
}

extension GlassesRuntime {
    /// A denied request is never replayed. Permission applies to new requests for this exact site.
    public func allowSite(_ host: String) {
        guard state.connection.ready, host == state.network.requested else { return }
        stopNetworking()
        state.network.allowed = host
        publish()
    }

    public func revokeSite() {
        stopNetworking()
        publish()
    }

    func stopNetworking(on link: Link? = nil) {
        for (id, request) in networkRequests where link == nil || request.link == link {
            request.task.cancel()
            networkRequests[id] = nil
        }
        if link == nil { state.network = GlassesNetwork() }
        state.network.active = networkRequests.count
    }

    func networkReply(_ packet: ProxyEnvelope, on link: Link) throws -> Message? {
        guard let device, device.isReady else { return nil }
        if packet.isCancellation {
            guard let current = networkRequests.removeValue(forKey: packet.id) else {
                return try packet.failure(.invalid)
            }
            current.task.cancel()
            state.network.active = networkRequests.count
            return try packet.failure(.cancelled)
        }
        guard let host = packet.host else { return try packet.failure(.denied) }
        let isGameService = host == "games.rayneo.cn"
        guard isGameService || host == "rayneo.com" || host.hasSuffix(".rayneo.com") else {
            return try packet.failure(.denied)
        }
        let request: URLRequest
        do { request = try packet.request(allowing: [host]) } catch let error as ProxyFailure {
            return try packet.failure(error)
        }
        guard isGameService || state.network.allowed == host else {
            state.network.requested = host
            return try packet.failure(.denied)
        }
        guard networkRequests[packet.id] == nil else { return try packet.failure(.duplicate) }
        guard networkRequests.count < 4 else { return try packet.failure(.busy) }
        let token = UUID()
        let connection = device.id
        let task = Task { [weak self, proxySession] in
            let message: Message?
            do { message = try await packet.perform(request, using: proxySession) } catch { message = nil }
            guard !Task.isCancelled else { return }
            await self?.finishNetwork(message, id: packet.id, token: token, connection: connection)
        }
        networkRequests[packet.id] = ForwardedRequest(token: token, link: link, task: task)
        state.network.active = networkRequests.count
        return nil
    }

    private func finishNetwork(_ message: Message?, id: String, token: UUID, connection: UUID) {
        guard device?.id == connection, let request = networkRequests[id], request.token == token else { return }
        networkRequests[id] = nil
        state.network.active = networkRequests.count
        if let message {
            send(25, message.encoded, on: request.link)
        } else {
            log("Couldn’t encode the network response")
        }
        publish()
    }
}

extension ProxyEnvelope {
    @concurrent func perform(_ request: URLRequest, using session: URLSession) async throws -> Message {
        do {
            let (stream, response) = try await session.bytes(for: request)
            defer { stream.task.cancel() }
            guard let response = response as? HTTPURLResponse else { return try failure(.connection) }
            var content = Data()
            if method != "HEAD", response.statusCode != 204 {
                for try await byte in stream {
                    guard content.count < limit else { return try failure(.tooLarge) }
                    content.append(byte)
                }
            }
            var headers: [String: [String]] = [:]
            for (key, value) in response.allHeaderFields {
                if let name = key as? String, let text = value as? String {
                    headers[name, default: []].append(text)
                }
            }
            return try result(status: response.statusCode, headers: headers, body: content)
        } catch let error as URLError {
            switch error.code {
            case .cancelled: return try failure(.cancelled)
            case .timedOut: return try failure(.timeout)
            case .notConnectedToInternet, .networkConnectionLost: return try failure(.offline)
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot:
                return try failure(.tls)
            default: return try failure(.connection)
            }
        } catch is CancellationError { return try failure(.cancelled) } catch { return try failure(.internalError) }
    }
}
