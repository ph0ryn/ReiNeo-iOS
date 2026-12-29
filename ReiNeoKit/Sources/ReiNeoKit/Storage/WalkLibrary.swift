import Foundation

public actor WalkLibrary {
    private let files: LibraryFiles
    init(directory: URL = URL.applicationSupportDirectory.appending(path: "Walks", directoryHint: .isDirectory)) {
        files = LibraryFiles(directory: directory)
    }

    public func list() throws -> [WalkingRoute] {
        try files.list(WalkingRoute.self, mismatch: WalkingRouteError.inconsistent).sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    public func save(_ route: WalkingRoute) throws { try files.save(route) }
    public func delete(_ id: UUID) throws { try files.delete(id) }

    public func importGPX(_ url: URL) throws -> [WalkingRoute] {
        guard url.isFileURL else { throw WalkingRouteError.invalidGPX }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        var bytes = Data()
        while let part = try reader.read(upToCount: 65536), !part.isEmpty {
            guard bytes.count + part.count <= WalkingRoute.maximumGPXBytes else { throw WalkingRouteError.largeGPX }
            bytes.append(part)
        }
        return try WalkingRoute.readGPX(bytes)
    }
}
