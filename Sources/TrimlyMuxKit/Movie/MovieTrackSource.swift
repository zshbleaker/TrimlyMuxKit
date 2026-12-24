import CoreMedia
import Foundation

/// One track of a movie as its container describes it: all that
/// ``QuickTimeMovieBuilder`` needs besides the ``TrackSampleIndex``. A container
/// maps its own track model onto this, so the movie side never sees a container.
struct MovieTrackSource {
    /// The container's own track number (`TrackSampleIndex.trackNumber`).
    var number: UInt64
    var codec: MuxCodec
    /// Units of the index's times: nanoseconds for video, the (output)
    /// sample rate for audio.
    var timescale: Int32
    /// PCM: bytes per frame, each frame one sample of the movie; else `nil`.
    var bytesPerFrame: Int?
    /// Whether each record of the index becomes a chunk of its own. Else records
    /// that follow each other in the file share one.
    var recordsAreChunks = false
    /// What goes in front of each stored frame; `nil` when samples are served
    /// in place.
    var framePrefix: FramePrefixRule?
    /// Serialised into `stsd` (`FormatDescriptionBuilder` makes it).
    var formatDescription: CMFormatDescription
    /// Presentation size for `tkhd` (video); `.zero` for audio.
    var naturalSize: CGSize
    /// ISO 639-2/T code for `mdhd`; anything else is written as "und".
    var language: String?
    /// The track to enable among those of its media type.
    var isPreferred: Bool

    var isVideo: Bool { codec.isVideo }

    /// Track units → nanoseconds, rounded.
    func nanoseconds(fromUnits units: Int64) -> Int64 {
        timescale == 1_000_000_000 ? units : Int64((Double(units) * 1e9 / Double(timescale)).rounded())
    }
}
