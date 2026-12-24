import Foundation

/// One track's QuickTime sample table, derived from its index: the media timescale,
/// run-length time-to-sample and composition offsets, sizes, sync samples, and
/// chunks (contiguous samples share one). Pure arithmetic;
/// ``QuickTimeMovieBuilder`` writes the boxes.
///
/// Media time is the decode time minus the track's first decode time, so the first
/// sample decodes at 0, as a sample table requires. The edit list then maps the
/// movie's start onto the first presented sample.
struct MovieTrackTables {
    struct TimeRun: Equatable { var count: UInt32; var delta: UInt32 }
    struct OffsetRun: Equatable { var count: UInt32; var offset: Int32 }
    struct ChunkRun: Equatable { var firstChunk: UInt32; var samplesPerChunk: UInt32 }

    var mediaTimescale: UInt32
    var timeToSample: [TimeRun] = []
    /// Empty when every composition offset is zero.
    var compositionOffsets: [OffsetRun] = []
    /// Non-zero when every sample has this size (PCM); `sizes` is then empty.
    var constantSize: UInt32 = 0
    var sizes: [UInt32] = []
    var sampleCount: Int = 0
    /// 1-based sync sample numbers; `nil` when every sample is one.
    var syncSamples: [UInt32]?
    /// Chunk offsets relative to the start of the mdat payload.
    var chunkOffsets: [Int64] = []
    var chunkRuns: [ChunkRun] = []
    /// Sum of the time-to-sample deltas.
    var mediaDuration: Int64 = 0
    /// Presented media range: where the first presented sample starts and
    /// where the last one ends.
    var presentationStart: Int64 = 0
    var presentationEnd: Int64 = 0
    /// Absolute source time of media time 0, ns (for the movie's origin).
    var mediaZeroNs: Int64 = 0
    /// Nanoseconds per media unit as a fraction, for converting the origin.
    var nsPerUnit: (numerator: Int64, denominator: Int64) = (1, 1)

    /// Absolute ns → media units, rounded.
    func mediaUnits(fromAbsoluteNs ns: Int64) -> Int64 {
        let relative = Double(ns - mediaZeroNs)
        return Int64((relative * Double(nsPerUnit.denominator) / Double(nsPerUnit.numerator)).rounded())
    }

    /// Media units → absolute ns, rounded.
    func absoluteNs(fromMedia units: Int64) -> Int64 {
        mediaZeroNs + Int64((Double(units) * Double(nsPerUnit.numerator) / Double(nsPerUnit.denominator)).rounded())
    }

    /// Builds the tables. `payloadOffset(record)` is where the record's served
    /// bytes start relative to the mdat payload; `servedSize(record)` their
    /// length (stored + prefix).
    static func make(
        source: MovieTrackSource,
        index: TrackSampleIndex,
        payloadOffset: (Int) -> Int64,
        servedSize: (Int) -> UInt32
    ) throws -> MovieTrackTables {
        let count = index.recordCount
        guard count > 0 else { throw MuxError.noPlayableTracks }
        var tables = MovieTrackTables(mediaTimescale: UInt32(source.timescale))

        // 1. Times in media units, relative to the first decode time.
        let dts0 = index.dts[0]
        var dts = index.dts.map { $0 - dts0 }
        var pts = index.pts.map { $0 - dts0 }
        var lastDuration = index.lastDuration
        if source.isVideo {
            // Video is counted in ns; use the coarsest exact timescale
            // (typically 1000 for a 1 ms TimestampScale).
            var g: Int64 = 1_000_000_000
            for value in dts where g > 1 { g = gcd(g, value) }
            for value in pts where g > 1 { g = gcd(g, value) }
            if g > 1 {
                dts = dts.map { $0 / g }
                pts = pts.map { $0 / g }
                lastDuration = max(1, Int64((Double(lastDuration) / Double(g)).rounded()))
            }
            tables.mediaTimescale = UInt32(1_000_000_000 / g)
            tables.nsPerUnit = (g, 1)
            if !fitsSampleTable(dts: dts, pts: pts) {
                // Timestamps too irregular for an exact 32-bit table: 90 kHz.
                let scale = 90_000.0 / 1e9 * Double(g)
                dts = dts.map { Int64((Double($0) * scale).rounded()) }
                pts = pts.map { Int64((Double($0) * scale).rounded()) }
                lastDuration = max(1, Int64((Double(lastDuration) * scale).rounded()))
                DecodeTimeModel.sanitize(pts: &pts, dts: &dts)
                tables.mediaTimescale = 90_000
                tables.nsPerUnit = (1_000_000_000, 90_000)
                guard fitsSampleTable(dts: dts, pts: pts) else {
                    throw MuxError.unrepresentable("video timestamps of track \(source.number)")
                }
            }
        } else {
            tables.nsPerUnit = (1_000_000_000, Int64(source.timescale))
            guard fitsSampleTable(dts: dts, pts: pts) else {
                throw MuxError.unrepresentable("audio timestamps of track \(source.number)")
            }
        }
        tables.mediaZeroNs = source.nanoseconds(fromUnits: dts0)

        // 2. Time to sample, composition offsets, presented range.
        var deltas = TimeRunBuilder()
        if index.isPCM {
            for i in 0..<count {
                let frames = Int64(index.frameCounts[i])
                if frames > 1 { deltas.add(1, count: UInt32(frames - 1)) }
                let next = i + 1 < count ? dts[i + 1] - (dts[i] + frames - 1) : 1
                deltas.add(UInt32(clamping: max(next, 1)), count: 1)
            }
            tables.sampleCount = index.sampleCount
            tables.presentationStart = pts[0]
            tables.presentationEnd = pts[count - 1] + Int64(index.frameCounts[count - 1])
        } else {
            var latest = Int64.min
            var earliest = Int64.max
            for value in pts {
                latest = max(latest, value)
                earliest = min(earliest, value)
            }
            for i in 0..<(count - 1) { deltas.add(UInt32(dts[i + 1] - dts[i]), count: 1) }
            // The last delta reaches the end of the latest presented sample,
            // so the media covers every composition time.
            let last = source.isVideo ? max(lastDuration, latest + lastDuration - dts[count - 1]) : lastDuration
            deltas.add(UInt32(clamping: last), count: 1)
            tables.sampleCount = count
            tables.presentationStart = earliest
            // The last packet's decoded tail that is padding (Matroska
            // DiscardPadding) is cut by the edit list, not the sample table:
            // the decoder still needs the whole packet.
            tables.presentationEnd = max(latest + lastDuration - (source.isVideo ? 0 : index.endPadding), earliest + 1)
            var offsets: [OffsetRun] = []
            var anyOffset = false
            for i in 0..<count {
                let offset = Int32(pts[i] - dts[i])
                if offset != 0 { anyOffset = true }
                if let lastRun = offsets.last, lastRun.offset == offset {
                    offsets[offsets.count - 1].count += 1
                } else {
                    offsets.append(OffsetRun(count: 1, offset: offset))
                }
            }
            if anyOffset { tables.compositionOffsets = offsets }
        }
        tables.timeToSample = deltas.runs
        tables.mediaDuration = deltas.total

        // 3. Sizes and sync samples.
        if let bytesPerFrame = source.bytesPerFrame {
            tables.constantSize = UInt32(bytesPerFrame)
        } else {
            tables.sizes = (0..<count).map(servedSize)
            if let first = tables.sizes.first, tables.sizes.allSatisfy({ $0 == first }) {
                tables.constantSize = first
                tables.sizes = []
            }
        }
        if let sync = index.syncRecords, !index.isPCM {
            tables.syncSamples = sync.map { $0 + 1 }
        }

        // 4. Chunks: samples that follow each other in the payload share one,
        // unless the source has made the chunks already.
        var samplesInChunk: [UInt32] = []
        var chunkEnd: Int64 = -1
        for i in 0..<count {
            let offset = payloadOffset(i)
            let samples = index.isPCM ? index.frameCounts[i] : 1
            let size = Int64(index.isPCM ? index.sizes[i] : servedSize(i))
            if !source.recordsAreChunks, offset == chunkEnd, let last = samplesInChunk.last,
               case let (sum, overflow) = last.addingReportingOverflow(samples),
               !overflow, sum <= 4096 || index.isPCM {
                samplesInChunk[samplesInChunk.count - 1] = sum
            } else {
                tables.chunkOffsets.append(offset)
                samplesInChunk.append(samples)
            }
            chunkEnd = offset + size
        }
        for (i, samples) in samplesInChunk.enumerated() where tables.chunkRuns.last?.samplesPerChunk != samples {
            tables.chunkRuns.append(ChunkRun(firstChunk: UInt32(i + 1), samplesPerChunk: samples))
        }
        return tables
    }

    private static func fitsSampleTable(dts: [Int64], pts: [Int64]) -> Bool {
        for i in dts.indices {
            if i + 1 < dts.count, dts[i + 1] - dts[i] > Int64(UInt32.max) { return false }
            if pts[i] - dts[i] > Int64(Int32.max) { return false }
        }
        return true
    }

    private static func gcd(_ a: Int64, _ b: Int64) -> Int64 {
        var (a, b) = (abs(a), abs(b))
        while b != 0 { (a, b) = (b, a % b) }
        return a
    }
}

/// Run-length time-to-sample entries.
struct TimeRunBuilder {
    private(set) var runs: [MovieTrackTables.TimeRun] = []
    private(set) var total: Int64 = 0

    mutating func add(_ delta: UInt32, count: UInt32) {
        guard count > 0 else { return }
        total += Int64(delta) * Int64(count)
        if let last = runs.last, last.delta == delta, UInt64(last.count) + UInt64(count) <= UInt64(UInt32.max) {
            runs[runs.count - 1].count += count
        } else {
            runs.append(MovieTrackTables.TimeRun(count: count, delta: delta))
        }
    }
}
