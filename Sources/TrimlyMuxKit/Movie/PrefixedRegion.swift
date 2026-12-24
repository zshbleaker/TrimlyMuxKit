import Foundation

/// What has to go in front of every stored frame of one track.
struct FramePrefixRule: Equatable, Sendable {
    /// When set, every frame is wrapped in an atom of this four-character type: a
    /// 32-bit big-endian size of the whole served sample, and the type. This is
    /// the `icpf` frame header of ProRes.
    var sizedAtomType: String?
    /// Bytes that every frame lost and gets back, after any atom header. This is
    /// Matroska's header stripping.
    var constant: Data = Data()

    var length: Int { (sizedAtomType == nil ? 0 : 8) + constant.count }

    func prefix(storedSize: Int) -> Data {
        var prefix = Data()
        if let sizedAtomType {
            let total = UInt32(clamping: 8 + constant.count + storedSize)
            withUnsafeBytes(of: total.bigEndian) { prefix.append(contentsOf: $0) }
            prefix.append(contentsOf: Array(sizedAtomType.utf8))
        }
        prefix.append(constant)
        return prefix
    }
}

/// The samples of the tracks that need a prefix, laid out anew in track order and
/// then decode order. Offsets are relative to the region's start.
struct PrefixedRegion: Equatable, Sendable {
    private(set) var rules: [FramePrefixRule] = []
    private(set) var starts: [Int64] = []
    private(set) var ruleIndices: [UInt16] = []
    private(set) var sourceOffsets: [Int64] = []
    private(set) var storedSizes: [UInt32] = []
    private(set) var length: Int64 = 0

    /// Adds the rule of one more track and returns its index.
    mutating func add(_ rule: FramePrefixRule) throws -> UInt16 {
        guard let index = UInt16(exactly: rules.count) else {
            throw MuxError.unrepresentable("\(rules.count) tracks with a frame prefix")
        }
        rules.append(rule)
        return index
    }

    /// Adds one stored frame and returns where its sample starts.
    mutating func append(rule ruleIndex: UInt16, sourceOffset: Int64, storedSize: UInt32) -> Int64 {
        let start = length
        starts.append(start)
        ruleIndices.append(ruleIndex)
        sourceOffsets.append(sourceOffset)
        storedSizes.append(storedSize)
        length += Int64(rules[Int(ruleIndex)].length) + Int64(storedSize)
        return start
    }

    /// The entry whose bytes contain `offset`.
    func entry(containing offset: Int64) -> Int? {
        var low = 0, high = starts.count
        while low < high {
            let mid = (low + high) / 2
            if starts[mid] <= offset { low = mid + 1 } else { high = mid }
        }
        return low > 0 ? low - 1 : nil
    }
}
