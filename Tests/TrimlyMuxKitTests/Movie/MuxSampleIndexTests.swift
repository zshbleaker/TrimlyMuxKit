import Foundation
import Testing
@testable import TrimlyMuxKit

@Suite("Sample index")
struct MuxSampleIndexTests {
    @Test("the index survives its binary form; damage and other versions do not decode", arguments: MKVFixtures.all + MKVFixtures.webM)
    func indexCodec(name: String) throws {
        let (_, index) = try MKVFixtures.index(name)
        let encoded = try index.encoded()
        #expect(MuxSampleIndex(encoded: encoded) == index)
        var otherVersion = encoded
        otherVersion[4] &+= 1
        #expect(MuxSampleIndex(encoded: otherVersion) == nil)
        #expect(MuxSampleIndex(encoded: encoded.prefix(encoded.count / 2)) == nil)
        #expect(MuxSampleIndex(encoded: Data("not an index".utf8)) == nil)
    }

    @Test("a stored index with a sample-less track is damage, not an index")
    func emptyTrackDoesNotDecode() throws {
        let (_, index) = try MKVFixtures.index("h264_bframes_aac.mkv")
        let padded = index.addingEmptyTrack()
        #expect(MuxSampleIndex(encoded: try index.encoded()) == index)
        #expect(MuxSampleIndex(encoded: try padded.encoded()) == nil)
    }

    // MARK: - The stored form

    /// Three tracks that use every column between them: reordered video with sync
    /// samples, PCM, and packets with padding at the end.
    private static let small = MuxSampleIndex(sourceLength: 5000, tracks: [
        TrackSampleIndex(
            trackNumber: 1, timescale: 1_000_000_000, offsets: [100, 900, 1300], sizes: [700, 300, 200],
            pts: [0, 80_000_000, 40_000_000], dts: [-80_000_000, -40_000_000, 0],
            syncRecords: [0], lastDuration: 40_000_000
        ),
        TrackSampleIndex(
            trackNumber: 2, timescale: 48_000, offsets: [2000, 4000], sizes: [1920, 960],
            pts: [0, 960], dts: [0, 960], frameCounts: [960, 480], lastDuration: 1
        ),
        TrackSampleIndex(
            trackNumber: 3, timescale: 48_000, offsets: [4960], sizes: [40],
            pts: [-312], dts: [-312], lastDuration: 960, endPadding: 648
        ),
    ])

    private static func bytes<T: FixedWidthInteger>(_ values: T...) -> Data {
        values.reduce(into: Data()) { data, value in
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
    }

    /// Indexes are stored for years by whoever uses the library. If this fails, they
    /// can no longer be read: raise `MuxSampleIndex.formatVersion` with the change.
    @Test("the stored form is version 3, field by field")
    func layout() throws {
        let encoded = try Self.small.encoded()
        #expect([UInt8](encoded.prefix(6)) == [0x54, 0x4D, 0x4B, 0x49, 3, 0])   // "TMKI", version

        var expected = Self.bytes(Int64(5000)) + Self.bytes(UInt32(3))          // file length, tracks
        // Number, timescale, records, flags (1: PCM, 2: every record is a sync
        // sample), last duration, end padding. Then the columns: offsets, times and
        // sync records as differences.
        expected += Self.bytes(UInt64(1)) + Self.bytes(Int32(1_000_000_000)) + Self.bytes(UInt32(3)) + Self.bytes(UInt8(0))
        expected += Self.bytes(Int64(40_000_000), 0)
        expected += Self.bytes(Int64(100), 800, 400)
        expected += Self.bytes(Int64(0), 80_000_000, -40_000_000)
        expected += Self.bytes(Int64(-80_000_000), 40_000_000, 40_000_000)
        expected += Self.bytes(UInt32(700), 300, 200)
        expected += Self.bytes(UInt32(1)) + Self.bytes(Int64(0))

        expected += Self.bytes(UInt64(2)) + Self.bytes(Int32(48_000)) + Self.bytes(UInt32(2)) + Self.bytes(UInt8(3))
        expected += Self.bytes(Int64(1), 0)
        expected += Self.bytes(Int64(2000), 2000)
        expected += Self.bytes(Int64(0), 960)
        expected += Self.bytes(Int64(0), 960)
        expected += Self.bytes(UInt32(1920), 960)
        expected += Self.bytes(UInt32(960), 480)

        expected += Self.bytes(UInt64(3)) + Self.bytes(Int32(48_000)) + Self.bytes(UInt32(1)) + Self.bytes(UInt8(2))
        expected += Self.bytes(Int64(960), 648)
        expected += Self.bytes(Int64(4960))
        expected += Self.bytes(Int64(-312))
        expected += Self.bytes(Int64(-312))
        expected += Self.bytes(UInt32(40))

        let body = try (encoded.dropFirst(6) as NSData).decompressed(using: .lzfse) as Data
        #expect(body == expected)
    }

    @Test("an index stored earlier decodes")
    func storedEarlier() throws {
        let stored = try #require(Data(base64Encoded: """
            VE1LSQMAYnZ4bisBAACUAAAAyAGIEwDxQAQDmAEBAPHkypo7AxAJ5FpiAgA4AfGeZABYHiDOAJAB+AAByAi0xATx5Kad/f8AAeQATDv7\
            EAgoSCAIQAa8QDwsaHXI9AABKG2YDIC7aGAD+JgI0Af4KAFgkcAoASgQmAyABwgEmObgAQgBCGEIXGgpAmB7iGEPYMgByP7/8SgI5CgAA\
            AAGAAAAAAAAAGJ2eCQ=
            """))
        #expect(MuxSampleIndex(encoded: stored) == Self.small)
    }

    // MARK: - Damage that still parses

    /// The compressed form carries no checksum, so damaged values can come through.
    /// None may reach the arithmetic that builds the movie.
    @Test("values that no scan produces do not decode")
    func implausible() throws {
        let damages: [(String, (inout MuxSampleIndex) -> Void)] = [
            ("time out of range", { $0.tracks[0].pts[1] = .max }),
            ("decode times that go back", { $0.tracks[0].dts[1] = -90_000_000 }),
            ("presentation before decoding", { $0.tracks[0].pts[0] = -100_000_000 }),
            ("frame past the end of the file", { $0.tracks[0].offsets[2] = 4900 }),
            ("negative offset", { $0.tracks[0].offsets[0] = -1 }),
            ("negative file length", { $0.sourceLength = .min }),
            ("no timescale", { $0.tracks[1].timescale = 0 }),
            ("last sample out of range", { $0.tracks[0].lastDuration = .max }),
            ("last sample of no length", { $0.tracks[0].lastDuration = 0 }),
            ("more padding than the last sample", { $0.tracks[2].endPadding = 960 }),
            ("sync sample past the last one", { $0.tracks[0].syncRecords = [.max] }),
            ("sync samples out of order", { $0.tracks[0].syncRecords = [1, 0] }),
        ]
        for (what, damage) in damages {
            var index = Self.small
            damage(&index)
            #expect(MuxSampleIndex(encoded: try index.encoded()) == nil, "\(what)")
        }
    }
}

extension MuxSampleIndex {
    /// The index with one more track that holds no sample, as a damaged record that
    /// still parses would.
    func addingEmptyTrack() -> MuxSampleIndex {
        var padded = self
        padded.tracks.append(TrackSampleIndex(trackNumber: tracks[0].trackNumber, timescale: tracks[0].timescale))
        return padded
    }
}
