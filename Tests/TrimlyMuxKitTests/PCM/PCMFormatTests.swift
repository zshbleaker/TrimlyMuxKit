import CoreMedia
import Foundation
import Testing
import TrimlyMuxKit

@Suite("PCM format")
struct PCMFormatTests {
    @Test("frames are counted whole, and the duration follows from them")
    func duration() throws {
        let format = PCMFormat(encoding: .int16, sampleRate: 48_000, channels: 2)
        #expect(format.bytesPerFrame == 4)
        #expect(try format.frameCount(byteCount: 192_003) == 48_000)
        #expect(try format.duration(byteCount: 192_003) == CMTime(value: 48_000, timescale: 48_000))
        #expect(try format.duration(byteCount: 3) == .zero)
        #expect(try format.frameCount(byteCount: 0) == 0)
        #expect(try format.frameCount(byteCount: -5) == 0)
    }

    @Test("a frame is one sample of every channel", arguments: zip(PCMFormat.Encoding.allCases, [1, 2, 3, 4, 4, 8]))
    func bytesPerFrame(encoding: PCMFormat.Encoding, bytesPerSample: Int) {
        #expect(encoding.bytesPerSample == bytesPerSample)
        #expect(PCMFormat(encoding: encoding, sampleRate: 8_000, channels: 6).bytesPerFrame == 6 * bytesPerSample)
    }

    @Test("the limits are accepted", arguments: [(1, 1), (64, 3_000_000)])
    func limits(channels: Int, sampleRate: Int) throws {
        try PCMFormat(encoding: .float64, sampleRate: sampleRate, channels: channels).validate()
    }

    @Test("what is out of range throws everywhere, and never traps", arguments: [
        (0, 48_000), (-1, 48_000), (65, 48_000), (Int.max, 48_000), (Int.min, 48_000),
        (2, 0), (2, -1), (2, 3_000_001), (2, Int.max), (2, Int.min),
    ])
    func outOfRange(channels: Int, sampleRate: Int) async throws {
        let format = PCMFormat(encoding: .float64, sampleRate: sampleRate, channels: channels)
        #expect(format.bytesPerFrame == (channels == 2 ? 16 : 0))
        let isInvalidFormat: (any Error) -> Bool = {
            if case MuxError.invalidPCMFormat = $0 { true } else { false }
        }
        #expect(performing: { try format.validate() }, throws: isInvalidFormat)
        for byteCount in [0, 1_024, Int64.max, Int64.min] {
            #expect(performing: { try format.frameCount(byteCount: byteCount) }, throws: isInvalidFormat)
            #expect(performing: { try format.duration(byteCount: byteCount) }, throws: isInvalidFormat)
            #expect(performing: { try MuxMovie(pcm: format, byteCount: byteCount) }, throws: isInvalidFormat)
            await #expect(performing: {
                try await PCMConverter.writeWAV(byteCount: byteCount, format: format, to: URL(filePath: "/dev/null")) { _ in Data() }
            }, throws: isInvalidFormat)
        }
        #expect(performing: {
            try PCMConverter.writeWAV(from: URL(filePath: "/dev/null"), format: format, to: URL(filePath: "/dev/null"))
        }, throws: isInvalidFormat)
    }

    @Test("the largest byte count there is does not overflow")
    func hugeByteCount() throws {
        let format = PCMFormat(encoding: .uint8, sampleRate: 1, channels: 1)
        #expect(try format.frameCount(byteCount: .max) == .max)
        #expect(try format.duration(byteCount: .max) == CMTime(value: .max, timescale: 1))
    }

    @Test("a passthrough export keeps every sample, unless it reverses 32-bit integers or 64-bit floats", arguments: [
        PCMFormat.ByteOrder.little, .big,
    ])
    func passthrough(written: PCMFormat.ByteOrder) {
        for encoding in PCMFormat.Encoding.allCases {
            for stored in PCMFormat.ByteOrder.allCases {
                let format = PCMFormat(encoding: encoding, byteOrder: stored, sampleRate: 48_000, channels: 2)
                let isRounded = stored != written && (encoding == .int32 || encoding == .float64)
                #expect(format.passthroughKeepsEverySample(writing: written) == !isRounded, "\(encoding) \(stored)")
            }
        }
    }

    private func frames(_ rate: Int, _ start: CMTime, _ duration: CMTime) -> Range<Int64> {
        PCMFormat(encoding: .int16, sampleRate: rate, channels: 2)
            .frames(in: CMTimeRange(start: start, duration: duration))
    }

    private func time(_ value: Int64, _ timescale: CMTimeScale) -> CMTime { CMTime(value: value, timescale: timescale) }

    /// Start and length in 1/600 s, the clock of an export.
    @Test("a frame belongs to the range if more than half of it does", arguments: [
        (44_100, 0, 301, 0, 22_123), (44_100, 1, 300, 74, 22_123), (44_100, 101, 600, 7_424, 51_523),
        (44_100, 2, 1, 147, 220), (11_025, 1, 300, 18, 5_531), (11_025, 5, 601, 92, 11_135),
        (16_000, 5, 601, 133, 16_160), (22_050, 7, 333, 257, 12_495), (48_000, 3, 299, 240, 24_160),
    ])
    func framesOfRange(rate: Int, start: Int, length: Int, first: Int, end: Int) {
        #expect(frames(rate, time(Int64(start), 600), time(Int64(length), 600)) == Int64(first)..<Int64(end))
    }

    @Test("a frame that an end of the range halves is left out, and nothing is before the start")
    func halves() {
        // One frame a second, so half a second is half a frame.
        #expect(frames(1, time(1, 2), time(4, 2)) == 1..<2)
        #expect(frames(1, time(49, 100), time(202, 100)) == 0..<3)
        #expect(frames(1, time(51, 100), time(198, 100)) == 1..<2)
        #expect(frames(10, time(-5, 1), time(7, 1)) == 0..<20)
        #expect(frames(10, time(-5, 1), time(1, 1)).isEmpty)
        #expect(frames(10, time(3, 1), .zero).isEmpty)
        #expect(frames(10, time(3, 1), time(-1, 1)).isEmpty)
    }

    @Test("times that are no numbers, or huge, never trap")
    func unusualTimes() {
        #expect(frames(48_000, time(1, 1), .positiveInfinity) == 48_000..<Int64.max)
        #expect(frames(48_000, .invalid, time(1, 1)).isEmpty)
        #expect(frames(48_000, .zero, .invalid).isEmpty)
        #expect(frames(48_000, .indefinite, time(1, 1)).isEmpty)
        #expect(frames(48_000, .zero, .indefinite).isEmpty)
        #expect(frames(48_000, .negativeInfinity, time(1, 1)).isEmpty)
        #expect(frames(48_000, .positiveInfinity, time(1, 1)).isEmpty)
        #expect(PCMFormat(encoding: .int16, sampleRate: 48_000, channels: 2).frames(in: .invalid).isEmpty)
        #expect(frames(3_000_000, .zero, time(.max, 1)) == 0..<Int64.max)
        #expect(frames(3_000_000, time(.max, 1), time(1, 1)) == Int64.max..<Int64.max)
        // Sample rates that cannot be used.
        for rate in [0, -48_000, 3_000_001, .max, .min] {
            #expect(frames(rate, .zero, time(1, 1)).isEmpty)
        }
    }

    @Test("the stored form stays readable")
    func codable() throws {
        let format = PCMFormat(encoding: .int24, byteOrder: .big, sampleRate: 44_100, channels: 2)
        let stored = Data(#"{"encoding":"int24","byteOrder":"big","sampleRate":44100,"channels":2}"#.utf8)
        #expect(try JSONDecoder().decode(PCMFormat.self, from: stored) == format)
        #expect(try JSONDecoder().decode(PCMFormat.self, from: JSONEncoder().encode(format)) == format)
    }
}
