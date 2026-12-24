import Foundation
import TrimlyMuxKit

/// Counts what the demuxer reads.
// Safety: `_bytesRead` is touched only while `lock` is held.
final class CountingReader: MuxByteReader, @unchecked Sendable {
    let base: MuxDataReader
    private let lock = NSLock()
    private var _bytesRead = 0
    var bytesRead: Int { lock.withLock { _bytesRead } }
    var length: Int64 { base.length }
    init(_ data: Data) { base = MuxDataReader(data) }
    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int {
        let count = try base.read(into: buffer, at: offset)
        lock.withLock { _bytesRead += count }
        return count
    }
}

/// Records the furthest byte any read reached.
// Safety: `_highWater` is touched only while `lock` is held.
final class HighWaterReader: MuxByteReader, @unchecked Sendable {
    private let base: MuxDataReader
    private let lock = NSLock()
    private var _highWater: Int64 = 0
    var highWater: Int64 { lock.withLock { _highWater } }
    var length: Int64 { base.length }
    init(_ data: Data) { base = MuxDataReader(data) }
    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int {
        let count = try base.read(into: buffer, at: offset)
        lock.withLock { _highWater = max(_highWater, offset + Int64(count)) }
        return count
    }
}
