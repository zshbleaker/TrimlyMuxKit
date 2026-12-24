import Foundation
import Testing
@testable import TrimlyMuxKit

@Suite("VP9 key frame header")
struct VP9ConfigurationTests {
    @Test("profile 0 key frame: 8-bit 4:2:0, BT.709 matrix, limited range")
    func profile0() throws {
        // marker 10, profile 0 0, show_existing 0, key 0, show 1, error_res 0;
        // sync code; color_space 2 (BT.709), range 0.
        let config = try #require(VP9Configuration.parse(keyFrame: Data([0x82, 0x49, 0x83, 0x42, 0x40, 0, 0])))
        #expect(config.profile == 0)
        #expect(config.bitDepth == 8)
        #expect(config.chromaSubsampling == 1)
        #expect(!config.isFullRange)
        #expect(config.matrixCoefficients == 1)
    }

    @Test("profile 2 key frame: 10-bit, BT.2020 matrix")
    func profile2() throws {
        // profile_low 0, profile_high 1; ten_or_twelve 0, color_space 5, range 0.
        let config = try #require(VP9Configuration.parse(keyFrame: Data([0x92, 0x49, 0x83, 0x42, 0x50, 0, 0])))
        #expect(config.profile == 2)
        #expect(config.bitDepth == 10)
        #expect(config.matrixCoefficients == 9)
    }

    @Test("profile 1 sRGB key frame: 4:4:4, full range, identity matrix")
    func profile1RGB() throws {
        // profile_low 1, profile_high 0; color_space 7 (RGB) then subsampling
        // 0 0 and the reserved bit.
        let config = try #require(VP9Configuration.parse(keyFrame: Data([0xA2, 0x49, 0x83, 0x42, 0xE0, 0, 0])))
        #expect(config.profile == 1)
        #expect(config.chromaSubsampling == 3)
        #expect(config.isFullRange)
        #expect(config.matrixCoefficients == 0)
    }

    @Test("an inter frame or a bad sync code is no key frame")
    func notKeyFrame() {
        #expect(VP9Configuration.parse(keyFrame: Data([0x86, 0x49, 0x83, 0x42, 0x40])) == nil)
        #expect(VP9Configuration.parse(keyFrame: Data([0x82, 0x49, 0x83, 0x43, 0x40])) == nil)
        #expect(VP9Configuration.parse(keyFrame: Data([0x82])) == nil)
    }

    @Test("level from picture size and sample rate")
    func level() {
        #expect(VP9Configuration.level(width: 320, height: 180, framesPerSecond: 30) == 11)
        #expect(VP9Configuration.level(width: 1920, height: 1080, framesPerSecond: 30) == 40)
        #expect(VP9Configuration.level(width: 3840, height: 2160, framesPerSecond: 60) == 51)
    }
}

@Suite("Opus packet length")
struct OpusPacketTests {
    @Test("the TOC byte states the frame size and count")
    func toc() {
        // config 31 (CELT FB 20 ms), code 0: one frame.
        #expect(OpusHeader.packetFrames(Data([31 << 3])) == 960)
        // config 16 (CELT NB 2.5 ms), code 1: two frames.
        #expect(OpusHeader.packetFrames(Data([16 << 3 | 1])) == 240)
        // config 3 (SILK NB 60 ms), code 3 with 2 frames in the count byte.
        #expect(OpusHeader.packetFrames(Data([3 << 3 | 3, 2])) == 5760)
        #expect(OpusHeader.packetFrames(Data()) == nil)
    }

    @Test("OpusHead: channels, pre-skip, input rate")
    func head() throws {
        let head = try #require(OpusHeader(Data([0x4F, 0x70, 0x75, 0x73, 0x48, 0x65, 0x61, 0x64, 1, 2, 0x38, 0x01, 0x44, 0xAC, 0, 0, 0, 0, 0])))
        #expect(head.channels == 2)
        #expect(head.preSkip == 312)
        #expect(head.inputSampleRate == 44100)
        #expect(OpusHeader(Data("OpusTags".utf8)) == nil)
    }
}
