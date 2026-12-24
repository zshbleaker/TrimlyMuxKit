import Foundation
import Testing
@testable import TrimlyMuxKit

@Suite("MuxFileReader")
struct MuxFileReaderTests {
    @Test("reads any range, up to the end of the file")
    func ranges() throws {
        let data = try MKVFixtures.data("h264_mp3.mkv")
        let reader = try MuxFileReader(url: MKVFixtures.url("h264_mp3.mkv"))
        #expect(reader.length == Int64(data.count))
        #expect(try reader.readData(at: 0, count: 100) == data.prefix(100))
        #expect(try reader.readData(at: 1000, count: 5000) == data.dropFirst(1000).prefix(5000))

        var buffer = [UInt8](repeating: 0, count: 100)
        let count = try buffer.withUnsafeMutableBytes { try reader.read(into: $0, at: reader.length - 10) }
        #expect(count == 10)
        #expect(Data(buffer.prefix(10)) == data.suffix(10))
        #expect(try buffer.withUnsafeMutableBytes { try reader.read(into: $0, at: reader.length + 5) } == 0)
        #expect(try reader.read(into: UnsafeMutableRawBufferPointer(start: nil, count: 0), at: 0) == 0)
        #expect(throws: MuxError.truncated(offset: -1)) {
            try buffer.withUnsafeMutableBytes { try reader.read(into: $0, at: -1) }
        }
    }

    @Test("threads that read at the same time do not disturb each other")
    func concurrentReads() async throws {
        let data = try MKVFixtures.data("prores_pcm.mkv")
        let reader = try MuxFileReader(url: MKVFixtures.url("prores_pcm.mkv"))
        await withTaskGroup(of: Bool.self) { group in
            for task in 0..<8 {
                group.addTask {
                    (0..<200).allSatisfy { step in
                        let offset = (task * 7919 + step * 104_729) % (data.count - 4096)
                        return (try? reader.readData(at: Int64(offset), count: 4096)) == data.subdata(in: offset..<(offset + 4096))
                    }
                }
            }
            for await matches in group { #expect(matches) }
        }
    }

    @Test("the date and the volume are those of the file")
    func facts() async throws {
        try await withTemporaryDirectory { directory in
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let date = Date(timeIntervalSince1970: 1_700_000_000)
            let urls = ["a.mkv", "b.mkv"].map { directory.appending(path: $0) }
            for url in urls {
                try Data([1, 2, 3]).write(to: url)
                try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
            }
            let readers = try urls.map(MuxFileReader.init)
            #expect(readers.map(\.modificationDate) == [date, date])
            #expect(readers[0].volume == readers[1].volume)
            #expect(readers[0].volume.hasPrefix("dev:"))

            // The open file, not the one that has taken its place.
            try Data([4, 5, 6, 7]).write(to: urls[0], options: .atomic)
            #expect(try readers[0].readData(at: 0, count: 10) == Data([1, 2, 3]))
        }
    }

    @Test("a file that is not there, and a URL that is no file, are refused")
    func failures() throws {
        #expect { try MuxFileReader(url: URL(filePath: "/nonexistent/clip.mkv")) } throws: { error in
            let error = error as NSError
            return error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT)
        }
        let remote = try #require(URL(string: "https://example.com/etc/hosts"))
        #expect(throws: CocoaError.self) { try MuxFileReader(url: remote) }
    }
}
