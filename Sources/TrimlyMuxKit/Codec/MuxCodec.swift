import AudioToolbox
import CoreMedia
import Foundation

/// The codecs a track can carry into a ``MuxMovie``, which are the ones the system
/// decodes from a QuickTime sample table, and what the timing model has to know
/// about each (frame duration, reordering).
///
/// Each container maps its own codec ids onto these. A track whose codec is not
/// here is skipped. VP8 is not: the system has no VP8 decoder, not even after
/// asking for the supplemental ones (macOS 27).
enum MuxCodec: Equatable, Sendable {
    case h264
    case hevc
    case prores(fourCC: FourCharCode)
    /// Decoded by a supplemental decoder of the system, which a process has to ask
    /// for with `VTRegisterSupplementalVideoDecoderIfAvailable`.
    case vp9
    /// Decoded by hardware only (M3 / A17 Pro and later). Elsewhere the asset of
    /// the movie is not playable.
    case av1
    case aac(AudioSpecificConfig)
    case ac3
    case eac3
    case flac(blockSize: Int?)
    case alac(frameLength: Int?)
    case mp3
    case mp2
    case pcm(PCMLayout)
    case opus
    case vorbis

    /// CoreAudio's Vorbis decoder ('vorb', listed by
    /// `kAudioFormatProperty_DecodeFormatIDs` on macOS 27): the SDK names no
    /// constant for it.
    static let vorbisFormatID: AudioFormatID = 0x766F_7262

    struct PCMLayout: Equatable, Sendable {
        var bitsPerChannel: Int
        var isFloat: Bool
        var isBigEndian: Bool
    }

    var mediaType: CMMediaType {
        switch self {
        case .h264, .hevc, .prores, .vp9, .av1: kCMMediaType_Video
        default: kCMMediaType_Audio
        }
    }

    var isVideo: Bool { mediaType == kCMMediaType_Video }

    /// Long-GOP codecs whose decode order differs from presentation order.
    var mayReorderFrames: Bool {
        switch self {
        case .h264, .hevc: true
        default: false
        }
    }

    /// Audio frames per packet when every packet has the same length.
    func framesPerPacket(sampleRate: Double) -> Int? {
        switch self {
        case .aac(let config): config.framesPerPacket
        case .ac3, .eac3: 1536
        case .mp3: sampleRate >= 32000 ? 1152 : 576
        case .mp2: 1152
        case .flac(let blockSize): blockSize
        case .alac(let frameLength): frameLength
        case .pcm: 1
        // Opus and Vorbis packets vary in length; `packetFrames` reads it.
        case .opus, .vorbis: nil
        case .h264, .hevc, .prores, .vp9, .av1: nil
        }
    }

    /// Bytes of each stored packet `packetFrames` needs, or `nil` when the
    /// codec's packet length is fixed or read from the container.
    var packetProbeLength: Int? {
        switch self {
        case .opus: 2
        default: nil
        }
    }

    /// Frames (at the track's timescale) the packet starting with `head`
    /// decodes to; `nil` when it does not say.
    func packetFrames(_ head: Data) -> Int? {
        switch self {
        case .opus: OpusHeader.packetFrames(head)
        default: nil
        }
    }

    /// Bytes of the track's first stored frame the format description is
    /// built from, or `nil` when CodecPrivate is enough: AC-3 / E-AC-3 build
    /// their configuration box from a syncframe, VP9 its vpcC from the key
    /// frame's uncompressed header.
    var firstFrameProbeLength: Int? {
        switch self {
        case .ac3, .eac3: 64
        case .vp9: VP9Configuration.headerProbeLength
        default: nil
        }
    }

    /// The ProRes flavour from a 4-byte fourCC configuration (Matroska's
    /// CodecPrivate); 422 when absent or unknown.
    static func proResFourCC(_ codecPrivate: Data?) -> FourCharCode {
        let known: Set<FourCharCode> = [
            kCMVideoCodecType_AppleProRes422Proxy, kCMVideoCodecType_AppleProRes422LT,
            kCMVideoCodecType_AppleProRes422, kCMVideoCodecType_AppleProRes422HQ,
            kCMVideoCodecType_AppleProRes4444, kCMVideoCodecType_AppleProRes4444XQ,
        ]
        if let codecPrivate, codecPrivate.count >= 4 {
            let code = FourCharCode(EBML.uint(codecPrivate.prefix(4)))
            if known.contains(code) { return code }
        }
        return kCMVideoCodecType_AppleProRes422
    }
}
