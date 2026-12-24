/// Where every stored frame of one track is, and when it is decoded and presented.
///
/// Columns, not one value per sample: a two-hour film has some 550 000 samples, and
/// five flat arrays keep that at about 16 MB while the movie is built.
struct TrackSampleIndex: Equatable, Sendable {
    /// The container's own track number.
    var trackNumber: UInt64
    /// Units per second of `pts`, `dts` and `lastDuration`.
    var timescale: Int32
    /// Per record: absolute file offset and stored length of the frame. A
    /// record is one sample, except for PCM, where it is a block of frames.
    var offsets: [Int64] = []
    var sizes: [UInt32] = []
    var pts: [Int64] = []
    /// Strictly increasing, never after `pts` (`DecodeTimeModel.sanitize`).
    var dts: [Int64] = []
    /// PCM only: frames per record (each frame is a sample of the movie).
    var frameCounts: [UInt32] = []
    /// Ascending record indices of sync samples; `nil` when every one is.
    var syncRecords: [UInt32]?
    /// How long the last sample lasts, in track units.
    var lastDuration: Int64 = 1
    /// Track units at the end of the last sample's decoded output that are
    /// not presented: Matroska's DiscardPadding on the track's final block
    /// (the encoder's padding of the last Opus / Vorbis packet). 0 for most.
    var endPadding: Int64 = 0

    var recordCount: Int { offsets.count }
    var isPCM: Bool { !frameCounts.isEmpty }
    var sampleCount: Int { isPCM ? frameCounts.reduce(0) { $0 + Int($1) } : offsets.count }

    func isSync(_ record: Int) -> Bool {
        guard let syncRecords else { return true }
        var low = 0, high = syncRecords.count
        while low < high {
            let mid = (low + high) / 2
            if Int(syncRecords[mid]) < record { low = mid + 1 } else { high = mid }
        }
        return low < syncRecords.count && Int(syncRecords[low]) == record
    }

    /// Earliest presentation time and the end of the latest one.
    var presentationRange: (start: Int64, end: Int64)? {
        guard !pts.isEmpty else { return nil }
        if isPCM, let last = pts.last, let frames = frameCounts.last {
            return (pts[0], last + Int64(frames))
        }
        var start = Int64.max, end = Int64.min
        for value in pts {
            start = min(start, value)
            end = max(end, value)
        }
        return (start, end + max(lastDuration, 1))
    }
}
