import AVFoundation
import Foundation
import Testing
import VideoToolbox
@testable import TrimlyMuxKit

extension AVFoundationTests {
    /// WebM files from the URL to the samples: VP9 and AV1 decode, Opus and Vorbis decode
    /// to the chirp the fixtures hold, in line with the source to the sample, so that
    /// priming (the pre-skip of Opus, the first block of Vorbis) is trimmed once, not twice
    /// or never, and an export to MOV reads back.
    ///
    /// AV1 needs a hardware decoder, which Macs have from M3 on. VP9 needs one too, which
    /// a virtual machine lacks. Without one the cases that need it are left out.
    @Suite("WebM assets")
    struct WebMAssetTests {
        static let av1Decodes = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
        static let vp9Decodes = MuxDecoders.decodesVP9
        /// All with the same content of 2 s, unlike `vp9_gop.webm`.
        static let playable = MKVFixtures.webM.filter {
            (av1Decodes || !$0.hasPrefix("av1")) && (vp9Decodes || !$0.hasPrefix("vp9")) && $0 != "vp9_gop.webm"
        }

        private let cache = MuxMovieCache(store: nil, log: .disabled)

        private func asset(_ name: String) -> AVURLAsset {
            MuxAsset.make(url: MKVFixtures.url(name), cache: cache)
        }

        /// The sound of the fixtures at sample `n` of 48 kHz: a chirp from 200 to 1400 Hz.
        static func chirp(_ n: Int) -> Double {
            let t = Double(n) / 48000
            return 0.125 * sin(2 * .pi * (200 * t + 300 * t * t))
        }

        /// By how many samples the decoded sound is late against the chirp, where it matches
        /// best, in windows of 0.2 s that start at the samples `windows`.
        static func chirpLags(_ asset: AVAsset, windows: [Int]) async throws -> [Int] {
            var samples: [Float] = []
            let settings = AssetProbe.floatPCM.merging([AVNumberOfChannelsKey: 1, AVSampleRateKey: 48000]) { $1 }
            try await AssetProbe.read(asset, .audio, settings) { samples += AssetProbe.floats($0) }
            // The chirp never repeats, so there is one peak over the whole priming of Vorbis.
            // Later windows only look near the lag of the first.
            var first: Int?
            return windows.map { start in
                let source = (start..<(start + 9600)).map(chirp)
                func score(_ lag: Int) -> Double {
                    var sum = 0.0
                    for (i, value) in source.enumerated() {
                        let n = start + i + lag
                        if n >= 0, n < samples.count { sum += Double(samples[n]) * value }
                    }
                    return sum
                }
                let range = first.map { ($0 - 64)...($0 + 64) } ?? -1500...1500
                let lag = range.max { score($0) < score($1) } ?? .max
                first = first ?? lag
                return lag
            }
        }

        @Test("every playable fixture opens with its tracks and its duration", arguments: playable)
        func opens(name: String) async throws {
            let (playable, duration, tracks) = try await asset(name).load(.isPlayable, .duration, .tracks)
            #expect(playable)
            let video = tracks.filter { $0.mediaType == .video }.count
            let audio = tracks.filter { $0.mediaType == .audio }.count
            #expect(video == (name == "opus_only.webm" ? 0 : 1))
            #expect(audio == (name == "vp9_hdr10.webm" ? 0 : 1))
            // ffprobe says 2.008 (the last packet of Opus), 2.021 (Vorbis), 2.0 otherwise.
            #expect(abs(duration.seconds - 2) <= 1.0 / 30 + 0.001, "\(name): \(duration.seconds)")
        }

        @Test("a VP8 file fails to load and does not open as a sound file")
        func vp8Fails() async throws {
            await #expect(performing: { _ = try await asset("vp8_opus.webm").load(.tracks) }, throws: {
                ($0 as? AVError)?.code == .fileFormatNotRecognized
            })
        }

        /// A VM can report hardware support while AVFoundation / VideoToolbox
        /// cannot start a decoder (−11800 ← −19092). Still check all compressed
        /// samples on those hosts.
        private func checkFrames(_ asset: AVAsset, name: String) async throws -> Bool {
            do {
                let count = try await AssetProbe.decodedVideoFrames(asset)
                #expect(count == 60, "\(name)")
                return true
            } catch where name.hasPrefix("av1") || name.hasPrefix("vp9") {
                print("No usable decoder for \(name), checking compressed frames instead")
                #expect(try await AssetProbe.videoPassthrough(asset).samples == 60)
                return false
            }
        }

        @Test("video decodes every frame, and images can be made at 0 s, 1 s and 1.7 s",
              arguments: playable.filter { $0 != "opus_only.webm" })
        func frames(name: String) async throws {
            let asset = asset(name)
            guard try await checkFrames(asset, name: name) else { return }
            let generator = AVAssetImageGenerator(asset: asset)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            for seconds in [0.0, 1.0, 1.7] {
                let (image, actual) = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600))
                #expect(image.width == 320)
                #expect(abs(actual.seconds - seconds) < 0.04, "\(name) at \(seconds): \(actual.seconds)")
            }
        }

        @Test("a file with several groups of pictures decodes from one to the next", .enabled(if: vp9Decodes))
        func groupsOfPictures() async throws {
            let asset = asset("vp9_gop.webm")
            #expect(abs(try await asset.load(.duration).seconds - 8) < 0.04)
            #expect(try await AssetProbe.videoPassthrough(asset).sync == 8)
            #expect(try await AssetProbe.decodedVideoFrames(asset) == 240)
        }

        @Test("VP9 in HDR10 stays PQ")
        func hdr10() async throws {
            let track = try #require(try await asset("vp9_hdr10.webm").loadTracks(withMediaType: .video).first)
            let format = try #require(try await track.load(.formatDescriptions).first)
            let transfer = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction)
            #expect(transfer as? String == kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
        }

        @Test("Opus and Vorbis decode the whole chirp from time zero",
              arguments: MKVFixtures.webM.filter { (av1Decodes || !$0.hasPrefix("av1")) && !["vp9_gop.webm", "vp9_hdr10.webm"].contains($0) })
        func audioDecodes(name: String) async throws {
            let asset = asset(name)
            let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
            let format = try #require(try await track.load(.formatDescriptions).first)
            let channels = Int(try #require(CMAudioFormatDescriptionGetStreamBasicDescription(format)).pointee.mChannelsPerFrame)
            let (rms, samples, first) = try await AssetProbe.audioRMS(asset)
            // An amplitude of 1/8 is an RMS of 0.0884, in every channel.
            #expect(rms > 0.07 && rms < 0.11, "\(name) rms \(rms)")
            // 2 s at 48 kHz, give or take the padding of the last packet.
            let frames = samples / max(channels, 1)
            #expect(abs(frames - 96000) <= 1024, "\(name) frames \(frames)")
            #expect(first == 0, "\(name) first \(String(describing: first))")
        }

        /// The last block states its DiscardPadding, which for these files is 648 samples of
        /// Opus and 256 of Vorbis. Without heeding it a track runs on past the source.
        @Test("the sound ends where the source ended: the padding of the last packet is not played",
              arguments: ["vp9_opus.webm", "vp9_vorbis.webm"])
        func audioEndsExactly(name: String) async throws {
            let asset = asset(name)
            let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
            let end = try await track.load(.timeRange).end
            // Opus is timed by its packets, exactly. Vorbis is timed by block times in
            // milliseconds.
            let tolerance = name.contains("opus") ? 0.0 : 0.001
            #expect(abs(end.seconds - 2) <= tolerance, "\(name) ends at \(end.seconds)")
            let (_, samples, _) = try await AssetProbe.audioRMS(asset)
            let channels = name.contains("vorbis") ? 2 : 1
            let frames = samples / channels
            #expect(abs(frames - 96000) <= (name.contains("opus") ? 0 : 48), "\(name) frames \(frames)")
        }

        @Test("the sound is in phase with the source: priming is trimmed exactly once",
              arguments: ["vp9_opus.webm", "vp9_vorbis.webm", "opus_only.webm"])
        func audioInPhase(name: String) async throws {
            // Once after the codec has warmed up, then twice more: with packet lengths other
            // than the decoder's, the sound would drift or tear.
            let lags = try await Self.chirpLags(asset(name), windows: [4800, 48000, 76800])
            // Apple's Vorbis decoder starts 16 samples early. It does the same with an Ogg
            // file that holds the same packets (macOS 27).
            let expected = name.contains("vorbis") ? -16 : 0
            #expect(lags.allSatisfy { abs($0 - expected) <= 2 }, "\(name) lags \(lags)")
        }

        /// To MOV, since MP4 refuses Vorbis in passthrough.
        @Test("a passthrough export writes a MOV that reads back with every frame and the sound",
              arguments: playable.filter { ["vp9_opus.webm", "av1_opus.webm", "vp9_vorbis.webm"].contains($0) })
        func passthroughExport(name: String) async throws {
            let source = asset(name)
            try await withTemporaryDirectory { directory in
                let output = directory.appending(path: "export.mov")
                let session = try #require(AVAssetExportSession(asset: source, presetName: AVAssetExportPresetPassthrough))
                try await session.export(to: output, as: .mov)
                let exported = AVURLAsset(url: output)
                _ = try await checkFrames(exported, name: name)
                let (rms, _, _) = try await AssetProbe.audioRMS(exported)
                #expect(rms > 0.07 && rms < 0.11, "\(name) rms \(rms)")
            }
        }
    }
}
