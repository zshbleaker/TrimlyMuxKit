import Foundation

/// One Matroska file with at least one track to play: its header, and the scan that
/// builds the index.
///
/// The scan is one sequential walk over every cluster. It reads block headers and
/// lace tables, never frame payloads. It is what the first opening of a file costs,
/// which is why its result is worth caching.
///
/// Every read goes through ``reader``, which may block for as long as a disk or a
/// network takes. Call it from a thread or queue of your own, not from Swift's
/// cooperative pool.
struct MKVDemuxer: Sendable {
    let reader: any MuxByteReader
    let container: MKVContainer
    /// Tracks that map to a format the system decodes and that can be served
    /// from the file's own bytes.
    let tracks: [MKVTrackInfo]

    /// Parses the header. Throws `.unrecognizedFormat` for other bytes, and what
    /// ``init(reader:container:)`` throws.
    init(reader: any MuxByteReader) throws {
        try self.init(reader: reader, container: MKVSegmentParser.parse(reader))
    }

    /// Throws `.noPlayableTracks` when no track can be served, or when the file has
    /// video and none of it can be: a VP8 film must not open as a sound file.
    /// Sound that cannot be served beside video that can is left out, and the file
    /// opens silent.
    init(reader: any MuxByteReader, container: MKVContainer) throws {
        self.reader = reader
        self.container = container
        tracks = container.tracks.compactMap(MKVTrackInfo.make)
        guard !tracks.isEmpty else { throw MuxError.noPlayableTracks }
        if container.tracks.contains(where: { $0.type == .video }), !tracks.contains(where: \.isVideo) {
            throw MuxError.noPlayableTracks
        }
    }

    /// FNV-1a over the bytes before the first cluster (at most 256 KB): the
    /// EBML header, SeekHead, Info (with its SegmentUID and date) and Tracks.
    /// With the file's length and modification date it identifies the file for a
    /// cache of indexes, without reading media.
    func headerFingerprint() throws -> UInt64 {
        let end = min(container.firstClusterOffset ?? reader.length, 256 << 10, reader.length)
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in try reader.readData(at: 0, count: Int(end)) {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3
        }
        return hash
    }

    func info(_ number: UInt64) -> MKVTrackInfo? {
        tracks.first { $0.number == number }
    }

    /// Whether `index` can have been made from this file. A movie is only built from
    /// one that can: its times are in the units of the tracks.
    func matches(_ index: MuxSampleIndex) -> Bool {
        index.sourceLength == reader.length && index.tracks.allSatisfy { track in
            guard let info = info(track.trackNumber) else { return false }
            return track.timescale == info.timescale && track.isPCM == (info.bytesPerFrame != nil)
        }
    }

    /// Tracks the file declares but the movie leaves out, with their codec ids.
    var skippedTracks: [(number: UInt64, codecID: String)] {
        container.tracks
            .filter { track in !tracks.contains { $0.number == track.number } }
            .map { ($0.number, $0.codecID) }
    }

    /// Walks every cluster and returns the index of every supported track that
    /// has at least one sample.
    ///
    /// - Parameters:
    ///   - progress: fraction of the file walked, at most every 1 %.
    ///   - isCancelled: polled once per cluster; `true` throws `.cancelled`.
    /// - Throws: `.noPlayableTracks` when no track has a sample.
    func buildIndex(
        progress: ((Double) -> Void)? = nil,
        isCancelled: () -> Bool = { false }
    ) throws -> MuxSampleIndex {
        var recorders: [UInt64: MKVTrackRecorder] = [:]
        for info in tracks { recorders[info.number] = MKVTrackRecorder(info: info) }
        let length = max(reader.length, 1)
        var reported = -1
        var cursor = container.firstClusterOffset
        while let offset = cursor {
            if isCancelled() { throw MuxError.cancelled }
            let cluster: MKVParsedCluster
            do {
                cluster = try MKVClusterParser.parse(reader, at: offset, container: container)
            } catch MuxError.truncated {
                break
            } catch MuxError.malformed {
                // Damage past this point: keep everything before it, the way
                // a player keeps playing up to a broken cluster.
                break
            }
            for block in cluster.blocks {
                guard let info = recorders[block.track]?.info else { continue }
                // Opus states each packet's length in its first bytes; the
                // caching reader serves them from the window the block
                // headers were read through.
                let heads = info.codec.packetProbeLength.map { probe in
                    block.frames.map { frame in
                        info.strippedHeader + ((try? reader.readData(at: frame.offset, count: min(probe, frame.size))) ?? Data())
                    }
                } ?? []
                recorders[block.track]?.add(block, packetHeads: heads)
            }
            if cluster.isTruncated || cluster.endOffset <= offset { break }
            cursor = MKVClusterParser.nextClusterOffset(reader, from: cluster.endOffset, container: container)
            let percent = Int(cluster.endOffset * 100 / length)
            if percent > reported {
                reported = percent
                progress?(Double(min(percent, 100)) / 100)
            }
        }
        var indexed: [TrackSampleIndex] = []
        for info in tracks {
            if var recorder = recorders[info.number], let track = recorder.finish() {
                indexed.append(track)
            }
        }
        guard !indexed.isEmpty else { throw MuxError.noPlayableTracks }
        progress?(1)
        return MuxSampleIndex(sourceLength: reader.length, tracks: indexed)
    }
}
