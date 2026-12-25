import Foundation
import Testing
@testable import TrimlyMuxKit

/// EBML primitives, the three lacing schemes, and ContentEncodings.
@Suite("MKV parsing primitives")
struct MKVParsingTests {
    private func vint(_ bytes: [UInt8], keepMarker: Bool = false) -> (UInt64, Int, Bool)? {
        bytes.withUnsafeBytes { raw in
            EBML.readVint(raw, at: 0, keepMarker: keepMarker).map { ($0.value, $0.length, $0.isUnknown) }
        }
    }

    @Test("vints: sizes strip the marker, IDs keep it, all ones is unknown")
    func vints() {
        #expect(vint([0x81])! == (1, 1, false))
        #expect(vint([0x40, 0x02])! == (2, 2, false))
        #expect(vint([0x1A, 0x45, 0xDF, 0xA3], keepMarker: true)! == (0x1A45_DFA3, 4, false))
        #expect(vint([0xFF])!.2)
        #expect(vint([0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])!.2)
        #expect(vint([0x00]) == nil)
    }

    @Test("signed and float values")
    func values() {
        #expect(EBML.int(Data([0xFF, 0xFE])) == -2)
        #expect(EBML.int(Data([0x01, 0x00])) == 256)
        // 0x40490FDB is π rounded to nearest; Swift's `Float.pi` rounds toward zero.
        #expect(EBML.float(Data([0x40, 0x49, 0x0F, 0xDB])) == Double(Float(bitPattern: 0x4049_0FDB)))
    }

    private func frames(_ lacing: UInt8, _ table: [UInt8], payload: Int) throws -> [Int]? {
        let bytes = table + [UInt8](repeating: 0, count: payload)
        return try bytes.withUnsafeBytes { raw in
            try MKVClusterParser.lacedFrames(
                raw, at: 0, lacing: lacing, dataOffset: 0,
                payloadEnd: Int64(bytes.count)
            )?.map(\.size)
        }
    }

    @Test("Xiph lacing: 255s add up")
    func xiphLacing() throws {
        // 3 frames: 300 (255 + 45), 10, rest.
        #expect(try frames(1, [0x02, 0xFF, 0x2D, 0x0A], payload: 330) == [300, 10, 20])
    }

    @Test("EBML lacing: signed deltas from the first size")
    func ebmlLacing() throws {
        // 3 frames: first 100 (2-byte vint 0x40 0x64), then a delta of −10
        // as a 1-byte signed vint (bias 63: 63 − 10 = 53 → 0xB5).
        #expect(try frames(3, [0x02, 0x40, 0x64, 0xB5], payload: 250) == [100, 90, 60])
    }

    @Test("fixed lacing splits evenly and rejects a remainder")
    func fixedLacing() throws {
        #expect(try frames(2, [0x03], payload: 400) == [100, 100, 100, 100])
        #expect(throws: MuxError.self) { try frames(2, [0x02], payload: 100) }
    }

    @Test("a lace table past the probe asks for more bytes")
    func truncatedLaceTable() throws {
        let bytes: [UInt8] = [0x02, 0xFF, 0xFF]
        let result = try bytes.withUnsafeBytes {
            try MKVClusterParser.lacedFrames($0, at: 0, lacing: 1, dataOffset: 0, payloadEnd: 10_000)
        }
        #expect(result == nil)
    }

    private func track(_ encodings: [MKVContentEncoding], codecID: String = "A_MPEG/L3") -> MKVTrack {
        var track = MKVTrack(number: 2)
        track.type = .audio
        track.codecID = codecID
        track.audio = AudioTrackSettings(samplingFrequency: 48000, channels: 2)
        track.contentEncodings = encodings
        return track
    }

    @Test("header stripping is served as a prefix, in descending encoding order")
    func headerStrippingPrefix() throws {
        let info = try #require(MKVTrackInfo.make(track([
            MKVContentEncoding(order: 0, scope: 1, kind: .headerStripping(Data([0xAA]))),
            MKVContentEncoding(order: 1, scope: 1, kind: .headerStripping(Data([0xBB]))),
        ])))
        #expect(info.strippedHeader == Data([0xAA, 0xBB]))
        #expect(info.needsFramePrefix)
        let rule = try #require(info.framePrefix)
        #expect(rule.prefix(storedSize: 10) == Data([0xAA, 0xBB]))
        #expect(rule.length == 2)
    }

    @Test("zlib and other encodings cannot be served in place: the track is skipped")
    func compressedTracksAreSkipped() {
        #expect(MKVTrackInfo.make(track([MKVContentEncoding(order: 0, scope: 1, kind: .zlib)])) == nil)
        #expect(MKVTrackInfo.make(track([MKVContentEncoding(order: 0, scope: 1, kind: .unsupported)])) == nil)
        // An encoding of the codec private only (scope 2) leaves frames alone.
        let privateOnly = MKVTrackInfo.make(track([MKVContentEncoding(order: 0, scope: 2, kind: .zlib)]))
        #expect(privateOnly?.needsFramePrefix == false)
    }

    @Test("ProRes frames get their 8-byte frame header back")
    func proResPrefix() throws {
        var prores = MKVTrack(number: 1)
        prores.type = .video
        prores.codecID = "V_PRORES"
        prores.video = VideoTrackSettings(pixelWidth: 320, pixelHeight: 180)
        let info = try #require(MKVTrackInfo.make(prores))
        let prefix = try #require(info.framePrefix).prefix(storedSize: 1000)
        #expect(prefix == Data([0, 0, 0x03, 0xF0]) + Data("icpf".utf8))
    }

    @Test("the ProRes flavour is the fourCC in CodecPrivate, else 422", arguments: [
        ("apco", "apco"), ("apch", "apch"), ("ap4x", "ap4x"), ("zzzz", "apcn"), ("ap", "apcn"), (nil, "apcn"),
    ] as [(String?, String)])
    func proResFlavour(codecPrivate: String?, fourCC: String) {
        var track = MKVTrack(number: 1)
        track.type = .video
        track.codecID = "V_PRORES"
        track.codecPrivate = codecPrivate.map { Data($0.utf8) }
        let expected = fourCC.utf8.reduce(FourCharCode(0)) { $0 << 8 | FourCharCode($1) }
        #expect(MuxCodec.matroska(track) == .prores(fourCC: expected))
    }

    @Test("bytes that are not Matroska are refused")
    func notMatroska() {
        #expect(throws: MuxError.self) { try MKVSegmentParser.parse(MuxDataReader(Data(repeating: 0x42, count: 512))) }
    }

    /// A file is opened far more often than it is scanned, so opening must touch
    /// the head of the file only: ffmpeg and mkvmerge write the Cues last,
    /// and they are only needed when the head holds no Cluster.
    @Test("opening reads the head only: Cues at the tail are not fetched", arguments: ["h264_bframes_aac.mkv", "prores_pcm.mkv"])
    func opensWithoutReadingTail(name: String) throws {
        let reader = HighWaterReader(try MKVFixtures.data(name))
        let demuxer = try MKVDemuxer(reader: reader)
        _ = try demuxer.headerFingerprint()
        let firstCluster = try #require(demuxer.container.firstClusterOffset)
        #expect(demuxer.container.cues.isEmpty)
        // One element-header read (12 bytes) at the cluster is the furthest.
        #expect(reader.highWater <= firstCluster + 12, "read up to \(reader.highWater) of \(reader.length), first cluster at \(firstCluster)")
        #expect(reader.highWater < reader.length / 2)
    }
}
