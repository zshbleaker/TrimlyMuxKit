import Foundation
@testable import TrimlyMuxKit

enum MKVFixtures {
    /// MKV and MKA files, made by `Tools/make-mkv-fixtures.sh`.
    static let all = [
        "h264_bframes_aac.mkv", "h264_nobframes_ac3.mkv", "hevc_hdr10_eac3.mkv", "prores_pcm.mkv",
        "h264_flac.mkv", "h264_alac.mkv", "h264_mp3.mkv", "h264_vfr.mkv", "aac_only.mka",
        "h264_truncated_nocues.mkv",
    ]

    /// WebM files, made by `Tools/make-webm-fixtures.sh`. Without `vp8_opus.webm`,
    /// which cannot be played.
    static let webM = [
        "vp9_opus.webm", "av1_opus.webm", "vp9_vorbis.webm", "vp9_hdr10.webm", "opus_only.webm",
        "vp9_opus_live.webm", "vp9_gop.webm",
    ]

    static func url(_ name: String) -> URL {
        (Bundle.module.resourceURL ?? Bundle.module.bundleURL)
            .appending(components: "Fixtures", name.contains(".webm") ? "WebM" : "MKV", name)
    }

    static func data(_ name: String) throws -> Data { try Data(contentsOf: url(name)) }

    static func demuxer(_ name: String) throws -> MKVDemuxer {
        try MKVDemuxer(reader: MuxDataReader(data(name)))
    }

    static func index(_ name: String) throws -> (MKVDemuxer, MuxSampleIndex) {
        let demuxer = try demuxer(name)
        return (demuxer, try demuxer.buildIndex())
    }

    struct Packet: Decodable {
        var stream_index: Int
        var pts_time: String?
        var duration_time: String?
        var flags: String
        var size: String

        var pts: Double { Double(pts_time ?? "0") ?? 0 }
        var end: Double { pts + (Double(duration_time ?? "0") ?? 0) }
    }

    struct Probe: Decodable {
        var packets: [Packet]
    }

    static func probe(_ name: String) throws -> Probe {
        try JSONDecoder().decode(Probe.self, from: Data(contentsOf: url(name + ".expected.json")))
    }

    /// ffprobe's stream index of a track: tracks are numbered from 1 in file
    /// order in every fixture.
    static func streamIndex(_ track: TrackSampleIndex) -> Int { Int(track.trackNumber) - 1 }
}
