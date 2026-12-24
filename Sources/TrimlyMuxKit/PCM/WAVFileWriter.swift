import Darwin
import Foundation

/// Writes a WAV file under another name beside its destination, and gives it its name
/// once it is complete. So nobody finds half a file there, and a file that is replaced
/// stays until then.
///
/// Whoever makes one ends with ``finish()`` or ``discard()``.
final class WAVFileWriter {
    private let layout: WAVLayout
    private let destination: URL
    private let partialFile: URL
    private let handle: FileHandle

    init(layout: WAVLayout, destination: URL) throws {
        self.layout = layout
        self.destination = destination
        // In the same directory, since a file can only be renamed within a volume.
        partialFile = destination.deletingLastPathComponent()
            .appending(component: "\(UUID().uuidString).wav.partial")
        try Data().write(to: partialFile, options: .withoutOverwriting)
        do {
            handle = try FileHandle(forWritingTo: partialFile)
            try handle.write(contentsOf: layout.header)
        } catch {
            try? FileManager.default.removeItem(at: partialFile)
            throw error
        }
    }

    /// Converts the samples that come next in the source, and writes them.
    func append(_ samples: consuming Data) throws {
        layout.convert(&samples)
        try handle.write(contentsOf: samples)
    }

    func finish() throws {
        try handle.close()
        // `rename` replaces a file in one step, also when several writers have the
        // same destination. Removing it first would leave a moment without a file.
        let result = partialFile.withUnsafeFileSystemRepresentation { from in
            destination.withUnsafeFileSystemRepresentation { to -> Int32 in
                guard let from, let to else { errno = EINVAL; return -1 }
                return rename(from, to)
            }
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    func discard() {
        try? handle.close()
        try? FileManager.default.removeItem(at: partialFile)
    }
}

/// A ``WAVFileWriter`` for asynchronous code. It works on a dispatch queue, so that a
/// slow disk holds up a thread of that queue and none of Swift's cooperative pool.
actor WAVFileQueue {
    private let queue = DispatchSerialQueue(label: "TrimlyMuxKit.WAVFileQueue")
    private var writer: WAVFileWriter?

    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    func open(layout: WAVLayout, destination: URL) throws {
        writer = try WAVFileWriter(layout: layout, destination: destination)
    }

    func append(_ samples: consuming Data) throws { try writer?.append(samples) }
    func finish() throws { try writer?.finish() }
    func discard() { writer?.discard() }
}
