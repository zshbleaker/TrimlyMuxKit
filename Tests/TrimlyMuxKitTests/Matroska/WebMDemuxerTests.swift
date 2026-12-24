import AudioToolbox
import CoreMedia
import Foundation
import Testing
@testable import TrimlyMuxKit

/// WebM is Matroska with the DocType `webm` and only VP8 / VP9 / AV1 video and Vorbis /
/// Opus audio, so these tests are about the codecs. Again with ffprobe's packet list as
/// ground truth: Opus packets sit exactly end to end even where a frame of 2.5 ms is not
/// a whole millisecond, the configuration of VP9 comes from its first key frame, and
/// that of AV1 and the audio cookies straight from CodecPrivate.
@Suite("WebM demuxer and index")
struct WebMDemuxerTests {
    static let videoFixtures = MKVFixtures.webM.filter { $0 != "opus_only.webm" }
    static let audioFixtures = MKVFixtures.webM.filter { $0 != "vp9_hdr10.webm" && $0 != "vp9_gop.webm" }

    /// The format description the virtual movie gets for `info`.
    static func formatDescription(_ demuxer: MKVDemuxer, _ index: MuxSampleIndex, _ info: MKVTrackInfo) throws -> CMFormatDescription {
        let track = try #require(index.track(info.number))
        return try MKVMovieBuilder.source(
            info,
            firstStoredFrame: { try demuxer.reader.readData(at: track.offsets[0], count: $0) },
            firstStoredSize: Int(track.sizes[0])
        ).formatDescription
    }

    static func atom(_ description: CMFormatDescription, _ name: String) -> Data? {
        let atoms = CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
        return (atoms as? [String: Any])?[name] as? Data
    }

    @Test("every WebM fixture opens as WebM and indexes all of its tracks", arguments: MKVFixtures.webM)
    func opens(name: String) throws {
        let (demuxer, index) = try MKVFixtures.index(name)
        #expect(demuxer.container.docType == "webm")
        #expect(demuxer.skippedTracks.isEmpty)
        let expected = ["vp9_hdr10.webm", "opus_only.webm", "vp9_gop.webm"].contains(name) ? 1 : 2
        #expect(demuxer.tracks.count == expected)
        #expect(index.tracks.count == expected)
        for info in demuxer.tracks {
            #expect(throws: Never.self) { try Self.formatDescription(demuxer, index, info) }
        }
    }

    @Test("VP8 has no system decoder: a VP8 film is refused, not opened as audio")
    func vp8IsRefused() throws {
        #expect(throws: MuxError.noPlayableTracks) { try MKVFixtures.demuxer("vp8_opus.webm") }
    }

    @Test("video packets match ffprobe: count, PTS, key frames, sizes", arguments: videoFixtures)
    func videoMatchesProbe(name: String) throws {
        let (demuxer, index) = try MKVFixtures.index(name)
        let info = try #require(demuxer.tracks.first { $0.isVideo })
        #expect(!info.reorders)
        let track = try #require(index.track(info.number))
        let packets = try MKVFixtures.probe(name).packets.filter { $0.stream_index == MKVFixtures.streamIndex(track) }
        #expect(track.recordCount == packets.count)
        for (i, packet) in packets.enumerated() where i < track.recordCount {
            #expect(track.pts[i] / 1_000_000 == Int64((packet.pts * 1000).rounded()), "\(name) #\(i)")
            #expect(track.isSync(i) == packet.flags.hasPrefix("K"), "\(name) #\(i)")
            #expect(Int(track.sizes[i]) == Int(packet.size), "\(name) #\(i)")
        }
        // No reordering in VP9 / AV1: decode order is presentation order.
        #expect(track.dts == track.pts)
    }

    @Test("audio packets match ffprobe and sit end to end on the 48 kHz clock", arguments: audioFixtures)
    func audioMatchesProbe(name: String) throws {
        let (demuxer, index) = try MKVFixtures.index(name)
        let info = try #require(demuxer.tracks.first { !$0.isVideo })
        let track = try #require(index.track(info.number))
        #expect(info.timescale == 48000)
        let packets = try MKVFixtures.probe(name).packets.filter { $0.stream_index == MKVFixtures.streamIndex(track) }
        #expect(track.recordCount == packets.count)
        for (i, packet) in packets.enumerated() where i < track.recordCount {
            let seconds = Double(track.pts[i]) / Double(track.timescale)
            #expect(abs(seconds - packet.pts) <= 0.0015, "\(name) #\(i): \(seconds) vs \(packet.pts)")
        }
    }

    @Test("Opus packets are timed by their own length, not the rounded block time")
    func opusIsGapless() throws {
        let (demuxer, index) = try MKVFixtures.index("opus_only.webm")
        let info = try #require(demuxer.tracks.first)
        #expect(info.codec == .opus)
        let track = try #require(index.track(info.number))
        // 2.5 ms frames: 120 samples, which millisecond block times cannot state.
        for i in 1..<track.recordCount { #expect(track.pts[i] - track.pts[i - 1] == 120, "#\(i)") }
        #expect(track.lastDuration == 120)
    }

    @Test("Opus pre-skip is the CodecDelay: the first packet presents before zero")
    func opusPreSkip() throws {
        let (demuxer, index) = try MKVFixtures.index("vp9_opus.webm")
        let info = try #require(demuxer.tracks.first { !$0.isVideo })
        let track = try #require(index.track(info.number))
        #expect(info.track.codecDelayNs == 6_500_000)
        #expect(track.pts[0] == -312)
        for i in 1..<track.recordCount { #expect(track.pts[i] - track.pts[i - 1] == 960, "#\(i)") }
    }

    @Test("the last block's DiscardPadding is the track's end padding; it survives the binary form",
          arguments: [("vp9_opus.webm", 648), ("vp9_vorbis.webm", 256), ("opus_only.webm", 0)])
    func endPadding(name: String, padding: Int64) throws {
        let (demuxer, index) = try MKVFixtures.index(name)
        let info = try #require(demuxer.tracks.first { !$0.isVideo })
        let track = try #require(index.track(info.number))
        // ffprobe's discard_padding on the last packet, in 48 kHz samples.
        #expect(track.endPadding == padding)
        #expect(MuxSampleIndex(encoded: try index.encoded()) == index)
    }

    @Test("Opus ends where the source ended: 2 s, the last packet's padding dropped")
    func opusEndsExactly() throws {
        let (demuxer, index) = try MKVFixtures.index("vp9_opus.webm")
        let info = try #require(demuxer.tracks.first { !$0.isVideo })
        let track = try #require(index.track(info.number))
        let end = try #require(track.presentationRange).end
        #expect(end - track.endPadding == 96000)
    }

    @Test("VP9's vpcC comes from the first key frame: profile 0, 8-bit 4:2:0, level 1.1")
    func vp9Configuration() throws {
        let (demuxer, index) = try MKVFixtures.index("vp9_opus.webm")
        let info = try #require(demuxer.tracks.first { $0.isVideo })
        #expect(info.codec == .vp9)
        let description = try Self.formatDescription(demuxer, index, info)
        #expect(CMFormatDescriptionGetMediaSubType(description) == kCMVideoCodecType_VP9)
        let vpcC = try #require(Self.atom(description, "vpcC"))
        // version 1, flags 0, profile 0, level 11, 8-bit | 4:2:0 colocated | limited range.
        #expect([UInt8](vpcC.prefix(7)) == [1, 0, 0, 0, 0, 11, 0x82])
        #expect(vpcC.count == 12)
    }

    @Test("10-bit VP9 HDR10: profile 2 from the key frame, PQ and BT.2020 from Colour")
    func vp9HDR10() throws {
        let (demuxer, index) = try MKVFixtures.index("vp9_hdr10.webm")
        let info = try #require(demuxer.tracks.first)
        let description = try Self.formatDescription(demuxer, index, info)
        let vpcC = try #require(Self.atom(description, "vpcC"))
        #expect(vpcC[4] == 2)
        #expect(vpcC[6] >> 4 == 10)
        // primaries 9 (BT.2020), transfer 16 (PQ), matrix 9 (BT.2020 NCL).
        #expect([UInt8](vpcC[7...9]) == [9, 16, 9])
        let transfer = CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_TransferFunction)
        #expect(transfer as? String == kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
    }

    @Test("AV1's av1C is CodecPrivate")
    func av1Configuration() throws {
        let (demuxer, index) = try MKVFixtures.index("av1_opus.webm")
        let info = try #require(demuxer.tracks.first { $0.isVideo })
        #expect(info.codec == .av1)
        let description = try Self.formatDescription(demuxer, index, info)
        #expect(CMFormatDescriptionGetMediaSubType(description) == kCMVideoCodecType_AV1)
        #expect(Self.atom(description, "av1C") == info.track.codecPrivate)
        #expect(info.track.codecPrivate?.first == 0x81)
    }

    @Test("Opus and Vorbis cookies are CodecPrivate, the forms CoreAudio reads from Ogg",
          arguments: ["vp9_opus.webm", "vp9_vorbis.webm"])
    func audioCookies(name: String) throws {
        let (demuxer, index) = try MKVFixtures.index(name)
        let info = try #require(demuxer.tracks.first { !$0.isVideo })
        let description = try Self.formatDescription(demuxer, index, info)
        let isOpus = name.contains("opus")
        #expect(CMFormatDescriptionGetMediaSubType(description) == (isOpus ? kAudioFormatOpus : MuxCodec.vorbisFormatID))
        var size = 0
        let cookie = try #require(CMAudioFormatDescriptionGetMagicCookie(description, sizeOut: &size))
        #expect(Data(bytes: cookie, count: size) == info.track.codecPrivate)
        let asbd = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee)
        #expect(asbd.mSampleRate == 48000)
        #expect(asbd.mChannelsPerFrame == (isOpus ? 1 : 2))
    }

    @Test("a live recording (no Cues, no Duration, unknown sizes) indexes every frame")
    func liveRecording() throws {
        let (demuxer, index) = try MKVFixtures.index("vp9_opus_live.webm")
        #expect(demuxer.container.cues.isEmpty)
        #expect(demuxer.container.durationNs == nil)
        let info = try #require(demuxer.tracks.first { $0.isVideo })
        let video = try #require(index.track(info.number))
        #expect(video.recordCount == 60)
    }

    @Test("decode times are strictly increasing and never after presentation", arguments: MKVFixtures.webM)
    func decodeTimeInvariants(name: String) throws {
        let (_, index) = try MKVFixtures.index(name)
        for track in index.tracks {
            for i in 1..<track.recordCount {
                #expect(track.dts[i - 1] < track.dts[i], "\(name) track \(track.trackNumber) #\(i)")
            }
            #expect(zip(track.dts, track.pts).allSatisfy { $0 <= $1 }, "\(name) track \(track.trackNumber)")
            #expect(track.lastDuration > 0)
        }
    }
}
