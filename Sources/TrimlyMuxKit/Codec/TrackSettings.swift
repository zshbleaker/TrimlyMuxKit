import Foundation

/// Everything `FormatDescriptionBuilder` needs about one track.
struct TrackCodecParameters: Sendable {
    var codec: MuxCodec
    /// The codec's configuration as the container stores it: avcC, hvcC, an
    /// AudioSpecificConfig, FLAC's STREAMINFO, an ALACSpecificConfig, a
    /// ProRes fourCC, an av1C, an OpusHead, Vorbis' laced headers. `nil` when
    /// there is none.
    var codecPrivate: Data?
    /// The container's frame duration (Matroska DefaultDuration), when stated.
    var frameDurationNs: Int64?
    var video: VideoTrackSettings?
    var audio: AudioTrackSettings?
}

struct VideoTrackSettings: Sendable {
    var pixelWidth: Int = 0
    var pixelHeight: Int = 0
    var displayWidth: Int?
    var displayHeight: Int?
    /// What `displayWidth` / `displayHeight` count (Matroska DisplayUnit):
    /// 0 pixels, 1 cm, 2 inches, 3 aspect ratio, 4 unknown.
    var displayUnit: Int = 0
    var cropLeft = 0, cropRight = 0, cropTop = 0, cropBottom = 0
    /// 0 undetermined, 1 interlaced, 2 progressive.
    var interlaced: Int = 0
    /// QuickTime 'fiel' detail numbering (Matroska FieldOrder uses the same):
    /// 1 / 6 temporal top / bottom first, 9 / 14 spatial first line early /
    /// late, anything else unspecified.
    var fieldOrder: Int = 2
    var colour: VideoColour?
}

/// Colour description in ITU-T H.273 numbering (Matroska Colour uses it). `nil` = absent.
struct VideoColour: Equatable, Sendable {
    var matrixCoefficients: Int?
    var range: Int?
    var transferCharacteristics: Int?
    var primaries: Int?
    var maxCLL: Int?
    var maxFALL: Int?
    var mastering: MasteringMetadata?
}

struct MasteringMetadata: Equatable, Sendable {
    var redX = 0.0, redY = 0.0
    var greenX = 0.0, greenY = 0.0
    var blueX = 0.0, blueY = 0.0
    var whiteX = 0.0, whiteY = 0.0
    var luminanceMax = 0.0
    var luminanceMin = 0.0
}

struct AudioTrackSettings: Sendable {
    var samplingFrequency: Double = 8000
    var outputSamplingFrequency: Double?
    var channels: Int = 1
    var bitDepth: Int?
}
