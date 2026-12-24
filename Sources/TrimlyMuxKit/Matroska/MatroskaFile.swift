import CoreMedia
import Foundation

/// A Matroska file: MKV, MKA or WebM.
///
/// Opening one reads its header only. That is enough to show what is in the file.
/// To play it, make the index and from that the movie:
///
/// ```swift
/// let file = try MatroskaFile(reader: reader)
/// for track in file.tracks {
///     print(track.number, track.kind, track.codecID, track.isPlayable)
/// }
/// let index = try file.makeIndex()
/// let movie = try file.makeMovie(index: index)
/// ```
///
/// All of it blocks as long as the ``MuxByteReader`` does. Call it from a thread or
/// a dispatch queue of your own.
public struct MatroskaFile: Sendable {
    /// `matroska` or `webm`.
    public let docType: String
    /// The title the file carries.
    public let title: String?
    /// When the file was made, if it says so.
    public let date: Date?
    /// The duration the file states. A file that was streamed or cut off may state
    /// none; ``MuxMovie/duration`` is known in any case.
    public let duration: CMTime?
    /// Every track the file declares, in its order, also those that a movie leaves
    /// out.
    public let tracks: [Track]

    let reader: any MuxByteReader
    let container: MKVContainer

    /// Reads the header of a file.
    ///
    /// - Parameters:
    ///   - reader: Reads the file. The value keeps it.
    ///   - scanWindowSize: How many bytes to read at once. The parser asks for a few
    ///     bytes at a time, which would be slow one by one. A larger window suits a
    ///     source with a long round trip.
    /// - Throws: ``MuxError/unrecognizedFormat`` if the file is no Matroska file, and
    ///   ``MuxError/malformed(_:)`` or ``MuxError/truncated(offset:)`` if its header
    ///   is damaged. A file without a playable track opens; making its index throws.
    public init(reader: any MuxByteReader, scanWindowSize: Int = 256 << 10) throws {
        self.reader = CachingReader(reader, windowSize: max(scanWindowSize, 1))
        container = try MKVSegmentParser.parse(self.reader)
        docType = container.docType
        title = container.title
        date = container.dateUTC
        duration = container.durationNs.map { CMTime(value: $0, timescale: 1_000_000_000) }
        tracks = container.tracks.map(Track.init)
    }

    /// Reads through the file and notes where every frame is.
    ///
    /// This takes as long as reading the whole file with small gaps, which for a
    /// long film on a slow disk or a server is a while. Keep the result, see
    /// ``MuxSampleIndex``. Where the file is damaged or cut off, the index ends.
    ///
    /// - Parameters:
    ///   - progress: Gets how much of the file is done, from 0 to 1, at most once
    ///     for each percent.
    ///   - isCancelled: Asked again and again. Return `true` to stop, for example
    ///     with `{ Task.isCancelled }`.
    /// - Throws: ``MuxError/noPlayableTracks``, for most files before the scan, and
    ///   ``MuxError/cancelled``.
    public func makeIndex(
        progress: ((Double) -> Void)? = nil,
        isCancelled: () -> Bool = { false }
    ) throws -> MuxSampleIndex {
        try demuxer().buildIndex(progress: progress, isCancelled: isCancelled)
    }

    /// Makes the movie that AVFoundation can play in place of the file.
    ///
    /// - Parameter index: What ``makeIndex(progress:isCancelled:)`` returned for this
    ///   file.
    /// - Throws: ``MuxError/malformed(_:)`` if the index was made from another file,
    ///   as far as that can be told, and ``MuxError/unrepresentable(_:)`` if the file
    ///   does not fit into a QuickTime movie.
    public func makeMovie(index: MuxSampleIndex) throws -> MuxMovie {
        let demuxer = try demuxer()
        guard demuxer.matches(index) else { throw MuxError.malformed("the index is of another file") }
        return try MKVMovieBuilder.build(demuxer: demuxer, index: index)
    }

    /// Identifies the file together with its length and modification date, without
    /// reading media.
    func headerFingerprint() throws -> UInt64 {
        try demuxer().headerFingerprint()
    }

    private func demuxer() throws -> MKVDemuxer {
        try MKVDemuxer(reader: reader, container: container)
    }
}
