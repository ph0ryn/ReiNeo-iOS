import Darwin
import Foundation
import Network
import ReiNeoKit

enum ExitCode: Int32 {
    case ok = 0
    case usage = 2
    case transport = 3
    case rejected = 4
    case unknown = 5
    case cursor = 6
}

struct CLIErrorOutput: Encodable {
    let ok = false
    let code: String
    let message: String
}

struct PairOutput: Encodable {
    let ok = true
    let action = "pair"
    let address: String
    let port: UInt16
}

struct UnpairOutput: Encodable {
    let ok = true
    let action = "unpair"
    let removed: Bool
}

struct CLIProblem: Error {
    let exitCode: ExitCode
    let code: String
    let message: String
}

@main
struct ReiNeoMac {
    static func main() async {
        umask(0o077)
        let args = Array(CommandLine.arguments.dropFirst())
        let code = await run(args: args)
        Darwin.exit(code.rawValue)
    }

    static func run(args: [String]) async -> ExitCode {
        guard let command = args.first else {
            fputs(usage, stderr)
            return .usage
        }
        if command == "-h" || command == "--help" || command == "help" {
            fputs(usage, stderr)
            return .ok
        }

        let home =
            ProcessInfo.processInfo.environment["REINEO_MAC_HOME"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? URL.applicationSupportDirectory.appending(path: "ReiNeo/MacLink", directoryHint: .isDirectory)
        let pairingFile = home.appending(path: "pairing.json")

        do {
            switch command {
            case "pair":
                return try runPair(args: Array(args.dropFirst()), home: home, destination: pairingFile)
            case "unpair":
                guard args.count == 1 else {
                    throw CLIProblem(exitCode: .usage, code: "invalid_args", message: "Usage: reineo-mac unpair")
                }
                return try runUnpair(file: pairingFile)
            case "send":
                return try await runSend(args: Array(args.dropFirst()), pairingFile: pairingFile)
            case "logs":
                return try await runLogs(args: Array(args.dropFirst()), pairingFile: pairingFile)
            default:
                throw CLIProblem(exitCode: .usage, code: "unknown_command", message: "Unknown command: \(command)")
            }
        } catch let problem as CLIProblem {
            emitJSON(CLIErrorOutput(code: problem.code, message: problem.message))
            return problem.exitCode
        } catch {
            emitJSON(CLIErrorOutput(code: "error", message: error.localizedDescription))
            return .transport
        }
    }

    private static func runPair(args: [String], home: URL, destination: URL) throws -> ExitCode {
        guard args.count == 1 else {
            throw CLIProblem(exitCode: .usage, code: "invalid_args", message: "Usage: reineo-mac pair <file|->")
        }
        let raw: Data
        if args[0] == "-" {
            raw = FileHandle.standardInput.readDataToEndOfFile()
        } else {
            let source = URL(fileURLWithPath: args[0])
            do {
                raw = try Data(contentsOf: source)
            } catch {
                throw CLIProblem(exitCode: .usage, code: "read_failed", message: "Couldn’t read \(args[0]): \(error.localizedDescription)")
            }
        }
        guard raw.count <= 4096 else {
            throw CLIProblem(exitCode: .usage, code: "invalid_pairing", message: "Pairing file exceeds 4,096 bytes.")
        }
        let pairing: RelayPairing
        do {
            pairing = try JSONDecoder().decode(RelayPairing.self, from: raw)
        } catch {
            throw CLIProblem(exitCode: .usage, code: "invalid_pairing", message: error.localizedDescription)
        }

        try FileManager.default.createDirectory(
            at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let encoded = try encoder.encode(pairing)
        try encoded.write(to: destination, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        emitJSON(PairOutput(address: pairing.address, port: pairing.port))
        return .ok
    }

    private static func runUnpair(file: URL) throws -> ExitCode {
        let fm = FileManager.default
        if fm.fileExists(atPath: file.path) {
            try fm.removeItem(at: file)
            emitJSON(UnpairOutput(removed: true))
        } else {
            emitJSON(UnpairOutput(removed: false))
        }
        return .ok
    }

    private static func runSend(args: [String], pairingFile: URL) async throws -> ExitCode {
        guard args.count == 2 else {
            throw CLIProblem(
                exitCode: .usage, code: "invalid_args", message: "Usage: reineo-mac send <ble|mfi> <HEX|--stdin>")
        }
        guard let link = Link(rawValue: args[0].lowercased()) else {
            throw CLIProblem(exitCode: .usage, code: "invalid_link", message: "Link must be ble or mfi.")
        }
        let bytes: Data
        if args[1] == "--stdin" {
            bytes = FileHandle.standardInput.readDataToEndOfFile()
        } else {
            guard let decoded = decodeHex(args[1]) else {
                throw CLIProblem(exitCode: .usage, code: "invalid_hex", message: "Payload must be valid hexadecimal.")
            }
            bytes = decoded
        }
        guard !bytes.isEmpty, bytes.count <= RelayProtocol.maxSendBytes else {
            throw CLIProblem(
                exitCode: .usage, code: "invalid_payload",
                message: "Payload must be between 1 and \(RelayProtocol.maxSendBytes) bytes.")
        }

        let pairing = try loadPairing(from: pairingFile)
        let request = RelayRequest(op: .send(link: link, bytes: bytes))
        let socket = try RelaySocket(pairing: pairing)
        defer { socket.cancel() }

        do {
            try await socket.withTimeout(.seconds(15)) {
                try await socket.send(request)
            }
        } catch {
            throw CLIProblem(
                exitCode: .transport, code: "connection_failed",
                message: "Couldn’t send request to iPhone: \(error.localizedDescription)")
        }

        let response: RelayResponse
        do {
            response = try await socket.withTimeout(.seconds(15)) {
                try await socket.receive(RelayResponse.self)
            }
        } catch {
            throw CLIProblem(
                exitCode: .unknown, code: "outcome_unknown",
                message: "Lost connection after sending request; iPhone may have queued the bytes (\(error.localizedDescription)).")
        }

        emitJSON(response)
        return exitCode(for: response)
    }

    private static func runLogs(args: [String], pairingFile: URL) async throws -> ExitCode {
        var now = false
        var follow = false
        var afterCursor: LogCursor?
        var limit: Int?

        var index = 0
        while index < args.count {
            let arg = args[index]
            switch arg {
            case "--now":
                now = true
                index += 1
            case "--follow":
                follow = true
                index += 1
            case "--after":
                guard index + 1 < args.count, let parsed = LogCursor(parsing: args[index + 1]) else {
                    throw CLIProblem(
                        exitCode: .usage, code: "invalid_cursor",
                        message: "Provide --after as <GENERATION_UUID>:<SEQUENCE>.")
                }
                afterCursor = parsed
                index += 2
            case "--limit":
                guard index + 1 < args.count, let value = Int(args[index + 1]),
                    (1...RelayProtocol.maxLogLimit).contains(value)
                else {
                    throw CLIProblem(
                        exitCode: .usage, code: "invalid_limit",
                        message: "Limit must be between 1 and \(RelayProtocol.maxLogLimit).")
                }
                limit = value
                index += 2
            default:
                throw CLIProblem(exitCode: .usage, code: "invalid_args", message: "Unknown option: \(arg)")
            }
        }

        if now && afterCursor != nil {
            throw CLIProblem(exitCode: .usage, code: "invalid_args", message: "Choose either --now or --after.")
        }

        let pairing = try loadPairing(from: pairingFile)
        var after: LogsAfter = now ? .now : afterCursor.map(LogsAfter.cursor) ?? .oldest

        if !follow {
            let response = try await fetchLogs(pairing: pairing, after: after, limit: limit)
            emitJSON(response)
            return exitCode(for: response)
        }

        var printedInitial = false
        while true {
            let response = try await fetchLogs(pairing: pairing, after: after, limit: limit)
            switch response.result {
            case .logs(let page):
                if !page.records.isEmpty || !printedInitial {
                    emitJSON(response)
                    printedInitial = true
                }
                after = .cursor(page.next)
                if !page.hasMore {
                    try await Task.sleep(for: .milliseconds(500))
                }
            case .error, .queued:
                emitJSON(response)
                return exitCode(for: response)
            }
        }
    }

    private static func fetchLogs(pairing: RelayPairing, after: LogsAfter, limit: Int?) async throws -> RelayResponse {
        let request = RelayRequest(op: .logs(after: after, limit: limit))
        let socket = try RelaySocket(pairing: pairing)
        do {
            return try await socket.sendAndReceive(request, timeout: .seconds(15))
        } catch {
            throw CLIProblem(
                exitCode: .transport, code: "connection_failed",
                message: "Couldn’t reach iPhone: \(error.localizedDescription)")
        }
    }

    private static func loadPairing(from file: URL) throws -> RelayPairing {
        guard FileManager.default.fileExists(atPath: file.path) else {
            throw CLIProblem(
                exitCode: .usage, code: "not_paired",
                message: "No pairing found at \(file.path). Run `reineo-mac pair <file>` first.")
        }
        do {
            return try JSONDecoder().decode(RelayPairing.self, from: Data(contentsOf: file))
        } catch {
            throw CLIProblem(exitCode: .usage, code: "invalid_pairing", message: error.localizedDescription)
        }
    }

    private static func exitCode(for response: RelayResponse) -> ExitCode {
        switch response.result {
        case .queued, .logs:
            return .ok
        case .error(let code, _, _):
            switch code {
            case .cursorExpired, .cursorReset: return .cursor
            default: return .rejected
            }
        }
    }

    private static func decodeHex(_ raw: String) -> Data? {
        let cleaned = raw.filter { !$0.isWhitespace }
        guard !cleaned.isEmpty, cleaned.count.isMultiple(of: 2) else { return nil }
        var bytes = Data(capacity: cleaned.count / 2)
        var index = cleaned.startIndex
        while index < cleaned.endIndex {
            let next = cleaned.index(index, offsetBy: 2)
            guard let byte = UInt8(cleaned[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }

    private static func emitJSON<T: Encodable>(_ value: T) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value),
            var line = String(data: data, encoding: .utf8)
        else { return }
        line.append("\n")
        fputs(line, stdout)
        fflush(stdout)
    }

    private static let usage = """
        reineo-mac pair <file|->
        reineo-mac unpair
        reineo-mac send <ble|mfi> <HEX|--stdin>
        reineo-mac logs --now
        reineo-mac logs [--after <GENERATION_UUID>:<SEQUENCE>] [--limit <N>] [--follow]

        """
}
