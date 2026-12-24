import Foundation

/// Writes the big-endian boxes of a QuickTime movie header.
///
/// A box's size is filled in when it closes, so nested calls read like the tree.
struct QuickTimeBoxWriter {
    private(set) var bytes: [UInt8] = []

    init(capacity: Int = 0) { bytes.reserveCapacity(capacity) }

    var count: Int { bytes.count }
    var data: Data { Data(bytes) }

    mutating func u8(_ value: UInt8) { bytes.append(value) }

    mutating func u16(_ value: UInt16) {
        bytes.append(UInt8(value >> 8))
        bytes.append(UInt8(value & 0xFF))
    }

    mutating func i16(_ value: Int16) { u16(UInt16(bitPattern: value)) }

    mutating func u32(_ value: UInt32) {
        bytes.append(UInt8(value >> 24))
        bytes.append(UInt8((value >> 16) & 0xFF))
        bytes.append(UInt8((value >> 8) & 0xFF))
        bytes.append(UInt8(value & 0xFF))
    }

    mutating func i32(_ value: Int32) { u32(UInt32(bitPattern: value)) }

    mutating func u64(_ value: UInt64) {
        u32(UInt32(value >> 32))
        u32(UInt32(value & 0xFFFF_FFFF))
    }

    mutating func i64(_ value: Int64) { u64(UInt64(bitPattern: value)) }

    mutating func fourCC(_ code: String) {
        let utf8 = Array(code.utf8)
        precondition(utf8.count == 4, "four-character code")
        bytes.append(contentsOf: utf8)
    }

    mutating func append(_ data: Data) { bytes.append(contentsOf: data) }

    /// Runs of big-endian `u64` values (start position, value count) that are
    /// file offsets still to be shifted by the final header length.
    private var rebasableRuns: [(start: Int, count: Int)] = []

    /// Marks the next `count` `u64` writes as offsets for `rebaseMarkedU64s`.
    mutating func markU64Run(count: Int) {
        if count > 0 { rebasableRuns.append((bytes.count, count)) }
    }

    /// Adds `delta` to every marked `u64` in place. Throws `.unrepresentable`
    /// when one would overflow.
    mutating func rebaseMarkedU64s(by delta: UInt64) throws {
        for run in rebasableRuns {
            for i in 0..<run.count {
                let position = run.start + i * 8
                var value: UInt64 = 0
                for byte in bytes[position..<(position + 8)] { value = value << 8 | UInt64(byte) }
                let (sum, overflow) = value.addingReportingOverflow(delta)
                guard !overflow else { throw MuxError.unrepresentable("offset \(value) + \(delta)") }
                for k in 0..<8 { bytes[position + k] = UInt8(truncatingIfNeeded: sum >> UInt64(56 - 8 * k)) }
            }
        }
    }

    mutating func zeros(_ count: Int) { bytes.append(contentsOf: repeatElement(0, count: count)) }

    /// A box whose size is patched when `body` returns.
    mutating func box(_ type: String, _ body: (inout QuickTimeBoxWriter) throws -> Void) throws {
        let start = bytes.count
        u32(0)
        fourCC(type)
        try body(&self)
        let size = bytes.count - start
        guard size <= Int(UInt32.max) else { throw MuxError.unrepresentable("\(type) box of \(size) bytes") }
        let value = UInt32(size)
        bytes[start] = UInt8(value >> 24)
        bytes[start + 1] = UInt8((value >> 16) & 0xFF)
        bytes[start + 2] = UInt8((value >> 8) & 0xFF)
        bytes[start + 3] = UInt8(value & 0xFF)
    }

    /// A box that starts with a version byte and 24 bits of flags.
    mutating func fullBox(
        _ type: String,
        version: UInt8 = 0,
        flags: UInt32 = 0,
        _ body: (inout QuickTimeBoxWriter) throws -> Void
    ) throws {
        try box(type) { writer in
            writer.u32(UInt32(version) << 24 | (flags & 0x00FF_FFFF))
            try body(&writer)
        }
    }

    /// The 3×3 identity transform of mvhd / tkhd.
    mutating func identityMatrix() {
        for value: UInt32 in [0x0001_0000, 0, 0, 0, 0x0001_0000, 0, 0, 0, 0x4000_0000] { u32(value) }
    }
}
