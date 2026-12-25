import CoreMedia
import Foundation

/// Matroska's CodecIDs, each with its configuration taken from CodecPrivate.
///
/// An id that is not listed leaves its track out; it is never fatal for the file.
/// WebM is the same container limited to VP8 / VP9 / AV1 and Vorbis / Opus, all of
/// which map except VP8.
extension MuxCodec {
    static func matroska(_ track: MKVTrack) -> MuxCodec? {
        let id = track.codecID
        switch track.type {
        case .video:
            switch id {
            case "V_MPEG4/ISO/AVC":
                guard let avcC = track.codecPrivate, CodecConfigurationRecord.isValidAVCC(avcC) else { return nil }
                return .h264
            case "V_MPEGH/ISO/HEVC":
                guard let hvcC = track.codecPrivate, CodecConfigurationRecord.isValidHVCC(hvcC) else { return nil }
                return .hevc
            case "V_PRORES":
                return .prores(fourCC: proResFourCC(track.codecPrivate))
            case "V_VP9":
                // CodecPrivate, when present, is optional feature metadata; the
                // vpcC comes from the first key frame.
                return .vp9
            case "V_AV1":
                guard let av1C = track.codecPrivate, CodecConfigurationRecord.isValidAV1C(av1C) else { return nil }
                return .av1
            default:
                return nil
            }
        case .audio:
            switch id {
            case _ where id.hasPrefix("A_AAC"):
                guard let config = AudioSpecificConfig.matroska(track) else { return nil }
                return .aac(config)
            case "A_AC3", "A_AC3/BSID9", "A_AC3/BSID10":
                return .ac3
            case "A_EAC3":
                return .eac3
            case "A_FLAC":
                guard let streamInfo = CodecConfigurationRecord.flacStreamInfo(track.codecPrivate) else { return nil }
                let minBlock = Int(streamInfo[0]) << 8 | Int(streamInfo[1])
                let maxBlock = Int(streamInfo[2]) << 8 | Int(streamInfo[3])
                return .flac(blockSize: minBlock == maxBlock && minBlock > 0 ? minBlock : nil)
            case "A_ALAC":
                guard let cookie = CodecConfigurationRecord.alacConfig(track.codecPrivate) else { return nil }
                let frameLength = Int(EBML.uint(cookie.prefix(4)))
                return .alac(frameLength: frameLength > 0 ? frameLength : nil)
            case "A_OPUS":
                guard let head = track.codecPrivate, OpusHeader(head) != nil else { return nil }
                return .opus
            case "A_VORBIS":
                guard let headers = track.codecPrivate, VorbisHeaders(codecPrivate: headers) != nil else { return nil }
                return .vorbis
            case "A_MPEG/L3":
                return .mp3
            case "A_MPEG/L2":
                return .mp2
            case "A_PCM/INT/LIT", "A_PCM/INT/BIG", "A_PCM/FLOAT/IEEE":
                let bits = track.audio?.bitDepth ?? (id == "A_PCM/FLOAT/IEEE" ? 32 : 16)
                guard bits > 0, bits % 8 == 0, bits <= 64 else { return nil }
                return .pcm(PCMLayout(
                    bitsPerChannel: bits,
                    isFloat: id == "A_PCM/FLOAT/IEEE",
                    isBigEndian: id == "A_PCM/INT/BIG"
                ))
            default:
                return nil
            }
        default:
            return nil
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

extension AudioSpecificConfig {
    /// AAC in Matroska: CodecPrivate is the raw AudioSpecificConfig, or empty
    /// for the legacy `A_AAC/MPEG4/*` ids.
    static func matroska(_ track: MKVTrack) -> AudioSpecificConfig? {
        if let data = track.codecPrivate, !data.isEmpty {
            return parse(data)
        }
        // Legacy ids carry no CodecPrivate: synthesize an AAC-LC config from
        // the track's rate and channels.
        // `Int(exactly:)`: a NaN, infinite or fractional rate is no table rate.
        guard let audio = track.audio,
              let rate = Int(exactly: audio.samplingFrequency),
              let index = sampleRates.firstIndex(of: rate),
              (1...7).contains(audio.channels)
        else { return nil }
        let objectType = track.codecID.contains("MAIN") ? 1 : 2
        let value = UInt16(objectType << 11 | index << 7 | audio.channels << 3)
        guard var config = parse(Data([UInt8(value >> 8), UInt8(value & 0xFF)])) else { return nil }
        let outputRate = audio.outputSamplingFrequency.flatMap { Int(exactly: $0) }
        let isSBR = track.codecID.hasSuffix("/SBR") || (outputRate.map { $0 != rate } ?? false)
        if isSBR {
            config.extensionSampleRate = outputRate ?? rate * 2
        }
        return config
    }
}
