import AVFoundation
import Testing
@testable import TrimlyMuxKit

extension AVFoundationTests {
    /// The virtual movie of a raw PCM file, as AVFoundation reads it.
    @Suite("Movie of a PCM file", .timeLimit(.minutes(5)))
    struct PCMMovieTests {
        static let formats = PCMFormat.testRates.flatMap { rate in
            [1, 2, 6].flatMap { PCMFormat.layouts(sampleRate: rate, channels: $0) }
        }

        private func serve(_ format: PCMFormat, length: Int64) throws -> (movie: MuxMovie, asset: AVURLAsset) {
            let reader = PCMPatternReader(pattern: PCMPattern(format: format), length: length)
            return (try MuxMovie(pcm: format, byteCount: length), PCMAsset.make(format, reader: reader))
        }

        @Test("reads like the WAV file of the same bytes", arguments: formats)
        func matchesWAV(format: PCMFormat) async throws {
            let frames: Int64 = 4_999
            let pattern = PCMPattern(format: format)
            let source = pattern.data(frames: 0..<frames)
            // All but the last byte of a frame that is not complete.
            let partialFrame = pattern.data(frames: frames..<(frames + 1)).dropLast()
            let data = source + partialFrame
            let movie = try MuxMovie(pcm: format, byteCount: Int64(data.count))
            let asset = PCMAsset.make(format, reader: MuxDataReader(data))
            let duration = CMTime(value: frames, timescale: CMTimeScale(format.sampleRate))
            #expect(movie.duration == duration)
            #expect(try await asset.load(.duration) == duration)

            let stored = try await DecodedPCM.read(asset, as: .stored)
            expectSame(stored.bytes, source)
            #expect(stored.channels == format.channels)
            #expect(stored.sampleRate == Double(format.sampleRate))

            let decoded = try await DecodedPCM.read(asset, as: .decoded(isFloat: format.encoding.isFloat))
            #expect(decoded.start == .zero)
            // AVFoundation decodes 32-bit integers by way of `Float`, which rounds them.
            if format.encoding != .int32 {
                expectSame(decoded.samples, pattern.decoded(frames: 0..<frames))
            }

            try await withTemporaryDirectory { directory in
                let wav = directory.appending(component: "same.wav")
                try await PCMConverter.writeWAV(byteCount: Int64(data.count), format: format, to: wav) {
                    data.subdata(in: Int($0.lowerBound)..<Int($0.upperBound))
                }
                let wavAsset = AVURLAsset(url: wav)
                #expect(try await wavAsset.load(.duration) == duration)
                let expected = try await DecodedPCM.read(wavAsset, as: .decoded(isFloat: format.encoding.isFloat))
                expectSame(decoded.bytes, expected.bytes)
                #expect(decoded.channels == expected.channels)
                #expect(decoded.sampleRate == expected.sampleRate)
            }
        }

        /// The range goes across chunks, whose length no power of two divides here.
        @Test("a range in the middle has the right samples", arguments: PCMFormat.layouts(sampleRate: 44_100, channels: 6))
        func middle(format: PCMFormat) async throws {
            let pattern = PCMPattern(format: format)
            let (_, asset) = try serve(format, length: Int64(400_000 * format.bytesPerFrame))
            let framesPerChunk = Int64(MuxMovie.pcmChunkByteCount / format.bytesPerFrame)
            let frames = (framesPerChunk - 1_234)..<(framesPerChunk + 4_321)
            let range = CMTimeRange(
                start: CMTime(value: frames.lowerBound, timescale: 44_100), end: CMTime(value: frames.upperBound, timescale: 44_100)
            )
            let stored = try await DecodedPCM.read(asset, as: .stored, timeRange: range)
            #expect(stored.start == range.start)
            expectSame(stored.bytes, pattern.data(frames: frames))
        }

        @Test("a file of more than 4 GB plays to its end", arguments: [PCMFormat.ByteOrder.little, .big])
        func beyond4GB(byteOrder: PCMFormat.ByteOrder) async throws {
            let format = PCMFormat(encoding: .int24, byteOrder: byteOrder, sampleRate: 96_000, channels: 2)
            let frames: Int64 = 1_500_000_007
            let (movie, asset) = try serve(format, length: frames * 6 + 5)
            #expect(movie.contentLength > 9_000_000_000)
            #expect(movie.header.count < 100_000)
            let duration = CMTime(value: frames, timescale: 96_000)
            #expect(try await asset.load(.duration) == duration)

            let last = (frames - 10_000)..<frames
            let range = CMTimeRange(start: CMTime(value: last.lowerBound, timescale: 96_000), end: duration)
            let decoded = try await DecodedPCM.read(asset, as: .decoded(isFloat: false), timeRange: range)
            #expect(decoded.start == range.start)
            expectSame(decoded.samples, PCMPattern(format: format).decoded(frames: last))
        }

        /// With one frame more, AVFoundation finds no track. This fails if the limit is
        /// set too high.
        @Test("the longest movie plays, and a longer one is refused")
        func frameLimit() async throws {
            let format = PCMFormat(encoding: .uint8, sampleRate: 48_000, channels: 1)
            let frames = MuxMovie.pcmFrameLimit
            let (_, asset) = try serve(format, length: frames)
            let duration = CMTime(value: frames, timescale: 48_000)
            #expect(try await asset.load(.duration) == duration)
            let last = (frames - 1_000)..<frames
            let range = CMTimeRange(start: CMTime(value: last.lowerBound, timescale: 48_000), end: duration)
            let stored = try await DecodedPCM.read(asset, as: .stored, timeRange: range)
            expectSame(stored.bytes, PCMPattern(format: format).data(frames: last))

            for byteCount in [frames + 1, Int64.max] {
                #expect(performing: { try MuxMovie(pcm: format, byteCount: byteCount) }, throws: {
                    if case MuxError.unrepresentable = $0 { true } else { false }
                })
            }
        }

        @Test("a file without a whole frame is refused", arguments: [Int64.min, -1, 0, 3])
        func empty(byteCount: Int64) {
            let format = PCMFormat(encoding: .int16, sampleRate: 48_000, channels: 2)
            #expect(throws: MuxError.emptyPCM) { try MuxMovie(pcm: format, byteCount: byteCount) }
        }

        @Test("chunks have whole frames, and all but the last the same length")
        func chunks() throws {
            // 18 bytes per frame.
            let format = PCMFormat(encoding: .int24, sampleRate: 48_000, channels: 6)
            let framesPerChunk = MuxMovie.pcmChunkByteCount / 18
            let movie = try MuxMovie(pcm: format, byteCount: Int64((2 * framesPerChunk + 10) * 18 + 7))
            let tree = BoxTree(movie.header)
            let stbl = "/moov/trak/mdia/minf/stbl"
            let co64 = try #require(tree.all(stbl + "/co64").first).lowerBound
            #expect(tree.u32(co64 + 4) == 3)
            for chunk in 0..<3 {
                #expect(tree.u64(co64 + 8 + chunk * 8) == UInt64(movie.header.count + chunk * framesPerChunk * 18))
            }
            let stsc = try #require(tree.all(stbl + "/stsc").first).lowerBound
            #expect((0..<7).map { tree.u32(stsc + 4 + $0 * 4) } == [2, 1, UInt32(framesPerChunk), 1, 3, 10, 1])
        }
    }
}
