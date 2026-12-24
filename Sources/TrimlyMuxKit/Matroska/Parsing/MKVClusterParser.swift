import Foundation

struct MKVBlock: Equatable, Sendable {
    var track: UInt64
    /// Absolute presentation time in nanoseconds (Matroska stores PTS).
    var timeNs: Int64
    var isKey: Bool
    var isInvisible: Bool
    /// BlockGroup/BlockDuration in nanoseconds.
    var durationNs: Int64?
    var discardPaddingNs: Int64?
    /// One entry per laced frame, in order.
    var frames: [MKVFrameRange]
}

struct MKVFrameRange: Equatable, Sendable {
    var offset: Int64
    var size: Int
}

struct MKVParsedCluster: Sendable {
    /// Absolute offset of the Cluster element.
    var offset: Int64
    var timeNs: Int64
    /// Where the element after this cluster starts.
    var endOffset: Int64
    /// The file ends inside this cluster; `blocks` holds the complete ones.
    var isTruncated: Bool
    /// In file order, which is decode order.
    var blocks: [MKVBlock]
}

/// Parses one Cluster into block headers: track, timestamp, flags, and where the
/// bytes of each (laced) frame are.
///
/// It reads element headers and lace tables, never frame payloads, so a cluster
/// costs a handful of small reads that ``CachingReader`` turns into a few aligned
/// ones.
enum MKVClusterParser {
    /// A lace table has to fit in this many bytes before the whole block is read.
    static let laceHeaderProbe = 1024

    static func parse(
        _ reader: any MuxByteReader,
        at offset: Int64,
        container: MKVContainer
    ) throws -> MKVParsedCluster {
        let header = try EBML.readHeader(reader, at: offset)
        guard header.id == EBMLID.cluster else {
            throw MuxError.malformed("no Cluster at \(offset)")
        }
        let limit = min(header.dataEnd ?? container.segmentEnd, container.segmentEnd, reader.length)
        let scale = container.timestampScale
        var clusterTicks: Int64 = 0
        var blocks: [MKVBlock] = []
        var cursor = header.dataOffset
        var truncated = false

        while cursor < limit {
            let child: EBMLElementHeader
            do {
                child = try EBML.readHeader(reader, at: cursor)
            } catch MuxError.truncated {
                truncated = true
                break
            }
            // An unknown-size cluster ends at the next top-level element.
            if header.size == nil, EBMLID.topLevel.contains(child.id) { break }
            guard let size = child.size else {
                throw MuxError.malformed("unknown-size cluster child at \(cursor)")
            }
            let end = child.dataOffset + size
            if end > reader.length {
                truncated = true
                break
            }
            switch child.id {
            case EBMLID.timestamp:
                // Bounded here, so a block's `clusterTicks + relative` cannot
                // overflow either.
                guard size <= 8,
                      let ticks = EBML.int64(try reader.readExactly(at: child.dataOffset, count: Int(size))),
                      MKVContainer.nanoseconds(ticks: ticks, scale: scale) != nil
                else { throw MuxError.malformed("cluster timestamp out of range at \(cursor)") }
                clusterTicks = ticks
            case EBMLID.simpleBlock:
                blocks.append(try parseBlock(reader, dataOffset: child.dataOffset, size: Int(size),
                                             clusterTicks: clusterTicks, scale: scale, isSimple: true))
            case EBMLID.blockGroup:
                if let block = try parseBlockGroup(reader, dataOffset: child.dataOffset, size: size,
                                                   clusterTicks: clusterTicks, scale: scale) {
                    blocks.append(block)
                }
            default:
                break
            }
            cursor = end
        }
        if cursor > limit { cursor = limit }

        return MKVParsedCluster(
            offset: offset,
            timeNs: MKVContainer.nanoseconds(ticks: clusterTicks, scale: scale) ?? 0,
            endOffset: header.dataEnd.map { min($0, reader.length) } ?? cursor,
            isTruncated: truncated,
            blocks: blocks
        )
    }

    /// The offset of the next Cluster element at or after `offset`, skipping
    /// Cues / Tags / Void and the like; `nil` at the end of the segment.
    static func nextClusterOffset(
        _ reader: any MuxByteReader,
        from offset: Int64,
        container: MKVContainer
    ) -> Int64? {
        var cursor = offset
        let end = min(container.segmentEnd, reader.length)
        while cursor < end {
            guard let header = try? EBML.readHeader(reader, at: cursor) else { return nil }
            if header.id == EBMLID.cluster { return cursor }
            guard let next = header.dataEnd, next > cursor else { return nil }
            cursor = next
        }
        return nil
    }

    // MARK: - Blocks

    private static func parseBlockGroup(
        _ reader: any MuxByteReader,
        dataOffset: Int64,
        size: Int64,
        clusterTicks: Int64,
        scale: Int64
    ) throws -> MKVBlock? {
        var block: MKVBlock?
        var hasReference = false
        var durationTicks: Int64?
        var discardPadding: Int64?
        var cursor = dataOffset
        let end = dataOffset + size
        while cursor < end {
            let child = try EBML.readHeader(reader, at: cursor)
            guard let childSize = child.size else { break }
            guard child.dataOffset + childSize <= end else {
                throw MuxError.malformed("block group child overruns its group at \(cursor)")
            }
            switch child.id {
            case EBMLID.block:
                block = try parseBlock(reader, dataOffset: child.dataOffset, size: Int(childSize),
                                       clusterTicks: clusterTicks, scale: scale, isSimple: false)
            case EBMLID.referenceBlock:
                hasReference = true
            case EBMLID.blockDuration where childSize <= 8:
                durationTicks = EBML.int64(try reader.readExactly(at: child.dataOffset, count: Int(childSize)))
            case EBMLID.discardPadding where childSize <= 8:
                discardPadding = EBML.int(try reader.readExactly(at: child.dataOffset, count: Int(childSize)))
            default:
                break
            }
            cursor = child.dataOffset + childSize
        }
        guard var block else { return nil }
        block.isKey = !hasReference
        // An implausible duration is dropped; the block is still good.
        block.durationNs = durationTicks.flatMap { MKVContainer.nanoseconds(ticks: $0, scale: scale) }
        block.discardPaddingNs = discardPadding
        return block
    }

    private static func parseBlock(
        _ reader: any MuxByteReader,
        dataOffset: Int64,
        size: Int,
        clusterTicks: Int64,
        scale: Int64,
        isSimple: Bool
    ) throws -> MKVBlock {
        /// `nil` when the lace table runs past `raw`.
        func parsed(_ raw: UnsafeRawBufferPointer) throws -> MKVBlock? {
            guard let track = EBML.readVint(raw, at: 0, keepMarker: false), raw.count >= track.length + 3 else {
                throw MuxError.malformed("bad block header at \(dataOffset)")
            }
            var index = track.length
            let relative = Int64(Int16(bitPattern: UInt16(raw[index]) << 8 | UInt16(raw[index + 1])))
            let flags = raw[index + 2]
            index += 3
            let lacing = (flags >> 1) & 0x03
            let payloadEnd = dataOffset + Int64(size)
            let frames: [MKVFrameRange]
            if lacing == 0 {
                let start = dataOffset + Int64(index)
                frames = [MKVFrameRange(offset: start, size: Int(payloadEnd - start))]
            } else {
                guard let laced = try lacedFrames(raw, at: index, lacing: lacing,
                                                  dataOffset: dataOffset, payloadEnd: payloadEnd)
                else { return nil }
                frames = laced
            }
            guard let timeNs = MKVContainer.nanoseconds(ticks: clusterTicks + relative, scale: scale) else {
                throw MuxError.malformed("block time out of range at \(dataOffset)")
            }
            return MKVBlock(
                track: track.value,
                timeNs: timeNs,
                isKey: isSimple ? flags & 0x80 != 0 : true,
                isInvisible: flags & 0x08 != 0,
                durationNs: nil,
                discardPaddingNs: nil,
                frames: frames
            )
        }
        // The probe lives in temporary storage: ~550k blocks in a large file
        // would otherwise be ~550k `Data` allocations (+ zeroing).
        let probe = min(size, laceHeaderProbe)
        if let block = try reader.withExactBytes(at: dataOffset, count: probe, parsed) { return block }
        if probe < size, let block = try reader.withExactBytes(at: dataOffset, count: size, parsed) {
            return block
        }
        throw MuxError.malformed("bad lace table at \(dataOffset)")
    }

    /// Splits a laced payload. Returns `nil` when the lace table runs past the
    /// bytes in `raw` (the caller then reads the whole block and retries).
    static func lacedFrames(
        _ raw: UnsafeRawBufferPointer,
        at start: Int,
        lacing: UInt8,
        dataOffset: Int64,
        payloadEnd: Int64
    ) throws -> [MKVFrameRange]? {
        var index = start
        guard index < raw.count else { return nil }
        // No frame is larger than the block: checked per size, so the sums
        // below cannot overflow.
        let maxFrame = Int(payloadEnd - dataOffset)
        let count = Int(raw[index]) + 1
        index += 1
        var sizes: [Int] = []
        sizes.reserveCapacity(count)
        switch lacing {
        case 1: // Xiph
            for _ in 0..<(count - 1) {
                var value = 0
                while true {
                    guard index < raw.count else { return nil }
                    let byte = Int(raw[index])
                    index += 1
                    value += byte
                    if byte != 255 { break }
                }
                sizes.append(value)
            }
        case 3 where count > 1: // EBML
            guard let first = EBML.readVint(raw, at: index, keepMarker: false) else {
                if raw.count - index < 8 { return nil }
                throw MuxError.malformed("bad EBML lace")
            }
            index += first.length
            var previous = Int(first.value)
            guard previous <= maxFrame else { throw MuxError.malformed("lace overrun") }
            sizes.append(previous)
            for _ in 1..<(count - 1) {
                guard let delta = EBML.readVint(raw, at: index, keepMarker: false) else {
                    if raw.count - index < 8 { return nil }
                    throw MuxError.malformed("bad EBML lace")
                }
                index += delta.length
                let bias = (Int64(1) << (7 * delta.length - 1)) - 1
                previous += Int(Int64(delta.value) - bias)
                guard (0...maxFrame).contains(previous) else { throw MuxError.malformed("lace overrun") }
                sizes.append(previous)
            }
        default: // 2: fixed-size, or a one-frame lace
            break
        }
        let payloadStart = dataOffset + Int64(index)
        let total = Int(payloadEnd - payloadStart)
        if lacing == 2 {
            guard count > 0, total % count == 0 else { throw MuxError.malformed("uneven fixed lace") }
            sizes = Array(repeating: total / count, count: count)
        } else {
            let known = sizes.reduce(0, +)
            guard known <= total, sizes.allSatisfy({ $0 >= 0 }) else { throw MuxError.malformed("lace overrun") }
            sizes.append(total - known)
        }
        var frames: [MKVFrameRange] = []
        frames.reserveCapacity(count)
        var offset = payloadStart
        for size in sizes {
            frames.append(MKVFrameRange(offset: offset, size: size))
            offset += Int64(size)
        }
        return frames
    }
}
