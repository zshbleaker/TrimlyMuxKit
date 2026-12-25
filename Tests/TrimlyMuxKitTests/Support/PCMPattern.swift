import Foundation
import Testing
import TrimlyMuxKit

/// Noise whose every sample follows from its frame and channel, so that a test can
/// tell what belongs anywhere in a file of any length.
struct PCMPattern: Sendable {
    let format: PCMFormat

    /// 32 bits that are the same for the same sample, and differ between channels.
    static func bits(frame: Int64, channel: Int) -> UInt32 {
        var x = UInt64(bitPattern: frame) &* 0x9E37_79B9_7F4A_7C15 &+ UInt64(channel + 1) &* 0xD1B5_4A32_D192_ED03
        x = (x ^ (x >> 30)) &* 0xBF58_476D_1CE4_E5B9
        x = (x ^ (x >> 27)) &* 0x94D0_49BB_1331_11EB
        return UInt32(truncatingIfNeeded: x >> 32)
    }

    /// The sample as a floating-point format stores it, from -1 to 1.
    private static func value(_ bits: UInt32) -> Double { Double(Int32(bitPattern: bits)) / 0x1p31 }

    /// The sample's bytes in the file, as the low bytes of an integer.
    private func stored(_ bits: UInt32) -> UInt64 {
        switch format.encoding {
        case .uint8: UInt64(bits >> 24) ^ 0x80
        case .int16: UInt64(bits >> 16)
        case .int24: UInt64(bits >> 8)
        case .int32: UInt64(bits)
        case .float32: UInt64(Float(Self.value(bits)).bitPattern)
        case .float64: Self.value(bits).bitPattern
        }
    }

    /// The bytes of `frames` in the file.
    func data(frames: Range<Int64>) -> Data {
        let width = format.encoding.bytesPerSample
        let isBigEndian = format.byteOrder == .big
        var data = Data(count: frames.count * format.bytesPerFrame)
        // The type is written out: `Data` has a second, deprecated method of this name,
        // which Swift 6.3 cannot rule out for a closure of several statements.
        data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            var position = 0
            for frame in frames {
                for channel in 0..<format.channels {
                    let sample = stored(Self.bits(frame: frame, channel: channel))
                    for i in 0..<width {
                        let byte = isBigEndian ? width - 1 - i : i
                        bytes[position + i] = UInt8(truncatingIfNeeded: sample >> UInt64(8 * byte))
                    }
                    position += width
                }
            }
        }
        return data
    }

    /// `frames` as 32-bit samples of the machine: integers for the integer
    /// encodings, floats for the others. Shorter integers are in the upper bits.
    func decoded(frames: Range<Int64>) -> [UInt32] {
        var samples: [UInt32] = []
        samples.reserveCapacity(frames.count * format.channels)
        for frame in frames {
            for channel in 0..<format.channels {
                let bits = Self.bits(frame: frame, channel: channel)
                switch format.encoding {
                case .uint8: samples.append(bits & 0xFF00_0000)
                case .int16: samples.append(bits & 0xFFFF_0000)
                case .int24: samples.append(bits & 0xFFFF_FF00)
                case .int32: samples.append(bits)
                case .float32, .float64: samples.append(Float(Self.value(bits)).bitPattern)
                }
            }
        }
        return samples
    }
}

/// A file of any length that holds a ``PCMPattern`` and takes no memory.
struct PCMPatternReader: MuxByteReader {
    let pattern: PCMPattern
    let length: Int64

    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int {
        let bytesPerFrame = Int64(pattern.format.bytesPerFrame)
        let end = min(length, offset + Int64(buffer.count))
        guard offset < end else { return 0 }
        let first = offset / bytesPerFrame
        let frames = pattern.data(frames: first..<((end - 1) / bytesPerFrame + 1))
        let skipped = Int(offset - first * bytesPerFrame)
        buffer.copyBytes(from: frames[skipped..<(skipped + Int(end - offset))])
        return Int(end - offset)
    }
}

extension PCMFormat: CustomTestStringConvertible {
    static let testRates = [8_000, 44_100, 48_000, 96_000, 192_000]

    /// Every encoding in both byte orders. `uint8` has only one.
    static func layouts(sampleRate: Int, channels: Int) -> [PCMFormat] {
        Encoding.allCases.flatMap { encoding in
            (encoding == .uint8 ? [ByteOrder.little] : ByteOrder.allCases).map {
                PCMFormat(encoding: encoding, byteOrder: $0, sampleRate: sampleRate, channels: channels)
            }
        }
    }

    public var testDescription: String {
        "\(encoding.rawValue) \(byteOrder.rawValue) \(sampleRate) Hz × \(channels)"
    }
}
