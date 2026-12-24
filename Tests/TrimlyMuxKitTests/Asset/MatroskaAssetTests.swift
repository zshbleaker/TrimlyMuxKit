import AVFoundation
import Foundation
import Testing
@testable import TrimlyMuxKit

extension AVFoundationTests {
    /// MKV files from the URL to the samples: AVFoundation opens each fixture, reads video
    /// with B-frames in passthrough with valid decode times, decodes every audio codec to
    /// the sine of 440 Hz the fixtures hold, makes images, keeps HDR10, trims the priming
    /// of AAC exactly, and exports to a MOV that reads back.
    @Suite("Matroska assets")
    struct MatroskaAssetTests {
        private let cache = MuxMovieCache(store: nil, log: .disabled)

        private func asset(_ name: String) -> AVURLAsset {
            MuxAsset.make(url: MKVFixtures.url(name), cache: cache)
        }

        @Test("every fixture opens with its tracks and its duration", arguments: MKVFixtures.all)
        func opens(name: String) async throws {
            let asset = asset(name)
            let (playable, duration, tracks) = try await asset.load(.isPlayable, .duration, .tracks)
            #expect(playable)
            let video = tracks.filter { $0.mediaType == .video }.count
            let audio = tracks.filter { $0.mediaType == .audio }.count
            #expect(video == (name.hasSuffix(".mka") ? 0 : 1))
            #expect(audio == (name == "h264_vfr.mkv" ? 0 : 1))
            // Within one frame at 30 fps of what ffprobe says.
            let expected = try AssetProbe.expectedDuration(name)
            #expect(abs(duration.seconds - expected) <= 1.0 / 30 + 0.001, "\(name): \(duration.seconds) vs \(expected)")
        }

        @Test("H.264 with B-frames reads in passthrough: 60 samples, 2 sync, valid decode times")
        func passthroughVideo() async throws {
            let pass = try await AssetProbe.videoPassthrough(asset("h264_bframes_aac.mkv"))
            #expect(pass.samples == 60)
            #expect(pass.sync == 2)
            #expect(pass.decodeTimesIncrease)
            #expect(pass.decodeNeverAfterPresentation)
        }

        @Test("every audio codec decodes to the sine of 440 Hz", arguments: [
            "h264_bframes_aac.mkv", "h264_nobframes_ac3.mkv", "hevc_hdr10_eac3.mkv", "prores_pcm.mkv",
            "h264_flac.mkv", "h264_alac.mkv", "h264_mp3.mkv", "aac_only.mka",
        ])
        func audioDecodes(name: String) async throws {
            let (rms, frames, _) = try await AssetProbe.audioRMS(asset(name))
            // ffmpeg's sine has an amplitude of 1/8, which is an RMS of 0.0884.
            #expect(rms > 0.07 && rms < 0.11, "\(name) rms \(rms)")
            #expect(frames > 90_000, "\(name) frames \(frames)")
        }

        @Test("video decodes, and images can be made at 0 s, 1 s and 1.7 s",
              arguments: MKVFixtures.all.filter { !$0.hasSuffix(".mka") })
        func frames(name: String) async throws {
            let asset = asset(name)
            let decoded = try await AssetProbe.decodedVideoFrames(asset)
            #expect(decoded >= (name == "h264_vfr.mkv" ? 20 : 56), "\(name) decoded \(decoded)")
            let generator = AVAssetImageGenerator(asset: asset)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            for seconds in [0.0, 1.0, 1.7] {
                let (image, actual) = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600))
                #expect(image.width == 320)
                #expect(abs(actual.seconds - seconds) < 0.11, "\(name) at \(seconds): \(actual.seconds)")
            }
        }

        @Test("ProRes decodes: the frame header that Matroska strips is put back")
        func proRes() async throws {
            #expect(try await AssetProbe.decodedVideoFrames(asset("prores_pcm.mkv")) == 60)
        }

        @Test("HDR10 stays HDR10: PQ, mastering display and content light level")
        func hdr10() async throws {
            let track = try #require(try await asset("hevc_hdr10_eac3.mkv").loadTracks(withMediaType: .video).first)
            let format = try #require(try await track.load(.formatDescriptions).first)
            let transfer = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction)
            #expect(transfer as? String == kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
            #expect((CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_MasteringDisplayColorVolume) as? Data)?.count == 24)
            #expect(CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_ContentLightLevelInfo) as? Data
                    == Data([0x03, 0xE8, 0x01, 0x90]))
        }

        @Test("the priming packet of AAC is trimmed exactly: the track starts at 0 with 1024 frames skipped")
        func aacPriming() async throws {
            let asset = asset("aac_only.mka")
            let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
            let (range, segments) = try await track.load(.timeRange, .segments)
            #expect(range.start == .zero)
            #expect(segments.first?.timeMapping.source.start == CMTime(value: 1024, timescale: 48000))
            let (_, frames, first) = try await AssetProbe.audioRMS(asset)
            #expect(first == 0)
            #expect(frames == 95 * 1024 - 1024)
        }

        /// AVFoundation takes the duration of a movie with AAC to be the media less the 2112
        /// frames of priming that Apple's encoder makes, whatever the edit list says, unless
        /// the movie states its own. The last packet of this file would then start after the
        /// "end" (95 232 > 95 168), and a reader without a time range returned it or not
        /// depending on timing: about 2 % of the reads came back 1024 frames short.
        @Test("an asset with only AAC is as long as its track, and every read returns the last packet")
        func aacTail() async throws {
            let duration = try await asset("aac_only.mka").load(.duration)
            #expect(duration == CMTime(value: 94 * 1024, timescale: 48000))
            let counts = try await withThrowingTaskGroup(of: [Int].self) { group in
                for _ in 0..<4 {
                    group.addTask {
                        var counts: [Int] = []
                        for _ in 0..<50 { counts.append(try await AssetProbe.decodedAudioFrames(asset("aac_only.mka"))) }
                        return counts
                    }
                }
                return try await group.reduce(into: []) { $0 += $1 }
            }
            #expect(counts.count == 200)
            #expect(counts.filter { $0 != 94 * 1024 } == [])
        }

        @Test("a passthrough export writes a MOV that reads back with every frame")
        func passthroughExport() async throws {
            let source = asset("h264_bframes_aac.mkv")
            try await withTemporaryDirectory { directory in
                let output = directory.appending(path: "export.mov")
                let session = try #require(AVAssetExportSession(asset: source, presetName: AVAssetExportPresetPassthrough))
                try await session.export(to: output, as: .mov)
                let exported = AVURLAsset(url: output)
                #expect(try await exported.loadTracks(withMediaType: .audio).count == 1)
                let pass = try await AssetProbe.videoPassthrough(exported)
                #expect(pass.samples == 60)
            }
        }

        @Test("a file that is missing or no Matroska fails to load and does not hang")
        func failures() async throws {
            let missing = MuxAsset.make(url: URL(filePath: "/nonexistent/clip.mkv"), cache: cache)
            await #expect(throws: (any Error).self) { _ = try await missing.load(.tracks) }
            try await withTemporaryDirectory { directory in
                let garbage = directory.appending(path: "garbage.mkv")
                try Data(repeating: 0x42, count: 8192).write(to: garbage)
                let asset = MuxAsset.make(url: garbage, cache: cache)
                await #expect(throws: (any Error).self) { _ = try await asset.load(.tracks) }
            }
        }
    }
}
