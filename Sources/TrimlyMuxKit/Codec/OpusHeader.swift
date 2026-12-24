import Foundation

/// Opus as containers store it (RFC 7845): the `OpusHead` identification header.
///
/// It is Matroska's CodecPrivate, and exactly the magic cookie CoreAudio reads from
/// an Ogg Opus file. ``packetFrames(_:)`` gets the length of a packet from its TOC
/// byte (RFC 6716 §3.1), which a block time in milliseconds cannot state for frames
/// of 2.5 ms.
struct OpusHeader: Equatable, Sendable {
    var channels: Int
    /// Samples at 48 kHz the decoder discards at the start (Matroska stores
    /// the same as CodecDelay).
    var preSkip: Int
    /// The rate the encoder was fed; informational. Opus always decodes at 48 kHz.
    var inputSampleRate: Int

    /// Opus always presents at 48 kHz, whatever the encoder was fed.
    static let sampleRate = 48000

    init?(_ data: Data) {
        let b = [UInt8](data.prefix(19))
        guard b.count == 19, b.starts(with: Array("OpusHead".utf8)), b[8] >> 4 == 0, b[9] > 0 else { return nil }
        channels = Int(b[9])
        preSkip = Int(b[10]) | Int(b[11]) << 8
        inputSampleRate = Int(b[12]) | Int(b[13]) << 8 | Int(b[14]) << 16 | Int(b[15]) << 24
    }

    /// Samples at 48 kHz in the packet starting with `head` (its TOC byte and,
    /// for code 3, the frame count byte); `nil` when it is too short or
    /// states more than the 120 ms a packet may hold.
    static func packetFrames(_ head: Data) -> Int? {
        guard let toc = head.first else { return nil }
        let config = Int(toc >> 3)
        let frameSize: Int = switch config {
        case 0..<12: [480, 960, 1920, 2880][config % 4]   // SILK 10 / 20 / 40 / 60 ms
        case 12..<16: [480, 960][config % 2]              // Hybrid 10 / 20 ms
        default: [120, 240, 480, 960][config % 4]         // CELT 2.5 / 5 / 10 / 20 ms
        }
        let count: Int
        switch toc & 3 {
        case 0: count = 1
        case 1, 2: count = 2
        default:
            guard head.count >= 2 else { return nil }
            count = Int(head[head.startIndex + 1] & 0x3F)
        }
        let frames = frameSize * count
        return frames > 0 && frames <= 5760 ? frames : nil
    }
}
