import Foundation

/// What the WAV file of a raw PCM file consists of: a header, then the samples in
/// little-endian byte order.
///
/// The header has 44 bytes, and sizes of 32 bits in it. For more samples than those can
/// count it is that of RF64 (EBU Tech 3306), with 80 bytes: the same chunks, and before
/// them a `ds64` chunk that has the sizes in 64 bits.
struct WAVLayout {
    /// The bytes of the source that are taken, which end with its last whole frame.
    let sourceByteCount: Int64
    /// How much to convert at a time: about 2 MB, in whole frames.
    let chunkByteCount: Int
    let header: Data
    /// The length of the samples whose bytes are to be reversed, if they are.
    private let swappedWidth: Int?

    /// The most samples, in bytes, of a file with sizes of 32 bits. The larger size is
    /// that of the file without its first 8 bytes; the limit is a few bytes below what
    /// would fit.
    static let maximumPlainByteCount = Int64(UInt32.max) - 44
    /// Stands in RF64 where a size of 32 bits would be, and refers to the `ds64` chunk.
    private static let sizeIsIn64Bits = UInt32.max

    init(format: PCMFormat, byteCount: Int64) throws {
        let frameCount = try format.frameCount(byteCount: byteCount)
        guard frameCount > 0 else { throw MuxError.emptyPCM }
        let bytesPerFrame = format.bytesPerFrame
        sourceByteCount = frameCount * Int64(bytesPerFrame)
        self.chunkByteCount = (2 << 20) / bytesPerFrame * bytesPerFrame
        let bytesPerSample = format.encoding.bytesPerSample
        swappedWidth = format.byteOrder == .big && bytesPerSample > 1 ? bytesPerSample : nil

        // None of the conversions can trap: the format is valid, and the length is
        // positive and in the plain header below its limit.
        let isRF64 = sourceByteCount > Self.maximumPlainByteCount
        var writer = LittleEndianWriter()
        if isRF64 {
            writer.fourCC("RF64")
            writer.uint32(Self.sizeIsIn64Bits)
            writer.fourCC("WAVE")
            writer.fourCC("ds64")
            writer.uint32(28)
            writer.uint64(80 - 8 + UInt64(sourceByteCount))
            writer.uint64(UInt64(sourceByteCount))
            writer.uint64(UInt64(frameCount))
            // The number of other chunks with a size of 64 bits.
            writer.uint32(0)
        } else {
            writer.fourCC("RIFF")
            writer.uint32(44 - 8 + UInt32(sourceByteCount))
            writer.fourCC("WAVE")
        }
        writer.fourCC("fmt ")
        writer.uint32(16)
        writer.uint16(format.encoding.isFloat ? 3 : 1)
        writer.uint16(UInt16(format.channels))
        writer.uint32(UInt32(format.sampleRate))
        writer.uint32(UInt32(format.sampleRate * bytesPerFrame))
        writer.uint16(UInt16(bytesPerFrame))
        writer.uint16(UInt16(bytesPerSample * 8))
        writer.fourCC("data")
        writer.uint32(isRF64 ? Self.sizeIsIn64Bits : UInt32(sourceByteCount))
        header = writer.data
    }

    /// The part of the source to convert after what ends at `offset`, or `nil` at the
    /// end.
    func chunk(at offset: Int64) -> Range<Int64>? {
        guard offset < sourceByteCount else { return nil }
        return offset..<(offset + min(Int64(chunkByteCount), sourceByteCount - offset))
    }

    /// Turns whole samples of the source into those of the WAV file.
    func convert(_ samples: inout Data) {
        guard let width = swappedWidth else { return }
        samples.withUnsafeMutableBytes { bytes in
            for sample in stride(from: 0, through: bytes.count - width, by: width) {
                for i in 0..<(width / 2) { bytes.swapAt(sample + i, sample + width - 1 - i) }
            }
        }
    }
}
