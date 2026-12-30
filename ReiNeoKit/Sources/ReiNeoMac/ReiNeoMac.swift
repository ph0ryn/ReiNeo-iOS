#if os(macOS)
import Darwin
import Foundation
import Network
import ReiNeoKit

private func printLine(_ line: String, to handle: FileHandle = .standardOutput) {
    handle.write(Data((line + "\n").utf8))
}

private struct ConsoleError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

private actor Server {
    private let archive: MacArchive
    private let live: Bool
    private var current: RelaySocket?
    private var status: RelayStatus?
    private var received = 0

    init(file: URL, live: Bool) throws {
        archive = try MacArchive(file: file)
        self.live = live
    }

    func serve(_ connection: NWConnection) async {
        let socket = RelaySocket(connection)
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(12)) } catch { return }
            socket.cancel()
        }
        defer {
            deadline.cancel()
            socket.cancel()
            if current === socket {
                current = nil
                status = nil
                printLine("iPhone disconnected. Stored \(received) records.")
            }
        }
        do {
            guard case .hello(let hello) = try await socket.receive(), hello.version == 1 else {
                throw RelayError.incompatible
            }
            deadline.cancel()
            current?.cancel()
            current = socket
            status = hello
            showStatus()
            try await socket.send(.pong(0))
            while current === socket {
                let message = try await socket.receive()
                guard current === socket else { return }
                switch message {
                case .hello(let state):
                    guard state.version == 1 else { throw RelayError.incompatible }
                    if state != status {
                        status = state
                        showStatus()
                    }
                case .record(let item) where status?.logs == true:
                    try archive.receive(item)
                    received += 1
                    try await socket.send(.receipt(item.id))
                    if live { try display(item) }
                case .reply(let id, let item) where status?.control == true:
                    printLine("Reply \(id.uuidString)")
                    try display(item)
                case .result(let id, let result):
                    printLine("Command \(id.uuidString) \(result.rawValue)")
                case .ping(let id): try await socket.send(.pong(id))
                case .pong: break
                default: throw RelayError.invalidPacket
                }
            }
        } catch {
            if current === socket, let failure = error as? LocalizedError {
                printLine(failure.errorDescription ?? "Mac Link stopped.", to: .standardError)
            }
        }
    }

    private func showStatus() {
        guard let status else {
            printLine("No iPhone connected.")
            return
        }
        let device = status.connection == nil ? "offline" : "online"
        printLine(
            "iPhone connected. Glasses \(device), MFi \(status.mfi), control \(status.control), logs \(status.logs)."
        )
    }

    private func display(_ record: TraceRecord) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        printLine(String(decoding: try encoder.encode(record), as: UTF8.self))
    }

    func interpret(_ line: String) async {
        let fields = line.split(whereSeparator: \.isWhitespace)
        guard let first = fields.first?.lowercased() else { return }
        if first == "state" {
            showStatus()
            return
        }
        if first == "help" {
            printLine(ReiNeoMac.commands)
            return
        }
        guard let socket = current, let status, let connection = status.connection, status.control else {
            printLine("Not sent. Connect the glasses and enable Mac control.", to: .standardError)
            return
        }
        do {
            let link: Link
            let bytes: Data
            switch first {
            case "status" where fields.count == 1:
                link = .ble
                bytes = try RelayCommand.status()
            case "ble", "mfi":
                link = first == "ble" ? .ble : .mfi
                bytes = try Self.hex(fields.dropFirst().joined())
            case "frame" where fields.count >= 4:
                guard
                    let target = Link.allCases.first(where: { $0.rawValue.lowercased() == fields[1].lowercased() }),
                    let bus = UInt8(fields[2])
                else { throw RelayError.invalidPacket }
                link = target
                bytes = try RelayCommand.packet(
                    bus: bus, payload: Self.hex(fields.dropFirst(3).joined()),
                    number: .random(in: 32768...65535))
            default: throw ConsoleError(ReiNeoMac.commands)
            }
            guard link != .mfi || status.mfi else { throw ConsoleError("The MFi stream is closed.") }
            let action = RelayCommand(connection: connection, link: link, bytes: bytes)
            try await socket.send(.write(action))
        } catch { printLine("Not sent. " + error.localizedDescription, to: .standardError) }
    }

    private static func hex(_ input: String) throws -> Data {
        guard !input.isEmpty, input.utf8.count <= 262144, input.utf8.count.isMultiple(of: 2),
            input.allSatisfy(\.isHexDigit)
        else { throw RelayError.invalidPacket }
        var data = Data()
        var index = input.startIndex
        while index < input.endIndex {
            let end = input.index(index, offsetBy: 2)
            guard let value = UInt8(input[index..<end], radix: 16) else { throw RelayError.invalidPacket }
            data.append(value)
            index = end
        }
        return data
    }
}

@main
enum ReiNeoMac {
    static let commands = """
        state                    Show relay permissions and connected links.
        status                   Request a fresh general status report on BLE.
        ble HEX | mfi HEX        Send exact hexadecimal bytes over one link.
        frame BLE|MFi BUS HEX    Wrap payload bytes in a CoreConnect frame on decimal BUS.
        quit                     Close the listener.
        """

    static let help = """
        reineo-mac setup TAILSCALE_IPV4 [PORT]
        reineo-mac serve [--live]
        reineo-mac export
        reineo-mac frames [BUS]

        setup creates a private mac-link.json. Import it on your iPhone.
        serve reads commands from standard input. --live also prints log contents.
        export emits the archive as one JSON object per line, with Base64 byte ranges.
        frames checks and joins each frame, optionally filtering by decimal BUS.
        It prints only metadata, including lengths, message types and acknowledgment flags.
        Set REINEO_MAC_HOME to choose a dedicated private directory.

        \(commands)
        """

    static func main() async {
        do { try await run() } catch {
            printLine("Mac Link: " + error.localizedDescription, to: .standardError)
            exit(EXIT_FAILURE)
        }
    }

    private static func run() async throws {
        umask(0o077)
        let args = Array(CommandLine.arguments.dropFirst())
        let home =
            ProcessInfo.processInfo.environment["REINEO_MAC_HOME"].map {
                URL(fileURLWithPath: $0, isDirectory: true)
            }
            ?? URL.applicationSupportDirectory.appending(path: "ReiNeo/MacLink", directoryHint: .isDirectory)
        let config = home.appending(path: "mac-link.json")
        let file = home.appending(path: "received.sqlite")
        switch args.first {
        case "setup" where args.count == 2 || args.count == 3:
            guard let port: UInt16 = args.count == 3 ? UInt16(args[2]) : 33967 else { throw RelayError.invalidPort }
            let settings = try RelayConfig.generate(address: args[1], port: port)
            try FileManager.default.createDirectory(
                at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(settings).write(to: config, options: .withoutOverwriting)
            printLine("Saved private pairing file at \(config.path).")
        case "export" where args.count == 1, "frames" where args.count == 1 || args.count == 2:
            let bus = args.count == 2 ? UInt8(args[1]) : nil
            guard args.count == 1 || bus != nil else {
                throw ConsoleError("Use a decimal bus number from 0 to 255.")
            }
            guard FileManager.default.fileExists(atPath: file.path) else {
                throw ConsoleError("No archive exists yet.")
            }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .millisecondsSince1970
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            func emit(_ item: some Encodable) throws {
                printLine(String(decoding: try encoder.encode(item), as: UTF8.self))
            }
            let archive = try MacArchive(file: file)
            if args.first == "frames" {
                try archive.enumerateFrames(bus: bus, emit)
            } else {
                try archive.enumerate(emit)
            }
        case "serve" where args.count == 1 || args == ["serve", "--live"]:
            let settings = try JSONDecoder().decode(RelayConfig.self, from: Data(contentsOf: config))
            let params = RelaySocket.parameters(key: settings.key)
            params.requiredLocalEndpoint = .hostPort(
                host: .init(settings.address), port: .init(rawValue: settings.port)!)
            params.allowLocalEndpointReuse = true
            let listener = try NWListener(using: params)
            let server = try Server(file: file, live: args.contains("--live"))
            let (events, writer) = AsyncThrowingStream<String, Error>.makeStream()
            listener.newConnectionHandler = { connection in Task { await server.serve(connection) } }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: printLine("Listening on Tailscale port \(settings.port). Type help for commands.")
                case .failed(let error): writer.finish(throwing: error)
                case .cancelled: writer.finish()
                default: break
                }
            }
            listener.start(queue: .global())
            defer { listener.cancel() }
            DispatchQueue.global().async {
                while let line = readLine() { writer.yield(line) }
            }
            for try await line in events {
                if line == "quit" { return }
                await server.interpret(line)
            }
        case nil, "help", "-h", "--help": printLine(help)
        default: throw ConsoleError(help)
        }
    }
}
#endif
