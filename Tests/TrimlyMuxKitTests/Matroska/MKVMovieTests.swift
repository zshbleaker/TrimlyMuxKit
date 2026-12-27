import Foundation
import Testing
@testable import TrimlyMuxKit

/// The synthesized QuickTime movie, read back box by box: what AVFoundation relies on
/// (data reference index, chunk offsets that land on the frames, sample counts, edit
/// lists, the AAC roll group), and the byte layout a resource loader serves.
@Suite("Movie of an MKV file")
struct MKVMovieTests {
    private func movie(_ name: String) throws -> (Data, MKVDemuxer, MuxSampleIndex, MuxMovie) {
        let data = try MKVFixtures.data(name)
        let demuxer = try MKVDemuxer(reader: MuxDataReader(data))
        let index = try demuxer.buildIndex()
        return (data, demuxer, index, try MKVMovieBuilder.build(demuxer: demuxer, index: index))
    }

    @Test("the header parses back: one trak per track, tables sized to the index", arguments: MKVFixtures.all)
    func structure(name: String) throws {
        let (data, _, index, movie) = try movie(name)
        let tree = BoxTree(movie.header)
        #expect(String(decoding: movie.header[8..<12], as: UTF8.self) == "qt  ")
        let traks = "/moov/trak"
        #expect(tree.all(traks).count == index.tracks.count)
        let stbl = "/moov/trak/mdia/minf/stbl"
        let stsds = tree.all(stbl + "/stsd")
        let stszs = tree.all(stbl + "/stsz")
        let co64s = tree.all(stbl + "/co64")
        #expect(stsds.count == index.tracks.count)
        for (i, track) in index.tracks.enumerated() {
            // data_reference_index of the one entry: 1, not CoreMedia's 0xFFFF.
            let entry = stsds[i].lowerBound + 8
            #expect(tree.u32(entry) + UInt32(entry) <= UInt32(stsds[i].upperBound))
            #expect(movie.header[entry + 14] == 0 && movie.header[entry + 15] == 1)
            #expect(Int(tree.u32(stszs[i].lowerBound + 8)) == track.sampleCount)
            // The first chunk starts on the track's first frame (after any prefix).
            let firstChunk = Int64(tree.u64(co64s[i].lowerBound + 8))
            let virtual = try movie.read(firstChunk..<(firstChunk + 16), from: MuxDataReader(data))
            let stored = data.subdata(in: Int(track.offsets[0])..<Int(track.offsets[0]) + 16)
            let prefix = movie.prefixed.rules.first.map { $0.length } ?? 0
            if movie.prefixed.length > 0, i == 0 {
                #expect(virtual.suffix(16 - prefix) == stored.prefix(16 - prefix))
            } else {
                #expect(virtual == stored)
            }
        }
        // The mdat announces the file and the prefixed region as its payload.
        let mdatSize = tree.u64(movie.header.count - 8)
        #expect(Int64(mdatSize) == 16 + Int64(data.count) + movie.prefixed.length)
        #expect(movie.contentLength == Int64(movie.header.count) + Int64(data.count) + movie.prefixed.length)
    }

    @Test("AAC: an edit skips the 1024-sample priming and a roll group stops AVFoundation guessing 2112")
    func aacPriming() throws {
        let (_, _, _, movie) = try movie("aac_only.mka")
        let tree = BoxTree(movie.header)
        let elst = try #require(tree.all("/moov/trak/edts/elst").first)
        #expect(tree.u32(elst.lowerBound + 4) == 1)                 // one entry, no empty edit
        #expect(tree.u32(elst.lowerBound + 12) == 1024)             // media time
        #expect(!tree.all("/moov/trak/mdia/minf/stbl/sgpd").isEmpty)
        #expect(!tree.all("/moov/trak/mdia/minf/stbl/sbgp").isEmpty)
    }

    /// The value of the movie's `iTunSMPB` item: priming, padding, valid frames.
    private func gaplessFields(_ header: Data) throws -> [Int64]? {
        guard let name = header.range(of: Data("iTunSMPB".utf8)) else { return nil }
        // 'data' box: size, type, type indicator, locale, then the text.
        let size = header[name.upperBound..<(name.upperBound + 4)].reduce(0) { $0 << 8 | Int($1) }
        let text = String(decoding: header[(name.upperBound + 16)..<(name.upperBound + size)], as: UTF8.self)
        let fields = text.split(separator: " ")
        #expect(fields.count == 12)
        return try fields[1...3].map { try #require(Int64($0, radix: 16)) }
    }

    /// The tracks of `name` whose codec `keep` accepts, numbered from `first`.
    private func sources(_ name: String, numberedFrom first: UInt64, where keep: (MuxCodec) -> Bool) throws
        -> [(source: MovieTrackSource, index: TrackSampleIndex)] {
        let (data, demuxer, index, _) = try movie(name)
        let kept = try index.tracks.compactMap { track -> (source: MovieTrackSource, index: TrackSampleIndex)? in
            let info = try #require(demuxer.info(track.trackNumber))
            guard keep(info.codec) else { return nil }
            return (try MKVMovieBuilder.source(info, firstStoredFrame: { data.subdata(in: Int(track.offsets[0])..<Int(track.offsets[0]) + $0) },
                                               firstStoredSize: Int(track.sizes[0])), track)
        }
        return kept.enumerated().map { offset, element in
            var element = element
            element.source.number = first + UInt64(offset)
            element.index.trackNumber = element.source.number
            return element
        }
    }

    @Test("AAC: the movie states its priming and length, so AVFoundation does not estimate its duration",
          arguments: ["aac_only.mka", "h264_bframes_aac.mkv"])
    func gaplessDeclaration(name: String) throws {
        let fields = try #require(try gaplessFields(try movie(name).3.header))
        #expect(fields == [Int64(1024), Int64(0), Int64(94 * 1024)])
    }

    @Test("no declaration without AAC", arguments: ["h264_flac.mkv", "h264_mp3.mkv", "prores_pcm.mkv", "h264_vfr.mkv"])
    func noGaplessDeclaration(name: String) throws {
        #expect(try gaplessFields(try movie(name).3.header) == nil)
    }

    @Test("the declaration is movie-wide: written for matching AAC tracks, not beside another codec it would trim")
    func gaplessDeclarationWithSeveralTracks() throws {
        let isAAC: (MuxCodec) -> Bool = { if case .aac = $0 { true } else { false } }
        let aac = try sources("aac_only.mka", numberedFrom: 1, where: isAAC)
        let second = try sources("aac_only.mka", numberedFrom: 2, where: isAAC)
        let flac = try sources("h264_flac.mkv", numberedFrom: 2, where: { !$0.isVideo })
        try #require(aac.count == 1 && second.count == 1 && flac.count == 1)
        let matching = try QuickTimeMovieBuilder.build(tracks: aac + second, sourceLength: 1 << 20, durationNs: nil)
        #expect(try gaplessFields(matching.header) == [Int64(1024), Int64(0), Int64(94 * 1024)])
        let mixed = try QuickTimeMovieBuilder.build(tracks: aac + flac, sourceLength: 1 << 20, durationNs: nil)
        #expect(try gaplessFields(mixed.header) == nil)
    }

    @Test("B-frame video carries composition offsets and sync samples; ProRes carries neither")
    func videoTables() throws {
        let bframes = BoxTree(try movie("h264_bframes_aac.mkv").3.header)
        #expect(bframes.all("/moov/trak/mdia/minf/stbl/ctts").count == 1)
        #expect(bframes.all("/moov/trak/mdia/minf/stbl/stss").count == 1)
        let prores = BoxTree(try movie("prores_pcm.mkv").3.header)
        #expect(prores.all("/moov/trak/mdia/minf/stbl/ctts").isEmpty)
        #expect(prores.all("/moov/trak/mdia/minf/stbl/stss").isEmpty)
    }

    @Test("ProRes frames are served from the prefixed region with their frame header restored")
    func proResRegion() throws {
        let (data, _, index, movie) = try movie("prores_pcm.mkv")
        let video = try #require(index.track(1))
        #expect(movie.prefixed.starts.count == video.recordCount)
        #expect(movie.prefixed.length == Int64(video.sizes.reduce(0) { $0 + Int($1) }) + Int64(8 * video.recordCount))
        let regionStart = Int64(movie.header.count) + Int64(data.count)
        let size = Int(video.sizes[1])
        let start = regionStart + movie.prefixed.starts[1]
        let served = try movie.read(start..<(start + Int64(size) + 8), from: MuxDataReader(data))
        let total = UInt32(size + 8)
        #expect(Array(served.prefix(4)) == [UInt8(total >> 24), UInt8((total >> 16) & 0xFF), UInt8((total >> 8) & 0xFF), UInt8(total & 0xFF)])
        #expect(String(decoding: served[4..<8], as: UTF8.self) == "icpf")
        #expect(served.suffix(size) == data.subdata(in: Int(video.offsets[1])..<Int(video.offsets[1]) + size))
    }

    @Test("any byte range reads the same as slicing the whole movie", arguments: ["prores_pcm.mkv", "h264_bframes_aac.mkv"])
    func segments(name: String) throws {
        let (data, _, _, movie) = try movie(name)
        let reader = MuxDataReader(data)
        let whole = try movie.read(0..<movie.contentLength, from: reader)
        #expect(Int64(whole.count) == movie.contentLength)
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            let a = Int64.random(in: 0..<movie.contentLength, using: &generator)
            let b = min(movie.contentLength, a + Int64.random(in: 1...40_000, using: &generator))
            #expect(try movie.read(a..<b, from: reader) == whole.subdata(in: Int(a)..<Int(b)))
            let sourceOffset = movie.sourceOffset(at: a)
            #expect(sourceOffset >= 0 && sourceOffset <= Int64(data.count))
        }
        #expect(movie.segments(in: movie.contentLength..<(movie.contentLength + 10)).isEmpty)
    }

    @Test("an in-memory index's sample-less track is skipped, not subscripted")
    func emptyTrackIsSkipped() throws {
        let (_, demuxer, index, movie) = try movie("h264_bframes_aac.mkv")
        let rebuilt = try MKVMovieBuilder.build(demuxer: demuxer, index: index.addingEmptyTrack())
        #expect(BoxTree(rebuilt.header).all("/moov/trak").count == BoxTree(movie.header).all("/moov/trak").count)
    }

    @Test("a frame of 4 GB and more does not overflow the 32-bit sizes")
    func hugeFrames() throws {
        let video = try sources("prores_pcm.mkv", numberedFrom: 1, where: \.isVideo)
        var huge = try #require(video.first)
        huge.index.sizes[0] = .max
        #expect(throws: Never.self) {
            try QuickTimeMovieBuilder.build(tracks: [huge], sourceLength: 1 << 40, durationNs: nil)
        }

        // PCM blocks that follow each other share a chunk, whose samples are counted
        // in 32 bits.
        var pcm = try #require(try sources("prores_pcm.mkv", numberedFrom: 1, where: { !$0.isVideo }).first)
        let count = Int64(UInt32.max)
        pcm.index = TrackSampleIndex(
            trackNumber: 1, timescale: 48_000, offsets: [0, count], sizes: [.max, .max],
            pts: [0, count], dts: [0, count], frameCounts: [.max, .max]
        )
        let movie = try QuickTimeMovieBuilder.build(tracks: [pcm], sourceLength: 1 << 40, durationNs: nil)
        let co64 = try #require(BoxTree(movie.header).all("/moov/trak/mdia/minf/stbl/co64").first)
        #expect(BoxTree(movie.header).u32(co64.lowerBound + 4) == 2)
    }

    @Test("ISO 639-2 languages pack into mdhd; anything else is und")
    func languages() {
        #expect(MKVMovieBuilder.packedLanguage(MKVTrack(number: 1, language: "eng")) == 0x15C7)
        #expect(MKVMovieBuilder.packedLanguage(MKVTrack(number: 1)) == 0x15C7)   // Matroska default
        #expect(MKVMovieBuilder.packedLanguage(MKVTrack(number: 1, language: "en")) == 0x55C4)
    }
}
