import CoreMedia
import Foundation
import Testing
@testable import TrimlyMuxKit

/// Every number in a Matroska file is whatever the file says. Damaged or hostile
/// values (64-bit integers past `Int64`, times that overflow once scaled, NaN and
/// infinite floats, absurd sizes) are refused or ignored as damage and never trap.
/// The files here are built in memory.
@Suite("MKV damaged values")
struct MKVDamageTests {
    private typealias B = EBMLBytes

    private func firstCluster(_ data: Data) throws -> (MuxDataReader, MKVContainer, Int64) {
        let reader = MuxDataReader(data)
        let container = try MKVSegmentParser.parse(reader)
        return (reader, container, try #require(container.firstClusterOffset))
    }

    @Test("a well-formed in-memory file indexes (the builder itself is sound)")
    func baseline() throws {
        let data = B.file(B.audioTrack() + B.cluster(timestamp: 10, B.simpleBlock() + B.simpleBlock(relative: 24)))
        let index = try MKVDemuxer(reader: MuxDataReader(data)).buildIndex()
        #expect(index.tracks.first?.recordCount == 2)
    }

    @Test("a cluster timestamp past Int64 is damage, not a trap")
    func clusterTimestampPastInt64() throws {
        let data = B.file(B.audioTrack() + B.cluster(timestamp: .max - 15, B.simpleBlock()))
        let (reader, container, offset) = try firstCluster(data)
        #expect(throws: MuxError.self) { try MKVClusterParser.parse(reader, at: offset, container: container) }
        #expect(throws: MuxError.noPlayableTracks) { try MKVDemuxer(reader: reader).buildIndex() }
    }

    @Test("a cluster timestamp that overflows once scaled to nanoseconds is damage")
    func clusterTimestampOverflowsScaled() throws {
        let data = B.file(B.audioTrack() + B.cluster(timestamp: 1 << 62, B.simpleBlock()))
        let (reader, container, offset) = try firstCluster(data)
        #expect(throws: MuxError.self) { try MKVClusterParser.parse(reader, at: offset, container: container) }
    }

    @Test("an absurd BlockDuration is dropped; the block stays")
    func blockDurationOverflow() throws {
        let block = B.element(EBMLID.blockGroup,
            B.element(EBMLID.block, [0x81, 0, 0, 0] + [UInt8](repeating: 0xAB, count: 16))
                + B.uint(EBMLID.blockDuration, 1 << 62))
        let (reader, container, offset) = try firstCluster(B.file(B.audioTrack() + B.cluster(timestamp: 0, block)))
        let cluster = try MKVClusterParser.parse(reader, at: offset, container: container)
        #expect(cluster.blocks.count == 1)
        #expect(cluster.blocks.first?.durationNs == nil)
    }

    /// The Cues are read only when the head of the Segment yields no Cluster:
    /// a damaged element before the first Cluster stops the walk, and the
    /// SeekHead's Cues then say where the clusters are. Out-of-range cue
    /// values are still ignored on that path.
    @Test("a head that breaks before any Cluster finds the clusters through the Cues")
    func cuesLocateClustersWhenHeadIsBroken() throws {
        let all: UInt64 = .max
        func seekHead(to position: UInt64) -> [UInt8] {
            B.element(EBMLID.seekHead, B.element(EBMLID.seek,
                B.uint(EBMLID.seekID, UInt64(EBMLID.cues)) + B.uint(EBMLID.seekPosition, position)))
        }
        func cues(cluster: UInt64) -> [UInt8] {
            B.element(EBMLID.cues,
                B.element(EBMLID.cuePoint, B.uint(EBMLID.cueTime, all)
                    + B.element(EBMLID.cueTrackPositions, B.uint(EBMLID.cueTrack, 1) + B.uint(EBMLID.cueClusterPosition, 0)))
                + B.element(EBMLID.cuePoint, B.uint(EBMLID.cueTime, 0)
                    + B.element(EBMLID.cueTrackPositions, B.uint(EBMLID.cueTrack, 1) + B.uint(EBMLID.cueClusterPosition, cluster))))
        }
        let info = B.element(EBMLID.info, B.uint(EBMLID.timestampScale, 1_000_000))
        let track = B.audioTrack()
        // A zero byte is no element id: the head walk stops here.
        let garbage: [UInt8] = [0x00, 0x00, 0x00, 0x00]
        // Fixed-width sizes, so every length is known before the positions are.
        let cuesOffset = UInt64(seekHead(to: 0).count + info.count + track.count + garbage.count)
        let clusterOffset = cuesOffset + UInt64(cues(cluster: 0).count)
        let data = B.file(seekHead(to: cuesOffset) + info + track + garbage + cues(cluster: clusterOffset)
            + B.cluster(timestamp: 0, B.simpleBlock() + B.simpleBlock(relative: 24)))

        let container = try MKVSegmentParser.parse(MuxDataReader(data))
        #expect(container.cues.count == 1, "the out-of-range cue point is dropped")
        #expect(container.firstClusterOffset == container.segmentDataOffset + Int64(clusterOffset))
        let index = try MKVDemuxer(reader: MuxDataReader(data)).buildIndex()
        #expect(index.tracks.first?.recordCount == 2)
    }

    @Test("header values past their range are ignored, and the file still opens")
    func headerValuesOutOfRange() throws {
        let all: UInt64 = .max
        let info = B.element(EBMLID.info, B.uint(EBMLID.timestampScale, all) + B.float(EBMLID.duration, .infinity))
        let seekHead = B.element(EBMLID.seekHead, B.element(EBMLID.seek,
            B.uint(EBMLID.seekID, UInt64(EBMLID.cues)) + B.uint(EBMLID.seekPosition, all)))
        let cues = B.element(EBMLID.cues,
            B.element(EBMLID.cuePoint, B.uint(EBMLID.cueTime, all)
                + B.element(EBMLID.cueTrackPositions, B.uint(EBMLID.cueTrack, 1) + B.uint(EBMLID.cueClusterPosition, 0)))
            + B.element(EBMLID.cuePoint, B.uint(EBMLID.cueTime, 0)
                + B.element(EBMLID.cueTrackPositions, B.uint(EBMLID.cueTrack, 1) + B.uint(EBMLID.cueClusterPosition, all))))
        let track = B.audioTrack(B.uint(EBMLID.defaultDuration, all) + B.uint(EBMLID.codecDelay, all) + B.uint(EBMLID.seekPreRoll, all))
        let data = B.file(seekHead + info + track + cues + B.cluster(timestamp: 0, B.simpleBlock()))
        let container = try MKVSegmentParser.parse(MuxDataReader(data))
        #expect(container.timestampScale == 1_000_000)
        #expect(container.durationNs == nil)
        #expect(container.cues.isEmpty)
        #expect(container.tracks.first?.defaultDurationNs == nil)
        #expect(container.tracks.first?.codecDelayNs == 0)
        let index = try MKVDemuxer(reader: MuxDataReader(data)).buildIndex()
        #expect(index.tracks.first?.recordCount == 1)
    }

    @Test("a huge but finite Duration is ignored")
    func hugeDuration() throws {
        let info = B.element(EBMLID.info, B.float(EBMLID.duration, 1e300))
        let container = try MKVSegmentParser.parse(MuxDataReader(B.file(info + B.audioTrack())))
        #expect(container.durationNs == nil)
    }

    @Test("EBML lace sizes that would overflow when summed are refused")
    func ebmlLaceOverflow() {
        // 256 frames: a first size near 2^56, then 254 deltas of +2^55 − 1.
        var table: [UInt8] = [0xFF, 0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE]
        for _ in 0..<254 { table += [0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE] }
        #expect(throws: MuxError.self) {
            try table.withUnsafeBytes {
                try MKVClusterParser.lacedFrames($0, at: 0, lacing: 3, dataOffset: 0, payloadEnd: Int64(table.count) + 100)
            }
        }
    }

    @Test("video dimensions past any real frame do not overflow the size maths")
    func hugeVideoDimensions() throws {
        let all: UInt64 = .max
        let video = B.element(EBMLID.video,
            B.uint(EBMLID.pixelWidth, all) + B.uint(EBMLID.pixelHeight, 2)
                + B.uint(EBMLID.displayWidth, all) + B.uint(EBMLID.displayHeight, 1))
        let tracks = B.element(EBMLID.tracks, B.element(EBMLID.trackEntry,
            B.uint(EBMLID.trackNumber, 1) + B.uint(EBMLID.trackType, 1) + B.string(EBMLID.codecID, "V_PRORES") + video))
        let container = try MKVSegmentParser.parse(MuxDataReader(B.file(tracks)))
        let settings = try #require(container.tracks.first?.video)
        let size = FormatDescriptionBuilder.naturalSize(settings)
        #expect(size.width.isFinite && size.height.isFinite)
        #expect(size.width * 65536 < Double(Int.max))
        _ = FormatDescriptionBuilder.videoExtensions(try #require(container.tracks.first).codecParameters(.prores(fourCC: kCMVideoCodecType_AppleProRes422)))
    }

    @Test("an absurd channel count does not overflow the PCM frame size")
    func hugeChannelCount() throws {
        let data = B.file(B.element(EBMLID.tracks, B.element(EBMLID.trackEntry,
            B.uint(EBMLID.trackNumber, 1) + B.uint(EBMLID.trackType, 2) + B.string(EBMLID.codecID, "A_PCM/INT/LIT")
                + B.element(EBMLID.audio, B.float(EBMLID.samplingFrequency, 48000)
                    + B.uint(EBMLID.channels, .max) + B.uint(EBMLID.bitDepth, 64)))))
        let track = try #require(try MKVSegmentParser.parse(MuxDataReader(data)).tracks.first)
        if let info = MKVTrackInfo.make(track), case .pcm = info.codec {
            _ = FormatDescriptionBuilder.basicDescription(info.codecParameters)
        }
    }

    @Test("legacy AAC ids with a non-finite sample rate are refused, not trapped")
    func legacyAACNonFiniteRate() {
        var track = MKVTrack(number: 1)
        track.type = .audio
        track.codecID = "A_AAC/MPEG4/LC"
        track.audio = AudioTrackSettings(samplingFrequency: .nan, channels: 2)
        #expect(AudioSpecificConfig.matroska(track) == nil)
        track.audio = AudioTrackSettings(samplingFrequency: 1e300, channels: 2)
        #expect(AudioSpecificConfig.matroska(track) == nil)
        track.audio = AudioTrackSettings(samplingFrequency: 24000, outputSamplingFrequency: .infinity, channels: 2)
        #expect(AudioSpecificConfig.matroska(track)?.extensionSampleRate == nil)
    }

    @Test("a track type past Int64 is no known type")
    func hugeTrackType() throws {
        let data = B.file(B.element(EBMLID.tracks, B.element(EBMLID.trackEntry,
            B.uint(EBMLID.trackNumber, 1) + B.uint(EBMLID.trackType, .max) + B.string(EBMLID.codecID, "A_MPEG/L3"))))
        let track = try #require(try MKVSegmentParser.parse(MuxDataReader(data)).tracks.first)
        #expect(track.type == nil)
    }

    /// Blocks name their track by number. Were both kept, the samples of one would
    /// be described as the other's, with times in the wrong units.
    @Test("a second track with the same number is left out")
    func duplicateTrackNumber() throws {
        func track(_ type: UInt64, _ codecID: String, _ settings: [UInt8]) -> [UInt8] {
            B.element(EBMLID.trackEntry,
                B.uint(EBMLID.trackNumber, 1) + B.uint(EBMLID.trackType, type) + B.string(EBMLID.codecID, codecID) + settings)
        }
        let sound = track(2, "A_MPEG/L3", B.element(EBMLID.audio, B.float(EBMLID.samplingFrequency, 1000)))
        let picture = track(1, "V_PRORES", B.element(EBMLID.video, B.uint(EBMLID.pixelWidth, 320) + B.uint(EBMLID.pixelHeight, 180)))
        // Close to the latest time a file may state: in units of 1/1000 s these
        // nanoseconds would be past Int64.
        let late: UInt64 = (1 << 53) / 1_000_000
        let data = B.file(B.element(EBMLID.tracks, sound + picture) + B.cluster(timestamp: late, B.simpleBlock()))
        let file = try MatroskaFile(reader: MuxDataReader(data))
        #expect(file.tracks.map(\.kind) == [.audio])
        let index = try file.makeIndex()
        #expect(index.tracks.map(\.timescale) == [1000])
        #expect(try !file.makeMovie(index: index).header.isEmpty)
    }

    /// Bytes set at random in real files, mostly in the header. The seed is fixed, so
    /// a file that traps can be found again.
    @Test("random damage is refused or played around, never a trap", arguments: MKVFixtures.all + MKVFixtures.webM)
    func randomDamage(name: String) throws {
        let original = try MKVFixtures.data(name)
        var random = SplitMix64(state: 1)
        for _ in 0..<60 {
            var data = original
            for _ in 0..<Int.random(in: 1...6, using: &random) {
                let end = Bool.random(using: &random) ? min(1200, data.count) : data.count
                data[Int.random(in: 0..<end, using: &random)] = [0xFF, 0x80, 0x01, 0x00].randomElement(using: &random) ?? 0
            }
            do {
                let file = try MatroskaFile(reader: MuxDataReader(data))
                let index = try file.makeIndex()
                #expect(MuxSampleIndex(encoded: try index.encoded()) == index)
                let movie = try file.makeMovie(index: index)
                #expect(!movie.segments(in: 0..<movie.contentLength).isEmpty)
            } catch is MuxError {}
        }
    }

    @Test("non-finite mastering metadata clamps instead of trapping")
    func masteringNonFinite() {
        var m = MasteringMetadata()
        m.redX = .nan
        m.greenY = .infinity
        m.blueX = -1e300
        m.luminanceMax = .infinity
        m.luminanceMin = .nan
        let data = FormatDescriptionBuilder.masteringDisplayColorVolume(m)
        #expect(data.count == 24)
        // G y saturates; luminance max saturates; NaN becomes 0.
        #expect(Array(data[2..<4]) == [0xFF, 0xFF])
        #expect(Array(data[16..<20]) == [0xFF, 0xFF, 0xFF, 0xFF])
        #expect(Array(data[8..<10]) == [0, 0])
    }
}

private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
