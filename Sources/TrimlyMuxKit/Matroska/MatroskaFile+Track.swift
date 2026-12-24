import CoreGraphics
import Foundation

extension MatroskaFile {
    /// What the header says about a track.
    public struct Track: Sendable, Hashable {
        public enum Kind: Sendable, Hashable {
            case video
            case audio
            case subtitle
            /// Buttons, metadata and other kinds that players do not show.
            case other
        }

        /// The number that identifies the track within the file. Tracks are often
        /// numbered from 1, but need not be.
        public let number: UInt64
        public let kind: Kind
        /// Matroska's name of the codec, such as `V_MPEGH/ISO/HEVC` or `A_OPUS`.
        public let codecID: String
        /// The language as the file states it: a BCP 47 tag such as `pt-BR`, or in
        /// older files an ISO 639-2 code such as `por`. A track without one is in
        /// English by Matroska's rules, `eng`; for an unknown language files say
        /// `und`.
        public let language: String
        /// The name of the track, such as "Director's commentary".
        public let name: String?
        /// Whether the track is meant to be chosen without a preference of the user.
        public let isDefault: Bool
        /// Whether the track is meant to be used at all.
        public let isEnabled: Bool
        /// Whether a ``MuxMovie`` carries the track.
        ///
        /// Subtitles never are. Video and audio are if the system decodes the codec
        /// and the track is not compressed on top of it or encrypted. It says nothing
        /// about the device: AV1 needs hardware that decodes it, and VP9 a
        /// supplemental decoder that the process has to ask for, see
        /// ``MuxDecoders``. Both are `true` also where they cannot be decoded.
        public let isPlayable: Bool
        /// The picture, for a video track that describes it.
        public let video: Video?
        /// The sound, for an audio track that describes it.
        public let audio: Audio?
    }

    /// The picture of a video track.
    public struct Video: Sendable, Hashable {
        /// Size of the coded picture in pixels.
        public let width: Int
        public let height: Int
        /// The size to show the picture at, after cropping and with square pixels.
        public let displaySize: CGSize
        /// Frames per second, if the file states a constant rate.
        public let frameRate: Double?
    }

    /// The sound of an audio track.
    public struct Audio: Sendable, Hashable {
        /// Samples per second after decoding.
        public let sampleRate: Double
        public let channels: Int
        /// Bits per sample, if the file states them. Mostly for PCM and lossless
        /// codecs.
        public let bitDepth: Int?
    }
}

extension MatroskaFile.Track {
    init(_ track: MKVTrack) {
        let info = MKVTrackInfo.make(track)
        number = track.number
        kind = switch track.type {
        case .video: .video
        case .audio: .audio
        case .subtitle: .subtitle
        default: .other
        }
        codecID = track.codecID
        language = track.languageBCP47 ?? track.language ?? "eng"
        name = track.name
        isDefault = track.isDefault
        isEnabled = track.isEnabled
        isPlayable = info != nil
        video = track.video.map { video in
            let size = FormatDescriptionBuilder.naturalSize(video)
            return MatroskaFile.Video(
                width: video.pixelWidth,
                height: video.pixelHeight,
                displaySize: CGSize(width: max(size.width, 0), height: max(size.height, 0)),
                frameRate: track.defaultDurationNs.map { 1e9 / Double($0) }
            )
        }
        audio = track.audio.map { audio in
            MatroskaFile.Audio(
                // The timescale of a playable audio track is the rate of its decoder.
                sampleRate: info.map { Double($0.timescale) } ?? audio.outputSamplingFrequency ?? audio.samplingFrequency,
                channels: audio.channels,
                bitDepth: audio.bitDepth
            )
        }
    }
}
