import AudioToolbox
import CoreMedia
import Foundation
import Testing
@testable import TrimlyMuxKit

/// The full index of files made by ffmpeg, with ffprobe's packet list as ground truth:
/// the same packets, presentation times (CodecDelay applied, as ffprobe applies it),
/// key frames and sizes; decode times that are strictly increasing and never after
/// presentation over whole tracks; opening reads only the head of the file.
@Suite("MKV demuxer and index")
struct MKVDemuxerTests {
    @Test("every fixture opens and indexes all of its tracks", arguments: MKVFixtures.all)
    func opens(name: String) throws {
        let (demuxer, index) = try MKVFixtures.index(name)
        #expect(demuxer.skippedTracks.isEmpty)
        let expectedTracks = name.hasSuffix(".mka") || name == "h264_vfr.mkv" ? 1 : 2
        #expect(demuxer.tracks.count == expectedTracks)
        #expect(index.tracks.count == expectedTracks)
        for info in demuxer.tracks {
            #expect(throws: Never.self) { try FormatDescriptionBuilder.make(info.codecParameters) }
        }
    }

    @Test("video packets match ffprobe: count, PTS, key frames, sizes", arguments: MKVFixtures.all.filter { !$0.hasSuffix(".mka") })
    func videoMatchesProbe(name: String) throws {
        let (demuxer, index) = try MKVFixtures.index(name)
        let info = try #require(demuxer.tracks.first { $0.isVideo })
        let track = try #require(index.track(info.number))
        var packets = try MKVFixtures.probe(name).packets.filter { $0.stream_index == MKVFixtures.streamIndex(track) }
        // A truncated file's last block is cut: ffprobe reports it, the index drops it.
        if name.contains("truncated") { packets = Array(packets.prefix(track.recordCount)) }
        #expect(track.recordCount == packets.count)
        for (i, packet) in packets.enumerated() where i < track.recordCount {
            #expect(track.pts[i] / 1_000_000 == Int64((packet.pts * 1000).rounded()), "\(name) #\(i)")
            #expect(track.isSync(i) == packet.flags.hasPrefix("K"), "\(name) #\(i)")
            // Matroska stores ProRes frames without their 8-byte 'icpf' frame
            // header; ffmpeg's demuxer (and so ffprobe) puts it back.
            let restored = info.restoresProResFrameHeader ? 8 : 0
            #expect(Int(track.sizes[i]) + restored == Int(packet.size), "\(name) #\(i)")
        }
    }

    @Test("audio packets match ffprobe: count and time within the 1 ms rounding",
          arguments: MKVFixtures.all.filter { $0 != "h264_vfr.mkv" })
    func audioMatchesProbe(name: String) throws {
        let (demuxer, index) = try MKVFixtures.index(name)
        let info = try #require(demuxer.tracks.first { !$0.isVideo })
        let track = try #require(index.track(info.number))
        var packets = try MKVFixtures.probe(name).packets.filter { $0.stream_index == MKVFixtures.streamIndex(track) }
        if name.contains("truncated") { packets = Array(packets.prefix(track.recordCount)) }
        #expect(track.recordCount == packets.count)
        for (i, packet) in packets.enumerated() where i < track.recordCount {
            let seconds = Double(track.pts[i]) / Double(track.timescale)
            #expect(abs(seconds - packet.pts) <= 0.0015, "\(name) #\(i): \(seconds) vs \(packet.pts)")
        }
    }

    @Test("decode times are strictly increasing and never after presentation", arguments: MKVFixtures.all)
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

    @Test("B-frame video decodes ahead of presentation; AAC sits on its grid from the priming packet")
    func timing() throws {
        let (demuxer, index) = try MKVFixtures.index("h264_bframes_aac.mkv")
        let video = try #require(index.track(1))
        #expect(video.dts[0] < video.pts[0])
        #expect(zip(video.pts, video.dts).contains { $0 != $1 })
        let info = try #require(demuxer.tracks.first { !$0.isVideo })
        let audio = try #require(index.track(info.number))
        #expect(info.timescale == 48000)
        for i in 1..<audio.recordCount { #expect(audio.pts[i] - audio.pts[i - 1] == 1024) }
        // ffmpeg stores the priming packet at 0 with a 1024-sample CodecDelay;
        // the index applies the delay the way ffprobe does.
        #expect(info.track.codecDelayNs == 21_333_333)
        #expect(audio.pts[0] == -1024)
    }

    @Test("PCM frames are samples, grouped in block records")
    func pcmRecords() throws {
        let (_, index) = try MKVFixtures.index("prores_pcm.mkv")
        let audio = try #require(index.track(2))
        #expect(audio.isPCM)
        #expect(audio.sampleCount == 96000)
        #expect(audio.recordCount > 1)
        #expect(audio.frameCounts.allSatisfy { $0 > 1 })
        #expect(audio.presentationRange?.end == 96000)
        for i in 1..<audio.recordCount {
            #expect(audio.pts[i] == audio.pts[i - 1] + Int64(audio.frameCounts[i - 1]))
        }
    }

    @Test("a file without cues and a cut last cluster indexes what is there")
    func truncatedWithoutCues() throws {
        let (demuxer, index) = try MKVFixtures.index("h264_truncated_nocues.mkv")
        #expect(demuxer.container.cues.isEmpty)
        let video = try #require(index.track(1))
        #expect(try #require(video.pts.max()) > 1_500_000_000)
        #expect(video.recordCount < 60)
    }

    @Test("opening reads the header, not the clusters")
    func openIsLazy() throws {
        let data = try MKVFixtures.data("prores_pcm.mkv")   // ~680 KB, 60 clusters
        let reader = CountingReader(data)
        let demuxer = try MKVDemuxer(reader: reader)
        #expect(demuxer.tracks.count == 2)
        #expect(reader.bytesRead < data.count / 10, "read \(reader.bytesRead) of \(data.count)")
    }

    @Test("the scan reports progress up to the end and stops when cancelled")
    func progressAndCancellation() throws {
        let demuxer = try MKVFixtures.demuxer("prores_pcm.mkv")
        var reported: [Double] = []
        _ = try demuxer.buildIndex(progress: { reported.append($0) })
        #expect(reported.last == 1)
        #expect(reported == reported.sorted())

        var clusters = 0
        #expect(throws: MuxError.cancelled) {
            _ = try demuxer.buildIndex(isCancelled: {
                clusters += 1
                return clusters > 3
            })
        }
    }

    @Test("the header fingerprint changes with the header, not with media bytes")
    func headerFingerprint() throws {
        var data = try MKVFixtures.data("h264_bframes_aac.mkv")
        let demuxer = try MKVDemuxer(reader: MuxDataReader(data))
        let original = try demuxer.headerFingerprint()
        let firstCluster = try #require(demuxer.container.firstClusterOffset)
        data[data.count - 100] ^= 0xFF
        #expect(try MKVDemuxer(reader: MuxDataReader(data)).headerFingerprint() == original)
        data[Int(firstCluster) - 1] ^= 0xFF
        #expect(try MKVDemuxer(reader: MuxDataReader(data)).headerFingerprint() != original)
    }

    @Test("HDR10 colour reaches the format description from the bitstream")
    func hdrColour() throws {
        // The fixture's Colour element holds only the matrix; transfer,
        // primaries, mastering display and light level come from the hvcC's
        // VUI and SEI through CoreMedia's parameter-set parser.
        let demuxer = try MKVFixtures.demuxer("hevc_hdr10_eac3.mkv")
        let info = try #require(demuxer.tracks.first { $0.isVideo })
        #expect(info.track.video?.colour?.transferCharacteristics == nil)
        let format = try FormatDescriptionBuilder.make(info.codecParameters)
        let transfer = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction)
        #expect(transfer as? String == kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
        let primaries = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries)
        #expect(primaries as? String == kCMFormatDescriptionColorPrimaries_ITU_R_2020 as String)
        let mastering = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_MasteringDisplayColorVolume)
        #expect((mastering as? Data)?.count == 24)
        let light = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_ContentLightLevelInfo)
        #expect(light as? Data == Data([0x03, 0xE8, 0x01, 0x90]))
        #expect(CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC)
    }

    @Test("a Matroska Colour element overrides the bitstream")
    func containerColourWins() throws {
        let demuxer = try MKVFixtures.demuxer("hevc_hdr10_eac3.mkv")
        var track = try #require(demuxer.tracks.first { $0.isVideo }).track
        track.video?.colour?.transferCharacteristics = 18   // HLG
        let format = try FormatDescriptionBuilder.make(track.codecParameters(.hevc))
        let transfer = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction)
        #expect(transfer as? String == kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
    }

    @Test("FieldOrder uses QuickTime's 'fiel' numbering, as ffmpeg's MOV muxer reads it", arguments: [
        (1, kCMFormatDescriptionFieldDetail_TemporalTopFirst as String),
        (6, kCMFormatDescriptionFieldDetail_TemporalBottomFirst as String),
        (9, kCMFormatDescriptionFieldDetail_SpatialFirstLineEarly as String),
        (14, kCMFormatDescriptionFieldDetail_SpatialFirstLineLate as String),
    ])
    func fieldOrder(order: Int, detail: String) {
        var track = MKVTrack(number: 1)
        track.type = .video
        track.codecID = "V_PRORES"
        track.video = VideoTrackSettings(pixelWidth: 1920, pixelHeight: 1080, interlaced: 1, fieldOrder: order)
        let ext = FormatDescriptionBuilder.videoExtensions(track.codecParameters(.prores(fourCC: kCMVideoCodecType_AppleProRes422)))
        #expect(ext[kCMFormatDescriptionExtension_FieldCount] as? Int == 2)
        #expect(ext[kCMFormatDescriptionExtension_FieldDetail] as? String == detail)
    }

    @Test("audio cookies are ones CoreAudio accepts", arguments: [
        "h264_bframes_aac.mkv", "h264_flac.mkv", "h264_alac.mkv", "h264_mp3.mkv", "prores_pcm.mkv",
    ])
    func audioFormat(name: String) throws {
        let demuxer = try MKVFixtures.demuxer(name)
        let info = try #require(demuxer.tracks.first { !$0.isVideo })
        let format = try FormatDescriptionBuilder.make(info.codecParameters)
        let asbd = try #require(CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee)
        #expect(asbd.mSampleRate == 48000)
        #expect(asbd.mChannelsPerFrame == 1)
        if let cookie = FormatDescriptionBuilder.magicCookie(info.codecParameters) {
            var filled = AudioStreamBasicDescription()
            filled.mFormatID = asbd.mFormatID
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            let status = cookie.withUnsafeBytes {
                AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, UInt32(cookie.count), $0.baseAddress, &size, &filled)
            }
            #expect(status == noErr)
            #expect(filled.mFramesPerPacket > 0)
        }
    }

    @Test("AC-3 and E-AC-3 get a dac3 / dec3 box from the first syncframe", arguments: [
        ("h264_nobframes_ac3.mkv", "dac3", 11), ("hevc_hdr10_eac3.mkv", "dec3", 13),
    ])
    func ac3Configuration(name: String, box: String, length: Int) throws {
        let data = try MKVFixtures.data(name)
        let demuxer = try MKVDemuxer(reader: MuxDataReader(data))
        let index = try demuxer.buildIndex()
        let info = try #require(demuxer.tracks.first { !$0.isVideo })
        let track = try #require(index.track(info.number))
        let frame = data.subdata(in: Int(track.offsets[0])..<Int(track.offsets[0]) + Int(track.sizes[0]))
        let cookie = try #require(FormatDescriptionBuilder.magicCookie(info.codecParameters, firstFrame: frame))
        #expect(cookie.count == length)
        #expect(String(decoding: cookie.subdata(in: 4..<8), as: UTF8.self) == box)
        // fscod 0 (48 kHz), acmod 1 (mono) in both layouts.
        let format = try FormatDescriptionBuilder.make(info.codecParameters, firstFrame: frame)
        var size = 0
        #expect(CMAudioFormatDescriptionGetMagicCookie(format, sizeOut: &size) != nil)
        #expect(size == length)
    }

    @Test("an AudioSpecificConfig parses, and HE-AAC reports its output rate")
    func audioSpecificConfig() throws {
        let lc = try #require(AudioSpecificConfig.parse(Data([0x11, 0x90])))   // AAC-LC 48 kHz stereo
        #expect(lc.audioObjectType == 2)
        #expect(lc.sampleRate == 48000)
        #expect(lc.channelConfiguration == 2)
        #expect(lc.formatID == kAudioFormatMPEG4AAC)
        // Explicit SBR: AOT 5, 24 kHz core, 48 kHz extension, then AOT 2.
        let he = try #require(AudioSpecificConfig.parse(Data([0x2B, 0x09, 0x88])))
        #expect(he.formatID == kAudioFormatMPEG4AAC_HE)
        #expect(he.outputSampleRate == 48000)
        #expect(he.framesPerPacket == 2048)
        #expect(AudioSpecificConfig.parse(Data()) == nil)
    }
}
