import Foundation

/// Serves small reads from a few aligned read-ahead windows.
///
/// An index scan is a run of small sequential reads (element headers, lace
/// tables). Against a file or a network stream each of them would be a call of its
/// own. Large reads pass straight through.
// Safety: `windows` is read and written only while `lock` is held, and the lock
// is held across the underlying `base.read` on purpose (one fetch per window, no
// double reads); file or network I/O does not belong inside `Mutex.withLock`.
// Every other stored property is an immutable `let`.
final class CachingReader: MuxByteReader, @unchecked Sendable {
    let base: any MuxByteReader
    let windowSize: Int
    let windowCount: Int
    var length: Int64 { base.length }

    private let lock = NSLock()
    private var windows: [(offset: Int64, data: Data)] = []

    init(_ base: any MuxByteReader, windowSize: Int = 64 << 10, windowCount: Int = 4) {
        self.base = base
        self.windowSize = windowSize
        self.windowCount = windowCount
    }

    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int {
        guard buffer.count > 0 else { return 0 }
        if buffer.count > windowSize / 2 || offset < 0 { return try base.read(into: buffer, at: offset) }
        lock.lock(); defer { lock.unlock() }
        let out = buffer.bindMemory(to: UInt8.self)
        var copied = 0
        // A read of at most half a window touches at most two aligned windows.
        // A read that crosses a boundary is stitched from the cached tail of
        // one and the head of the next, so no byte is fetched twice.
        while copied < out.count {
            let position = offset + Int64(copied)
            guard let window = try window(containing: position) else {
                if copied == 0 { return try base.read(into: buffer, at: offset) }
                break
            }
            let start = Int(position - window.offset)
            let count = min(out.count - copied, window.data.count - start)
            window.data.copyBytes(to: UnsafeMutableBufferPointer(rebasing: out[copied..<(copied + count)]),
                                  from: start..<(start + count))
            copied += count
            // A window shorter than `windowSize` ends at end of file.
            if window.data.count < windowSize { break }
        }
        return copied
    }

    private func window(containing position: Int64) throws -> (offset: Int64, data: Data)? {
        if let hit = windows.first(where: { $0.offset <= position && position < $0.offset + Int64($0.data.count) }) {
            return hit
        }
        let start = position - position % Int64(windowSize)
        let data = try base.readData(at: start, count: windowSize)
        guard start + Int64(data.count) > position else { return nil }
        windows.append((start, data))
        if windows.count > windowCount { windows.removeFirst() }
        return (start, data)
    }
}
