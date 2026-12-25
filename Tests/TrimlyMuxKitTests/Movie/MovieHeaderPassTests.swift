import Foundation
import Testing
@testable import TrimlyMuxKit

/// The movie's header is written once, and its `co64` entries are then shifted by the
/// length of the header. The result is the same, byte for byte, as writing it twice:
/// once to measure it, and again with the real offsets (`HeaderPasses.twoPass`).
@Suite("Movie header passes")
struct MovieHeaderPassTests {
    private func tracks(_ name: String) throws -> (tracks: [(source: MovieTrackSource, index: TrackSampleIndex)], sourceLength: Int64, durationNs: Int64?) {
        let demuxer = try MKVDemuxer(reader: MuxDataReader(try MKVFixtures.data(name)))
        let index = try demuxer.buildIndex()
        let tracks = try index.tracks.compactMap { track -> (source: MovieTrackSource, index: TrackSampleIndex)? in
            guard let info = demuxer.info(track.trackNumber) else { return nil }
            let source = try MKVMovieBuilder.source(
                info,
                firstStoredFrame: { try demuxer.reader.readData(at: track.offsets[0], count: $0) },
                firstStoredSize: Int(track.sizes[0])
            )
            return (source, track)
        }
        return (tracks, index.sourceLength, demuxer.container.durationNs)
    }

    @Test("single-pass header with patched co64 equals the two-pass header",
          arguments: MKVFixtures.all + MKVFixtures.webM)
    func singlePassEqualsTwoPass(name: String) throws {
        let input = try tracks(name)
        let single = try QuickTimeMovieBuilder.build(tracks: input.tracks, sourceLength: input.sourceLength,
                                                     durationNs: input.durationNs, headerPasses: .single)
        let twoPass = try QuickTimeMovieBuilder.build(tracks: input.tracks, sourceLength: input.sourceLength,
                                                      durationNs: input.durationNs, headerPasses: .twoPass)
        #expect(single.header == twoPass.header)
        #expect(single.contentLength == twoPass.contentLength)
    }

    @Test("rebasing shifts exactly the marked u64 runs")
    func rebaseShiftsMarkedRuns() throws {
        var w = QuickTimeBoxWriter()
        w.u32(0xDEAD_BEEF)
        w.markU64Run(count: 2)
        w.u64(5)
        w.u64(0x0000_00FF_FFFF_FFFF)
        w.u64(7)   // not marked
        try w.rebaseMarkedU64s(by: 1000)
        var expected = QuickTimeBoxWriter()
        expected.u32(0xDEAD_BEEF)
        expected.u64(1005)
        expected.u64(0x0000_00FF_FFFF_FFFF + 1000)
        expected.u64(7)
        expectSame(w.bytes, expected.bytes)

        var overflowing = QuickTimeBoxWriter()
        overflowing.markU64Run(count: 1)
        overflowing.u64(UInt64.max)
        #expect(throws: MuxError.self) { try overflowing.rebaseMarkedU64s(by: 1) }
    }
}
