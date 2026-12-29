import Foundation

/// One file per user document. A save replaces only the selected document.
struct LibraryFiles {
    let directory: URL
    private func url(_ id: UUID) -> URL { directory.appending(path: id.compact + ".json") }

    func list<T: Decodable & Identifiable>(_ type: T.Type, mismatch: any Error) throws -> [T] where T.ID == UUID {
        let manager = FileManager.default
        guard manager.fileExists(atPath: directory.path) else { return [] }
        let files = try manager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        return try files.filter { $0.pathExtension == "json" }.map { file in
            let document = try JSONDecoder().decode(type, from: Data(contentsOf: file))
            guard file.lastPathComponent == url(document.id).lastPathComponent else { throw mismatch }
            return document
        }
    }

    func save<T: Encodable & Identifiable>(_ document: T) throws where T.ID == UUID {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtection)
        #endif
        try JSONEncoder().encode(document).write(to: url(document.id), options: options)
    }

    func delete(_ id: UUID) throws {
        try FileManager.default.removeItem(at: url(id))
    }
}
