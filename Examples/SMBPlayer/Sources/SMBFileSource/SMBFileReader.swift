import Foundation
import Synchronization
import TrimlyMuxKit
import TrimlySMBKit

/// Reads a file on an SMB server for TrimlyMuxKit. Copy this file into your app.
///
/// `SMBFile.read` is asynchronous and `MuxByteReader.read` is not, so the reader
/// starts a task and blocks its thread until the task is done. That is safe because
/// the blocked thread is never one of Swift's cooperative pool, which the task needs
/// to go on: the assets of `MuxAsset` and `MuxMovieCache.movie(for:)` call a reader
/// on dispatch queues only.
///
/// The same holds for your own code. Call `MatroskaFile`, `MuxMovie.read` and
/// `MuxMovieCache.waitForMovie` from a thread or a dispatch queue of your own when
/// they use this reader, and do not block the pool in other ways, for example with
/// `AVAssetReaderOutput.copyNextSampleBuffer()` in a task: once all its threads are
/// blocked, no read finishes.
public nonisolated final class SMBFileReader: MuxByteReader {
    private let file: SMBFile
    private let priority: SMBPriority

    public var length: Int64 { file.size }

    public init(_ file: SMBFile, priority: SMBPriority = .playback) {
        self.file = file
        self.priority = priority
    }

    public func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int {
        guard offset >= 0 else { throw SMBError(.failed, posixCode: EINVAL) }
        var filled = 0
        // `SMBFile.read` returns all of a range inside the file or throws, so one
        // round does it. The loop is what `MuxByteReader` asks of any source: fewer
        // bytes than the buffer holds only at the end of the file.
        while filled < buffer.count, offset + Int64(filled) < file.size {
            let start = offset + Int64(filled)
            let range = start..<(start + Int64(buffer.count - filled))
            let data = try Self.wait { [file, priority] in
                try await file.read(range, priority: priority)
            }
            if data.isEmpty { break }
            data.withUnsafeBytes { bytes in
                UnsafeMutableRawBufferPointer(rebasing: buffer[filled...]).copyMemory(from: bytes)
            }
            filled += data.count
        }
        return filled
    }

    /// Runs `operation` in a task and blocks the calling thread until it is done. The
    /// time limits of `SMBConfiguration` end a read that the server does not answer.
    private static func wait<T: Sendable>(
        for operation: @escaping @Sendable () async throws -> T
    ) throws -> T {
        let outcome = Outcome<T>()
        let done = DispatchSemaphore(value: 0)
        Task {
            do {
                let value = try await operation()
                outcome.result.withLock { $0 = .success(value) }
            } catch {
                outcome.result.withLock { $0 = .failure(error) }
            }
            done.signal()
        }
        done.wait()
        return try outcome.result.withLock { $0! }.get()
    }

    private final class Outcome<T: Sendable>: Sendable {
        let result = Mutex<Result<T, any Error>?>(nil)
    }
}

nonisolated extension SMBFileReader {
    /// An open file as a source, to make assets of.
    ///
    /// The source keeps the file open. It is closed once the source, and every asset
    /// made of it, are gone.
    ///
    /// - Parameters:
    ///   - file: The file, opened with `SMBClient.open`.
    ///   - format: What the file is.
    ///   - server: What tells this server and login from others, such as
    ///     `me@nas.local:445`.
    ///   - priority: How urgent its reads are. `.playback` is for what a player waits
    ///     for. Index a file beforehand with `.interactive`, or with `.background`
    ///     if nobody is waiting.
    public static func source(
        for file: SMBFile, format: MuxFormat, server: String, priority: SMBPriority = .playback
    ) -> MuxSource {
        MuxSource(
            // For the asset's URL and for a log handler.
            name: file.path.name,
            format: format,
            // Finds the movie of this file in memory again without reading anything.
            identifier: "smb://\(server)/\(file.path)",
            // A cached index is not used once the file has changed.
            modificationDate: file.item.modificationDate,
            // One scan at a time for each server, as two would share the link.
            scanGroup: "smb://\(server)",
            // A scan waits a round trip for each window, so a large one fills more of
            // the link than the 256 KB that suit a disk.
            scanWindowSize: 1 << 20
        ) {
            SMBFileReader(file, priority: priority)
        }
    }
}
