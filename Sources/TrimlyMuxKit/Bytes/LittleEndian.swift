import Foundation

/// Writes the binary form of a ``MuxSampleIndex`` and the header of a WAV file.
struct LittleEndianWriter {
    private(set) var data = Data()

    mutating func uint8(_ value: UInt8) { data.append(value) }
    mutating func uint16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    mutating func uint32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    mutating func int32(_ value: Int32) { uint32(UInt32(bitPattern: value)) }
    mutating func uint64(_ value: UInt64) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
    mutating func int64(_ value: Int64) { uint64(UInt64(bitPattern: value)) }

    mutating func fourCC(_ code: StaticString) {
        precondition(code.utf8CodeUnitCount == 4, "four-character code")
        data.append(code.utf8Start, count: 4)
    }

    /// First value, then successive differences: offsets and times grow in
    /// small, repetitive steps, which is what LZFSE compresses well.
    mutating func deltas(_ values: [Int64]) {
        var previous: Int64 = 0
        for value in values {
            int64(value &- previous)
            previous = value
        }
    }
}

/// Reads the binary form of a ``MuxSampleIndex``. Everything is `nil` past the end.
struct LittleEndianReader {
    private let bytes: [UInt8]
    private var cursor = 0

    init(_ data: Data) { bytes = [UInt8](data) }

    var remaining: Int { bytes.count - cursor }

    private mutating func load<T: FixedWidthInteger>(_: T.Type) -> T? {
        let size = MemoryLayout<T>.size
        guard remaining >= size else { return nil }
        let value = bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: cursor, as: T.self) }
        cursor += size
        return T(littleEndian: value)
    }

    mutating func uint8() -> UInt8? { load(UInt8.self) }
    mutating func uint32() -> UInt32? { load(UInt32.self) }
    mutating func int32() -> Int32? { load(Int32.self) }
    mutating func uint64() -> UInt64? { load(UInt64.self) }
    mutating func int64() -> Int64? { load(Int64.self) }

    mutating func uint32s(_ count: Int) -> [UInt32]? {
        guard count >= 0, count <= remaining / 4 else { return nil }
        var values: [UInt32] = []
        values.reserveCapacity(count)
        for _ in 0..<count {
            guard let value = uint32() else { return nil }
            values.append(value)
        }
        return values
    }

    mutating func deltas(_ count: Int) -> [Int64]? {
        guard count >= 0, count <= remaining / 8 else { return nil }
        var values: [Int64] = []
        values.reserveCapacity(count)
        var previous: Int64 = 0
        for _ in 0..<count {
            guard let delta = int64() else { return nil }
            previous = previous &+ delta
            values.append(previous)
        }
        return values
    }
}
