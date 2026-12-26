import AVFoundation
import Foundation
import Testing
@testable import TrimlyMuxKit

/// Reads assets the way an app does, through AVFoundation.
enum AssetProbe {
    /// The duration that ffprobe states for a fixture. For the one that is cut off, the
    /// end of the last complete video frame that ffprobe lists.
    static func expectedDuration(_ name: String) throws -> Double {
        if name.contains("truncated") {
            let (_, index) = try MKVFixtures.index(name)
            let complete = try #require(index.track(1)).recordCount
            let video = try MKVFixtures.probe(name).packets.filter { $0.stream_index == 0 }.prefix(complete)
            return (video.map(\.pts).max() ?? 0) + 1.0 / 30
        }
        let duration = try #require(try MKVFixtures.demuxer(name).container.durationNs)
        return Double(duration) / 1e9
    }

    /// The loudness, number of samples (of all channels) and start of the decoded sound.
    static func audioRMS(_ asset: AVAsset) async throws -> (rms: Double, frames: Int, firstTime: Double?) {
        var sum = 0.0
        var count = 0
        var first: Double?
        try await read(asset, .audio, floatPCM) { buffer in
            if first == nil { first = CMSampleBufferGetPresentationTimeStamp(buffer).seconds }
            for value in floats(buffer) {
                sum += Double(value * value)
                count += 1
            }
        }
        return (count > 0 ? (sum / Double(count)).squareRoot() : 0, count, first)
    }

    static let floatPCM: [String: any Sendable] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsNonInterleaved: false,
    ]

    static func floats(_ buffer: CMSampleBuffer) -> [Float] {
        guard let block = CMSampleBufferGetDataBuffer(buffer) else { return [] }
        let length = CMBlockBufferGetDataLength(block)
        var samples = [Float](repeating: 0, count: length / MemoryLayout<Float>.size)
        _ = samples.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
        }
        return samples
    }

    /// How many audio frames a reader without a time range decodes.
    static func decodedAudioFrames(_ asset: AVAsset) async throws -> Int {
        var frames = 0
        try await read(asset, .audio, [AVFormatIDKey: kAudioFormatLinearPCM]) {
            frames += CMSampleBufferGetNumSamples($0)
        }
        return frames
    }

    struct VideoPass {
        var samples = 0
        var sync = 0
        var decodeTimesIncrease = true
        var decodeNeverAfterPresentation = true
    }

    static func videoPassthrough(_ asset: AVAsset) async throws -> VideoPass {
        var pass = VideoPass()
        var previous = CMTime.negativeInfinity
        try await read(asset, .video, nil) { buffer in
            guard CMSampleBufferGetNumSamples(buffer) > 0 else { return }
            pass.samples += 1
            let dts = CMSampleBufferGetDecodeTimeStamp(buffer)
            let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
            if dts.isValid {
                if dts <= previous { pass.decodeTimesIncrease = false }
                if dts > pts { pass.decodeNeverAfterPresentation = false }
                previous = dts
            }
            let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[CFString: Any]]
            if !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false) { pass.sync += 1 }
        }
        return pass
    }

    static func decodedVideoFrames(_ asset: AVAsset) async throws -> Int {
        var frames = 0
        try await read(asset, .video, [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]) {
            if CMSampleBufferGetImageBuffer($0) != nil { frames += 1 }
        }
        return frames
    }

    /// Reads the first track of a kind to its end, and expects that to succeed.
    static func read(
        _ asset: AVAsset, _ type: AVMediaType, _ settings: [String: any Sendable]?, _ body: (CMSampleBuffer) -> Void
    ) async throws {
        let track = try #require(try await asset.loadTracks(withMediaType: type).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        reader.add(output)
        guard reader.startReading() else { throw try #require(reader.error) }
        while let buffer = await output.nextSampleBuffer() { body(buffer) }
        #expect(reader.status == .completed, "\(String(describing: reader.error))")
    }
}
