//
//  CompressedFrameDecoderTests.swift
//  TrimlyMuxKitTests
//
//  The VideoToolbox fallback for tracks `AVAssetImageGenerator` refuses (iOS:
//  VP9 WebM → AVErrorNoSourceTrack). macOS's generator never refuses these
//  fixtures, so the fallback is called directly and checked against the
//  generator's own frames at the same times.
//
//  Lives under ``AVFoundationTests`` so it does not open readers beside the
//  Matroska / WebM suites (those hang once too many readers are in flight).
//

import AVFoundation
import CoreGraphics
import Testing
import Foundation
import ImageIO
@testable import TrimlyMuxKit

extension AVFoundationTests {
    @Suite("Compressed frame decoder (VideoToolbox fallback)")
    struct CompressedFrameDecoderTests {
        private static let vp9Decodes = MuxDecoders.decodesVP9

        private func asset(_ name: String) -> AVURLAsset {
            MuxAsset.make(url: Bundle.module.resourceURL!.appendingPathComponent("Fixtures/WebM/" + name))
        }

        /// Mean absolute difference per channel (0…255) of two images drawn at 32×32.
        private func difference(_ a: CGImage, _ b: CGImage) -> Double {
            func pixels(_ image: CGImage) -> [UInt8] {
                var data = [UInt8](repeating: 0, count: 32 * 32 * 4)
                data.withUnsafeMutableBytes { buffer in
                    let context = CGContext(
                        data: buffer.baseAddress, width: 32, height: 32, bitsPerComponent: 8,
                        bytesPerRow: 32 * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                    )
                    context?.draw(image, in: CGRect(x: 0, y: 0, width: 32, height: 32))
                }
                return data
            }
            let (pa, pb) = (pixels(a), pixels(b))
            return Double(zip(pa, pb).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }) / Double(pa.count)
        }

        @Test(
            "VP9 frames decode at the requested times and match the generator's",
            .enabled(if: vp9Decodes, "needs a VP9 decoder"),
            arguments: ["vp9_opus.webm", "vp9_vorbis.webm"]
        )
        func matchesGenerator(name: String) async throws {
            let asset = asset(name)
            let times = [0.0, 0.42, 1.7].map { CMTime(seconds: $0, preferredTimescale: 600) }
            let frames = try await CompressedFrameDecoder.frames(asset: asset, at: times, maximumSize: nil)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            for time in times {
                let image = try #require(frames[time], "\(name) at \(time.seconds)")
                #expect(image.width == 320)
                let reference = try await generator.image(at: time).image
                #expect(difference(image, reference) < 6, "\(name) at \(time.seconds)")
            }
            let first = try #require(frames[times[0]]), last = try #require(frames[times[2]])
            #expect(difference(first, last) > 6, "the 0 s and 1.7 s frames should differ")
        }

        @Test(
            "a lone frame past the first key frame decodes, bounded by the maximum size",
            .enabled(if: vp9Decodes, "needs a VP9 decoder")
        )
        func loneLaterFrame() async throws {
            let image = try await CompressedFrameDecoder.frame(
                asset: asset("vp9_opus.webm"),
                at: CMTime(seconds: 1.7, preferredTimescale: 600),
                maximumSize: CGSize(width: 160, height: 160)
            )
            #expect(image.width == 160)
        }

        // MARK: Where decoding starts (audit 261028 P5)
        //
        // `vp9_gop.webm`: 8 s, 30 fps, a key frame every second (0, 1, … 7 s). A
        // frame costs one decode of every sample from its key frame; times in
        // different seconds must not pay for the seconds between them.

        @Test(.enabled(if: vp9Decodes, "needs a VP9 decoder"))
        func stillImages() async throws {
            let times = Self.seconds([0.1, 0.5])
            let images = try await CompressedFrameDecoder.images(asset: asset("vp9_gop.webm"), at: times)
            #expect(Set(images.keys) == Set(times))
        }

        private static func seconds(_ values: [Double]) -> [CMTime] {
            values.map { CMTime(seconds: $0, preferredTimescale: 600) }
        }

        @Test(
            "times far apart each decode from their own key frame, not through the gap",
            .enabled(if: vp9Decodes, "needs a VP9 decoder")
        )
        func spreadTimesSkipTheGaps() async throws {
            let asset = asset("vp9_gop.webm")
            let times = Self.seconds([0.2, 0.4, 3.4, 7.5])
            let tally = CompressedFrameDecoder.Tally()
            let frames = try await CompressedFrameDecoder.frames(asset: asset, at: times, maximumSize: nil, tally: tally)
            #expect(frames.count == 4)
            // Decoding 0 → 7.5 s straight through is 226 samples. From the key frames
            // it is 0 → 0.4 s, 3 → 3.4 s and 7 → 7.5 s: about 13 + 13 + 16.
            #expect(tally.samplesDecoded < 60, "decoded \(tally.samplesDecoded) samples")
            #expect(tally.readers == 3, "opened \(tally.readers) readers")
        }

        @Test(
            "every group's frames match the generator's",
            .enabled(if: vp9Decodes, "needs a VP9 decoder")
        )
        func groupedFramesMatchGenerator() async throws {
            let asset = asset("vp9_gop.webm")
            let times = Self.seconds([0, 1.5, 2.9, 4.2, 6.6])
            let frames = try await CompressedFrameDecoder.frames(asset: asset, at: times, maximumSize: nil)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            for time in times {
                let image = try #require(frames[time], "at \(time.seconds)")
                let reference = try await generator.image(at: time).image
                #expect(difference(image, reference) < 6, "at \(time.seconds)")
            }
        }

        @Test(
            "a time past the end gets the last frame, and does not cost a decode from zero",
            .enabled(if: vp9Decodes, "needs a VP9 decoder")
        )
        func pastTheEnd() async throws {
            let asset = asset("vp9_gop.webm")
            let times = Self.seconds([3.4, 20])
            let tally = CompressedFrameDecoder.Tally()
            let frames = try await CompressedFrameDecoder.frames(asset: asset, at: times, maximumSize: nil, tally: tally)
            let late = try #require(frames[times[1]])
            let last = try await CompressedFrameDecoder.frame(
                asset: asset, at: CMTime(seconds: 7.95, preferredTimescale: 600), maximumSize: nil
            )
            #expect(difference(late, last) < 6)
            #expect(tally.samplesDecoded < 80, "decoded \(tally.samplesDecoded) samples")
        }

        @Test(
            "times inside one GOP share a single decode",
            .enabled(if: vp9Decodes, "needs a VP9 decoder")
        )
        func sameGOPSharesOneDecode() async throws {
            let tally = CompressedFrameDecoder.Tally()
            let frames = try await CompressedFrameDecoder.frames(
                asset: asset("vp9_gop.webm"), at: Self.seconds([3.1, 3.5, 3.9]), maximumSize: nil, tally: tally
            )
            #expect(frames.count == 3)
            #expect(tally.readers == 1)
            #expect(tally.samplesDecoded <= 30, "decoded \(tally.samplesDecoded) samples")
        }

        @Test("the key frame of a time comes from the sample table, and a passthrough reader starts on it")
        func keyFrameStart() async throws {
            let asset = asset("vp9_gop.webm")
            let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
            let starts = Self.seconds([0, 0.5, 1.0, 3.4, 7.9, 20]).map {
                CompressedFrameDecoder.keyFrameStart(of: track, at: $0)?.seconds
            }
            #expect(starts == [0, 0, 1, 3, 7, 7])

            // What the decoder relies on: a reader started at 3.4 s begins at the
            // 3.0 s key frame (a sync sample, so no NotSync attachment).
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            reader.add(output)
            reader.timeRange = CMTimeRange(start: Self.seconds([3.4])[0], end: .positiveInfinity)
            #expect(reader.startReading())
            defer { reader.cancelReading() }
            var sample = output.copyNextSampleBuffer()
            while let candidate = sample, CMSampleBufferGetNumSamples(candidate) == 0 { sample = output.copyNextSampleBuffer() }
            let first = try #require(sample)
            #expect(CMSampleBufferGetPresentationTimeStamp(first).seconds == 3.0)
            let attachments = CMSampleBufferGetSampleAttachmentsArray(first, createIfNecessary: false) as? [[CFString: Any]]
            #expect(attachments?.first?[kCMSampleAttachmentKey_NotSync] == nil)
        }

        @Test("times are grouped by the key frame they start from, in order")
        func grouping() {
            func t(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 600) }
            #expect(CompressedFrameDecoder.groups(times: [], starts: []).isEmpty)
            #expect(CompressedFrameDecoder.groups(
                times: [t(0.2), t(0.4), t(3.4), t(3.9), t(7.5)],
                starts: [t(0), t(0), t(3), t(3), t(7)]
            ) == [
                .init(start: t(0), times: [t(0.2), t(0.4)]),
                .init(start: t(3), times: [t(3.4), t(3.9)]),
                .init(start: t(7), times: [t(7.5)]),
            ])
            // Equal times (two tiles at one instant) stay together.
            #expect(CompressedFrameDecoder.groups(times: [t(1), t(1)], starts: [t(1), t(1)]).count == 1)
        }

        @Test("only the generator's no-source-track refusal takes the fallback")
        func handles() {
            #expect(CompressedFrameDecoder.handles(
                NSError(domain: AVFoundationErrorDomain, code: AVError.Code.noSourceTrack.rawValue)
            ))
            #expect(!CompressedFrameDecoder.handles(
                NSError(domain: AVFoundationErrorDomain, code: AVError.Code.decoderNotFound.rawValue)
            ))
            #expect(!CompressedFrameDecoder.handles(CancellationError()))
        }

        @Test("the decode size fits the rotated frame and the orientation follows the transform")
        func sizeAndOrientation() {
            let portrait = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 1080, ty: 0)
            #expect(CompressedFrameDecoder.orientation(of: portrait) == .right)
            #expect(CompressedFrameDecoder.orientation(of: .identity) == .up)
            // 1920×1080 rotated to 1080×1920, fitted into 540×540 → scale 0.28125.
            #expect(CompressedFrameDecoder.pixelSize(
                naturalSize: CGSize(width: 1920, height: 1080),
                transform: portrait,
                maximumSize: CGSize(width: 540, height: 540)
            ) == CGSize(width: 540, height: 304))
            #expect(CompressedFrameDecoder.pixelSize(
                naturalSize: CGSize(width: 320, height: 240), transform: .identity, maximumSize: nil
            ) == CGSize(width: 320, height: 240))
        }
    }
}
