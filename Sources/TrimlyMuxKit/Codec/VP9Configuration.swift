import Foundation

/// The VP9 codec configuration box (`vpcC`, VP Codec ISO Media File Format Binding
/// §2.2) that a sample description needs.
///
/// WebM rarely stores one: ffmpeg and the MediaRecorder of browsers write no
/// CodecPrivate for VP9. So profile, bit depth, chroma subsampling, range and matrix
/// come from the uncompressed header of the first key frame (VP9 bitstream
/// specification §6.2, `color_config`), primaries and transfer from the container's
/// Colour, since the bitstream carries neither, and the level from picture size and
/// frame rate (Annex A).
struct VP9Configuration: Equatable, Sendable {
    var profile = 0
    var level = 0
    var bitDepth = 8
    /// vpcC numbering: 0 4:2:0 vertical, 1 4:2:0 colocated, 2 4:2:2, 3 4:4:4.
    var chromaSubsampling = 1
    var isFullRange = false
    /// ITU-T H.273 numbers; 2 = unspecified.
    var colourPrimaries = 2
    var transferCharacteristics = 2
    var matrixCoefficients = 2

    /// Enough of a key frame for its header up to `color_config`.
    static let headerProbeLength = 16

    /// The colour description of a key frame's uncompressed header, or `nil`
    /// when `keyFrame` does not start with a VP9 key frame (the first frame of
    /// a superframe starts at its first byte, so a whole block works too).
    static func parse(keyFrame: Data) -> VP9Configuration? {
        var bits = BitReader(keyFrame)
        guard bits.next(2) == 2 else { return nil }                 // frame_marker
        let low = bits.next(1), high = bits.next(1)
        var config = VP9Configuration()
        config.profile = high << 1 | low
        if config.profile == 3 { bits.skip(1) }                       // reserved_zero
        guard bits.next(1) == 0,                                      // show_existing_frame
              bits.next(1) == 0                                       // frame_type: KEY_FRAME
        else { return nil }
        bits.skip(2)                                                  // show_frame, error_resilient_mode
        guard bits.next(24) == 0x49_8342 else { return nil }          // frame_sync_code
        if config.profile >= 2 { config.bitDepth = bits.next(1) == 1 ? 12 : 10 }
        let colorSpace = bits.next(3)
        let hasChromaBits = config.profile == 1 || config.profile == 3
        if colorSpace != 7 {
            config.isFullRange = bits.next(1) == 1
            if hasChromaBits {
                let x = bits.next(1), y = bits.next(1)
                config.chromaSubsampling = x == 1 ? (y == 1 ? 1 : 2) : 3
            }
        } else {
            // CS_RGB: full range; 4:4:4 is the only RGB layout profiles 1 / 3 allow.
            config.isFullRange = true
            config.chromaSubsampling = hasChromaBits ? 3 : 1
        }
        guard !bits.isPastEnd else { return nil }
        // color_space → H.273 MatrixCoefficients: unknown, BT.601, BT.709,
        // SMPTE 170, SMPTE 240, BT.2020, reserved, sRGB (identity).
        config.matrixCoefficients = [2, 6, 1, 6, 7, 9, 2, 0][colorSpace]
        return config
    }

    /// The lowest level (Annex A) whose picture size and luma sample rate
    /// hold the stream; 0 (undefined) when even level 6.2 cannot.
    static func level(width: Int, height: Int, framesPerSecond: Double) -> Int {
        let picture = Double(width * height)
        let rate = picture * framesPerSecond
        let levels: [(level: Int, rate: Double, picture: Double)] = [
            (10, 829_440, 36_864), (11, 2_764_800, 73_728), (20, 4_608_000, 122_880),
            (21, 9_216_000, 245_760), (30, 20_736_000, 552_960), (31, 36_864_000, 983_040),
            (40, 83_558_400, 2_228_224), (41, 160_432_128, 2_228_224), (50, 311_951_360, 8_912_896),
            (51, 588_251_136, 8_912_896), (52, 1_176_502_272, 8_912_896), (60, 1_176_502_272, 35_651_584),
            (61, 2_353_004_544, 35_651_584), (62, 4_706_009_088, 35_651_584),
        ]
        return levels.first { rate <= $0.rate && picture <= $0.picture }?.level ?? 0
    }

    /// The vpcC FullBox payload (version 1, flags 0), as a sample description
    /// extension atom carries it.
    var vpcC: Data {
        Data([
            1, 0, 0, 0,
            UInt8(clamping: profile), UInt8(clamping: level),
            UInt8(clamping: bitDepth) << 4 | UInt8(clamping: chromaSubsampling) << 1 | (isFullRange ? 1 : 0),
            UInt8(clamping: colourPrimaries), UInt8(clamping: transferCharacteristics),
            UInt8(clamping: matrixCoefficients),
            0, 0,                                                     // codecIntializationDataSize
        ])
    }

    /// `keyFrame`'s configuration with the container's colour description
    /// laid over it; profile 0 8-bit 4:2:0 when the frame does not parse
    /// (the decoder reads the real values from the bitstream either way).
    static func make(keyFrame: Data?, video: VideoTrackSettings?, framesPerSecond: Double?) -> VP9Configuration {
        var config = keyFrame.flatMap(parse) ?? VP9Configuration()
        if let colour = video?.colour {
            func valid(_ value: Int?) -> Int? { value.flatMap { (0...255).contains($0) && $0 != 2 ? $0 : nil } }
            config.colourPrimaries = valid(colour.primaries) ?? config.colourPrimaries
            config.transferCharacteristics = valid(colour.transferCharacteristics) ?? config.transferCharacteristics
            config.matrixCoefficients = valid(colour.matrixCoefficients) ?? config.matrixCoefficients
            if colour.range == 1 || colour.range == 2 { config.isFullRange = colour.range == 2 }
        }
        if let video, video.pixelWidth > 0, video.pixelHeight > 0 {
            config.level = level(width: video.pixelWidth, height: video.pixelHeight, framesPerSecond: framesPerSecond ?? 30)
        }
        return config
    }

    /// The colour description for a format description: what the container's
    /// Colour does not state, the bitstream's matrix and range.
    var colour: VideoColour {
        VideoColour(
            matrixCoefficients: matrixCoefficients,
            range: isFullRange ? 2 : 1,
            transferCharacteristics: transferCharacteristics,
            primaries: colourPrimaries
        )
    }
}
