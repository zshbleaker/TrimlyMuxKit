import Foundation

/// Reads a small buffer bit by bit, most significant first: codec configuration
/// records and the headers of coded frames.
struct BitReader {
    private let bytes: [UInt8]
    private var position = 0
    /// Set once `next(_:)` has read past the end.
    private(set) var isPastEnd = false

    init(_ data: Data) { bytes = [UInt8](data) }

    var remaining: Int { bytes.count * 8 - position }

    /// The next `count` (≤ 32) bits, or `nil` — consuming nothing — when
    /// fewer remain.
    mutating func read(_ count: Int) -> Int? {
        guard count <= remaining, count <= 32 else { return nil }
        return next(count)
    }

    /// The next `count` bits; bits past the end read as zeros and set
    /// `isPastEnd`, so a header parser can read straight through and check
    /// once at the end.
    mutating func next(_ count: Int) -> Int {
        var value = 0
        for _ in 0..<count {
            let byte = position / 8
            var bit = 0
            if byte < bytes.count { bit = Int(bytes[byte] >> (7 - UInt8(position % 8))) & 1 } else { isPastEnd = true }
            value = value << 1 | bit
            position += 1
        }
        return value
    }

    mutating func skip(_ count: Int) { _ = next(count) }
}

struct BitWriter {
    private var bytes: [UInt8] = []
    private var bitCount = 0

    mutating func write(_ value: Int, _ count: Int) {
        for i in stride(from: count - 1, through: 0, by: -1) {
            if bitCount % 8 == 0 { bytes.append(0) }
            if (value >> i) & 1 != 0 { bytes[bytes.count - 1] |= 1 << (7 - UInt8(bitCount % 8)) }
            bitCount += 1
        }
    }

    var data: Data { Data(bytes) }
}
