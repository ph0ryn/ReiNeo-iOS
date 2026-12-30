import Foundation

public enum PromptMode: Int, Sendable, CaseIterable {
    case followSpeech = 1
    case automatic = 2
    case manual = 3
}

public struct PromptPosition: Equatable, Sendable {
    public let page: Int
    public let highlight: Int
    static let start = Self(page: 0, highlight: 0)
}

struct PromptLayout: Sendable {
    var countdown: Int
    var speed: Int
    var gear: Int
    var depth: Int
    var size: Int
    var width: Int
    var leading: Int

    init(_ values: [String: Any]) throws {
        func option(_ key: String) throws -> Int {
            guard let integer = values.integer(key), integer >= 0 else { throw WireError.malformed }
            return integer
        }
        countdown = try option("countdown")
        speed = try option("speed")
        gear = try option("gear")
        depth = try option("depth")
        size = try option("size")
        width = try option("width")
        leading = try option("leading")
    }
    func json(mode: PromptMode) -> [String: Any] {
        [
            "scroll": mode.rawValue, "countdown": countdown, "speed": speed, "gear": gear, "depth": depth,
            "size": size, "width": width, "leading": leading,
        ]
    }
}

struct PromptReport {
    enum State: Int {
        case playing = 1
        case paused = 2
        case idle = 3
        case previewing = 4
        case sync = 6
    }
    let state: State
    let document: String
    let checksum: String
    let position: PromptPosition
    let layout: PromptLayout
    let mode: PromptMode?

    init(_ message: Message) throws {
        let json = try message.object()
        guard message.type == 10, json.integer("action") == 2, json.integer("code") == 0,
            let status = json.integer("state"),
            let state = State(rawValue: status),
            let doc = json["did"] as? String, let checksum = json["checksum"] as? String,
            let page = json.integer("pageOffset"), page >= 0,
            let highlight = json.integer("highLightOffset"), highlight >= 0,
            let scroll = json.integer("scroll")
        else { throw WireError.malformed }
        self.state = state
        self.document = doc
        self.checksum = checksum
        position = .init(page: page, highlight: highlight)
        layout = try PromptLayout(json)
        mode = PromptMode(rawValue: scroll)
    }
}

extension PromptScript {
    func file() throws -> FileSender {
        guard valid else { throw ScriptError.invalid }
        // The glasses compare the entire file name to the document ID, including any extension.
        return try FileSender(id: UUID().compact, filename: id.compact, bus: 17, data: Data(text.utf8))
    }
}

enum PromptWire {
    static func query() throws -> Message {
        try Message(type: 10, object: ["action": 1])
    }

    private static func document(_ file: Transfer.Info, mode: PromptMode, layout: PromptLayout) -> [String: Any] {
        var body = layout.json(mode: mode)
        body["action"] = 1
        body["did"] = file.name
        body["checksum"] = file.md5
        body["total"] = file.size
        body["pageOffset"] = 0
        body["highLightOffset"] = 0
        return body
    }

    static func start(_ file: Transfer.Info, mode: PromptMode, layout: PromptLayout) throws -> Message {
        var body = document(file, mode: mode, layout: layout)
        body["constantDisabledLines"] = 2
        body["manualHighLightLines"] = 3
        return try Message(type: 2, object: body)
    }

    static func cue(_ file: Transfer.Info, mode: PromptMode, layout: PromptLayout) throws -> Message {
        var body = document(file, mode: mode, layout: layout)
        body["code"] = 1
        return try Message(type: 3, object: body)
    }

    static func command(_ type: UInt32, document: UUID, position: PromptPosition = .start) throws -> Message {
        var body: [String: Any] = ["action": 1, "did": document.compact]
        switch type {
        case 4:
            body["offset"] = position.highlight
            body["code"] = 0
            body["isCompleted"] = false
        case 5, 6: break
        case 8:
            body["pageOffset"] = position.page
            body["highLightOffset"] = position.highlight
        default: throw WireError.unsupported
        }
        return try Message(type: type, object: body)
    }

    static func audio(_ bytes: Data) throws -> [Data] {
        guard [240, 480, 720].contains(bytes.count) else { throw WireError.malformed }
        return stride(from: 0, to: bytes.count, by: 240).map { Data(bytes.dropFirst($0).prefix(240)) }
    }
}
