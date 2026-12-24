import AVFoundation
import Testing
import TrimlyMuxKit

enum PCMAsset {
    /// The asset of a raw PCM file that `reader` reads.
    static func make(_ format: PCMFormat, reader: any MuxByteReader) -> AVURLAsset {
        MuxAsset.make(
            source: MuxSource(name: "sound.pcm", format: .pcm(format)) { reader },
            cache: MuxMovieCache(store: nil, log: .disabled)
        )
    }
}

/// What AVFoundation reads from the only audio track of an asset.
struct DecodedPCM: Equatable {
    var channels: Int
    var sampleRate: Double
    /// The time of the first sample.
    var start: CMTime
    /// Interleaved, in the form that was asked for.
    var bytes: Data
    /// Whether samples as they are stored have the most significant byte first.
    var isBigEndian: Bool

    /// Samples of 32 bits, as `PCMPattern.decoded(frames:)` gives them.
    var samples: [UInt32] {
        bytes.withUnsafeBytes { raw in
            (0..<(raw.count / 4)).map { raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self) }
        }
    }

    enum Form {
        /// As they are stored, without a decoder.
        case stored
        /// Decoded to 32-bit samples of the machine, integers or floats.
        case decoded(isFloat: Bool)

        fileprivate var outputSettings: [String: Any]? {
            guard case .decoded(let isFloat) = self else { return nil }
            return [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: isFloat,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
        }
    }

    private static let queue = DispatchQueue(label: "DecodedPCM", attributes: .concurrent)

    /// Reads `timeRange`, or everything.
    static func read(_ asset: AVAsset, as form: Form, timeRange: CMTimeRange? = nil) async throws -> DecodedPCM {
        let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let description = try #require(try await track.load(.formatDescriptions).first)
        let format = try #require(description.audioStreamBasicDescription)
        nonisolated(unsafe) let input = (asset: asset, track: track)
        // `copyNextSampleBuffer` blocks, and what it waits for needs a thread of the
        // cooperative pool.
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result {
                    var result = DecodedPCM(
                        channels: Int(format.mChannelsPerFrame), sampleRate: format.mSampleRate, start: .invalid,
                        bytes: Data(), isBigEndian: format.mFormatFlags & kAudioFormatFlagIsBigEndian != 0
                    )
                    try result.read(input.asset, input.track, form, timeRange)
                    return result
                })
            }
        }
    }

    private mutating func read(_ asset: AVAsset, _ track: AVAssetTrack, _ form: Form, _ timeRange: CMTimeRange?) throws {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: form.outputSettings)
        reader.add(output)
        if let timeRange { reader.timeRange = timeRange }
        guard reader.startReading() else { throw try #require(reader.error) }
        while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            if !start.isValid { start = buffer.presentationTimeStamp }
            bytes.append(try block.dataBytes())
        }
        if let error = reader.error { throw error }
    }
}
