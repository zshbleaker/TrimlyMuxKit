import CoreMedia
import Foundation

/// What is fixed about a track once the header is read: the codec, the units its
/// times are counted in, the packet grid, and what has to be put back in front of
/// each stored frame before a decoder sees it.
struct MKVTrackInfo: Sendable {
    var track: MKVTrack
    var codec: MuxCodec
    /// Units of every time this track reports: nanoseconds for video, the
    /// (output) sample rate for audio.
    var timescale: Int32
    /// Fixed packet length in frames (audio), or `nil`.
    var framesPerPacket: Int?
    /// PCM bytes per frame, or `nil`.
    var bytesPerFrame: Int?
    /// Bytes every stored frame lost and the decoder needs back, in front of
    /// the stored ones: ContentCompAlgo 3 (header stripping). Empty for almost
    /// every file.
    var strippedHeader: Data

    var number: UInt64 { track.number }
    var reorders: Bool { codec.mayReorderFrames }
    var isVideo: Bool { codec.isVideo }

    /// Matroska stores ProRes frames without their 8-byte frame header (frame
    /// size + 'icpf', Matroska codec specs "V_PRORES"); Apple's decoder needs
    /// it.
    var restoresProResFrameHeader: Bool {
        if case .prores = codec { true } else { false }
    }

    /// Whether a sample's bytes differ from the stored frame — such tracks
    /// are served from the virtual movie's prefixed region, not in place
    /// (`FramePrefixRule`).
    var needsFramePrefix: Bool { restoresProResFrameHeader || !strippedHeader.isEmpty }

    /// What the virtual movie puts in front of each stored frame; `nil` when
    /// frames are served in place.
    var framePrefix: FramePrefixRule? {
        guard needsFramePrefix else { return nil }
        return FramePrefixRule(sizedAtomType: restoresProResFrameHeader ? "icpf" : nil, constant: strippedHeader)
    }

    /// What the format description is built from.
    var codecParameters: TrackCodecParameters { track.codecParameters(codec) }

    /// `nil` when the track cannot be served: unknown codec, an encoding that
    /// is not header stripping (zlib, bzlib, lzo, encryption — a frame must be
    /// served from the file's own bytes, never inflated into a copy), or an
    /// implausible sample rate.
    static func make(_ track: MKVTrack) -> MKVTrackInfo? {
        guard let codec = MuxCodec.matroska(track) else { return nil }
        var stripped = Data()
        for encoding in track.contentEncodings.filter(\.appliesToFrames).sorted(by: { $0.order > $1.order }) {
            guard case .headerStripping(let bytes) = encoding.kind else { return nil }
            stripped = bytes + stripped
        }
        var timescale: Int32 = 1_000_000_000
        var framesPerPacket: Int?
        var bytesPerFrame: Int?
        if !codec.isVideo {
            let rate: Double
            switch codec {
            case .aac(let config): rate = Double(config.outputSampleRate)
            case .opus: rate = Double(OpusHeader.sampleRate)
            case .vorbis: rate = Double(track.codecPrivate.flatMap { VorbisHeaders(codecPrivate: $0) }?.sampleRate ?? 0)
            default: rate = track.audio?.samplingFrequency ?? 0
            }
            guard rate >= 1000, rate <= 768_000 else { return nil }
            timescale = Int32(rate.rounded())
            framesPerPacket = codec.framesPerPacket(sampleRate: rate)
            if case .pcm(let layout) = codec {
                // A stripped PCM header would break the frame grid.
                guard stripped.isEmpty else { return nil }
                bytesPerFrame = layout.bitsPerChannel / 8 * max(track.audio?.channels ?? 1, 1)
            }
        }
        return MKVTrackInfo(
            track: track,
            codec: codec,
            timescale: timescale,
            framesPerPacket: framesPerPacket,
            bytesPerFrame: bytesPerFrame,
            strippedHeader: stripped
        )
    }

    /// Nanoseconds → track units, rounded.
    func units(fromNanoseconds ns: Int64) -> Int64 {
        timescale == 1_000_000_000 ? ns : Int64((Double(ns) * Double(timescale) / 1e9).rounded())
    }

    /// Track units → nanoseconds, rounded.
    func nanoseconds(fromUnits units: Int64) -> Int64 {
        timescale == 1_000_000_000 ? units : Int64((Double(units) * 1e9 / Double(timescale)).rounded())
    }
}

extension MKVTrack {
    /// The container-neutral view `FormatDescriptionBuilder` reads.
    func codecParameters(_ codec: MuxCodec) -> TrackCodecParameters {
        TrackCodecParameters(codec: codec, codecPrivate: codecPrivate, frameDurationNs: defaultDurationNs, video: video, audio: audio)
    }
}
