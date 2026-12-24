import Foundation

/// Turns one track's blocks, fed in file (= decode) order, into the columns of its
/// index, and derives the decode times once the track is complete.
///
/// Audio timestamps in Matroska are rounded to the TimestampScale, which is almost
/// always 1 ms. So the time of a single packet is up to half a millisecond off,
/// while the spacing of packets is exact by nature:
///
/// - Codecs with packets of a fixed length snap every packet to a grid anchored at
///   the track's first block. The decoder then sees packets without gaps.
/// - PCM blocks continue the previous block when they are within 2 ms of its end,
///   and otherwise snap to a grid of the first block's length.
/// - Codecs that state the length of a packet in its first bytes (Opus) are laid
///   end to end in the same way.
///
/// Video keeps the stored presentation times and gets its decode times from
/// ``DecodeTimeModel``, over the whole track.
struct MKVTrackRecorder {
    let info: MKVTrackInfo
    private(set) var index: TrackSampleIndex
    private var keys: [UInt32] = []
    private var allKeys = true
    /// Raw time of the track's first block, ns: the origin of the audio grid.
    private var anchorNs: Int64?
    /// PCM: frames in the first block, the grid's spacing.
    private var pcmGridLength: Int64?
    /// PCM: where the previous block ended, in frames.
    private var pcmExpected: Int64?
    /// Variable-length audio: each record's share of its BlockDuration (or
    /// its own stated length), 0 when unknown.
    private var shares: [Int64] = []
    /// Self-timed packets: where the previous packet ended, in track units.
    private var packetExpected: Int64?
    /// DiscardPadding of the latest block, ns: only the track's final block's
    /// counts (the encoder's padding of its last packet).
    private var lastDiscardPaddingNs: Int64 = 0

    init(info: MKVTrackInfo) {
        self.info = info
        index = TrackSampleIndex(trackNumber: info.number, timescale: info.timescale)
    }

    private mutating func append(offset: Int64, size: Int, pts: Int64, isKey: Bool) {
        if !isKey { allKeys = false } else { keys.append(UInt32(truncatingIfNeeded: index.offsets.count)) }
        index.offsets.append(offset)
        index.sizes.append(UInt32(clamping: size))
        index.pts.append(pts)
    }

    /// `packetHeads`: the first bytes of each laced frame, for codecs whose
    /// packets state their own length (`MuxCodec.packetProbeLength`).
    mutating func add(_ block: MKVBlock, packetHeads: [Data] = []) {
        // CodecDelay "MUST be subtracted from each block timestamp" (Matroska
        // spec): ffmpeg's AAC priming packet is stored at 0 with a 1024-sample
        // delay, and presents at −21.3 ms (ffprobe agrees).
        var block = block
        block.timeNs -= info.track.codecDelayNs
        lastDiscardPaddingNs = block.discardPaddingNs ?? 0
        if anchorNs == nil { anchorNs = block.timeNs }
        if info.isVideo {
            let frameDuration = info.track.defaultDurationNs ?? 0
            for (i, frame) in block.frames.enumerated() where frame.size > 0 {
                append(offset: frame.offset, size: frame.size,
                       pts: block.timeNs + Int64(i) * frameDuration, isKey: block.isKey)
            }
        } else if let bytesPerFrame = info.bytesPerFrame {
            addPCM(block, bytesPerFrame: bytesPerFrame)
        } else if info.codec.packetProbeLength != nil {
            addSelfTimed(block, heads: packetHeads)
        } else if let packet = info.framesPerPacket, packet > 0 {
            let origin = info.units(fromNanoseconds: anchorNs ?? block.timeNs)
            let base = info.units(fromNanoseconds: block.timeNs)
            for (i, frame) in block.frames.enumerated() where frame.size > 0 {
                let raw = base + Int64(i * packet)
                let k = (Double(raw - origin) / Double(packet)).rounded()
                append(offset: frame.offset, size: frame.size,
                       pts: origin + Int64(k) * Int64(packet), isKey: true)
            }
        } else {
            // Variable-length packets: times from the block, laces split the
            // BlockDuration evenly, durations from the next packet at the end.
            let base = info.units(fromNanoseconds: block.timeNs)
            let share = block.durationNs.map { info.units(fromNanoseconds: $0) / Int64(max(block.frames.count, 1)) } ?? 0
            for (i, frame) in block.frames.enumerated() where frame.size > 0 {
                append(offset: frame.offset, size: frame.size, pts: base + Int64(i) * share, isKey: true)
                shares.append(share)
            }
        }
    }

    private mutating func addSelfTimed(_ block: MKVBlock, heads: [Data]) {
        let tolerance = Int64(info.timescale) / 500
        var raw = info.units(fromNanoseconds: block.timeNs)
        for (i, frame) in block.frames.enumerated() where frame.size > 0 {
            let length = Int64(i < heads.count ? info.codec.packetFrames(heads[i]) ?? 0 : 0)
            let pts = packetExpected.map { abs(raw - $0) <= tolerance ? $0 : raw } ?? raw
            append(offset: frame.offset, size: frame.size, pts: pts, isKey: true)
            shares.append(length)
            packetExpected = length > 0 ? pts + length : nil
            raw = pts + length
        }
    }

    private mutating func addPCM(_ block: MKVBlock, bytesPerFrame: Int) {
        let tolerance = Int64(info.timescale) / 500
        let origin = info.units(fromNanoseconds: anchorNs ?? block.timeNs)
        for frame in block.frames {
            // A record counts its frames in 32 bits.
            let frames = min(frame.size / bytesPerFrame, Int(UInt32.max))
            guard frames > 0 else { continue }
            if pcmGridLength == nil { pcmGridLength = Int64(frames) }
            let raw = info.units(fromNanoseconds: block.timeNs)
            var snapped = raw
            if let length = pcmGridLength, length > 0 {
                let k = (Double(raw - origin) / Double(length)).rounded()
                let candidate = origin + Int64(k) * length
                if abs(candidate - raw) <= tolerance { snapped = candidate }
            }
            let pts = pcmExpected.map { abs(raw - $0) <= tolerance ? $0 : snapped } ?? snapped
            append(offset: frame.offset, size: frames * bytesPerFrame, pts: pts, isKey: true)
            index.frameCounts.append(UInt32(frames))
            pcmExpected = pts + Int64(frames)
        }
    }

    /// The finished columns, or `nil` when the track had no sample.
    mutating func finish() -> TrackSampleIndex? {
        guard !index.pts.isEmpty else { return nil }
        var pts = index.pts
        var dts = pts
        let gap = DecodeTimeModel.smallestGap(pts)
        if info.isVideo {
            let defaultDuration = info.track.defaultDurationNs.flatMap { $0 > 0 ? $0 : nil }
            if info.reorders {
                let depth = DecodeTimeModel.reorderDepth(observed: DecodeTimeModel.observedReorderDepth(gopPTS: pts))
                let step = [defaultDuration, gap].compactMap { $0 }.min() ?? 40_000_000
                dts = DecodeTimeModel.decodeTimes(gopPTS: pts, depth: depth, step: step)
            }
            index.lastDuration = defaultDuration ?? gap ?? 40_000_000
        } else if index.isPCM {
            // A block must not start before the previous one ended.
            for i in pts.indices.dropFirst() {
                let end = pts[i - 1] + Int64(index.frameCounts[i - 1])
                if pts[i] < end { pts[i] = end }
            }
            dts = pts
            index.lastDuration = 1
        } else if let packet = info.framesPerPacket, packet > 0 {
            index.lastDuration = Int64(packet)
        } else {
            let fallback = info.track.defaultDurationNs.map(info.units(fromNanoseconds:)) ?? Int64(info.timescale) / 50
            var durations = shares
            for i in durations.indices where durations[i] <= 0 {
                if i + 1 < pts.count, pts[i + 1] > pts[i] {
                    durations[i] = pts[i + 1] - pts[i]
                } else {
                    durations[i] = i > 0 ? durations[i - 1] : fallback
                }
            }
            index.lastDuration = max(durations.last ?? fallback, 1)
        }
        if !info.isVideo, !index.isPCM, lastDiscardPaddingNs > 0 {
            // Never more than the last packet holds: a damaged value must not
            // eat into the samples before it.
            index.endPadding = min(info.units(fromNanoseconds: lastDiscardPaddingNs), max(index.lastDuration - 1, 0))
        }
        DecodeTimeModel.sanitize(pts: &pts, dts: &dts)
        index.pts = pts
        index.dts = dts
        index.syncRecords = allKeys ? nil : keys
        index.lastDuration = max(index.lastDuration, 1)
        return index
    }
}
