import AudioToolbox
import Foundation

/// AAC's decoder configuration, the AudioSpecificConfig (ISO 14496-3 §1.6.2.1):
/// what Matroska stores as CodecPrivate and what an MP4 carries in its `esds`.
///
/// CoreAudio rejects a raw one as a magic cookie (`!dat`) and wants the
/// ES_Descriptor of an MP4 `esds` box, without the box's version and flags, so
/// ``esdsCookie`` wraps it.
struct AudioSpecificConfig: Equatable, Sendable {
    var audioObjectType: Int
    var sampleRate: Int
    var channelConfiguration: Int
    /// The output rate when SBR is signalled (HE-AAC), else `nil`.
    var extensionSampleRate: Int?
    var hasPS: Bool
    /// The bytes handed to the decoder.
    var bytes: Data

    static let sampleRates = [
        96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350,
    ]

    var formatID: AudioFormatID {
        if hasPS { return kAudioFormatMPEG4AAC_HE_V2 }
        if extensionSampleRate != nil { return kAudioFormatMPEG4AAC_HE }
        switch audioObjectType {
        case 23: return kAudioFormatMPEG4AAC_LD
        case 39: return kAudioFormatMPEG4AAC_ELD
        default: return kAudioFormatMPEG4AAC
        }
    }

    /// The rate the decoder outputs.
    var outputSampleRate: Int { extensionSampleRate ?? sampleRate }

    var framesPerPacket: Int {
        if extensionSampleRate != nil { return 2048 }
        switch audioObjectType {
        case 23: return 512
        case 39: return 480
        default: return 1024
        }
    }

    static func parse(_ data: Data) -> AudioSpecificConfig? {
        var bits = BitReader(data)
        func objectType() -> Int? {
            guard let type = bits.read(5) else { return nil }
            if type == 31 { return bits.read(6).map { 32 + $0 } }
            return type
        }
        func rate() -> Int? {
            guard let index = bits.read(4) else { return nil }
            if index == 15 { return bits.read(24) }
            return index < sampleRates.count ? sampleRates[index] : nil
        }
        guard var aot = objectType(), let sampleRate = rate(), let channels = bits.read(4) else { return nil }
        var extensionRate: Int?
        var hasPS = false
        if aot == 5 || aot == 29 {
            hasPS = aot == 29
            extensionRate = rate()
            guard let core = objectType() else { return nil }
            aot = core
        }
        guard aot > 0 else { return nil }
        return AudioSpecificConfig(
            audioObjectType: aot,
            sampleRate: sampleRate,
            channelConfiguration: channels,
            extensionSampleRate: extensionRate,
            hasPS: hasPS,
            bytes: data
        )
    }

    /// ES_Descriptor (tag 3) › DecoderConfigDescriptor (tag 4) ›
    /// DecoderSpecificInfo (tag 5) = ASC, then SLConfigDescriptor (tag 6).
    /// Lengths use the 4-byte expanded form, as CoreAudio's own encoder does.
    var esdsCookie: Data {
        func descriptor(_ tag: UInt8, _ body: [UInt8]) -> [UInt8] {
            let n = body.count
            return [tag, 0x80 | UInt8((n >> 21) & 0x7F), 0x80 | UInt8((n >> 14) & 0x7F),
                    0x80 | UInt8((n >> 7) & 0x7F), UInt8(n & 0x7F)] + body
        }
        let specific = descriptor(0x05, [UInt8](bytes))
        let decoderConfig = descriptor(0x04, [0x40, 0x15, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0] + specific)
        let sl = descriptor(0x06, [0x02])
        return Data(descriptor(0x03, [0x00, 0x00, 0x00] + decoderConfig + sl))
    }
}
