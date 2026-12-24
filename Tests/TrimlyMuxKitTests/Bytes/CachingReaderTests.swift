import Foundation
import Testing
@testable import TrimlyMuxKit

/// Counts what the cache actually asks the base reader for.
// Safety: `_calls` and `_bytes` are touched only while `lock` is held.
private final class BaseReadCounter: MuxByteReader, @unchecked Sendable {
    private let inner: MuxDataReader
    private let lock = NSLock()
    private var _calls = 0
    private var _bytes = 0
    var length: Int64 { inner.length }
    var calls: Int { lock.withLock { _calls } }
    var bytes: Int { lock.withLock { _bytes } }

    init(_ data: Data) { inner = MuxDataReader(data) }

    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int {
        let got = try inner.read(into: buffer, at: offset)
        lock.withLock { _calls += 1; _bytes += got }
        return got
    }
}

/// A small read that crosses a window boundary is stitched from the cached window and
/// the next one, not read again from the base.
@Suite("CachingReader")
struct CachingReaderTests {
    private static func pattern(_ count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ ($0 >> 8)) })
    }

    @Test("sequential small reads across many window boundaries read each byte from base once",
          arguments: [7, 12, 13, 100])
    func sequentialReadsDoNotReloadStraddledWindows(stride: Int) throws {
        let data = Self.pattern(4096)
        let base = BaseReadCounter(data)
        let reader = CachingReader(base, windowSize: 256, windowCount: 4)
        var offset = 0
        while offset + stride <= data.count {
            let got = try reader.readData(at: Int64(offset), count: stride)
            #expect(got == data[offset..<(offset + stride)], "bytes at \(offset)")
            offset += stride
        }
        #expect(base.bytes <= data.count, "base served \(base.bytes) bytes for a \(data.count)-byte file")
        #expect(base.calls <= data.count / 256)
    }

    @Test("results equal the underlying bytes, including EOF and pass-through reads")
    func matchesUnderlyingBytes() throws {
        let data = Self.pattern(1000)
        let reader = CachingReader(MuxDataReader(data), windowSize: 256, windowCount: 2)
        // Boundary-crossing, EOF-crossing, exactly at EOF, and > windowSize/2 reads.
        let cases: [(Int, Int)] = [
            (250, 12), (255, 2), (256, 1), (508, 20), (0, 128), (0, 129), (100, 500),
            (990, 10), (990, 40), (995, 100), (1000, 4), (999, 1), (768, 232), (760, 100),
            (3, 5), (1000, 0),
        ]
        for (offset, count) in cases {
            let got = try reader.readData(at: Int64(offset), count: count)
            let end = min(data.count, offset + count)
            let expected = offset < data.count ? data[offset..<end] : Data()
            #expect(got == expected, "read \(count) at \(offset)")
        }
        // Reading far past EOF behaves like the base reader.
        #expect(throws: MuxError.self) {
            var byte: UInt8 = 0
            _ = try withUnsafeMutableBytes(of: &byte) { try reader.read(into: $0, at: 5000) }
        }
    }

    @Test("a straddling read at the end of a short final window returns the tail without re-reading")
    func straddleAtEOFServedFromCache() throws {
        let data = Self.pattern(600)
        let base = BaseReadCounter(data)
        let reader = CachingReader(base, windowSize: 256, windowCount: 4)
        _ = try reader.readData(at: 596, count: 2)
        let callsAfterFirst = base.calls
        let tail = try reader.readData(at: 590, count: 40)
        #expect(tail == data[590..<600])
        #expect(base.calls == callsAfterFirst, "the short final window is already cached")
    }
}
