import Foundation

public enum Connection: Sendable, Equatable {
    case unpaired
    case connecting(String)
    case waiting(String)
    case authenticating(String)
    case connected(String)
    case unlinking(String)
    case disconnected(String)

    public var name: String? {
        switch self {
        case .unpaired: nil
        case .connecting(let name), .waiting(let name), .authenticating(let name), .connected(let name),
            .unlinking(let name), .disconnected(let name):
            name
        }
    }

    public var ready: Bool {
        if case .connected = self { return true }
        return false
    }
}

public struct Diagnostic: Identifiable, Equatable, Sendable, Codable {
    public let id: UUID
    public let date: Date
    public let connection: UUID?
    public let message: String
}

/// The pair and the connection the user saw when confirming removal.
public struct UnlinkTarget: Equatable, Sendable {
    public let peer: Peer
    let connection: UUID
}

public struct GlassesState: Sendable, Equatable {
    public enum Discovery: Sendable, Equatable {
        case idle, scanning, finished
    }

    public internal(set) var connection: Connection = .unpaired
    public internal(set) var unlinkTarget: UnlinkTarget?
    public internal(set) var discovery: Discovery = .idle
    public internal(set) var systemSetup: SystemSetup = .unavailable
    public internal(set) var hasClassicIdentifier: Bool?
    public internal(set) var delivery = DeliveryReport()
    public internal(set) var info = GlassesInfo()
    public internal(set) var readingBattery = false
    public internal(set) var dashboard = DashboardState()
    public internal(set) var account = AccountState()
    public internal(set) var speech = SpeechState()
    public internal(set) var prompt = PromptState()
    public internal(set) var recording = RecordingState()
    public internal(set) var lifeLog = LifeLogState()
    public internal(set) var answers = AnswersState()
    public internal(set) var rewind = RewindState()
    public internal(set) var navigation = NavigationState()
    public internal(set) var muse = MuseState()
    public internal(set) var mac = MacState()
    public internal(set) var glassesLogs: GlassesLogs = .idle
    public internal(set) var notifications = NotificationChannel()
    public internal(set) var notificationDisplayEnabled = false
    public internal(set) var notificationDisplayMode = NotificationChannel.DisplayMode.fixed
    public internal(set) var notificationFixedDuration = NotificationChannel.FixedDuration.five
    public internal(set) var maintenance = MaintenanceInfo()
    public internal(set) var firmwareUpdate = FirmwareUpdate()
    public internal(set) var network = GlassesNetwork()
    public internal(set) var historyRevision: [Conversation.Kind: Int] = [:]
    public internal(set) var toDos = ToDoList()
    public internal(set) var schedule = GlassesSchedule()
    /// Keep the last app list visible across disconnects. Only info.apps authorizes layout changes.
    public internal(set) var companionApps = CompanionApp.catalog(including: [])
    public internal(set) var lastLauncherRequest: [String]?
    public internal(set) var launcherShortcuts: LauncherShortcuts = .idle
    public internal(set) var pendingChange: DeviceChange?
    public internal(set) var accessory: AccessoryState = .disconnected
    var microphoneOwner: AudioSession?
    var bluetoothUnavailable = false

    public var unlinking: Bool {
        if case .unlinking = connection { return true }
        return false
    }

    var allowsAutomaticConnection: Bool {
        !unlinking && !systemSetup.waitingForPicker && !systemSetup.requiresSelection
    }

    public var canReconnect: Bool {
        guard allowsAutomaticConnection, discovery == .idle, pendingChange == nil else { return false }
        if connection.ready && firmwareUpdate.protectsConnection { return false }
        switch connection {
        case .waiting, .disconnected, .connected: return true
        default: return false
        }
    }

    public var canFindAccessory: Bool {
        guard !bluetoothUnavailable, discovery == .idle, accessory.canPair, systemSetup != .unavailable,
            allowsAutomaticConnection
        else { return false }
        switch connection {
        case .unpaired, .connecting, .authenticating, .unlinking: return false
        case .waiting, .disconnected, .connected: return true
        }
    }

    public internal(set) var mfiVerified = false
    public internal(set) var retryAt: Date?
    public internal(set) var nearby: [Peer] = []
    public internal(set) var issue: String?
    public internal(set) var ancs: Bool?
    public internal(set) var diagnostics: [Diagnostic] = []

    public init() {}
}
