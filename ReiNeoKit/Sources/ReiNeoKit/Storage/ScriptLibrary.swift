import Foundation

public struct PromptScript: Identifiable, Equatable, Codable, Sendable {
    public let id: UUID
    public var title: String
    public var text: String

    public init(title: String = "", text: String = "") {
        id = UUID()
        self.title = title
        self.text = text
    }
    public var valid: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && title.count <= 120
            && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.utf8.count <= 512 * 1024
    }
}

enum ScriptError: LocalizedError, Equatable {
    case invalid, inconsistent
    var errorDescription: String? {
        switch self {
        case .invalid: "Enter a title of up to 120 characters and a script of up to 512 KB."
        case .inconsistent: "The saved script didn’t match its file."
        }
    }
}

public actor ScriptLibrary {
    let directory: URL
    init(directory: URL = URL.applicationSupportDirectory.appending(path: "Scripts", directoryHint: .isDirectory)) {
        self.directory = directory
    }

    private func url(_ id: UUID) -> URL { directory.appending(path: id.compact + ".json") }

    public func list() throws -> [PromptScript] {
        let manager = FileManager.default
        guard manager.fileExists(atPath: directory.path) else { return [] }
        let files = try manager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        return try files.filter { $0.pathExtension == "json" }.map { file in
            let script = try JSONDecoder().decode(PromptScript.self, from: Data(contentsOf: file))
            guard script.valid, file.lastPathComponent == url(script.id).lastPathComponent else {
                throw ScriptError.inconsistent
            }
            return script
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    public func save(_ script: PromptScript) throws {
        guard script.valid else { throw ScriptError.invalid }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtection)
        #endif
        try JSONEncoder().encode(script).write(to: url(script.id), options: options)
    }

    public func delete(_ id: UUID) throws {
        try FileManager.default.removeItem(at: url(id))
    }
}
