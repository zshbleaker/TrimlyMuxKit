import Foundation
@testable import TrimlyMuxKit

/// Builds EBML elements with 8-byte sizes, so values of any width fit.
enum EBMLBytes {
    static func element(_ id: UInt32, _ payload: [UInt8]) -> [UInt8] {
        var idBytes = withUnsafeBytes(of: id.bigEndian, Array.init)
        while idBytes.first == 0 { idBytes.removeFirst() }
        let n = UInt64(payload.count)
        let size: [UInt8] = [0x01] + (0..<7).map { UInt8(truncatingIfNeeded: n >> (8 * (6 - $0))) }
        return idBytes + size + payload
    }

    static func uint(_ id: UInt32, _ value: UInt64) -> [UInt8] {
        element(id, withUnsafeBytes(of: value.bigEndian, Array.init))
    }

    static func float(_ id: UInt32, _ value: Double) -> [UInt8] {
        element(id, withUnsafeBytes(of: value.bitPattern.bigEndian, Array.init))
    }

    static func string(_ id: UInt32, _ value: String) -> [UInt8] { element(id, Array(value.utf8)) }

    /// An MP3 track 1 at 48 kHz, stereo, plus `extra` children.
    static func audioTrack(_ extra: [UInt8] = [], audio: [UInt8] = []) -> [UInt8] {
        element(EBMLID.tracks, element(EBMLID.trackEntry,
            uint(EBMLID.trackNumber, 1) + uint(EBMLID.trackType, 2) + string(EBMLID.codecID, "A_MPEG/L3")
                + element(EBMLID.audio, float(EBMLID.samplingFrequency, 48000) + uint(EBMLID.channels, 2) + audio)
                + extra
        ))
    }

    /// A key SimpleBlock for track 1 at `relative` ticks, 16 payload bytes.
    static func simpleBlock(relative: Int16 = 0) -> [UInt8] {
        let rel = UInt16(bitPattern: relative)
        return element(EBMLID.simpleBlock, [0x81, UInt8(rel >> 8), UInt8(rel & 0xFF), 0x80] + [UInt8](repeating: 0xAB, count: 16))
    }

    static func cluster(timestamp: UInt64, _ children: [UInt8]) -> [UInt8] {
        element(EBMLID.cluster, uint(EBMLID.timestamp, timestamp) + children)
    }

    static func file(_ segmentChildren: [UInt8]) -> Data {
        Data(element(EBMLID.ebml, string(EBMLID.docType, "matroska")) + element(EBMLID.segment, segmentChildren))
    }
}
