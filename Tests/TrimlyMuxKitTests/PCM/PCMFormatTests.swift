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

    @Test("the stored form stays readable")
    func codable() throws {
        let format = PCMFormat(encoding: .int24, byteOrder: .big, sampleRate: 44_100, channels: 2)
        let stored = Data(#"{"encoding":"int24","byteOrder":"big","sampleRate":44100,"channels":2}"#.utf8)
        #expect(try JSONDecoder().decode(PCMFormat.self, from: stored) == format)
        #expect(try JSONDecoder().decode(PCMFormat.self, from: JSONEncoder().encode(format)) == format)
    }
}
