import CoreMedia

extension MuxMovie {
    /// Makes the movie that AVFoundation can play in place of a raw PCM file.
    ///
    /// ``MuxAsset`` does this for you. Nothing is read for it, since the length of the file and the format say
    /// everything. The samples are played as they are in the file, in either byte
    /// order. Unlike a WAV file, the movie may be larger than 4 GB.
    ///
    /// ```swift
    /// let format = PCMFormat(encoding: .int24, byteOrder: .big, sampleRate: 96_000, channels: 2)
    /// let movie = try MuxMovie(pcm: format, byteCount: reader.length)
    /// ```
    ///
    /// A passthrough export of the movie writes WAV, AIFF, QuickTime and other files.
    /// AVFoundation reverses the byte order where the file type needs the other one. For
    /// ``PCMFormat/Encoding/int32`` and ``PCMFormat/Encoding/float64`` it keeps only 24
    /// significant bits then, for example from big-endian samples to WAV (macOS 27).
    /// ``PCMConverter`` keeps all of them.
    ///
    /// - Parameters:
    ///   - format: What the samples in the file are.
    ///   - byteCount: The length of the file in bytes. A partial frame at its end is
    ///     not played.
    /// - Throws: ``MuxError/invalidPCMFormat(_:)``, ``MuxError/emptyPCM`` if there is
    ///   no whole frame, and ``MuxError/unrepresentable(_:)`` for more than
    ///   2 147 483 647 frames, which are 12 hours at 48 kHz and 3 hours at 192 kHz.
    public init(pcm format: PCMFormat, byteCount: Int64) throws {
        let frameCount = try format.frameCount(byteCount: byteCount)
        guard frameCount > 0 else { throw MuxError.emptyPCM }
        guard frameCount <= Self.pcmFrameLimit else {
            throw MuxError.unrepresentable("\(frameCount) PCM frames")
        }

        let bytesPerFrame = Int64(format.bytesPerFrame)
        let framesPerChunk = max(1, Int64(Self.pcmChunkByteCount) / bytesPerFrame)
        var index = TrackSampleIndex(trackNumber: 1, timescale: Int32(format.sampleRate))
        for start in stride(from: 0, to: frameCount, by: Int(framesPerChunk)) {
            let frames = min(framesPerChunk, frameCount - start)
            index.offsets.append(start * bytesPerFrame)
            index.sizes.append(UInt32(frames * bytesPerFrame))
            index.pts.append(start)
            index.dts.append(start)
            index.frameCounts.append(UInt32(frames))
        }

        let codec = MuxCodec.pcm(MuxCodec.PCMLayout(
            bitsPerChannel: format.encoding.bytesPerSample * 8,
            isFloat: format.encoding.isFloat,
            isBigEndian: format.byteOrder == .big
        ))
        let parameters = TrackCodecParameters(
            codec: codec,
            audio: AudioTrackSettings(samplingFrequency: Double(format.sampleRate), channels: format.channels)
        )
        let source = MovieTrackSource(
            number: 1,
            codec: codec,
            timescale: index.timescale,
            bytesPerFrame: format.bytesPerFrame,
            recordsAreChunks: true,
            formatDescription: try FormatDescriptionBuilder.make(parameters),
            naturalSize: .zero,
            isPreferred: true
        )
        self = try QuickTimeMovieBuilder.build(tracks: [(source, index)], sourceLength: byteCount, durationNs: nil)
    }

    /// A chunk is a run of samples with one entry in the header. How long it is
    /// makes no difference to what AVFoundation reads: it asks for everything from
    /// the first byte it needs, and cuts long chunks up and joins short ones into
    /// buffers of at most three seconds, whether a chunk has 4 KB or 1 GB (macOS 27).
    ///
    /// So the header decides. At 1 MB it takes 8 bytes for each MB of the file, or
    /// 0.8 MB for 100 GB, and is made in a moment. A single chunk would be smaller
    /// still, but a reader that takes a chunk at a time would have to hold all of it.
    static let pcmChunkByteCount = 1 << 20

    /// QuickTime counts the samples of a track in 32 bits, and each frame of PCM is
    /// one. AVFoundation takes the count as signed: with one more it finds no track
    /// in the movie, and reports no error (macOS 27).
    static let pcmFrameLimit = Int64(Int32.max)
}
