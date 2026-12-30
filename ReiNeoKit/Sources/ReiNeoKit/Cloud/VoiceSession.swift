import Foundation
import Network

enum VoicePlan: Equatable, Sendable {
    case translation(CaptionSettings)
    case assistant(String)
    case recognition(String)
    case answers(language: String, streaming: Bool)
    case lifeLog(language: String, task: String)
    case rewind(language: String, task: String)

    var language: String {
        switch self {
        case .translation(let settings): settings.source
        case .rewind(let language, _): language
        case .assistant(let value), .recognition(let value), .lifeLog(let value, _), .answers(let value, _): value
        }
    }
}

struct TranslationRoute: Sendable {
    let origin: APIOrigin
    let engine: TranslationEngine

    init(capabilities: Data, route: Data, mode: String = "TRANSLATION") throws {
        let options = try CloudAccount.response(capabilities, business: true, failure: .invalidResponse)
        let selected: String?
        switch options["default"] {
        case let vendor as String: selected = vendor
        case let byMode as [String: Any]: selected = byMode[mode] as? String
        default: throw CloudError.invalidResponse
        }
        guard let vendor = selected, !vendor.isEmpty,
            vendor == vendor.trimmingCharacters(in: .whitespacesAndNewlines)
        else { throw CloudError.invalidResponse }
        if let engines = options["engines"] as? [String], !engines.contains(vendor) {
            throw CloudError.invalidResponse
        }
        let resolved = try CloudAccount.response(route, business: true, failure: .invalidResponse)
        guard let destinations = resolved["translationEndpoint"] as? [String], let destination = destinations.first
        else {
            throw CloudError.invalidResponse
        }
        origin = try APIOrigin(destination)
        let access: TranslationEngine.Access
        switch resolved["accessMode"] as? String {
        case "DIRECT": access = .direct
        case "BACKFLOW": access = .backflow
        default: throw CloudError.invalidResponse
        }
        let token = resolved["routeToken"] as? String ?? ""
        guard access == .direct || !token.isEmpty else { throw CloudError.invalidResponse }
        engine = TranslationEngine(vendor: vendor, access: access, token: token)
    }
}

struct VoiceEndpoint: Sendable {
    let request: URLRequest
    let wire: VoiceWire
}

typealias VoiceReceiver = @Sendable (VoiceEvent) async -> Void

struct VoiceClient: Sendable {
    var run: @Sendable (VoicePlan, String, AudioFeed, @escaping VoiceReceiver) async throws -> Void

    static func live(_ cloud: RayNeoCloud) -> Self {
        Self { plan, model, feed, receive in
            var network: String?
            if case .translation = plan {
                let monitor = NWPathMonitor()
                defer { monitor.cancel() }
                var paths = monitor.makeAsyncIterator()
                guard let path = await paths.next(), path.status == .satisfied else {
                    throw CloudError.serviceUnavailable
                }
                if path.usesInterfaceType(.wifi) {
                    network = "WIFI"
                } else if path.usesInterfaceType(.cellular) {
                    network = "CELLULAR"
                } else {
                    network = "OTHER"
                }
            }
            try Task.checkCancellation()
            let endpoint = try await cloud.prepareVoice(plan, model: model, network: network)
            try Task.checkCancellation()
            guard feed.isOpen else { throw CancellationError() }
            let task = RejectRedirects.session.webSocketTask(with: endpoint.request)
            task.maximumMessageSize = 1024 * 1024
            let socket = VoiceSocket(
                send: { try await task.send(.data($0)) },
                receive: {
                    guard case .data(let bytes) = try await task.receive() else { throw VoiceFailure.badReply }
                    return bytes
                }, close: { task.cancel(with: .goingAway, reason: nil) },
                ping: {
                    let pong = AsyncStream<Bool>.makeStream()
                    task.sendPing { error in
                        pong.continuation.yield(error == nil)
                        pong.continuation.finish()
                    }
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        group.addTask {
                            var replies = pong.stream.makeAsyncIterator()
                            guard await replies.next() == true else { throw VoiceFailure.disconnected }
                        }
                        group.addTask {
                            try await Task.sleep(for: .seconds(10))
                            throw VoiceFailure.timedOut
                        }
                        try await group.next()
                        group.cancelAll()
                    }
                })
            task.resume()
            do {
                try await socket.run(endpoint.wire, feed: feed, receiveEvent: receive)
            } catch is URLError {
                if Task.isCancelled { throw CancellationError() }
                throw VoiceFailure.disconnected
            }
        }
    }
}

struct VoiceSocket: Sendable {
    var send: @Sendable (Data) async throws -> Void
    var receive: @Sendable () async throws -> Data
    var close: @Sendable () -> Void
    var ping: (@Sendable () async throws -> Void)?

    func run(
        _ wire: VoiceWire, feed: AudioFeed, handshakeTimeout: Duration = .seconds(8),
        pingInterval: Duration = .seconds(15), receiveEvent: @escaping VoiceReceiver
    ) async throws {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await exchangeConfiguration(wire, timeout: handshakeTimeout)
            guard !Task.isCancelled, feed.isOpen else {
                close()
                throw CancellationError()
            }
            await receiveEvent(.ready)
            try await withThrowingTaskGroup(of: Bool.self) { tasks in
                // Close the socket before waiting for cancellation of an outstanding receive.
                defer {
                    tasks.cancelAll()
                    close()
                }
                tasks.addTask {
                    var index = 0
                    var samples = feed.makeAsyncIterator()
                    while let sample = try await samples.nextSample() {
                        try Task.checkCancellation()
                        guard feed.canRead else { break }
                        index += 1
                        try await send(
                            wire.audio(sample.bytes, index: index, activity: sample.activity, last: sample.last))
                    }
                    try Task.checkCancellation()
                    if let end = wire.finish() { try await send(end) }
                    // The microphone can close before the answer arrives.
                    return false
                }
                tasks.addTask {
                    while !Task.isCancelled {
                        let events = try wire.events(await receive())
                        for event in events where event != .ready {
                            try Task.checkCancellation()
                            await receiveEvent(event)
                            if event == .finished { return true }
                        }
                    }
                    throw CancellationError()
                }
                if let ping {
                    tasks.addTask {
                        while !Task.isCancelled {
                            try await Task.sleep(for: pingInterval)
                            try await ping()
                            try Task.checkCancellation()
                            await receiveEvent(.pong)
                        }
                        throw CancellationError()
                    }
                }
                while let finished = try await tasks.next() {
                    if finished { return }
                }
            }
        } onCancel: {
            close()
        }
    }

    private func exchangeConfiguration(_ wire: VoiceWire, timeout: Duration) async throws {
        try await withThrowingTaskGroup(of: Void.self) { tasks in
            tasks.addTask {
                try await send(wire.config())
                // Live Rewind starts replying only after it receives the buffered audio.
                if case .rewind = wire.service { return }
                while !Task.isCancelled {
                    let events = try wire.events(await receive())
                    if events.contains(.ready) { return }
                    if events.contains(.finished) { throw VoiceFailure.rejected }
                }
                throw CancellationError()
            }
            tasks.addTask {
                try await Task.sleep(for: timeout)
                throw VoiceFailure.timedOut
            }
            do { try await tasks.next() } catch {
                close()
                throw error
            }
            tasks.cancelAll()
        }
    }
}
