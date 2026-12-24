import CoreMedia
import Foundation

/// Makes the ``MuxMovie`` of a Matroska file from its index.
///
/// Each indexed track is described as a ``MovieTrackSource`` (format description
/// from CodecPrivate, Matroska's default language, FlagDefault and FlagEnabled as
/// the preferred track). ``QuickTimeMovieBuilder`` does the rest.
enum MKVMovieBuilder {
    /// Builds the virtual movie for `index`, read from the file `demuxer` opened.
    static func build(demuxer: MKVDemuxer, index: MuxSampleIndex) throws -> MuxMovie {
        let tracks = try index.tracks.compactMap { track -> (source: MovieTrackSource, index: TrackSampleIndex)? in
            guard let info = demuxer.info(track.trackNumber),
                  let firstOffset = track.offsets.first, let firstSize = track.sizes.first
            else { return nil }
            return (try source(info, firstStoredFrame: { try demuxer.reader.readData(at: firstOffset, count: $0) },
                               firstStoredSize: Int(firstSize)), track)
        }
        return try QuickTimeMovieBuilder.build(
            tracks: tracks,
            sourceLength: index.sourceLength,
            durationNs: demuxer.container.durationNs
        )
    }

    /// The container-neutral description of one Matroska track.
    /// `firstStoredFrame(count)` reads the start of the track's first stored
    /// frame; only the codecs whose configuration Matroska does not store
    /// need it (`MuxCodec.firstFrameProbeLength`: AC-3 / E-AC-3, VP9).
    static func source(
        _ info: MKVTrackInfo,
        firstStoredFrame: (Int) throws -> Data,
        firstStoredSize: Int
    ) throws -> MovieTrackSource {
        let firstFrame = info.codec.firstFrameProbeLength.flatMap { length in
            (try? firstStoredFrame(min(firstStoredSize, length))).map { info.strippedHeader + $0 }
        }
        return MovieTrackSource(
            number: info.number,
            codec: info.codec,
            timescale: info.timescale,
            bytesPerFrame: info.bytesPerFrame,
            framePrefix: info.framePrefix,
            formatDescription: try FormatDescriptionBuilder.make(info.codecParameters, firstFrame: firstFrame),
            naturalSize: info.track.video.map(FormatDescriptionBuilder.naturalSize) ?? .zero,
            language: info.track.language ?? "eng",
            isPreferred: info.track.isDefault && info.track.isEnabled
        )
    }

    /// The `mdhd` language of `track`; Matroska's default is "eng".
    static func packedLanguage(_ track: MKVTrack) -> UInt16 {
        QuickTimeMovieBuilder.packedLanguage(track.language ?? "eng")
    }
}
