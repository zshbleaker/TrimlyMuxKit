import Foundation

/// The ids of the elements this library reads.
///
/// Matroska is EBML all the way down. An element is an id (a variable-length
/// integer that keeps its length marker), a size (one without it) and the data. A
/// size whose value bits are all ones is unknown, which only Segment and Cluster
/// may use.
enum EBMLID {
    static let ebml: UInt32 = 0x1A45_DFA3
    static let docType: UInt32 = 0x4282
    static let segment: UInt32 = 0x1853_8067
    static let seekHead: UInt32 = 0x114D_9B74
    static let seek: UInt32 = 0x4DBB
    static let seekID: UInt32 = 0x53AB
    static let seekPosition: UInt32 = 0x53AC
    static let info: UInt32 = 0x1549_A966
    static let timestampScale: UInt32 = 0x2A_D7B1
    static let duration: UInt32 = 0x4489
    static let dateUTC: UInt32 = 0x4461
    static let title: UInt32 = 0x7BA9
    static let tracks: UInt32 = 0x1654_AE6B
    static let trackEntry: UInt32 = 0xAE
    static let trackNumber: UInt32 = 0xD7
    static let trackUID: UInt32 = 0x73C5
    static let trackType: UInt32 = 0x83
    static let flagEnabled: UInt32 = 0xB9
    static let flagDefault: UInt32 = 0x88
    static let flagForced: UInt32 = 0x55AA
    static let defaultDuration: UInt32 = 0x23_E383
    static let name: UInt32 = 0x536E
    static let language: UInt32 = 0x22_B59C
    static let languageBCP47: UInt32 = 0x22_B59D
    static let codecID: UInt32 = 0x86
    static let codecPrivate: UInt32 = 0x63A2
    static let codecDelay: UInt32 = 0x56AA
    static let seekPreRoll: UInt32 = 0x56BB
    static let video: UInt32 = 0xE0
    static let flagInterlaced: UInt32 = 0x9A
    static let fieldOrder: UInt32 = 0x9D
    static let pixelWidth: UInt32 = 0xB0
    static let pixelHeight: UInt32 = 0xBA
    static let pixelCropBottom: UInt32 = 0x54AA
    static let pixelCropTop: UInt32 = 0x54BB
    static let pixelCropLeft: UInt32 = 0x54CC
    static let pixelCropRight: UInt32 = 0x54DD
    static let displayWidth: UInt32 = 0x54B0
    static let displayHeight: UInt32 = 0x54BA
    static let displayUnit: UInt32 = 0x54B2
    static let colour: UInt32 = 0x55B0
    static let matrixCoefficients: UInt32 = 0x55B1
    static let range: UInt32 = 0x55B9
    static let transferCharacteristics: UInt32 = 0x55BA
    static let primaries: UInt32 = 0x55BB
    static let maxCLL: UInt32 = 0x55BC
    static let maxFALL: UInt32 = 0x55BD
    static let masteringMetadata: UInt32 = 0x55D0
    static let primaryRChromaticityX: UInt32 = 0x55D1
    static let primaryRChromaticityY: UInt32 = 0x55D2
    static let primaryGChromaticityX: UInt32 = 0x55D3
    static let primaryGChromaticityY: UInt32 = 0x55D4
    static let primaryBChromaticityX: UInt32 = 0x55D5
    static let primaryBChromaticityY: UInt32 = 0x55D6
    static let whitePointChromaticityX: UInt32 = 0x55D7
    static let whitePointChromaticityY: UInt32 = 0x55D8
    static let luminanceMax: UInt32 = 0x55D9
    static let luminanceMin: UInt32 = 0x55DA
    static let audio: UInt32 = 0xE1
    static let samplingFrequency: UInt32 = 0xB5
    static let outputSamplingFrequency: UInt32 = 0x78B5
    static let channels: UInt32 = 0x9F
    static let bitDepth: UInt32 = 0x6264
    static let contentEncodings: UInt32 = 0x6D80
    static let contentEncoding: UInt32 = 0x6240
    static let contentEncodingOrder: UInt32 = 0x5031
    static let contentEncodingScope: UInt32 = 0x5032
    static let contentEncodingType: UInt32 = 0x5033
    static let contentCompression: UInt32 = 0x5034
    static let contentCompAlgo: UInt32 = 0x4254
    static let contentCompSettings: UInt32 = 0x4255
    static let contentEncryption: UInt32 = 0x5035
    static let cluster: UInt32 = 0x1F43_B675
    static let timestamp: UInt32 = 0xE7
    static let simpleBlock: UInt32 = 0xA3
    static let blockGroup: UInt32 = 0xA0
    static let block: UInt32 = 0xA1
    static let blockDuration: UInt32 = 0x9B
    static let referenceBlock: UInt32 = 0xFB
    static let discardPadding: UInt32 = 0x75A2
    static let cues: UInt32 = 0x1C53_BB6B
    static let cuePoint: UInt32 = 0xBB
    static let cueTime: UInt32 = 0xB3
    static let cueTrackPositions: UInt32 = 0xB7
    static let cueTrack: UInt32 = 0xF7
    static let cueClusterPosition: UInt32 = 0xF1
    static let tags: UInt32 = 0x1254_C367
    static let chapters: UInt32 = 0x1043_A770
    static let attachments: UInt32 = 0x1941_A469
    static let void: UInt32 = 0xEC

    /// Segment children. Inside an unknown-size Cluster, meeting one of these
    /// is how the cluster's end is found.
    static let topLevel: Set<UInt32> = [
        seekHead, info, tracks, cluster, cues, tags, chapters, attachments,
    ]
}

/// One element header as read from the file.
struct EBMLElementHeader: Equatable, Sendable {
    let id: UInt32
    /// Absolute offset of the first ID byte.
    let offset: Int64
    /// Absolute offset of the first data byte.
    let dataOffset: Int64
    /// Data size in bytes, `nil` when unknown.
    let size: Int64?

    var dataEnd: Int64? { size.map { dataOffset + $0 } }
}

/// Reads variable-length integers, element headers and values.
enum EBML {
    /// Reads a vint from `bytes` at `index`. `keepMarker` is true for IDs.
    /// Returns the value, its byte length, and whether it was the reserved
    /// all-ones "unknown" value.
    static func readVint(
        _ bytes: UnsafeRawBufferPointer,
        at index: Int,
        keepMarker: Bool
    ) -> (value: UInt64, length: Int, isUnknown: Bool)? {
        guard index < bytes.count else { return nil }
        let first = bytes[index]
        guard first != 0 else { return nil }
        let length = first.leadingZeroBitCount + 1
        guard length <= 8, index + length <= bytes.count else { return nil }
        let markerMask: UInt8 = 0x80 >> (length - 1)
        var value = UInt64(keepMarker ? first : first & ~markerMask)
        var allOnes = (first & (markerMask &- 1)) == (markerMask &- 1)
        for i in 1..<length {
            let byte = bytes[index + i]
            value = (value << 8) | UInt64(byte)
            if byte != 0xFF { allOnes = false }
        }
        return (value, length, !keepMarker && allOnes)
    }

    /// Reads an element header at `offset`. Throws `.truncated` when the file
    /// ends before the header does.
    static func readHeader(_ reader: any MuxByteReader, at offset: Int64) throws -> EBMLElementHeader {
        try reader.withBytes(at: offset, count: 12) { raw -> EBMLElementHeader in
            guard let id = readVint(raw, at: 0, keepMarker: true) else {
                if raw.count < 4 { throw MuxError.truncated(offset: offset) }
                throw MuxError.malformed("bad element id at \(offset)")
            }
            guard let size = readVint(raw, at: id.length, keepMarker: false) else {
                if raw.count < id.length + 8 { throw MuxError.truncated(offset: offset) }
                throw MuxError.malformed("bad element size at \(offset)")
            }
            return EBMLElementHeader(
                id: UInt32(truncatingIfNeeded: id.value),
                offset: offset,
                dataOffset: offset + Int64(id.length + size.length),
                size: size.isUnknown ? nil : Int64(size.value)
            )
        }
    }

    /// Visits the children of a fully-known element whose data is in memory.
    static func forEachChild(
        of data: Data,
        baseOffset: Int64 = 0,
        _ body: (_ id: UInt32, _ payload: Data, _ absoluteOffset: Int64) throws -> Void
    ) throws {
        try data.withUnsafeBytes { raw in
            var index = 0
            while index < raw.count {
                guard let id = readVint(raw, at: index, keepMarker: true),
                      let size = readVint(raw, at: index + id.length, keepMarker: false)
                else { throw MuxError.malformed("bad child header at \(baseOffset + Int64(index))") }
                let start = index + id.length + size.length
                // An unknown-size child only happens in damaged headers: take
                // the rest of the parent.
                let length = size.isUnknown ? raw.count - start : Int(clamping: size.value)
                guard start <= raw.count, length <= raw.count - start else {
                    throw MuxError.malformed("child overruns parent at \(baseOffset + Int64(index))")
                }
                let payload = Data(raw[start..<(start + length)])
                try body(UInt32(truncatingIfNeeded: id.value), payload, baseOffset + Int64(start))
                index = start + length
            }
        }
    }

    static func uint(_ data: Data) -> UInt64 {
        data.prefix(8).reduce(0) { ($0 << 8) | UInt64($1) }
    }

    /// An unsigned value that has to fit `Int64` (times, positions); `nil`
    /// when the file holds more.
    static func int64(_ data: Data) -> Int64? {
        Int64(exactly: uint(data))
    }

    /// A small count or dimension, clamped to `limit`.
    static func clampedInt(_ data: Data, limit: Int) -> Int {
        Int(clamping: min(uint(data), UInt64(limit)))
    }

    static func int(_ data: Data) -> Int64 {
        guard let first = data.first else { return 0 }
        var value: Int64 = first & 0x80 != 0 ? -1 : 0
        for byte in data.prefix(8) { value = (value << 8) | Int64(byte) }
        return value
    }

    static func float(_ data: Data) -> Double {
        switch data.count {
        case 4: Double(Float(bitPattern: UInt32(truncatingIfNeeded: uint(data))))
        case 8: Double(bitPattern: uint(data))
        default: 0
        }
    }

    static func string(_ data: Data) -> String {
        let trimmed = data.prefix { $0 != 0 }
        return String(decoding: trimmed, as: UTF8.self)
    }
}
