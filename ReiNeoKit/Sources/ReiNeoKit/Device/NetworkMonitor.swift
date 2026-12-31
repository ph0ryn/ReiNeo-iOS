import Network

extension GlassesRuntime {
    static func networkChanges() -> AsyncStream<Bool> {
        AsyncStream(bufferingPolicy: .bufferingNewest(4)) { subscription in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in subscription.yield(path.status != .unsatisfied) }
            subscription.onTermination = { _ in monitor.cancel() }
            monitor.start(queue: .global(qos: .utility))
        }
    }
}
