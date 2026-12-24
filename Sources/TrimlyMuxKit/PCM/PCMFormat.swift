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
}
