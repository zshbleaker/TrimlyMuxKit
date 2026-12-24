import Foundation

/// What the header of a Segment says: file info, tracks with their codec
/// parameters, and the cue points if they were needed. Nothing here comes from a
/// cluster.
struct MKVContainer: Sendable {
    var docType: String
    /// Nanoseconds per timestamp tick (Info/TimestampScale, default 1 ms).
    var timestampScale: Int64
    /// Info/Duration in nanoseconds, `nil` when absent or zero.
    var durationNs: Int64?
    var title: String?
    var dateUTC: Date?
    var tracks: [MKVTrack]
    /// Sorted by time, then cluster position. Read only when the head of the
    /// Segment holds no Cluster (`MKVSegmentParser`); empty for a sound file.
    var cues: [MKVCuePoint]
    /// Absolute offset of the Segment's data (SeekPosition / CueClusterPosition
    /// are relative to it).
    var segmentDataOffset: Int64
    /// Absolute end of the Segment's data; the file length when unknown.
    var segmentEnd: Int64
    /// Absolute offset of the first Cluster element, if one exists.
    var firstClusterOffset: Int64?

    func track(number: UInt64) -> MKVTrack? {
        tracks.first { $0.number == number }
    }

    /// Times are whatever the file says. Beyond ±2^53 ns (about 104 days) a
    /// time is damage: refusing it here keeps every later conversion — to
    /// `Double`, track units, movie ticks — exact and free of overflow traps.
    static let maxTimeNs: Int64 = 1 << 53

    /// `ticks × scale` in nanoseconds; `nil` when that leaves ±`maxTimeNs`.
    static func nanoseconds(ticks: Int64, scale: Int64) -> Int64? {
        let (ns, overflow) = ticks.multipliedReportingOverflow(by: scale)
        guard !overflow, ns.magnitude <= UInt64(maxTimeNs) else { return nil }
        return ns
    }

    /// A non-negative duration element in nanoseconds (DefaultDuration,
    /// CodecDelay, SeekPreRoll); `nil` when it is out of range.
    static func durationNs(_ data: Data) -> Int64? {
        guard let value = EBML.int64(data), value <= maxTimeNs else { return nil }
        return value
    }

    /// `base + relative` for an offset read from the file; `nil` on overflow.
    static func offset(_ base: Int64, plus relative: Int64?) -> Int64? {
        guard let relative else { return nil }
        let (sum, overflow) = base.addingReportingOverflow(relative)
        return overflow ? nil : sum
    }
}

struct MKVCuePoint: Equatable, Sendable {
    var timeNs: Int64
    var track: UInt64
    /// Absolute offset of the Cluster element.
    var clusterOffset: Int64
}

enum MKVTrackType: Int, Sendable {
    case video = 1
    case audio = 2
    case complex = 3
    case logo = 0x10
    case subtitle = 0x11
    case buttons = 0x12
    case control = 0x20
    case metadata = 0x21
}

struct MKVTrack: Sendable {
    var number: UInt64
    var uid: UInt64 = 0
    var type: MKVTrackType?
    var codecID: String = ""
    var codecPrivate: Data?
    var defaultDurationNs: Int64?
    var codecDelayNs: Int64 = 0
    var seekPreRollNs: Int64 = 0
    var name: String?
    /// Legacy ISO 639-2 code; Matroska's default is "eng".
    var language: String?
    var languageBCP47: String?
    var isEnabled = true
    var isDefault = true
    var isForced = false
    var video: VideoTrackSettings?
    var audio: AudioTrackSettings?
    var contentEncodings: [MKVContentEncoding] = []
}

struct MKVContentEncoding: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// ContentCompAlgo 0: an RFC 1950 zlib stream per frame.
        case zlib
        /// ContentCompAlgo 3: these bytes were removed from the start of every frame.
        case headerStripping(Data)
        /// bzlib, lzo1x, encryption — never decodable here.
        case unsupported
    }

    var order: Int = 0
    /// Bit 1: frame data; bit 2: codec private; bit 4: next encoding.
    var scope: Int = 1
    var kind: Kind

    var appliesToFrames: Bool { scope & 1 != 0 }
}
