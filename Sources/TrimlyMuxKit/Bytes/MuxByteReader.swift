import Foundation

/// Where the library gets the bytes of a source file: a local file, a server, an
/// encrypted container, memory.
///
/// ```swift
/// final class ArchiveReader: MuxByteReader {
///     let entry: ArchiveEntry
///     var length: Int64 { entry.size }
///
///     func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int {
///         try entry.copyBytes(to: buffer, from: offset)
///     }
/// }
/// ```
///
/// ``MuxFileReader`` reads a file and ``MuxDataReader`` reads from memory.
///
/// ## Threads
///
/// Reading is synchronous and may block for as long as it takes. The library may
/// read from several threads at the same time, so an implementation must not keep
/// a shared file position. In turn, whatever takes a reader blocks as well: call
/// it from a thread or a dispatch queue of your own, not from Swift's cooperative
/// pool, unless the reader never waits.
///
/// ## Stopping
///
/// To stop what reads from it, for example while its source is being closed, a reader
/// throws ``MuxError/cancelled``. If it is the reader of a scan that other callers
/// wait for, they begin the scan anew with their own readers.
public protocol MuxByteReader: Sendable {
    /// The length of the file in bytes. It must not change while the reader is in
    /// use.
    var length: Int64 { get }

    /// Fills `buffer` with the bytes from `offset` on.
    ///
    /// - Returns: The number of bytes copied, from 0 to `buffer.count`. Fewer than
    ///   `buffer.count` means that the file ends there, so a source that delivers
    ///   in pieces has to loop until the buffer is full.
    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int
}

extension MuxByteReader {
    /// Reads up to `count` bytes at `offset`; fewer only at the end of the file.
    func readData(at offset: Int64, count: Int) throws -> Data {
        guard count > 0, offset < length else { return Data() }
        let wanted = Int(min(Int64(count), length - offset))
        var data = Data(count: wanted)
        let got = try data.withUnsafeMutableBytes { try read(into: $0, at: offset) }
        if got < wanted { data.removeSubrange(got..<wanted) }
        return data
    }

    /// Reads exactly `count` bytes or throws ``MuxError/truncated(offset:)``.
    func readExactly(at offset: Int64, count: Int) throws -> Data {
        let data = try readData(at: offset, count: count)
        guard data.count == count else { throw MuxError.truncated(offset: offset) }
        return data
    }

    /// ``readData(at:count:)`` without allocating a `Data`: runs `body` over up to
    /// `count` bytes in temporary storage, which is on the stack for small counts;
    /// fewer bytes only at the end of the file. The buffer is valid only inside
    /// `body`. For the scan, which looks at each element and block.
    func withBytes<R>(
        at offset: Int64,
        count: Int,
        _ body: (UnsafeRawBufferPointer) throws -> R
    ) throws -> R {
        guard count > 0, offset < length else { return try body(UnsafeRawBufferPointer(start: nil, count: 0)) }
        let wanted = Int(min(Int64(count), length - offset))
        return try withUnsafeTemporaryAllocation(byteCount: wanted, alignment: 1) { buffer in
            let got = try read(into: buffer, at: offset)
            return try body(UnsafeRawBufferPointer(rebasing: buffer[..<min(got, wanted)]))
        }
    }

    /// ``readExactly(at:count:)`` without allocating a `Data`: throws
    /// ``MuxError/truncated(offset:)`` unless all `count` bytes are there.
    func withExactBytes<R>(
        at offset: Int64,
        count: Int,
        _ body: (UnsafeRawBufferPointer) throws -> R
    ) throws -> R {
        try withBytes(at: offset, count: count) { bytes in
            guard bytes.count == count else { throw MuxError.truncated(offset: offset) }
            return try body(bytes)
        }
    }
}
