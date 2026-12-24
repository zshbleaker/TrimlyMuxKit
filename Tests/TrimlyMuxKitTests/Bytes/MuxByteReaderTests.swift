import Foundation
import Testing
@testable import TrimlyMuxKit

/// The read helpers without an allocation (`withBytes`, `withExactBytes`) treat the
/// end of the file exactly as `readData` and `readExactly` do: the scan tells
/// `.truncated` from `.malformed` by how many bytes came back.
@Suite("MuxByteReader helpers")
struct MuxByteReaderTests {
    private let data = Data((0..<100).map { UInt8($0) })

    private func collect(_ reader: MuxDataReader, at offset: Int64, count: Int) throws -> Data {
        try reader.withBytes(at: offset, count: count) { Data($0) }
    }

    @Test("withBytes matches readData, including short reads at EOF and empty reads")
    func withBytesMatchesReadData() throws {
        let reader = MuxDataReader(data)
        for (offset, count) in [(0, 12), (88, 12), (90, 12), (99, 12), (100, 12), (0, 0), (50, -1), (0, 100), (0, 500)] {
            let expected = try reader.readData(at: Int64(offset), count: count)
            #expect(try collect(reader, at: Int64(offset), count: count) == expected, "\(count) at \(offset)")
        }
    }

    @Test("withExactBytes matches readExactly, throwing .truncated for a short read")
    func withExactBytesMatchesReadExactly() throws {
        let reader = MuxDataReader(data)
        #expect(try reader.withExactBytes(at: 10, count: 90) { Data($0) } == data[10..<100])
        #expect(try reader.withExactBytes(at: 3, count: 0) { $0.count } == 0)
        for (offset, count) in [(95, 6), (100, 1), (200, 1)] {
            #expect(throws: MuxError.truncated(offset: Int64(offset))) {
                try reader.withExactBytes(at: Int64(offset), count: count) { _ in () }
            }
        }
    }

    @Test("a slice of other data is read from its own start")
    func slice() throws {
        let reader = MuxDataReader(data[40..<60])
        #expect(reader.length == 20)
        #expect(try reader.readData(at: 0, count: 5) == data[40..<45])
        #expect(try reader.readData(at: 15, count: 50) == data[55..<60])
    }

    @Test("element headers parse and truncate at the end of the file")
    func headerAtEnd() throws {
        // Cluster ID, 1-byte size 0 (the whole file); then a header cut short.
        let full = Data([0x1F, 0x43, 0xB6, 0x75, 0x80])
        let header = try EBML.readHeader(MuxDataReader(full), at: 0)
        #expect(header.id == EBMLID.cluster && header.dataOffset == 5 && header.size == 0)
        #expect(throws: MuxError.truncated(offset: 0)) {
            try EBML.readHeader(MuxDataReader(Data([0x1F, 0x43])), at: 0)
        }
        #expect(throws: MuxError.truncated(offset: 0)) {
            try EBML.readHeader(MuxDataReader(Data([0x1F, 0x43, 0xB6, 0x75])), at: 0)
        }
        #expect(throws: MuxError.self) {
            try EBML.readHeader(MuxDataReader(Data([0x00, 0x00, 0x00, 0x00, 0x00])), at: 0)
        }
    }
}
