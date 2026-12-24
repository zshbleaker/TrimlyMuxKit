import Foundation

/// Where every frame of a file is, and when it plays: what a scan of the file
/// produces, and what its ``MuxMovie`` is made from.
///
/// The scan reads through the whole file, while the movie is made from an index in
/// milliseconds. So an index is worth keeping, and ``encoded()`` is the form to
/// keep it in:
///
/// ```swift
/// let index = try file.makeIndex()
/// try index.encoded().write(to: cacheURL)
///
/// // Later, with the same file:
/// if let index = MuxSampleIndex(encoded: try Data(contentsOf: cacheURL)) {
///     let movie = try file.makeMovie(index: index)
/// }
/// ```
///
/// An index belongs to the file it was made from. The library cannot tell whether
/// that file was changed since in a way that keeps its length, so keep something
/// with the index that identifies the file, such as its modification date.
public struct MuxSampleIndex: Equatable, Sendable {
    /// Bumped whenever what the scan produces changes, so that a stored index of
    /// an older version is built again and not trusted.
    static let formatVersion: UInt16 = 3

    /// The length of the file the index was built from.
    var sourceLength: Int64
    var tracks: [TrackSampleIndex]

    init(sourceLength: Int64, tracks: [TrackSampleIndex]) {
        self.sourceLength = sourceLength
        self.tracks = tracks
    }

    func track(_ number: UInt64) -> TrackSampleIndex? {
        tracks.first { $0.trackNumber == number }
    }
}

// MARK: - Binary form

extension MuxSampleIndex {
    private static let magic: [UInt8] = Array("TMKI".utf8)

    /// The index as bytes to store: a few bytes per sample. The layout is not
    /// documented and may change with a new version of the library.
    public func encoded() throws -> Data {
        // Magic and version, then the columns, delta-encoded and compressed with
        // LZFSE.
        var body = LittleEndianWriter()
        body.int64(sourceLength)
        body.uint32(UInt32(tracks.count))
        for track in tracks {
            body.uint64(track.trackNumber)
            body.int32(track.timescale)
            body.uint32(UInt32(track.recordCount))
            body.uint8((track.isPCM ? 1 : 0) | (track.syncRecords == nil ? 2 : 0))
            body.int64(track.lastDuration)
            body.int64(track.endPadding)
            body.deltas(track.offsets)
            body.deltas(track.pts)
            body.deltas(track.dts)
            track.sizes.forEach { body.uint32($0) }
            track.frameCounts.forEach { body.uint32($0) }
            if let sync = track.syncRecords {
                body.uint32(UInt32(sync.count))
                body.deltas(sync.map(Int64.init))
            }
        }
        let compressed = try (body.data as NSData).compressed(using: .lzfse) as Data
        var out = Data(Self.magic)
        withUnsafeBytes(of: Self.formatVersion.littleEndian) { out.append(contentsOf: $0) }
        out.append(compressed)
        return out
    }

    /// The index that ``encoded()`` returned `data` for.
    ///
    /// `nil` if the data is damaged or comes from a version of the library with
    /// another format. Make the index anew then.
    public init?(encoded data: Data) {
        guard data.count > 6, Array(data.prefix(4)) == Self.magic else { return nil }
        let version = UInt16(data[data.startIndex + 4]) | UInt16(data[data.startIndex + 5]) << 8
        guard version == Self.formatVersion,
              let body = try? (data.dropFirst(6) as NSData).decompressed(using: .lzfse) as Data
        else { return nil }
        var reader = LittleEndianReader(body)
        guard let sourceLength = reader.int64(), let trackCount = reader.uint32(), trackCount < 4096 else { return nil }
        var tracks: [TrackSampleIndex] = []
        for _ in 0..<trackCount {
            guard let number = reader.uint64(), let timescale = reader.int32(),
                  let count32 = reader.uint32(), let flags = reader.uint8(),
                  let lastDuration = reader.int64(), let endPadding = reader.int64()
            else { return nil }
            let count = Int(count32)
            // A scan never keeps a track without samples; one here is damage.
            guard count > 0, count <= reader.remaining / 8,
                  let offsets = reader.deltas(count), let pts = reader.deltas(count), let dts = reader.deltas(count),
                  let sizes = reader.uint32s(count),
                  let frameCounts = reader.uint32s(flags & 1 != 0 ? count : 0)
            else { return nil }
            var sync: [UInt32]?
            if flags & 2 == 0 {
                guard let syncCount = reader.uint32(), Int(syncCount) <= count,
                      let values = reader.deltas(Int(syncCount)) else { return nil }
                sync = values.map { UInt32(truncatingIfNeeded: $0) }
            }
            let track = TrackSampleIndex(
                trackNumber: number, timescale: timescale, offsets: offsets, sizes: sizes,
                pts: pts, dts: dts, frameCounts: frameCounts, syncRecords: sync, lastDuration: lastDuration,
                endPadding: endPadding
            )
            guard track.isPlausible(sourceLength: sourceLength) else { return nil }
            tracks.append(track)
        }
        guard reader.remaining == 0 else { return nil }
        self.init(sourceLength: sourceLength, tracks: tracks)
    }
}

extension TrackSampleIndex {
    /// Whether the columns are what a scan can produce. Building a movie relies on
    /// this: with other values its arithmetic could overflow. Compressed data
    /// carries no checksum, so damage may get as far as here.
    fileprivate func isPlausible(sourceLength: Int64) -> Bool {
        guard sourceLength >= 0, timescale > 0, timescale <= 1_000_000_000,
              lastDuration > 0, (0..<lastDuration).contains(endPadding)
        else { return false }
        /// In nanoseconds. More than a scan accepts from a file, and little enough
        /// that two times and a duration add up without overflow.
        func isWithin(_ limit: Int64, _ time: Int64) -> Bool {
            abs(Double(time)) * 1e9 / Double(timescale) <= Double(limit)
        }
        func isInRange(_ time: Int64) -> Bool { isWithin(3 << 60, time) }
        guard isWithin(1 << 60, lastDuration) else { return false }
        for i in offsets.indices {
            guard offsets[i] >= 0, offsets[i] <= sourceLength - Int64(sizes[i]),
                  isInRange(pts[i]), isInRange(dts[i]), dts[i] <= pts[i],
                  i == 0 || dts[i - 1] < dts[i]
            else { return false }
        }
        guard let syncRecords else { return true }
        return syncRecords.allSatisfy { Int($0) < recordCount }
            && zip(syncRecords, syncRecords.dropFirst()).allSatisfy { $0 < $1 }
    }
}
