import CoreMedia
import CryptoKit
import Foundation
import Testing
import TrimlyMuxKit

/// The public way from a file to its movie, without looking inside.
@Suite("MatroskaFile")
struct MatroskaFileTests {
    private func file(_ name: String) throws -> MatroskaFile {
        try MatroskaFile(reader: MuxDataReader(try MKVFixtures.data(name)))
    }

    @Test("the header says what is in the file")
    func header() throws {
        let file = try file("h264_bframes_aac.mkv")
        #expect(file.docType == "matroska")
        #expect(file.title == "Trimly fixture")
        #expect(file.date == nil)
        #expect(try #require(file.duration).seconds > 1.9)

        #expect(file.tracks.map(\.number) == [1, 2])
        let video = try #require(file.tracks.first)
        #expect(video.kind == .video)
        #expect(video.codecID == "V_MPEG4/ISO/AVC")
        #expect(video.isPlayable && video.isEnabled)
        #expect(video.video?.width == 320 && video.video?.height == 180)
        #expect(video.video?.displaySize == CGSize(width: 320, height: 180))
        #expect(abs(try #require(video.video?.frameRate) - 30) < 0.1)
        #expect(video.audio == nil)

        let audio = try #require(file.tracks.last)
        #expect(audio.kind == .audio)
        #expect(audio.codecID == "A_AAC")
        #expect(audio.isPlayable)
        #expect(audio.audio?.sampleRate == 48_000)
        #expect(audio.audio?.channels == 1)
        #expect(audio.video == nil)
    }

    @Test("PCM states its bit depth, a live recording no duration")
    func optionalFacts() throws {
        #expect(try file("prores_pcm.mkv").tracks.last?.audio?.bitDepth == 16)
        let live = try file("vp9_opus_live.webm")
        #expect(live.docType == "webm")
        #expect(live.duration == nil)
    }

    @Test("a file whose video has no decoder opens and says so, but makes no index")
    func unplayableVideo() throws {
        let file = try file("vp8_opus.webm")
        #expect(file.tracks.map(\.codecID) == ["V_VP8", "A_OPUS"])
        #expect(file.tracks.map(\.isPlayable) == [false, true])
        #expect(file.tracks.first?.video?.width == 320)
        #expect(throws: MuxError.noPlayableTracks) { try file.makeIndex() }
    }

    @Test("other files are refused")
    func otherFormats() {
        #expect(throws: MuxError.unrecognizedFormat) {
            try MatroskaFile(reader: MuxDataReader(Data(repeating: 0x42, count: 4096)))
        }
        #expect(throws: MuxError.self) { try MatroskaFile(reader: MuxDataReader(Data())) }
    }

    @Test("opening reads the head of the file, for any window", arguments: [0, 1, 4 << 10])
    func opensLazily(window: Int) throws {
        let reader = CountingReader(try MKVFixtures.data("prores_pcm.mkv"))
        let file = try MatroskaFile(reader: reader, scanWindowSize: window)
        #expect(file.tracks.count == 2)
        #expect(reader.bytesRead < Int(reader.length) / 10)
    }

    @Test("a stored index gives the same movie", arguments: MKVFixtures.all + MKVFixtures.webM)
    func storedIndex(name: String) throws {
        let first = try file(name)
        let index = try first.makeIndex()
        let stored = try index.encoded()

        let second = try file(name)
        let loaded = try #require(MuxSampleIndex(encoded: stored))
        #expect(loaded == index)
        let movie = try second.makeMovie(index: loaded)
        #expect(movie.header == (try first.makeMovie(index: index)).header)
        #expect(movie.sourceLength == Int64(try MKVFixtures.data(name).count))
        #expect(movie.contentLength >= Int64(movie.header.count) + movie.sourceLength)
        #expect(movie.duration.seconds > 1 && movie.duration.seconds < 9)
    }

    @Test("an index of another file is refused")
    func foreignIndex() throws {
        let index = try file("h264_mp3.mkv").makeIndex()
        let other = try file("h264_flac.mkv")
        #expect(throws: MuxError.self) { try other.makeMovie(index: index) }
    }

    @Test("the scan reports its progress and can be stopped")
    func progress() throws {
        let file = try file("prores_pcm.mkv")
        var reported: [Double] = []
        _ = try file.makeIndex(progress: { reported.append($0) })
        #expect(reported.last == 1)
        #expect(reported == reported.sorted())
        #expect(throws: MuxError.cancelled) { try file.makeIndex(isCancelled: { true }) }
    }

    @Test("a movie is served from its segments, also by a reader of one's own",
          arguments: ["prores_pcm.mkv", "h264_bframes_aac.mkv"])
    func serving(name: String) throws {
        let data = try MKVFixtures.data(name)
        let reader = CountingReader(data)
        let file = try MatroskaFile(reader: reader)
        let movie = try file.makeMovie(index: try file.makeIndex())

        #expect(movie.firstSegment(in: -5..<4) == movie.segments(in: -5..<4).first)
        #expect(movie.firstSegment(in: 0..<0) == nil)
        var offset: Int64 = 0
        var assembled = Data()
        for segment in movie.segments(in: 0..<movie.contentLength) {
            #expect(movie.firstSegment(in: offset..<movie.contentLength) == segment)
            offset += Int64(segment.count)
            switch segment {
            case .bytes(let bytes): assembled += bytes
            case .source(let offset, let count): assembled += data[Int(offset)..<(Int(offset) + count)]
            }
        }
        #expect(Int64(assembled.count) == movie.contentLength)
        #expect(assembled == (try movie.read(0..<movie.contentLength, from: reader)))
        #expect(assembled.starts(with: movie.header))

        let headerLength = Int64(movie.header.count)
        #expect(movie.sourceOffset(at: 10) == 0)
        #expect(movie.sourceOffset(at: headerLength + 10) == 10)
        #expect(movie.segments(in: headerLength..<(headerLength + 10)) == [.source(offset: 0, count: 10)])
        #expect(movie.segments(in: -5..<4).map(\.count) == [4])
        #expect(movie.segments(in: movie.contentLength..<(movie.contentLength + 1)).isEmpty)
    }

    /// The header decides how AVFoundation plays a file, and a small change in it can
    /// go unnoticed on one system and break another. So any change shows here. If it
    /// is intended, check that the files still play and update the digests.
    ///
    /// Sample descriptions are written by CoreMedia, so a new version of the system
    /// may change them as well. These are from macOS 27.3.
    @Test("the header of the movie is the same, byte for byte", arguments: [
        ("aac_only.mka", "b9991a3c13fd9f5c325155a038d7656f2f1eb76b763902406dfcc54acc2ed6e9"),
        ("av1_opus.webm", "106f65de7db9293c73405da3a170561db57819e23b851b7a6dc038a1196c4f37"),
        ("h264_alac.mkv", "9c7e8d8d05710b0fcb59966a297753c6cd9ad7bbde57c9cf615be903f3a61d6d"),
        ("h264_bframes_aac.mkv", "e651f48dc42ef2e48a9beac468befece607fc01b0e71455c8aef6b7449e5ae33"),
        ("h264_flac.mkv", "4b2de2a97af7a98e1146ca71b1ecf602ee81cd32649ba9ae51ea6da4715114d5"),
        ("h264_mp3.mkv", "2fd203771b73c838672327cc3d3d8360e9dc468399f90456cb72da9f027ba0fa"),
        ("h264_nobframes_ac3.mkv", "8e56c4416a178f51cbf5e9b44903f0293b77a8d6e4ed07f259020eb889148d0a"),
        ("h264_truncated_nocues.mkv", "07407c3ac3f2de269613a87b1fb1d7c094fbd55cae67447aca1768f1a60c8788"),
        ("h264_vfr.mkv", "38d5bbd0fd2a775bfe9700a650642f9be20b4f8f9289b45990ba15501acfde9b"),
        ("hevc_hdr10_eac3.mkv", "8c0719a46e60e455155923cb38c1924f242c3fd85b94d527c1f148de24204fcc"),
        ("opus_only.webm", "91bdddb5500b262ff1f3ca1080ee31ac2412932a6efb2cd6b34032edac452e4f"),
        ("prores_pcm.mkv", "9c42f929bb7f7ea251d21d3173767890b30bf43a4185300d3c8a07e614573f04"),
        ("vp9_gop.webm", "782412c2564160b6d83e7912b808bd711a476f13dbe12d6b4ad4af3e6f8a0e92"),
        ("vp9_hdr10.webm", "12115fa6cd9e71f13530f5a5aa428c74b297637718645a2a24afbb61950e4e65"),
        ("vp9_opus.webm", "948318be75fd07ab1ba07a4edcd8ff431e3073dc40fe0477ad7a806a5e387fe3"),
        ("vp9_opus_live.webm", "d57d8bf2ec76deebf0245470424d02dbecb5a5d730f4443a9767051bae377711"),
        ("vp9_vorbis.webm", "fd46ec98fefa4ee957952be2434e9d1f5f6a425b992b80be43ade89ad9aa7134"),
    ])
    func headerDigest(name: String, digest: String) throws {
        let file = try file(name)
        let header = try file.makeMovie(index: try file.makeIndex()).header
        #expect(SHA256.hash(data: header).map { String(format: "%02x", $0) }.joined() == digest)
    }
}
