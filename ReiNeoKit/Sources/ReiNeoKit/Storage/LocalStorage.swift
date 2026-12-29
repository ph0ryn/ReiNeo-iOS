import Foundation

/// Logical file sizes for the user's libraries, including indexes and in-progress files.
public struct LocalStorage: Equatable, Sendable {
    public enum Category: String, CaseIterable, Sendable {
        case recordings = "Recordings"
        case history = "History"
        case scripts = "Scripts"
        case walks = "Walks"
        case logs = "MacLink"

        var directory: URL { folder(in: .applicationSupportDirectory) }
        fileprivate func folder(in parent: URL) -> URL {
            parent.appending(path: rawValue, directoryHint: .isDirectory)
        }
    }
    private var sizes: [Category: Int64] = [:]
    public subscript(_ area: Category) -> Int64? { sizes[area] }
    public var total: Int64? {
        guard sizes.count == Category.allCases.count else { return nil }
        return sizes.values.reduce(0, +)
    }

    @concurrent public static func measure() async throws -> Self {
        try await measure(in: .applicationSupportDirectory)
    }

    @concurrent static func measure(in parent: URL) async throws -> Self {
        var snapshot = Self()
        for area in Category.allCases {
            try Task.checkCancellation()
            do {
                snapshot.sizes[area] = try size(of: area.folder(in: parent))
            } catch let error as CocoaError where error.isFileError {
                // Keep the other categories visible. This area and the total are unknown.
                continue
            }
        }
        return snapshot
    }

    private static func size(of directory: URL) throws -> Int64 {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]
        let info: URLResourceValues
        do {
            info = try directory.resourceValues(forKeys: keys)
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return 0
        }
        guard info.isDirectory == true, info.isSymbolicLink == false else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var pending = [directory]
        var total: Int64 = 0
        while let folder = pending.popLast() {
            try Task.checkCancellation()
            let children = try FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: Array(keys))
            for file in children {
                let value = try file.resourceValues(forKeys: keys)
                guard value.isSymbolicLink == false else { throw CocoaError(.fileReadCorruptFile) }
                if value.isDirectory == true {
                    pending.append(file)
                } else if value.isRegularFile == true, let size = value.fileSize {
                    total += Int64(size)
                } else {
                    throw CocoaError(.fileReadUnknown)
                }
            }
        }
        return total
    }
}
