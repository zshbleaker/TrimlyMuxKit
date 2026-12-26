import AVFoundation
import Testing
@testable import TrimlyMuxKit

extension AVFoundationTests {
    /// What the system makes of the header of a WAV file of more than 4 GB.
    ///
    /// The files are sparse: the header, nothing, and the last samples. So a test takes
    /// neither the time nor the space of the real ones.
    @Suite("Reading RF64", .timeLimit(.minutes(2)))
    struct RF64ReadingTests {
        private static let last: Int64 = 10_000

        /// Writes the WAV file of `frames` frames of the pattern, with only the last ones.
        private func write(_ format: PCMFormat, frames: Int64, to url: URL) throws -> Data {
            let layout = try WAVLayout(format: format, byteCount: frames * Int64(format.bytesPerFrame))
            #expect(layout.header.starts(with: Array("RF64".utf8)))
            var samples = PCMPattern(format: format).data(frames: (frames - Self.last)..<frames)
            layout.convert(&samples)
            try layout.header.write(to: url)
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            try file.seek(toOffset: UInt64(layout.header.count) + UInt64(layout.sourceByteCount) - UInt64(samples.count))
            try file.write(contentsOf: samples)
            return samples
        }

        @Test("AVFoundation and Core Audio read it to its last sample", arguments: [
            PCMFormat(encoding: .int16, sampleRate: 48_000, channels: 2),
            PCMFormat(encoding: .int24, byteOrder: .big, sampleRate: 96_000, channels: 2),
            PCMFormat(encoding: .float32, sampleRate: 192_000, channels: 6),
        ])
        func lastSamples(format: PCMFormat) async throws {
            try await withTemporaryDirectory { directory in
                let url = directory.appending(component: "long.wav")
                let frames = 5_000_000_000 / Int64(format.bytesPerFrame)
                let samples = try write(format, frames: frames, to: url)

                let file = try AVAudioFile(forReading: url)
                #expect(file.length == frames)
                #expect(file.fileFormat.sampleRate == Double(format.sampleRate))
                #expect(Int(file.fileFormat.channelCount) == format.channels)

                let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
                let end = CMTime(value: frames, timescale: CMTimeScale(format.sampleRate))
                #expect(try await asset.load(.duration) == end)
                let start = CMTime(value: frames - Self.last, timescale: CMTimeScale(format.sampleRate))
                let stored = try await DecodedPCM.read(asset, as: .stored, timeRange: CMTimeRange(start: start, end: end))
                #expect(stored.start == start)
                expectSame(stored.bytes, samples)
            }
        }
    }
}
