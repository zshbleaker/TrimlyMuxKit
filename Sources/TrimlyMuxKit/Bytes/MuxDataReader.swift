import Foundation

/// Reads a source file that is in memory.
public struct MuxDataReader: MuxByteReader {
    let data: Data

    public var length: Int64 { Int64(data.count) }

    public init(_ data: Data) { self.data = data }

    public func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int {
        guard offset >= 0, offset <= length else { throw MuxError.truncated(offset: offset) }
        // The data may be a slice, whose indices do not start at 0.
        let start = data.startIndex + Int(offset)
        let count = min(buffer.count, data.endIndex - start)
        guard count > 0 else { return 0 }
        data.copyBytes(to: buffer.bindMemory(to: UInt8.self), from: start..<(start + count))
        return count
    }
}
