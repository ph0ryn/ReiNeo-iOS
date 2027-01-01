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

    static func vendor(_ options: [String: Any], mode: String) throws -> String {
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
        return vendor
    }

    init(vendor: String, resolved: [String: Any]) throws {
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

struct VoiceTrace: Sendable {
    enum Phase: String { case config, send, receive, ping, close }

    private let start = ContinuousClock.now
    private weak var runtime: GlassesRuntime?

    init(_ runtime: GlassesRuntime) { self.runtime = runtime }

    func failure(
        _ error: Error, during phase: Phase, close: URLSessionWebSocketTask.CloseCode = .invalid, http: Int? = nil
    ) async {
        guard !Task.isCancelled else { return }
        let elapsed = start.duration(to: .now).components
        let ms = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
        let ns = error as NSError
        // NSError can contain arbitrary domains, descriptions, failing URLs and credentials.
        let domain: String
        switch ns.domain {
        case NSURLErrorDomain, NSPOSIXErrorDomain, NSCocoaErrorDomain, NSOSStatusErrorDomain: domain = ns.domain
        default:
            switch error {
            case is VoiceFailure: domain = "VoiceFailure"
            case is CloudError: domain = "CloudError"
            case is WireError: domain = "WireError"
            case is AudioFeed.FeedError: domain = "AudioFeed"
            case is NWError: domain = "NWError"
            default: domain = "other"
            }
        }
        let stage = close == .invalid ? phase : .close
        var text = "Voice failure phase=\(stage.rawValue) elapsedMs=\(ms) domain=\(domain) code=\(ns.code)"
        if error as? VoiceFailure == .nonBinary { text += " reply=nonBinary" }
        if close != .invalid { text += " operation=\(phase.rawValue) close=\(close.rawValue)" }
        if let http { text += " http=\(http)" }
        await runtime?.log(text, includeConnection: false)
    }
}

struct VoiceClient: Sendable {
    var run: @Sendable (VoicePlan, String, AudioFeed, UUID?, VoiceTrace, @escaping VoiceReceiver) async throws -> Void

    static func live(_ cloud: RayNeoCloud) -> Self {
        Self { plan, model, feed, retryGroup, trace, receive in
            let endpoint: VoiceEndpoint
            do {
                let network = try await networkType(for: plan)
                try Task.checkCancellation()
                endpoint = try await cloud.prepareVoice(plan, model: model, network: network, retryGroup: retryGroup)
            } catch {
                await trace.failure(error, during: .config)
                throw error
            }
            try Task.checkCancellation()
            guard feed.isOpen else { throw CancellationError() }
            let task = RejectRedirects.session.webSocketTask(with: endpoint.request)
            task.maximumMessageSize = 1024 * 1024
            let socket = VoiceSocket(
                send: { try await task.send(.data($0)) },
                receive: {
                    guard case .data(let bytes) = try await task.receive() else { throw VoiceFailure.nonBinary }
                    return bytes
                }, close: { task.cancel(with: .goingAway, reason: nil) },
                ping: { try await ping(task) },
                status: { (task.closeCode, (task.response as? HTTPURLResponse)?.statusCode) })
            task.resume()
            try await socket.run(endpoint.wire, feed: feed, trace: trace, receiveEvent: receive)
        }
    }

    private static func networkType(for plan: VoicePlan) async throws -> String? {
        guard case .translation = plan else { return nil }
        let monitor = NWPathMonitor()
        defer { monitor.cancel() }
        var paths = monitor.makeAsyncIterator()
        guard let path = await paths.next(), path.status == .satisfied else {
            throw CloudError.serviceUnavailable
        }
        if path.usesInterfaceType(.wifi) { return "WIFI" }
        if path.usesInterfaceType(.cellular) { return "CELLULAR" }
        return "OTHER"
    }

    private static func ping(_ task: URLSessionWebSocketTask) async throws {
        let pong = AsyncThrowingStream<Void, Error>.makeStream()
        task.sendPing { error in pong.continuation.finish(throwing: error) }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                var replies = pong.stream.makeAsyncIterator()
                _ = try await replies.next()
                try Task.checkCancellation()
            }
            group.addTask {
                try await Task.sleep(for: .seconds(10))
                throw VoiceFailure.timedOut
            }
            try await group.next()
            group.cancelAll()
        }
    }
}

struct VoiceSocket: Sendable {
    var send: @Sendable (Data) async throws -> Void
    var receive: @Sendable () async throws -> Data
    var close: @Sendable () -> Void
    var ping: (@Sendable () async throws -> Void)?
    var status: @Sendable () -> (URLSessionWebSocketTask.CloseCode, Int?) = { (.invalid, nil) }

    private struct FailedOperation: Error {
        let phase: VoiceTrace.Phase
        let cause: Error
        let close: URLSessionWebSocketTask.CloseCode
        let http: Int?
    }

    private func failure(_ error: Error, during phase: VoiceTrace.Phase) -> FailedOperation {
        // Snapshot before cancelling sibling operations or sending our own goingAway.
        let (code, http) = status()
        return FailedOperation(phase: phase, cause: error, close: code, http: http)
    }

    func run(
        _ wire: VoiceWire, feed: AudioFeed, handshakeTimeout: Duration = .seconds(8),
        pingInterval: Duration = .seconds(15), trace: VoiceTrace? = nil, receiveEvent: @escaping VoiceReceiver
    ) async throws {
        do {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await exchangeConfiguration(wire, timeout: handshakeTimeout)
                guard !Task.isCancelled, feed.isOpen else {
                    close()
                    throw CancellationError()
                }
                await receiveEvent(.ready)
                try await stream(wire, feed: feed, pingInterval: pingInterval, receiveEvent: receiveEvent)
            } onCancel: {
                close()
            }
        } catch let failure as FailedOperation {
            try Task.checkCancellation()
            await trace?.failure(failure.cause, during: failure.phase, close: failure.close, http: failure.http)
            throw failure.cause
        }
    }

    private func stream(
        _ wire: VoiceWire, feed: AudioFeed, pingInterval: Duration, receiveEvent: @escaping VoiceReceiver
    ) async throws {
        try await withThrowingTaskGroup(of: Bool.self) { tasks in
            // Close the socket before waiting for cancellation of an outstanding receive.
            defer {
                tasks.cancelAll()
                close()
            }
            tasks.addTask {
                do {
                    var index = 0
                    var samples = feed.makeAsyncIterator()
                    while let sample = try await samples.next() {
                        try Task.checkCancellation()
                        guard feed.canRead else { break }
                        index += 1
                        try await send(
                            wire.audio(sample.bytes, index: index, activity: sample.activity, last: sample.last))
                    }
                    try Task.checkCancellation()
                    if let end = wire.finish() { try await send(end) }
                    return false
                } catch { throw failure(error, during: .send) }
            }
            tasks.addTask {
                do {
                    while !Task.isCancelled {
                        let events = try wire.events(await receive())
                        for event in events where event != .ready {
                            try Task.checkCancellation()
                            await receiveEvent(event)
                            if event == .finished { return true }
                        }
                    }
                    throw CancellationError()
                } catch { throw failure(error, during: .receive) }
            }
            if let ping {
                tasks.addTask {
                    do {
                        while !Task.isCancelled {
                            try await Task.sleep(for: pingInterval)
                            try await ping()
                            try Task.checkCancellation()
                            await receiveEvent(.pong)
                        }
                        throw CancellationError()
                    } catch { throw failure(error, during: .ping) }
                }
            }
            while let finished = try await tasks.next() {
                if finished { return }
            }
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
                let problem = failure(error, during: .config)
                close()
                throw problem
            }
            tasks.cancelAll()
        }
    }
}
