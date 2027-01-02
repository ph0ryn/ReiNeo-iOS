import Foundation
import OSLog

public actor GlassesRuntime {
    public internal(set) var state = GlassesState()
    private var handlingEvent = false
    private var observers: [UUID: AsyncStream<GlassesState>.Continuation] = [:]
    private let commands = AsyncStream<LinkCommand>.makeStream()
    private let savePairingClient: @Sendable (Data) throws -> Void
    private var pairingClient: Data?
    private var pairingLoadIssue: String?
    private let saveRegistration: @Sendable (Registration) throws -> Void
    private let deleteRegistration: @Sendable () throws -> Void
    let defaults: UserDefaults
    let cloud: RayNeoCloud
    let voice: VoiceClient
    let museConnector: MuseConnector
    private let logger = Logger(subsystem: "dev.ph0ryn.ReiNeo", category: "Runtime")
    private var registration: Registration?
    private var bluetoothIssue: String?
    private var setupFailure: SetupFailure?
    private var setupID: UUID?
    private var unlinkReply: CheckedContinuation<Bool, Never>?
    var registeredPeer: UUID? { registration?.id }
    private var offlineConnection: Connection {
        registration.map { .disconnected($0.name) } ?? .unpaired
    }
    private var selected: Peer?
    private var expectedPeer: UUID? {
        guard state.discovery == .idle else { return nil }
        if let selected { return selected.id }
        return state.allowsAutomaticConnection ? registeredPeer : nil
    }
    private var resumeAfterSearch = false
    private let deadline = SessionDeadline()
    private let registrationRetry = SessionDeadline()
    let deliveryCheck = SessionDeadline()
    private let retryTask = SessionDeadline()
    private var retryDelay = 2
    private(set) var active = false
    var device: DeviceSession?
    var verification: Task<Void, Never>?
    var awaitingCurrentSettings = false
    var initialSync: Task<Void, Never>?
    var retrySyncOnMFi = false
    let accessoryRecheck = SessionDeadline()
    let batteryDeadline = SessionDeadline()
    let migrationDeadline = SessionDeadline()
    var dashboardRequest: DashboardRequest?
    var weatherRequest: WeatherRequest?
    var weatherCache = WeatherCache()
    let weatherRefresh = SessionDeadline()
    private let network: @Sendable () -> AsyncStream<Bool>
    private var networkTask: Task<Void, Never>?
    private(set) var networkOnline: Bool?
    var syncingWeather = false
    var pendingClock: Link?
    var lastClockUpdate: Message?
    var wakes: [WakeRequest] = []
    let wakeCheck = SessionDeadline()
    var restoringAccount = false
    var accountSession = UUID()
    var voiceLanguageRefresh: Task<Void, Never>?
    var toDoSync: ToDoSync?
    let calendarSource: any CalendarSource
    var calendarSync = CalendarSync()
    var scheduleSync: ScheduleSync?
    var scheduleVisible = false
    var toDosVisible = false
    var scheduleStale = false
    var deferredList: GlassesList?
    var eventQueryInterrupted = false
    var logJob: GlassesLogJob?
    var audio: AudioRouter?
    var voices: [AudioFeature: VoiceJob] = [:]
    var completions: [SpeechCompletion: SpeechCompletion.Progress] = [:]
    var startupCapabilities = StartupCapabilities()
    var capabilityAnnouncement: Task<Void, Never>?
    var captions: TranslationSession?
    var lastCaptionPackets: (sid: String, count: Int)?
    var assistant: AssistantSession?
    public nonisolated let scripts = ScriptLibrary()
    public nonisolated let walks = WalkLibrary()
    var prompter: PromptSession?
    public nonisolated let recordings: RecordingLibrary
    var recording: RecordingSession?
    var recordingDisplays: [UUID: AsyncStream<RecordingLevel>.Continuation] = [:]
    var inventoryCheck: Task<Void, Never>?
    var lifeLog: LifeLogSession?
    var answers: AnswerSession?
    var rewind: RewindSession?
    var walk: WalkSession?
    var museLink: MuseLink?
    var museVoice: MuseSpeech?
    var rejectedMuseVoice: (MuseSpeech.Source, MuseVoiceStatus)?
    var pendingMuseReady: Link?
    var completedRewinds: [String] = []
    var lifeLogGuide: UInt16?
    var lifeLogCheck: Task<Void, Never>?
    var lifeLogVisible = false
    var historyDirectory = LocalStorage.Category.history.directory
    var history: Task<SpeechHistory, Error>?
    var historyWrite: Task<Void, Never>?
    var maintenanceTimer: Task<Void, Never>?
    var hardwareTimer: Task<Void, Never>?
    var firmwareJob: FirmwareJob?
    var shortcutRead: ShortcutRead?
    var shortcutSequence: UInt32 = 0
    let proxySession: URLSession
    var networkRequests: [String: ForwardedRequest] = [:]
    var notificationCheck: Task<Void, Never>?
    let macStore: MacStore
    let macRelay = MacRelay()
    var pendingRemoteWrite: PendingRemoteWrite?
    let remoteWriteTimeout = SessionDeadline()

    public init() {
        let cloud = RayNeoCloud(vault: Keychain())
        self.init(voice: .live(cloud), cloud: cloud)
    }

    init(
        voice: VoiceClient, recordings: RecordingLibrary = RecordingLibrary(),
        cloud: RayNeoCloud = RayNeoCloud(vault: Keychain()), defaults: sending UserDefaults = .standard,
        calendarSource: any CalendarSource = CalendarEvents(),
        muse: MuseConnector = .live, proxySession: URLSession = RejectRedirects.session,
        network: @escaping @Sendable () -> AsyncStream<Bool> = GlassesRuntime.networkChanges,
        macStore: MacStore = .keychain,
        savePairingClient: @escaping @Sendable (Data) throws -> Void = { try Keychain().save($0, for: .pairingClient) },
        saveRegistration: @escaping @Sendable (Registration) throws -> Void = { try Keychain().save($0, for: .registration) },
        deleteRegistration: @escaping @Sendable () throws -> Void = { try Keychain().delete(.registration) }
    ) {
        self.network = network
        self.macStore = macStore
        self.savePairingClient = savePairingClient
        self.saveRegistration = saveRegistration
        self.deleteRegistration = deleteRegistration
        self.recordings = recordings
        self.calendarSource = calendarSource
        museConnector = muse
        self.proxySession = proxySession
        self.cloud = cloud
        state.notificationDisplayEnabled = defaults.bool(forKey: Self.notificationDisplayKey)
        state.notificationDisplayMode =
            NotificationChannel.DisplayMode(rawValue: defaults.integer(forKey: Self.notificationDisplayModeKey)) ?? .fixed
        state.notificationFixedDuration =
            NotificationChannel.FixedDuration(rawValue: defaults.integer(forKey: Self.notificationFixedDurationKey)) ?? .five
        state.lifeLog.lastReportedEnabled = defaults.bool(forKey: Self.lifeLogSwitchKey)
        self.defaults = defaults
        self.voice = voice
    }

    deinit { networkTask?.cancel() }

    func updateNetworkMonitoring() {
        guard syncingWeather || museLink != nil else {
            networkTask?.cancel()
            networkTask = nil
            networkOnline = nil
            return
        }
        guard networkTask == nil else { return }
        networkTask = Task { [weak self, changes = network()] in
            for await online in changes {
                guard let self else { break }
                await self.handle(.network(online))
            }
        }
    }

    nonisolated var output: AsyncStream<LinkCommand> { commands.stream }

    func start(allowMigration: Bool = false) {
        restoreAnswerSettings()
        startRecorder()
        restoringAccount = true
        Task { await restoreAccount() }
        loadPairing(allowMigration: allowMigration)
        restoreSpeech()
    }

    func loadPairing(
        allowMigration: Bool,
        readClient: @Sendable () throws -> Data? = { try Keychain().read(.pairingClient, as: Data.self) },
        readRegistration: @Sendable () throws -> Registration? = { try Keychain().read(.registration, as: Registration.self) }
    ) {
        var client: Data?
        do {
            client = try readClient()
            try restorePairing(registration: readRegistration(), client: client, allowMigration: allowMigration)
            if let pairingLoadIssue, state.issue == pairingLoadIssue { state.issue = nil }
            pairingLoadIssue = nil
        } catch WireError.malformed, is DecodingError {
            pairingClient = client?.count == 6 ? client : nil
            pairingLoadIssue = nil
            report("The saved pairing is invalid or outdated. Use Find Nearby Glasses to pair again.")
        } catch {
            let message = "Unable to load the pairing information. " + error.localizedDescription
            pairingLoadIssue = message
            report(message)
        }
    }

    func restorePairing(registration saved: Registration?, client: Data?, allowMigration: Bool = false) throws {
        if let client, client.count != 6 { throw WireError.malformed }
        if let saved {
            guard saved.confirmed, saved.address.count == 6, saved.client.count == 6, saved.client == client
            else { throw WireError.malformed }
        }
        pairingClient = client
        guard let saved else { return }
        registration = saved
        restoreCalendarSync(for: saved.id)
        restoreSystemSetup(saved, allowMigration: allowMigration)
        reconnect()
    }

    public func updates() -> AsyncStream<GlassesState> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<GlassesState>.makeStream(bufferingPolicy: .bufferingNewest(1))
        observers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.unsubscribe(id) }
        }
        continuation.yield(state)
        return stream
    }

    private func unsubscribe(_ id: UUID) { observers.removeValue(forKey: id) }

    func publish() {
        state.unlinkTarget = unlinkTarget
        state.microphoneOwner = audio?.owner
        guard !handlingEvent else { return }
        for subscriber in observers.values { subscriber.yield(state) }
    }

    func request(_ command: LinkCommand) { commands.continuation.yield(command) }

    func log(_ text: String, includeConnection: Bool = true) {
        logger.info("\(text, privacy: .private)")
        let entry = Diagnostic(
            id: UUID(), date: .now, connection: includeConnection ? device?.id : nil, message: text)
        if state.mac.logs { record(.diagnostic(entry)) }
        state.diagnostics.append(entry)
        if state.diagnostics.count > 80 { state.diagnostics.removeFirst() }
    }

    public func recordDiagnostic(_ text: String) {
        log(text)
        publish()
    }

    func report(_ issue: String) {
        state.issue = issue
        log(issue)
        publish()
    }

    public func dismissIssue() {
        bluetoothIssue = nil
        state.issue = nil
        publish()
    }

    private var unlinkTarget: UnlinkTarget? {
        guard state.connection.ready, state.canReconnect,
            let device, device.isReady, device.peer.id == registeredPeer
        else { return nil }
        return UnlinkTarget(peer: device.peer, connection: device.id)
    }

    public func unlink(
        _ target: UnlinkTarget, removeAccessory: @MainActor @Sendable (UUID) async throws -> Void
    ) async {
        guard !state.unlinking else { return }
        guard active, target == unlinkTarget else {
            report("The connection changed. Review your glasses before unlinking.")
            return
        }
        state.issue = nil
        guard sendUnlinkRequest() else { return }
        state.connection = .unlinking(target.peer.name)
        defer {
            state.connection = offlineConnection
            publish()
        }
        notifyMac()
        let confirmed = await withCheckedContinuation { reply in
            unlinkReply = reply
            armDeadline(id: target.connection, seconds: 2)
            publish()
        }

        // Cancel by peripheral even when iOS is already trying to reopen a lost link.
        let id = target.peer.id
        request(.cancelSelection(id))
        endConnection()
        stopWalk()
        endAnswers(reason: nil)
        guard confirmed else {
            report("The glasses didn’t confirm unlinking. ReiNeo kept your registration. Reconnect to try again.")
            return
        }
        do {
            try deleteRegistration()
        } catch {
            report("Couldn’t remove the glasses from ReiNeo. " + error.localizedDescription)
            return
        }
        registration = nil
        forgetCalendarSync(for: id)
        defaults.removeObject(forKey: Self.notificationDisplayKey)
        defaults.removeObject(forKey: Self.notificationDisplayModeKey)
        defaults.removeObject(forKey: Self.notificationFixedDurationKey)
        state.notificationDisplayEnabled = false
        state.notificationDisplayMode = .fixed
        state.notificationFixedDuration = .five
        defaults.removeObject(forKey: Self.lifeLogSwitchKey)
        state.lifeLog.lastReportedEnabled = false
        let managed = state.systemSetup.hasAuthorizedAccessory
        clearSystemSetup(for: id)
        state.companionApps = CompanionApp.catalog(including: [])
        state.toDos = ToDoList()
        completedRewinds.removeAll()
        log("Removed glasses from ReiNeo")
        if managed {
            publish()
            do {
                try await removeAccessory(id)
            } catch {
                log("iOS accessory removal failed. " + error.localizedDescription)
                report(
                    "iOS didn’t confirm removal. If the glasses are in Settings → Bluetooth, tap ⓘ, then Forget This Device."
                )
            }
        }
    }

    private func sendUnlinkRequest() -> Bool {
        do {
            let off = try NotificationChannel.display(false)
            guard send(21, off.encoded) != nil else { return false }
            return send(16, TLV(0x14, []).encoded, needsAck: true) != nil
        } catch {
            report("Couldn’t turn off notification forwarding. " + error.localizedDescription)
            return false
        }
    }

    private func finishUnlinkRequest(confirmed: Bool) {
        unlinkReply?.resume(returning: confirmed)
        unlinkReply = nil
    }

    public func findGlasses() {
        if let pairingLoadIssue { report(pairingLoadIssue); return }
        guard device == nil, selected == nil, state.allowsAutomaticConnection, state.discovery != .scanning
        else { return }
        if state.discovery == .idle {
            switch state.connection {
            case .connecting, .waiting: resumeAfterSearch = true
            default: resumeAfterSearch = state.retryAt != nil
            }
        }
        cancelRetry()
        state.issue = nil
        state.nearby.removeAll()
        state.connection = offlineConnection
        state.discovery = .scanning
        request(.scan)
        publish()
    }

    public func stopSearching() {
        guard state.discovery != .idle else { return }
        let resume = resumeAfterSearch
        endSearch()
        if resume { reconnect() } else { publish() }
    }

    private func endSearch() {
        if state.discovery == .scanning { request(.stopScan) }
        state.discovery = .idle
        state.nearby.removeAll()
        resumeAfterSearch = false
    }

    public func pair(_ peer: Peer) {
        guard device == nil, state.allowsAutomaticConnection,
            state.discovery != .idle, state.nearby.contains(peer)
        else {
            return
        }
        guard registration == nil || registration?.id == peer.id else {
            report(PairingError.differentGlasses.localizedDescription)
            return
        }
        endSearch()
        selected = peer
        connect(peer)
    }

    /// Release the address to the system picker only after the glasses have
    /// confirmed this phone's registration.
    public func setUpAccessory(
        id: UUID, name: String,
        finishAuthorization: @MainActor @Sendable (Data) async throws -> Void
    ) async throws {
        try Task.checkCancellation()
        if let pairingLoadIssue { throw SetupFailure(message: pairingLoadIssue, requiresExplanation: true) }
        guard registration == nil || registration?.id == id else {
            throw SetupFailure(message: PairingError.differentGlasses.localizedDescription, requiresExplanation: true)
        }
        guard !state.unlinking, device == nil, selected == nil, state.discovery == .idle,
            !state.systemSetup.waitingForPicker, !name.isEmpty
        else {
            throw SetupFailure(message: PairingError.unexpectedState.localizedDescription, requiresExplanation: true)
        }
        let attempt = UUID()
        setupID = attempt
        setupFailure = nil
        state.issue = nil
        defer {
            if setupID == attempt {
                setupID = nil
                setupFailure = nil
            }
        }
        let peer = Peer(id: id, name: registration?.name ?? name)
        selected = peer
        if registeredPeer == id, state.systemSetup != .managed {
            requireSystemAuthorization(id)
        }
        connect(peer)
        for await _ in updates() {
            guard setupID == attempt else { throw CancellationError() }
            if let setupFailure { throw setupFailure }
            if Task.isCancelled { break }
            if let session = device, session.needsAuthorization, selected?.id == id {
                guard session.peer.id == id, let address = session.registration?.address else {
                    cancelSelection(id)
                    publish()
                    throw PairingError.differentGlasses
                }
                do {
                    try await finishAuthorization(address)
                    guard setupID == attempt else { throw CancellationError() }
                    if let setupFailure { throw setupFailure }
                    try Task.checkCancellation()
                    guard device === session, selected?.id == id else { throw authorizationFailure }
                    for action in try session.finishAuthorization() { try apply(action, to: session) }
                    confirmSystemAccessory(id)
                    return
                } catch {
                    if device === session {
                        cancelSelection(id)
                        publish()
                    }
                    throw error
                }
            }
            guard selected?.id == id else { throw authorizationFailure }
        }
        if setupID == attempt, let setupFailure { throw setupFailure }
        if setupID == attempt, selected?.id == id {
            cancelSelection(id)
            publish()
        }
        throw CancellationError()
    }

    private var authorizationFailure: SetupFailure {
        setupFailure ?? SetupFailure(message: PairingError.authenticationFailed.localizedDescription,
            requiresExplanation: false)
    }

    func cancelSelection(_ id: UUID) {
        if let device { request(.cancel(device.id)) } else { request(.cancelSelection(id)) }
        endConnection()
    }

    private func selectionExpired(_ id: UUID) {
        guard !Task.isCancelled, device == nil, selected?.id == id else { return }
        request(.cancelSelection(id))
        fail("Couldn’t reach the selected glasses. Keep them nearby and try again.")
    }

    public func reconnect() {
        guard state.allowsAutomaticConnection, state.discovery == .idle, selected == nil, let registration
        else { return }
        if case .waiting = state.connection { request(.cancelSelection(registration.id)) }
        if let device {
            guard device.isReady, !state.firmwareUpdate.protectsConnection else { return }
            request(.cancel(device.id))
            endConnection()
        }
        selected = nil
        connect(Peer(id: registration.id, name: registration.name))
    }

    private func connect(_ peer: Peer) {
        cancelRetry()
        if selected == peer {
            deadline.arm(after: .seconds(30)) { [weak self] in
                await self?.selectionExpired(peer.id)
            }
        }
        state.connection = .connecting(peer.name)
        log("Connecting to glasses")
        request(.connect(peer, reconnect: registeredPeer == peer.id))
        publish()
    }

    public func setForeground(_ foreground: Bool) {
        guard active != foreground else { return }
        active = foreground
        if foreground {
            if pairingLoadIssue != nil { loadPairing(allowMigration: false) }
            refreshMacLink()
        }
        updateLifeLogPage()
        log(foreground ? "App active" : "App in background")
        if device?.isReady == true {
            if foreground {
                if accessoryRecheck.end == nil { checkAccessory() }
                refreshWeatherIfNeeded()
                refreshCalendar()
                if scheduleVisible && scheduleStale { loadSchedule() }
                if toDosVisible && state.toDos.stale { loadToDos() }
            }
            sendForeground()
        }
        publish()
    }

    private func sendForeground() {
        send(16, TLV(0x1f, [active ? 2 : 1]).encoded, needsAck: false)
        updateRecordingDisplay()
    }

    public func pairAccessory() {
        guard active, selected == nil, let registeredPeer, state.canFindAccessory else { return }
        request(.pickAccessory(registeredPeer))
    }

    func checkAccessory() {
        guard let device, device.isReady else { return }
        accessoryRecheck.cancel()
        request(.monitorAccessory(device.id, device.peer, device.serial))
        if case .connected = state.accessory, !state.mfiVerified {
            send(6, CapabilityPacket.queryBytes, on: .mfi)
        }
    }

    func handle(_ event: LinkEvent) {
        if case .written(_, let link, _, let receipt) = event,
            !state.mac.logs && (link != .mfi || receipt == nil)
        {
            return
        }
        let previous = state
        handlingEvent = true
        defer {
            if let device {
                checkFirmwareDelivery(device)
                updateDelivery(device)
            }
            handlingEvent = false
            if previous != state { publish() }
        }
        switch event {
        case .clockChanged:
            updateClock()
            refreshCalendar()
        case .calendarChanged:
            refreshCalendar()
        case .completionDeclined(let job):
            completions.removeValue(forKey: job)
            log("iOS declined extra time for “\(job.name)”")
        case .completionExpired(let job):
            completionExpired(job)
        case .location(let id, let update):
            receiveLocation(update, id: id)
        case .weatherLocation(let id, let update):
            receiveWeatherLocation(update, id: id)
        case .network(let online):
            guard !Task.isCancelled, networkTask != nil, networkOnline != online else { return }
            let wasOnline = weatherOnline
            networkOnline = online
            if syncingWeather && wasOnline != online { weatherNetworkChanged(online) }
            updateMuseNetwork(online)
        case .waiting(let id):
            guard device == nil, selected == nil, let registration, registration.id == id,
                case .connecting = state.connection
            else { return }
            state.connection = .waiting(registration.name)
            log("Waiting for the registered glasses to come into range")
        case .connectionOpportunity(let peerID):
            guard state.retryAt != nil, !state.bluetoothUnavailable, registration?.id == peerID,
                registration != nil, device == nil
            else { return }
            reconnect()
        case .available:
            let wasUnavailable = state.bluetoothUnavailable
            state.bluetoothUnavailable = false
            if let bluetoothIssue, state.issue == bluetoothIssue { state.issue = nil }
            bluetoothIssue = nil
            if wasUnavailable && registration != nil { reconnect() }
            log("Bluetooth available")
        case .unavailable(let reason):
            let hadActiveWork = device != nil || selected != nil || state.discovery == .scanning
            let expectsBluetooth = hadActiveWork || (registration != nil && !state.systemSetup.requiresSelection)
            state.bluetoothUnavailable = true
            let picker = recordSetupFailure(reason.message)
            if let device {
                request(.cancel(device.id))
            } else if let selected {
                request(.cancelSelection(selected.id))
            }
            endConnection()
            log("Bluetooth unavailable: \(reason.message)")
            if !picker, expectsBluetooth, reason != .resetting {
                bluetoothIssue = reason.message
                report(reason.message)
            }
        case .found(let peer):
            guard state.discovery == .scanning, registration == nil || registration?.id == peer.id,
                !state.nearby.contains(where: { $0.id == peer.id })
            else { return }
            state.nearby.append(peer)
        case .scanEnded:
            guard state.discovery == .scanning else { return }
            state.discovery = .finished
        case .opened(let id, let peer):
            guard device?.id != id else { return }
            guard expectedPeer == peer.id else {
                request(.cancel(id))
                return
            }
            if device != nil, selected != nil {
                request(.cancel(id))
                fail("The connection changed during pairing. Select the glasses again.")
                return
            }
            cancelRetry()
            if device != nil { endConnection() }
            let requiresSystemAuthorization = setupID != nil && selected?.id == peer.id
            device = DeviceSession(id: id, peer: peer, saved: registration, selected: selected?.id == peer.id,
                requiresAuthorization: requiresSystemAuthorization, pairingClient: pairingClient)
            if registration != nil && !requiresSystemAuthorization {
                request(.monitorAccessory(id, peer, nil))
            }
            state.connection = .authenticating(peer.name)
            state.issue = nil
            log("BLE connected. Verifying registration")
            armDeadline(id: id, seconds: selected != nil ? 60 : 12)
        case .failed(let peer, let issue):
            guard device == nil, expectedPeer == peer.id else { return }
            fail(issue, retry: true)
        case .closed(let id, let reason):
            guard device?.id == id else { return }
            _ = recordSetupFailure(reason)
            log(reason)
            endConnection()
            if registration != nil { reconnect() }
        case .problem(let id, let issue):
            guard device?.id == id else { return }
            fail(issue, retry: true)
        case .input(let id, let input, let receivedAt):
            guard let device, device.id == id else { return }
            if case .status = input {
                registrationRetry.cancel()
            }
            if case .bytes(.mfi, _) = input {
                guard case .connected = state.accessory else { return }
            }
            if case .bytes(let link, let bytes) = input, state.mac.logs {
                record(.bytes(id, link, .received, bytes, .now))
            }
            do {
                let timestamp: ContinuousClock.Instant
                if case .bytes = input { timestamp = receivedAt } else { timestamp = .now }
                for action in try device.accept(input, now: timestamp) { try apply(action, to: device) }
                checkTestDelivery(device)
            } catch is DeviceSession.PendingInputOverflow {
                fail("Too much data arrived before the glasses finished connecting.", retry: selected == nil)
            } catch {
                fail(error.localizedDescription, explain: (error as? PairingError)?.requiresExplanation == true
                    || error is Keychain.Failure)
            }
        case .accessoryPickerFailed(let peer, let reason):
            guard registeredPeer == peer, device == nil, state.canFindAccessory else { return }
            state.accessory = .unavailable(reason)
        case .accessory(let id, let status):
            guard let device, device.id == id, status != state.accessory else { return }
            if case .connected = state.accessory {
                cancelPendingRemoteWrite(.linkUnavailable, link: .mfi)
                device.reset(.mfi)
                for index in wakes.indices where wakes[index].link == .mfi { wakes[index].link = nil }
                disconnectSpeech(on: .mfi)
                stopNetworking(on: .mfi)
                state.mfiVerified = false
                resumeLogDownloadOnBLE()
                lostMuseAccessory()
                if pendingClock == .mfi { pendingClock = nil }
                if let weatherRequest, weatherRequest.links.remove(.mfi) != nil, weatherRequest.links.isEmpty {
                    stopWeatherRequest()
                }
            }
            state.accessory = status
            notifyMac()
            log("MFi: \(status)")
            if case .connected = status { send(6, CapabilityPacket.queryBytes, on: .mfi) }
        case .ancs(let id, let allowed):
            guard device?.id == id else { return }
            let previous = state.ancs
            state.ancs = allowed
            if previous != allowed,
                previous != nil || state.notifications.pending != nil || state.notifications.availability != nil
            {
                checkNotificationService()
            }
        case .ancsRequestFailed(let id, let issue):
            guard device?.id == id else { return }
            report(issue)
        case .written(let id, let link, let bytes, let receipt):
            guard device?.id == id else { return }
            if state.mac.logs { record(.bytes(id, link, .written, bytes, .now)) }
            if let receipt, link == .mfi {
                confirmFirmwareSlice(receipt)
                completeMuseWrite(receipt, on: .mfi)
            }
        case .diagnostic(let text):
            log(text)
        }
    }

    private func apply(_ action: DeviceSession.Action, to session: DeviceSession, receipt: UInt16? = nil) throws {
        let id = session.id
        switch action {
        case .diagnostic(let text):
            log(text)
        case .saveClient(let client):
            try savePairingClient(client)
            pairingClient = client
        case .save(let record):
            try saveRegistration(record)
            registration = record
            restoreCalendarSync(for: record.id)
            restoreSystemSetup(record, allowMigration: false)
        case .bond:
            log("Requesting iOS pairing")
            request(.bond(id))
        case .subscribe:
            log("Subscribing to BLE notifications")
            request(.subscribe(id))
        case .readStatus:
            log("Proof verified. Checking registration")
            request(.read(id))
        case .retryReadStatus:
            registrationRetry.arm(after: .milliseconds(250)) { [weak self] in
                await self?.retryRegistrationRead(id)
            }
        case .needsAuthorization:
            armDeadline(id: id, seconds: 30)
            log("Registration verified. Waiting for iOS approval")
        case .ready:
            request(.readANCS(id))
            audio = AudioRouter(connection: id)
            verifyAnswerPeer(session.peer.id)
            deadline.cancel()
            retryDelay = 2
            selected = nil
            state.connection = .connected(session.peer.name)
            reconnectFirmwareTransfer(session)
            notifyMac()
            log("Glasses authenticated")
            sendForeground()
            reconnectWalk(to: session.peer.id)
            scheduleCapabilityAnnouncement(id)
        case .sync:
            verifyFirmwareAfterRestart(session)
            startInitialSync(id)
            syncNotificationSettings()
            startWeatherSync()
            refreshCalendar()
        case .write(let link, let data):
            request(.write(id, link, data, receipt: receipt))
            updateDelivery(session)
        case .deliver(let link, let frame, let receivedAt):
            let wasVerified = state.mfiVerified
            dispatch(frame, on: link, receivedAt: receivedAt)
            if !wasVerified && state.mfiVerified {
                request(.accessoryVerified(id, receivedAt))
                resumeInitialSyncOnMFi()
            }
        case .rewindOverflow(let link, let frame):
            rejectEarlyRewind(frame, on: link)
        case .alsoReceivedOnBLE(let frame):
            retryWakeOnBLE(frame)
        case .invalid(let link, let error):
            log("Dropped invalid \(link.rawValue) frame (\(error))")
        case .acknowledged(let number, 6):
            startupCapabilities.acknowledge(number)
        case .acknowledged(let number, 9):
            confirmFirmwareSlice(number)
        case .acknowledged(let number, 13):
            if lifeLog?.displayReceipt == number { lifeLog?.displayReceipt = nil }
            updateDelivery(session)
        case .acknowledged(let number, 15):
            acknowledgeGuide(number)
        case .acknowledged(let number, 21):
            state.notifications.finishTestDelivery(number, confirmed: true)
        case .acknowledged(let number, 22):
            acknowledgeSchedule(number)
        case .acknowledged(let number, 28):
            completeMuseWrite(number, on: .ble)
            updateDelivery(session)
        case .acknowledged:
            updateDelivery(session)
        }
    }

    private func updateDelivery(_ session: DeviceSession) {
        state.delivery = session.delivery
        checkSpeechDelivery(session)
        guard session.delivery.pending > 0 else {
            if deliveryCheck.end != nil { deliveryCheck.cancel() }
            return
        }
        guard deliveryCheck.end == nil, let due = session.nextDeadline else { return }
        let id = session.id
        deliveryCheck.arm(at: due) { [weak self] in
            await self?.expireAcknowledgments(id)
        }
    }

    private func expireAcknowledgments(_ id: UUID) {
        guard !Task.isCancelled, let device, device.id == id else { return }
        deliveryCheck.cancel()
        let count = device.expireRequests(at: .now)
        checkTestDelivery(device)
        checkFirmwareDelivery(device)
        updateDelivery(device)
        if count > 0 {
            log("No transport acknowledgment for \(count) message(s)")
            publish()
        }
    }

    private func retryRegistrationRead(_ id: UUID) {
        guard !Task.isCancelled, device?.id == id else { return }
        request(.read(id))
    }

    private func armDeadline(id: UUID, seconds: Int) {
        deadline.arm(after: .seconds(seconds)) { [weak self] in
            await self?.expire(id)
        }
    }

    func expire(_ id: UUID) {
        guard !Task.isCancelled, device?.id == id else { return }
        if state.unlinking {
            finishUnlinkRequest(confirmed: false)
            return
        }
        guard let device, !device.isReady else { return }
        log("Connection timed out during \(device.stepDescription)")
        fail("The glasses didn’t finish connecting. Check that they’re powered on and nearby.", retry: true)
    }

    private func recordSetupFailure(_ reason: String, explain: Bool = false) -> Bool {
        guard setupID != nil, selected != nil else { return false }
        setupFailure = SetupFailure(message: reason, requiresExplanation: explain)
        return true
    }

    private func fail(_ reason: String, retry: Bool = false, explain: Bool = false) {
        let picker = recordSetupFailure(reason, explain: explain)
        if let device { request(.cancel(device.id)) }
        endConnection()
        if retry { scheduleRetry() }
        if picker { recordDiagnostic(reason) } else { report(reason) }
    }

    private func cancelRetry() {
        retryTask.cancel()
        state.retryAt = nil
    }

    private func scheduleRetry() {
        guard registration != nil, !state.bluetoothUnavailable, state.allowsAutomaticConnection
        else { return }
        cancelRetry()
        let delay = retryDelay
        retryDelay = min(60, delay * 2)
        state.retryAt = .now.addingTimeInterval(Double(delay))
        retryTask.arm(after: .seconds(delay)) { [weak self] in
            await self?.retry()
        }
    }

    private func retry() {
        guard !Task.isCancelled, state.retryAt != nil else { return }
        reconnect()
    }

    private func endConnection() {
        finishUnlinkRequest(confirmed: false)
        endSearch()
        wakeCheck.cancel()
        wakes.removeAll()
        deliveryCheck.cancel()
        state.delivery = DeliveryReport()
        capabilityAnnouncement?.cancel()
        capabilityAnnouncement = nil
        startupCapabilities = StartupCapabilities()
        disconnectSpeech()
        disconnectWalk()
        disconnectMuse()
        disconnectDashboard()
        lastClockUpdate = nil
        disconnectGlassesLogs()
        disconnectFirmware()
        maintenanceTimer?.cancel()
        hardwareTimer?.cancel()
        state.maintenance = MaintenanceInfo()
        finishShortcutRead(.idle)
        stopNetworking()
        cancelToDos()
        disconnectSchedule()
        state.toDos.items.removeAll()
        cancelRetry()
        deadline.cancel()
        registrationRetry.cancel()
        initialSync?.cancel()
        initialSync = nil
        retrySyncOnMFi = false
        accessoryRecheck.cancel()
        batteryDeadline.cancel()
        state.readingBattery = false
        if state.pendingChange != nil {
            finishVerification()
            report("Disconnected before the glasses confirmed the change.")
        }
        state.info = GlassesInfo()
        state.lastLauncherRequest = nil
        device = nil
        selected = nil
        state.ancs = nil
        notificationCheck?.cancel()
        state.notifications = NotificationChannel()
        state.accessory = .disconnected
        state.mfiVerified = false
        if !state.unlinking { state.connection = offlineConnection }
        cancelPendingRemoteWrite(.noGlasses)
        notifyMac()
    }

    // File offers, ranges and completion have their own receipts. The glasses do not send frame ACKs.
    func sendTransfer(_ packet: Transfer, on link: Link) -> Bool {
        do {
            return send(17, try packet.encoded(), on: link, needsAck: false) != nil
        } catch {
            log("Couldn’t encode the file transfer packet.")
            return false
        }
    }

    @discardableResult
    func send(
        _ bus: UInt8, _ payload: Data, on link: Link = .ble, needsAck: Bool = true,
        trackAccessoryWrite: Bool = false
    ) -> UInt16? {
        guard let device, device.isReady, !state.unlinking else { return nil }
        do {
            let packet = try device.packet(bus: bus, payload: payload, on: link, needsAck: needsAck)
            try apply(packet, to: device, receipt: trackAccessoryWrite && link == .mfi ? device.lastNumber : nil)
            return device.lastNumber
        } catch {
            report("Unable to send a message on bus \(bus).")
            return nil
        }
    }

    private func dispatch(_ frame: Frame, on link: Link, receivedAt: ContinuousClock.Instant) {
        if state.unlinking && frame.bus != 16 { return }
        do {
            let payload = try Payload(bus: frame.bus, bytes: frame.payload)
            if case .message(_, let message) = payload, try holdWake(frame, message, on: link, receivedAt: receivedAt) {
                if link == .mfi { state.mfiVerified = true }
                return
            }
            switch payload {
            case .pairing(let fields) where link == .ble:
                if fields.contains(where: { $0.tag == 0x15 || $0 == TLV(0x17, [0]) }) {
                    finishUnlinkRequest(confirmed: true)
                }
            case .capabilities(let packet):
                try handleCapabilities(packet, on: link)
            case .developer(let record):
                try receiveShortcutRecord(record, on: link)
            case .message(11, let message):
                acceptLogStatus(message)
            case .message(9, let message):
                try handleMaintenance(message, on: link, receivedAt: receivedAt)
            case .transfer(17, let packet):
                if packet.id == state.prompt.transferID {
                    receiveScriptTransfer(packet, on: link)
                } else {
                    acceptLogTransfer(packet, on: link)
                }
            case .message(15, let message) where message.type == 98:
                try handleHardware(message)
            case .message(15, let message):
                try handleSettings(message, on: link)
            case .message(19, let message):
                try receiveCaption(message, on: link)
            case .message(20, let message):
                try receivePrompt(message, on: link)
            case .message(13, let message)
            where (161...168).contains(message.type) || (message.type == 3 && audio?.owner?.feature == .lifeLog):
                try receiveLifeLog(message, on: link)
            case .message(13, let message) where message.type == 14:
                receiveMuseVoice(try Muse(assistantVoice: message.data), legacy: true, on: link)
            case .message(13, let message):
                try receiveAssistant(message, on: link)
            case .message(14, let message):
                try receiveRecording(message, on: link)
            case .message(22, let message):
                handleEvents(message)
            case .message(23, let message):
                try receiveAnswers(message, on: link)
            case .message(27, let message):
                if let reply = try OfficeBuddy.response(to: message) { send(27, reply.encoded, on: link) }
            case .message(29, let message):
                try receiveRewind(message, on: link, at: receivedAt)
            case .message(32, let message):
                try receiveNavigation(message)
            case .muse(let packet):
                receiveMuse(packet, on: link)
            case .message(21, let message):
                try receiveNotification(message)
            case .message(25, let message) where message.type != 2:
                if let reply = try networkReply(ProxyEnvelope(message), on: link) {
                    send(25, reply.encoded, on: link)
                }
            default: return
            }
            if link == .mfi { state.mfiVerified = true }
        } catch {
            log("Dropped invalid message on \(link.rawValue) bus \(frame.bus)")
        }
    }
}
