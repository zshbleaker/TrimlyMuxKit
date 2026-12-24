import AVFoundation
import Testing
@testable import TrimlyMuxKit

extension AVFoundationTests {
    /// What a passthrough export makes of the movie of a raw PCM file.
    @Suite("Export of a PCM file", .timeLimit(.minutes(5)))
    struct PCMExportTests {
        static let formats = PCMFormat.layouts(sampleRate: 48_000, channels: 2) + PCMFormat.layouts(sampleRate: 96_000, channels: 6)
        static let frames: Range<Int64> = 12_345..<35_801

        private func serve(_ format: PCMFormat) -> AVURLAsset {
            let length = Int64(50_000 * format.bytesPerFrame)
            return PCMAsset.make(format, reader: PCMPatternReader(pattern: PCMPattern(format: format), length: length))
        }

        private func range(_ format: PCMFormat) -> CMTimeRange {
            let scale = CMTimeScale(format.sampleRate)
            return CMTimeRange(
                start: CMTime(value: Self.frames.lowerBound, timescale: scale), end: CMTime(value: Self.frames.upperBound, timescale: scale)
            )
        }

        private func export(_ asset: AVAsset, _ range: CMTimeRange?, as type: AVFileType, to url: URL) async throws -> DecodedPCM {
            let session = try #require(AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough))
            #expect(session.supportedFileTypes.contains(type))
            if let range { session.timeRange = range }
            try await session.export(to: url, as: type)
            return try await DecodedPCM.read(AVURLAsset(url: url), as: .stored)
        }

        /// The samples of the exported range in the byte order of `result`.
        private func expected(_ format: PCMFormat, like result: DecodedPCM) -> Data {
            var format = format
            format.byteOrder = result.isBigEndian ? .big : .little
            return PCMPattern(format: format).data(frames: Self.frames)
        }

        @Test("a range goes into a WAV file, to the sample", arguments: formats)
        func wav(format: PCMFormat) async throws {
            try await withTemporaryDirectory { directory in
                let asset = serve(format)
                let result = try await export(asset, range(format), as: .wav, to: directory.appending(component: "clip.wav"))
                #expect(result.channels == format.channels)
                #expect(result.sampleRate == Double(format.sampleRate))
                let expected = expected(format, like: result)
                #expect(result.bytes.count == expected.count)
                // AVFoundation reverses the bytes of these by way of `Float`.
                let isRounded = format.byteOrder == .big && [.int32, .float64].contains(format.encoding)
                withKnownIssue("AVFoundation keeps 24 significant bits", isIntermittent: true) {
                    #expect(result.bytes == expected)
                } when: { isRounded }
            }
        }

        @Test("a composition of the movie exports the same way", arguments: PCMFormat.layouts(sampleRate: 48_000, channels: 2))
        func composition(format: PCMFormat) async throws {
            try await withTemporaryDirectory { directory in
                let asset = serve(format)
                let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
                let composition = AVMutableComposition()
                let copy = try #require(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
                try copy.insertTimeRange(range(format), of: track, at: .zero)
                let direct = try await export(asset, range(format), as: .wav, to: directory.appending(component: "direct.wav"))
                let composed = try await export(composition, nil, as: .wav, to: directory.appending(component: "composed.wav"))
                #expect(composed.bytes == direct.bytes)
            }
        }

        @Test("a QuickTime movie takes every format as it is", arguments: formats)
        func quickTime(format: PCMFormat) async throws {
            try await withTemporaryDirectory { directory in
                let result = try await export(
                    serve(format), range(format), as: .mov, to: directory.appending(component: "clip.mov")
                )
                #expect(result.bytes == expected(format, like: result))
            }
        }

        /// The way to a WAV file that keeps every bit in every format.
        @Test("the converter writes a part of the file exactly", arguments: formats)
        func converter(format: PCMFormat) async throws {
            try await withTemporaryDirectory { directory in
                let clip = directory.appending(component: "clip.wav")
                let source = PCMPattern(format: format).data(frames: 0..<50_000)
                let start = Self.frames.lowerBound * Int64(format.bytesPerFrame)
                let byteCount = Int64(Self.frames.count * format.bytesPerFrame)
                try await PCMConverter.writeWAV(byteCount: byteCount, format: format, to: clip) { range in
                    source.subdata(in: Int(start + range.lowerBound)..<Int(start + range.upperBound))
                }
                let result = try await DecodedPCM.read(AVURLAsset(url: clip), as: .stored)
                #expect(result.bytes == expected(format, like: result))
            }
        }
    }
}
