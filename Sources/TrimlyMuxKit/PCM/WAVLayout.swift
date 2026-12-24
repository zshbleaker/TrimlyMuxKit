import Foundation

/// What the WAV file of a raw PCM file consists of: a header of 44 bytes, then the
/// samples in little-endian byte order.
struct WAVLayout {
    /// The bytes of the source that are taken, which end with its last whole frame.
    let sourceByteCount: Int64
    /// How much to convert at a time: about 2 MB, in whole frames.
    let chunkByteCount: Int
    let header: Data
    /// The length of the samples whose bytes are to be reversed, if they are.
    private let swappedWidth: Int?

    static let headerByteCount = 44
    /// The sizes in the header have 32 bits. The larger one is of the file without
    /// its first 8 bytes; the limit is a few bytes below what would fit.
    static let maximumSampleByteCount = Int64(UInt32.max) - Int64(headerByteCount)

    init(format: PCMFormat, byteCount: Int64) throws {
        let frameCount = try format.frameCount(byteCount: byteCount)
        guard frameCount > 0 else { throw MuxError.emptyPCM }
        let bytesPerFrame = format.bytesPerFrame
        sourceByteCount = frameCount * Int64(bytesPerFrame)
        guard sourceByteCount <= Self.maximumSampleByteCount else { throw MuxError.tooLargeForWAV }
        self.chunkByteCount = (2 << 20) / bytesPerFrame * bytesPerFrame
        let bytesPerSample = format.encoding.bytesPerSample
        swappedWidth = format.byteOrder == .big && bytesPerSample > 1 ? bytesPerSample : nil

        // None of the conversions can trap: the format is valid, and the length was
        // checked.
        var writer = LittleEndianWriter()
        writer.fourCC("RIFF")
        writer.uint32(UInt32(Self.headerByteCount - 8) + UInt32(sourceByteCount))
        writer.fourCC("WAVE")
        writer.fourCC("fmt ")
        writer.uint32(16)
        writer.uint16(format.encoding.isFloat ? 3 : 1)
        writer.uint16(UInt16(format.channels))
        writer.uint32(UInt32(format.sampleRate))
        writer.uint32(UInt32(format.sampleRate * bytesPerFrame))
        writer.uint16(UInt16(bytesPerFrame))
        writer.uint16(UInt16(bytesPerSample * 8))
        writer.fourCC("data")
        writer.uint32(UInt32(sourceByteCount))
        header = writer.data
    }

    /// The part of the source to convert after what ends at `offset`, or `nil` at the
    /// end.
    func chunk(at offset: Int64) -> Range<Int64>? {
        guard offset < sourceByteCount else { return nil }
        return offset..<min(offset + Int64(chunkByteCount), sourceByteCount)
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
