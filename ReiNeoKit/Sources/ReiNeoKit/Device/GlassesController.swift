#if os(iOS)
import Foundation
import Network
import UIKit

/// One ordered inbound queue for both control and audio. The app delegate owns this controller.
@MainActor
public final class GlassesController {
    public let runtime = GlassesRuntime()
    private let events = AsyncStream<LinkEvent>.makeStream()
    private lazy var bluetooth = BluetoothLink(events: events.continuation)
    private lazy var accessory = AccessoryLink(events: events.continuation)
    private var location: WalkLocationSource?
    private var weatherLocation: WeatherLocationSource?
    private let weatherNetwork = NWPathMonitor()
    private var completions: [SpeechCompletion: UIBackgroundTaskIdentifier] = [:]
    private var receiving: Task<Void, Never>?
    private var writing: Task<Void, Never>?

    public init() {}

    deinit { weatherNetwork.cancel() }

    public func start(
        allowMigration: @escaping @MainActor () -> Bool,
        onSystemAccess: @escaping @MainActor () -> Void
    ) {
        guard receiving == nil else { return }
        weatherNetwork.pathUpdateHandler = { [events = events.continuation] path in
            events.yield(.weatherNetwork(path.status != .unsatisfied))
        }
        weatherNetwork.start(queue: .global(qos: .utility))
        for name in [UIApplication.significantTimeChangeNotification, NSNotification.Name.NSSystemTimeZoneDidChange] {
            NotificationCenter.default.addObserver(self, selector: #selector(clockChanged(_:)), name: name, object: nil)
        }
        writing = Task { [weak self, runtime] in
            for await command in runtime.output {
                guard let self else { break }
                run(command)
            }
        }
        receiving = Task { [weak self, runtime, stream = events.stream] in
            // During didFinishLaunching, scene-based apps always report background.
            // Sample the initial scene here without waiting for a view or an active state.
            await runtime.start(allowMigration: allowMigration())
            let state = await runtime.state
            if state.systemSetup == .managed || state.systemSetup.requiresSelection {
                onSystemAccess()
            }
            for await event in stream {
                if case .closed(let id, _) = event { self?.accessory.stop(id) }
                if case .unavailable = event { self?.accessory.stop() }
                await runtime.handle(event)
            }
        }
    }

    @objc nonisolated private func clockChanged(_ notification: Notification) {
        events.continuation.yield(.clockChanged)
    }

    private func run(_ command: LinkCommand) {
        switch command {
        case .scan: bluetooth.search()
        case .stopScan: bluetooth.stopSearch()
        case .cancelSelection(let peer):
            accessory.stopWatching(peer)
            bluetooth.cancelSelection(peer)
        case .connect(let peer, let reconnect):
            accessory.watch(peer)
            bluetooth.connect(peer, reconnect: reconnect)
        case .cancel(let id):
            accessory.stop(id)
            guard bluetooth.connection == id else { return }
            bluetooth.cancel(id)
        case .read(let id): bluetooth.read(id)
        case .readANCS(let id): bluetooth.readANCS(id)
        case .requestANCS(let id): bluetooth.readANCS(id, requestPermission: true)
        case .bond(let id): bluetooth.bond(id)
        case .subscribe(let id): bluetooth.subscribe(id)
        case .write(let id, .ble, let bytes, _): bluetooth.write(bytes, id: id)
        case .write(let id, .mfi, let bytes, let receipt):
            accessory.write(bytes, id: id, receipt: receipt)
        case .remoteWrite(let pending, let id, let bytes):
            pending.enqueue {
                switch pending.link {
                case .ble: bluetooth.remoteWrite(bytes, id: id)
                case .mfi: accessory.remoteWrite(bytes, id: id)
                }
            }
        case .monitorAccessory(let id, let peer, let serial):
            guard bluetooth.connection == id else { return }
            accessory.monitor(id, peer: peer, serial: serial)
        case .pickAccessory(let peer): accessory.pick(for: peer)
        case .beginCompletion(let job): beginCompletion(job)
        case .endCompletion(let job): endCompletion(job)
        case .startLocation(let id):
            location?.stop()
            location = WalkLocationSource(id: id, events: events.continuation)
            location?.start()
        case .stopLocation(let id):
            guard location?.id == id else { return }
            location?.stop()
            location = nil
        case .weatherLocation(let id, let cached, let deadline):
            weatherLocation?.stop()
            weatherLocation = WeatherLocationSource(
                id: id, events: events.continuation, cached: cached, deadline: deadline)
            weatherLocation?.start()
        case .stopWeatherLocation(let id):
            guard weatherLocation?.id == id else { return }
            weatherLocation?.stop()
            weatherLocation = nil
        }
    }

    private func beginCompletion(_ job: SpeechCompletion) {
        guard completions[job] == nil else { return }
        let id = UIApplication.shared.beginBackgroundTask(withName: job.name) { [weak self] in
            guard let self, self.completions[job] != nil else { return }
            self.endCompletion(job)
            self.events.continuation.yield(.completionExpired(job))
        }
        guard id != .invalid else {
            events.continuation.yield(.diagnostic("iOS declined extra time for “\(job.name)”"))
            return
        }
        completions[job] = id
    }

    private func endCompletion(_ job: SpeechCompletion) {
        guard let id = completions.removeValue(forKey: job) else { return }
        UIApplication.shared.endBackgroundTask(id)
    }
}
#endif
