//
//  CompressedFrameDecoder.swift
//  TrimlyMuxKit
//
//  Frames for a video track that `AVAssetImageGenerator` refuses outright.
//  On iOS 27 the generator answers a VP9 WebM track with `AVErrorNoSourceTrack`
//  (−11869 ← −12430) at every time, although the device has the decoder
//  (`VTIsHardwareDecodeSupported(vp09)` after registration) and AVPlayer
//  readies the item; macOS generates the same frames (iPhone log, 2026-10-28).
//  This reads the track's compressed samples — passthrough, so no decoder is
//  involved in reading — and decodes them with a `VTDecompressionSession`,
//  which does use the registered decoder.
//
//  Slow path by design: every frame from the preceding key frame is decoded,
//  so it runs only after the generator has refused. Frames are matched in
//  output order, which is presentation order for VP9 and AV1 (no reordering);
//  a codec with B-frames would need sorting first.
//
//  Each requested time is decoded from its own key frame (audit 261028 P5):
//  times that share one key frame share one read and decode, and the seconds
//  between one group and the next are skipped, not decoded through. A filmstrip
//  of a one-hour WebM used to decode the whole hour to reach its last tile. The
//  key frame comes from the track's sample table (`AVSampleCursor`, no media
//  bytes read), and a passthrough `AVAssetReader` started at it begins there —
//  measured on macOS 27 (`CompressedFrameDecoderTests`): started at 3.4 s of a
//  file with key frames every second, its first sample is the one at 3.0 s.
//

import Foundation
import CoreGraphics
import ImageIO
import AVFoundation
import CoreImage
import VideoToolbox

public nonisolated enum CompressedFrameDecoder {
    public enum DecodeError: Error {
        case noVideoTrack
        case noFrames
        case reader((any Error)?)
        case decoder(OSStatus)
    }

    /// The generator refusal this path exists for. Any other failure (a
    /// network read, a damaged sample) would fail here the same way.
    public static func handles(_ error: any Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == AVFoundationErrorDomain
            && nsError.code == AVError.Code.noSourceTrack.rawValue
    }

    /// Still images of a flat asset. Use VideoToolbox only when the system
    /// generator refuses its source track (notably VP9 on iOS).
    public static func images(
        asset: AVAsset, at times: [CMTime], maximumSize: CGSize? = nil
    ) async throws -> [CMTime: CGImage] {
        // Local to this call, with exactly one image request in flight at a time.
        nonisolated(unsafe) let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        if let maximumSize { generator.maximumSize = maximumSize }
        var result: [CMTime: CGImage] = [:]
        do {
            for time in times where result[time] == nil {
                try Task.checkCancellation()
                result[time] = try await generator.image(at: time).image
            }
            return result
        } catch where handles(error) {
            return try await frames(asset: asset, at: times, maximumSize: maximumSize)
        }
    }

    /// Decode directly after an existing generator has refused the track.
    public static func frames(
        asset: AVAsset, at times: [CMTime], maximumSize: CGSize?
    ) async throws -> [CMTime: CGImage] {
        try await frames(asset: asset, at: times, maximumSize: maximumSize, tally: nil)
    }

    public static func frame(asset: AVAsset, at time: CMTime, maximumSize: CGSize?) async throws -> CGImage {
        guard let image = try await frames(asset: asset, at: [time], maximumSize: maximumSize)[time] else {
            throw DecodeError.noFrames
        }
        return image
    }

    /// The first frame presented at or after each of `times`; the last frame
    /// for a time past it. `maximumSize` bounds the oriented frame, as
    /// `AVAssetImageGenerator.maximumSize` does.
    static func frames(
        asset: AVAsset,
        at times: [CMTime],
        maximumSize: CGSize?,
        tally: Tally?
    ) async throws -> [CMTime: CGImage] {
        guard !times.isEmpty else { return [:] }
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw DecodeError.noVideoTrack
        }
        let (formats, transform, naturalSize) = try await track.load(
            .formatDescriptions, .preferredTransform, .naturalSize
        )
        guard let format = formats.first else { throw DecodeError.noVideoTrack }
        let plan = Plan(
            times: times.sorted(),
            pixelSize: pixelSize(naturalSize: naturalSize, transform: transform, maximumSize: maximumSize),
            orientation: orientation(of: transform)
        )
        // Safety: `AVAsset` / `AVAssetTrack` are not Sendable; they are handed to
        // one blocking worker and used only there, and the caller awaits it.
        nonisolated(unsafe) let (source, videoTrack) = (asset, track)
        return try await BlockingWork.run { isCancelled in
            var result: [CMTime: CGImage] = [:]
            let groups = groups(for: plan.times, track: videoTrack)
            for (index, group) in groups.enumerated() {
                if isCancelled() { throw CancellationError() }
                if let frames = try decode(source, track: videoTrack, format: format, from: group.start,
                                           plan: plan.with(times: group.times), tally: tally) {
                    result.merge(frames) { _, new in new }
                    continue
                }
                // A reader that does not begin on a key frame would decode
                // garbage. Then this one and every later time are decoded in
                // one pass from the beginning — once, not once per group.
                let rest = groups[index...].flatMap(\.times)
                let frames = try decode(source, track: videoTrack, format: format, from: .zero,
                                        plan: plan.with(times: rest), tally: tally)
                result.merge(frames ?? [:]) { _, new in new }
                break
            }
            return result
        }
    }

    private struct Plan: Sendable {
        let times: [CMTime]
        let pixelSize: CGSize
        let orientation: CGImagePropertyOrientation

        func with(times: [CMTime]) -> Plan { Plan(times: times, pixelSize: pixelSize, orientation: orientation) }
    }

    /// Requested times that decode from one key frame.
    struct Group: Equatable, Sendable {
        let start: CMTime
        var times: [CMTime]
    }

    /// `times` (ascending) grouped by the key frame each starts from: runs of
    /// equal `starts` (the key frame of `times[i]` is `starts[i]`) become one
    /// group, in order.
    static func groups(times: [CMTime], starts: [CMTime]) -> [Group] {
        var groups: [Group] = []
        for (time, start) in zip(times, starts) {
            if let last = groups.last, last.start == start {
                groups[groups.count - 1].times.append(time)
            } else {
                groups.append(Group(start: start, times: [time]))
            }
        }
        return groups
    }

    /// The groups of `times` (ascending) in `track`. A track without a usable
    /// sample table is one group from the first time on, as AVFoundation
    /// snaps the reader to a key frame itself.
    private static func groups(for times: [CMTime], track: AVAssetTrack) -> [Group] {
        var starts: [CMTime] = []
        for time in times {
            guard let start = keyFrameStart(of: track, at: time) else {
                return [Group(start: times[0], times: times)]
            }
            starts.append(start)
        }
        return groups(times: times, starts: starts)
    }

    /// The presentation time of the key frame at or before the frame `time`
    /// falls on (the last key frame for a time past the end), read from the
    /// sample table without touching media data; `nil` when the track has none.
    static func keyFrameStart(of track: AVAssetTrack, at time: CMTime) -> CMTime? {
        guard let cursor = track.makeSampleCursor(presentationTimeStamp: time) else { return nil }
        while !cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue {
            if cursor.stepInDecodeOrder(byCount: -1) == 0 { break }
        }
        let start = cursor.presentationTimeStamp
        return start.isNumeric ? start : nil
    }

    /// What a call cost, for tests: how many readers it opened and how many
    /// compressed samples it fed the decoder. Touched only on the decode thread.
    ///
    /// Safety: the counters are written only by the one blocking decode worker,
    /// and tests read them after the awaited decode call has returned.
    final class Tally: @unchecked Sendable {
        var readers = 0
        var samplesDecoded = 0
    }

    /// Safety: written by the decoder's output callback and read only after
    /// `VTDecompressionSessionWaitForAsynchronousFrames` has returned, which
    /// orders the callback's write before the read.
    private final class Output: @unchecked Sendable {
        var frame: (buffer: CVPixelBuffer, time: CMTime)?
    }

    /// `nil` when reading from `start` did not begin on a key frame.
    private static func decode(
        _ asset: AVAsset,
        track: AVAssetTrack,
        format: CMFormatDescription,
        from start: CMTime,
        plan: Plan,
        tally: Tally?
    ) throws -> [CMTime: CGImage]? {
        tally?.readers += 1
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        reader.add(output)
        reader.timeRange = CMTimeRange(start: start, end: .positiveInfinity)
        guard reader.startReading() else { throw DecodeError.reader(reader.error) }
        defer { reader.cancelReading() }

        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: Int(plan.pixelSize.width),
            kCVPixelBufferHeightKey: Int(plan.pixelSize.height),
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var created: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: nil,
            formatDescription: format,
            decoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &created
        )
        guard status == noErr, let session = created else { throw DecodeError.decoder(status) }
        defer { VTDecompressionSessionInvalidate(session) }

        var pending = plan.times[...]
        var result: [CMTime: CGImage] = [:]
        var last: CVPixelBuffer?
        var isFirst = true
        while !pending.isEmpty, let sample = output.copyNextSampleBuffer() {
            guard CMSampleBufferGetNumSamples(sample) > 0 else { continue }
            if isFirst {
                isFirst = false
                if start > .zero, !isSync(sample) { return nil }
            }
            tally?.samplesDecoded += 1
            let decoded = Output()
            let decodeStatus = VTDecompressionSessionDecodeFrame(
                session, sampleBuffer: sample, flags: [], infoFlagsOut: nil
            ) { status, _, imageBuffer, presentationTime, _ in
                if status == noErr, let imageBuffer {
                    decoded.frame = (imageBuffer, presentationTime)
                }
            }
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            guard decodeStatus == noErr else { throw DecodeError.decoder(decodeStatus) }
            // A VP9 hidden (alt-ref) frame decodes to nothing.
            guard let frame = decoded.frame else { continue }
            last = frame.buffer
            while let next = pending.first, next <= frame.time {
                result[next] = try image(frame.buffer, orientation: plan.orientation)
                pending.removeFirst()
            }
        }
        if let last {
            for time in pending {
                result[time] = try image(last, orientation: plan.orientation)
            }
        }
        guard !result.isEmpty else { throw DecodeError.noFrames }
        return result
    }

    private static func isSync(_ sample: CMSampleBuffer) -> Bool {
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
            as? [[CFString: Any]]
        return (attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) != true
    }

    private static let context = CIContext(options: [.cacheIntermediates: false])

    private static func image(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) throws -> CGImage {
        let oriented = CIImage(cvPixelBuffer: buffer).oriented(orientation)
        guard let image = context.createCGImage(oriented, from: oriented.extent) else {
            throw DecodeError.noFrames
        }
        return image
    }

    /// The decoded (pre-rotation) size that fits the oriented frame into
    /// `maximumSize`, never upscaled; even, as decoders prefer.
    static func pixelSize(naturalSize: CGSize, transform: CGAffineTransform, maximumSize: CGSize?) -> CGSize {
        let oriented = naturalSize.applying(transform)
        let width = abs(oriented.width), height = abs(oriented.height)
        guard width > 0, height > 0 else { return naturalSize }
        var scale = 1.0
        if let maximumSize, maximumSize.width > 0, maximumSize.height > 0 {
            scale = min(1, maximumSize.width / width, maximumSize.height / height)
        }
        func even(_ value: CGFloat) -> CGFloat { max(2, (value * scale / 2).rounded() * 2) }
        return CGSize(width: even(naturalSize.width), height: even(naturalSize.height))
    }

    /// The quarter turns a track's preferred transform describes.
    static func orientation(of transform: CGAffineTransform) -> CGImagePropertyOrientation {
        switch (transform.a, transform.b, transform.c, transform.d) {
        case (0, 1, -1, 0): .right
        case (0, -1, 1, 0): .left
        case (-1, 0, 0, -1): .down
        default: .up
        }
    }
}
