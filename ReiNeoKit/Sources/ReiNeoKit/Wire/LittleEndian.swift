import Foundation

extension Data {
    mutating func little<T: FixedWidthInteger>(_ type: T.Type = T.self) throws -> T {
        let value = try take(MemoryLayout<T>.size)
        return value.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(as: T.self)) }
    }

    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
