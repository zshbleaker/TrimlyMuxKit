import CoreMedia

/// How the samples of a raw PCM file are stored.
///
/// A raw PCM file, often named `.pcm` or `.raw`, is nothing but samples: it does not
/// say what they are, so whoever opens one has to. The channels are interleaved, as
/// they are in a WAV file.
///
/// ```swift
/// let format = PCMFormat(encoding: .int16, sampleRate: 48_000, channels: 2)
/// let seconds = try format.duration(byteCount: fileSize).seconds
/// ```
///
/// Any value can be made, for example from what a user typed. ``validate()`` tells
/// whether it can be used, and everything that takes a format checks it.
public struct PCMFormat: Hashable, Sendable, Codable {
    /// What one sample of one channel is.
    ///
    /// The raw values are stable, so they can be stored.
    public enum Encoding: String, Hashable, Sendable, Codable, CaseIterable {
        /// 8-bit integer without a sign, with silence at 128, as in a WAV file.
        case uint8
        case int16
        /// 24-bit integer in 3 bytes.
        case int24
        case int32
        case float32
        case float64

        public var bytesPerSample: Int {
            switch self {
            case .uint8: 1
            case .int16: 2
            case .int24: 3
            case .int32, .float32: 4
            case .float64: 8
            }
        }

        public var isFloat: Bool { self == .float32 || self == .float64 }
    }

    /// The order of the bytes in a sample. It means nothing for
    /// ``Encoding/uint8``.
    ///
    /// The raw values are stable, so they can be stored.
    public enum ByteOrder: String, Hashable, Sendable, Codable, CaseIterable {
        /// Least significant byte first, as nearly everything writes it today.
        case little
        /// Most significant byte first.
        case big
    }

    /// The numbers of channels that can be used.
    public static let supportedChannels = 1...64
    /// The sample rates that can be used, in Hz.
    ///
    /// With 64 channels of ``Encoding/float64`` the highest one stays below the 4 GB
    /// per second that the header of a WAV file can state.
    public static let supportedSampleRates = 1...3_000_000

    public var encoding: Encoding
    public var byteOrder: ByteOrder
    /// Frames per second.
    public var sampleRate: Int
    public var channels: Int

    public init(encoding: Encoding, byteOrder: ByteOrder = .little, sampleRate: Int, channels: Int) {
        self.encoding = encoding
        self.byteOrder = byteOrder
        self.sampleRate = sampleRate
        self.channels = channels
    }

    /// The length of a frame, which is one sample of every channel, or 0 if the
    /// number of channels is not supported.
    public var bytesPerFrame: Int {
        // The check also keeps the product from overflowing.
        Self.supportedChannels.contains(channels) ? encoding.bytesPerSample * channels : 0
    }

    /// Checks the number of channels and the sample rate.
    ///
    /// - Throws: ``MuxError/invalidPCMFormat(_:)``
    public func validate() throws {
        guard Self.supportedChannels.contains(channels) else {
            throw MuxError.invalidPCMFormat("\(channels) channels")
        }
        guard Self.supportedSampleRates.contains(sampleRate) else {
            throw MuxError.invalidPCMFormat("sample rate of \(sampleRate) Hz")
        }
    }

    /// The number of whole frames in a file of `byteCount` bytes. A partial frame at
    /// the end does not count.
    ///
    /// - Throws: ``MuxError/invalidPCMFormat(_:)``
    public func frameCount(byteCount: Int64) throws -> Int64 {
        try validate()
        return max(byteCount, 0) / Int64(bytesPerFrame)
    }

    /// How long a file of `byteCount` bytes plays, exactly.
    ///
    /// - Throws: ``MuxError/invalidPCMFormat(_:)``
    public func duration(byteCount: Int64) throws -> CMTime {
        CMTime(value: try frameCount(byteCount: byteCount), timescale: CMTimeScale(sampleRate))
    }

    /// Whether a passthrough export with AVFoundation writes every sample with all its
    /// bits, into a file that stores samples in `byteOrder`. A WAV file stores them
    /// ``ByteOrder/little``.
    ///
    /// It is `false` for ``Encoding/int32`` and ``Encoding/float64`` when the byte order
    /// has to be reversed: AVFoundation turns them through `Float` then, which keeps 24
    /// significant bits. ``PCMConverter`` writes a WAV file that keeps them all.
    ///
    /// Measured writing WAV (macOS 27). For ``ByteOrder/big`` the answer follows the same
    /// rule, which has not been measured.
    public func passthroughKeepsEverySample(writing byteOrder: ByteOrder) -> Bool {
        byteOrder == self.byteOrder || (encoding != .int32 && encoding != .float64)
    }

    /// The frames whose middle lies inside `timeRange`, so of those that an end of the
    /// range cuts, the ones with more than half in it. A frame that an end halves is
    /// left out.
    ///
    /// These are the frames that a passthrough export to WAV takes of a range, for
    /// little-endian samples of 16 bits and more, which it copies. Of big-endian and
    /// ``Encoding/uint8`` ones, which it converts, it also takes frames that the range
    /// only touches (measured on macOS 27). So give it a range of exactly these frames,
    /// with ``sampleRate`` as the timescale, which leaves it no choice.
    ///
    /// The result is not limited by the length of any file, only to frames from 0 on:
    /// clamp it to `0..<frameCount`. A range with an end of `.positiveInfinity` goes up
    /// to `Int64.max`. It is empty for a range with a time that is no number otherwise,
    /// and for a sample rate that is not supported.
    public func frames(in timeRange: CMTimeRange) -> Range<Int64> {
        let (from, to) = (timeRange.start, timeRange.end)
        guard Self.supportedSampleRates.contains(sampleRate), from.isNumeric, from.timescale > 0 else { return 0..<0 }

        // Twice the position in frames, as the fraction `position / scale`. 128 bits hold
        // it for any time.
        func doubled(_ time: CMTime) -> (position: Int128, scale: Int128) {
            (2 * Int128(time.value) * Int128(sampleRate), Int128(time.timescale))
        }
        func floorDivide(_ value: Int128, by divisor: Int128) -> Int128 {
            let (quotient, remainder) = value.quotientAndRemainder(dividingBy: divisor)
            return remainder < 0 ? quotient - 1 : quotient
        }
        let start = doubled(from)
        // Rounded to the nearest frame; one that is halved is left out.
        let first = Int64(clamping: max(0, floorDivide(start.position + start.scale, by: 2 * start.scale)))
        if to == .positiveInfinity { return first..<Int64.max }
        guard to.isNumeric, to.timescale > 0 else { return 0..<0 }
        let end = doubled(to)
        let last = Int64(clamping: -floorDivide(end.scale - end.position, by: 2 * end.scale))
        return first..<max(first, last)
    }
}
