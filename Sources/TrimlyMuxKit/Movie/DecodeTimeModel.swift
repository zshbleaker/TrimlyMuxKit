import Foundation

/// Decode times for tracks whose container stores presentation times only, as
/// Matroska does.
///
/// CoreMedia needs a decode time for each sample that is strictly increasing and
/// never after the presentation time. For video that reorders its frames the rule
/// is: in a group of pictures given in decode order s₀…s_{N−1}, with its
/// presentation times sorted p₀ ≤ … ≤ p_{N−1} and a reorder depth d,
/// DTS(sᵢ) = p_{i−d}, or p₀ − (d−i)·Δ for i < d. That is the sorted presentation
/// times delayed by d samples, which is how MP4 muxers derive `ctts`.
///
/// The index applies it to a whole track at once. With closed groups the sorted
/// times of the track are those of the groups one after another, so both ways give
/// the same times, and the whole track also works across group boundaries and with
/// open groups. The depth is the largest one observed anywhere in the track.
enum DecodeTimeModel {
    /// Upper bound on the reorder depth; H.264 / HEVC DPBs hold at most 16.
    static let maxReorderDepth = 16
    /// Lower bound: a short first GOP may hide B-frames that appear later, and
    /// over-estimating only moves DTS earlier, which is harmless.
    static let minReorderDepth = 2

    /// How far decode order runs ahead of presentation order in one GOP:
    /// max(i − rank(PTS(sᵢ))).
    static func observedReorderDepth(gopPTS: [Int64]) -> Int {
        let ranks = rank(gopPTS)
        var depth = 0
        for (i, rank) in ranks.enumerated() { depth = max(depth, i - rank) }
        return depth
    }

    static func reorderDepth(observed: Int) -> Int {
        min(maxReorderDepth, max(observed, minReorderDepth))
    }

    /// Decode times for one GOP given in decode order. `step` is the spacing
    /// used for the samples before the first sorted PTS; pass the frame
    /// duration (or the smallest PTS gap of the GOP).
    static func decodeTimes(gopPTS: [Int64], depth: Int, step: Int64) -> [Int64] {
        let sorted = gopPTS.sorted()
        let step = max(step, 1)
        return gopPTS.indices.map { i in
            i >= depth ? sorted[i - depth] : sorted[0] - Int64(depth - i) * step
        }
    }

    /// The smallest positive gap between sorted PTS values, `nil` for a single
    /// sample.
    static func smallestGap(_ pts: [Int64]) -> Int64? {
        let sorted = pts.sorted()
        var gap: Int64?
        for (a, b) in zip(sorted, sorted.dropFirst()) where b > a {
            gap = min(gap ?? (b - a), b - a)
        }
        return gap
    }

    /// Per-sample durations from the sorted-PTS successor; the latest sample
    /// takes `last` (the next GOP's first PTS minus its own, or a fallback).
    static func durations(gopPTS: [Int64], lastDuration: Int64) -> [Int64] {
        let order = gopPTS.indices.sorted { (gopPTS[$0], $0) < (gopPTS[$1], $1) }
        var result = Array(repeating: lastDuration, count: gopPTS.count)
        for (a, b) in zip(order, order.dropFirst()) {
            let gap = gopPTS[b] - gopPTS[a]
            result[a] = gap > 0 ? gap : lastDuration
        }
        return result
    }

    /// Rank of each element in sorted order; ties keep decode order.
    static func rank(_ values: [Int64]) -> [Int] {
        let order = values.indices.sorted { (values[$0], $0) < (values[$1], $1) }
        var ranks = Array(repeating: 0, count: values.count)
        for (rank, index) in order.enumerated() { ranks[index] = rank }
        return ranks
    }

    /// Makes a track's times valid for a QuickTime sample table whatever the
    /// file said: decode times strictly increasing, presentation never before
    /// decode. Well-formed input passes through unchanged; a broken one
    /// (duplicate or backward timestamps) is bent forward just enough.
    static func sanitize(pts: inout [Int64], dts: inout [Int64]) {
        guard !dts.isEmpty else { return }
        for i in dts.indices {
            if i > 0, dts[i] <= dts[i - 1] { dts[i] = dts[i - 1] + 1 }
            if pts[i] < dts[i] { pts[i] = dts[i] }
        }
    }
}
