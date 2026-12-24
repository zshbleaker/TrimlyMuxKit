import Foundation

/// Decoder configuration records as containers store them: plausibility checks for
/// avcC, hvcC and av1C, the parameter sets in the first two, FLAC's STREAMINFO and
/// the ALACSpecificConfig.
enum CodecConfigurationRecord {
    static func isValidAVCC(_ data: Data) -> Bool {
        let b = [UInt8](data.prefix(6))
        guard b.count == 6, b[0] == 1 else { return false }
        let lengthSize = Int(b[4] & 0x03) + 1
        return lengthSize != 3 && b[5] & 0x1F >= 1
    }

    static func isValidHVCC(_ data: Data) -> Bool {
        let b = [UInt8](data.prefix(23))
        guard b.count == 23, b[0] == 1 else { return false }
        let lengthSize = Int(b[21] & 0x03) + 1
        return lengthSize != 3 && b[22] >= 1
    }

    /// AV1CodecConfigurationRecord (AV1 ISOBMFF binding §2.3): marker 1 and
    /// version 1 in the first byte, four fixed bytes before the config OBUs.
    static func isValidAV1C(_ data: Data) -> Bool {
        data.count >= 4 && data[data.startIndex] == 0x81
    }

    /// SPS and PPS NAL units of an avcC, and its NAL length size.
    static func parameterSets(avcC data: Data) -> (sets: [Data], lengthSize: Int)? {
        let b = [UInt8](data)
        guard isValidAVCC(data) else { return nil }
        var sets: [Data] = []
        var i = 5
        for groupMask in [0x1F, 0xFF] {
            guard i < b.count else { return nil }
            let count = Int(b[i]) & groupMask
            i += 1
            for _ in 0..<count {
                guard i + 2 <= b.count else { return nil }
                let length = Int(b[i]) << 8 | Int(b[i + 1])
                i += 2
                guard length > 0, i + length <= b.count else { return nil }
                sets.append(Data(b[i..<(i + length)]))
                i += length
            }
        }
        return (sets, Int(b[4] & 0x03) + 1)
    }

    /// Every NAL unit of an hvcC's arrays (VPS, SPS, PPS and SEI), and its NAL
    /// length size.
    static func parameterSets(hvcC data: Data) -> (sets: [Data], lengthSize: Int)? {
        let b = [UInt8](data)
        guard isValidHVCC(data) else { return nil }
        var sets: [Data] = []
        var i = 23
        for _ in 0..<Int(b[22]) {
            guard i + 3 <= b.count else { return nil }
            let count = Int(b[i + 1]) << 8 | Int(b[i + 2])
            i += 3
            for _ in 0..<count {
                guard i + 2 <= b.count else { return nil }
                let length = Int(b[i]) << 8 | Int(b[i + 1])
                i += 2
                guard length > 0, i + length <= b.count else { return nil }
                sets.append(Data(b[i..<(i + length)]))
                i += length
            }
        }
        return (sets, Int(b[21] & 0x03) + 1)
    }

    /// The 34-byte STREAMINFO from a FLAC configuration as Matroska stores it ("fLaC" +
    /// metadata blocks, first block STREAMINFO).
    static func flacStreamInfo(_ codecPrivate: Data?) -> Data? {
        guard let codecPrivate else { return nil }
        let bytes = [UInt8](codecPrivate)
        var start = 0
        if bytes.count >= 4, bytes[0..<4] == [0x66, 0x4C, 0x61, 0x43] { start = 4 }
        guard bytes.count >= start + 4 + 34, bytes[start] & 0x7F == 0 else {
            // ffmpeg's own extradata is the bare STREAMINFO.
            return bytes.count == 34 ? codecPrivate : nil
        }
        return Data(bytes[(start + 4)..<(start + 38)])
    }

    /// ALACSpecificConfig; some muxers keep the 12-byte `alac` atom header.
    static func alacConfig(_ codecPrivate: Data?) -> Data? {
        guard let codecPrivate else { return nil }
        let bytes = [UInt8](codecPrivate)
        if bytes.count >= 36, bytes[4..<8] == [0x61, 0x6C, 0x61, 0x63] {
            return Data(bytes[12...])
        }
        return bytes.count >= 24 ? codecPrivate : nil
    }
}
