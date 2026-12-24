import Foundation
import Testing
@testable import TrimlyMuxKit

/// Synthesized decode times are strictly increasing, never after the presentation
/// time, and keep increasing across a group of pictures.
@Suite("Decode time model")
struct DecodeTimeModelTests {
    /// I0 P3 B1 B2 P6 B4 B5 in frame units of 10.
    private let classic: [Int64] = [0, 30, 10, 20, 60, 40, 50]
    /// B-pyramid: I0 P4 B2 b1 b3.
    private let pyramid: [Int64] = [0, 40, 20, 10, 30]

    @Test("observed reorder depth is how far decode order runs ahead")
    func observedDepth() {
        #expect(DecodeTimeModel.observedReorderDepth(gopPTS: [0, 10, 20, 30]) == 0)
        // I0 P3 B1 B2: each B is decoded no more than one picture ahead of
        // its presentation rank (DTS = sorted PTS delayed by one holds).
        #expect(DecodeTimeModel.observedReorderDepth(gopPTS: classic) == 1)
        #expect(DecodeTimeModel.observedReorderDepth(gopPTS: pyramid) == 2)
    }

    @Test("the depth is clamped to [2, 16]")
    func depthClamp() {
        #expect(DecodeTimeModel.reorderDepth(observed: 0) == 2)
        #expect(DecodeTimeModel.reorderDepth(observed: 3) == 3)
        #expect(DecodeTimeModel.reorderDepth(observed: 40) == 16)
    }

    @Test("decode times are increasing and never after presentation", arguments: [
        [0, 30, 10, 20, 60, 40, 50],
        [0, 40, 20, 10, 30],
        [0, 10, 20, 30, 40],
        [0, 20, 10, 50, 30, 40],   // VFR-ish spacing
    ] as [[Int64]])
    func decodeTimesInvariants(pts: [Int64]) {
        let depth = DecodeTimeModel.reorderDepth(observed: DecodeTimeModel.observedReorderDepth(gopPTS: pts))
        let dts = DecodeTimeModel.decodeTimes(gopPTS: pts, depth: depth, step: DecodeTimeModel.smallestGap(pts) ?? 10)
        for (a, b) in zip(dts, dts.dropFirst()) { #expect(a < b) }
        for (d, p) in zip(dts, pts) { #expect(d <= p) }
    }

    @Test("decode times keep increasing across a closed-GOP boundary")
    func acrossGOPs() {
        let first = classic
        let second = classic.map { $0 + 70 }
        let step: Int64 = 10
        let dts = DecodeTimeModel.decodeTimes(gopPTS: first, depth: 2, step: step)
            + DecodeTimeModel.decodeTimes(gopPTS: second, depth: 2, step: step)
        for (a, b) in zip(dts, dts.dropFirst()) { #expect(a < b) }
    }

    @Test("the classic GOP gets the MP4-muxer decode times")
    func classicValues() {
        #expect(DecodeTimeModel.decodeTimes(gopPTS: classic, depth: 2, step: 10) == [-20, -10, 0, 10, 20, 30, 40])
    }

    @Test("durations come from the next presentation time")
    func durations() {
        #expect(DecodeTimeModel.durations(gopPTS: classic, lastDuration: 10) == [10, 10, 10, 10, 10, 10, 10])
        #expect(DecodeTimeModel.durations(gopPTS: [0, 30, 10], lastDuration: 5) == [10, 5, 20])
    }

    @Test("sanitize leaves valid times alone and bends broken ones just enough")
    func sanitize() {
        var pts: [Int64] = [0, 30, 10, 20]
        var dts: [Int64] = [-20, -10, 0, 10]
        DecodeTimeModel.sanitize(pts: &pts, dts: &dts)
        #expect(pts == [0, 30, 10, 20])
        #expect(dts == [-20, -10, 0, 10])

        // Duplicate and backward timestamps (a broken mux).
        var brokenPTS: [Int64] = [0, 0, 5, 3]
        var brokenDTS: [Int64] = [0, 0, 5, 3]
        DecodeTimeModel.sanitize(pts: &brokenPTS, dts: &brokenDTS)
        #expect(brokenDTS == [0, 1, 5, 6])
        #expect(brokenPTS == [0, 1, 5, 6])
    }
}
