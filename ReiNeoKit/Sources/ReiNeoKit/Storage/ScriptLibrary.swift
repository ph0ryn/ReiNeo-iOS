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
    private let files: LibraryFiles
    init(directory: URL = URL.applicationSupportDirectory.appending(path: "Scripts", directoryHint: .isDirectory)) {
        files = LibraryFiles(directory: directory)
    }

    public func list() throws -> [PromptScript] {
        let scripts = try files.list(PromptScript.self, mismatch: ScriptError.inconsistent)
        guard scripts.allSatisfy(\.valid) else { throw ScriptError.inconsistent }
        return scripts.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    public func save(_ script: PromptScript) throws {
        guard script.valid else { throw ScriptError.invalid }
        try files.save(script)
    }

    public func delete(_ id: UUID) throws { try files.delete(id) }
}
