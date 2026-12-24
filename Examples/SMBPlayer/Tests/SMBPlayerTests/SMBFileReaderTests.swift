import AVFoundation
import Foundation
import SMBFileSource
import Testing
import TrimlyMuxKit
import TrimlySMBKit

/// One at a time: many asset readers at once stop delivering.
@Suite("SMBFileReader", .serialized, .timeLimit(.minutes(3)), .enabled(if: FakeServer.isSupported, "needs the fake SMB server"))
struct SMBFileReaderTests {
    private func client(_ server: FakeServer) -> SMBClient {
        SMBClient(host: "127.0.0.1", port: server.port, credentials: SMBCredentials(user: "someone", password: "secret"))
    }

    private func cache() -> MuxMovieCache { MuxMovieCache(store: nil, log: .disabled) }

    private func expectSameOverSMB(_ local: URL, as name: String, format: MuxFormat) async throws {
        let server = try FakeServer(serving: [name: local])
        defer { server.stop() }
        let client = client(server)
        defer { client.close() }
        let file = try await client.open(SMBPath("share/\(name)"))

        let source = SMBFileReader.source(for: file, format: format, server: "test")
        let overSMB = try await Decoded.read(MuxAsset.make(source: source, cache: cache()))
        let onDisk = try await Decoded.read(MuxAsset.make(url: local, format: format, cache: cache()))

        #expect(!onDisk.sound.isEmpty)
        #expect(onDisk.frames == (name.hasSuffix(".pcm") ? 0 : 60))
        #expect(overSMB.frames == onDisk.frames)
        #expect(overSMB.picture == onDisk.picture)
        #expect(overSMB.sound == onDisk.sound)
    }

    @Test("an MKV file decodes to the same pictures and samples as on disk")
    func mkv() async throws {
        try await expectSameOverSMB(Media.mkv, as: "clip.mkv", format: .matroska)
    }

    @Test("a WebM file decodes to the same pictures and samples as on disk")
    func webm() async throws {
        try await expectSameOverSMB(Media.webm, as: "clip.webm", format: .matroska)
    }

    @Test("a raw PCM file decodes to the same samples as on disk")
    func rawPCM() async throws {
        try await withTemporaryDirectory { directory in
            let url = directory.appending(path: "take.pcm")
            try Media.makeRawPCM(at: url)
            let format = PCMFormat(encoding: .int24, byteOrder: .big, sampleRate: 48_000, channels: 2)
            try await expectSameOverSMB(url, as: "take.pcm", format: .pcm(format))
        }
    }

    @Test("a read gives fewer bytes than asked for only at the end of the file")
    func end() async throws {
        let server = try FakeServer(serving: ["clip.mkv": Media.mkv])
        defer { server.stop() }
        let client = client(server)
        defer { client.close() }
        let file = try await client.open("share/clip.mkv")
        let reader = SMBFileReader(file)
        let local = try Data(contentsOf: Media.mkv)
        #expect(reader.length == Int64(local.count))

        // On a thread of its own, as the reader blocks.
        let results = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(with: Result {
                    try [Int64(0), reader.length - 10, reader.length, reader.length + 10].map { offset in
                        var bytes = Data(count: 100)
                        let count = try bytes.withUnsafeMutableBytes { try reader.read(into: $0, at: offset) }
                        return bytes.prefix(count)
                    }
                })
            }
        }
        #expect(results == [local.prefix(100), local.suffix(10), Data(), Data()])
    }

    @Test("the file is closed once the source and its assets are gone")
    func closes() async throws {
        let server = try FakeServer(serving: ["clip.mkv": Media.mkv])
        defer { server.stop() }
        let client = client(server)
        defer { client.close() }
        weak var opened: SMBFile?
        do {
            let file = try await client.open("share/clip.mkv")
            opened = file
            let source = SMBFileReader.source(for: file, format: .matroska, server: "test")
            let asset = MuxAsset.make(source: source, cache: cache())
            #expect(try await asset.load(.isPlayable))
        }
        let deadline = ContinuousClock.now + .seconds(30)
        while opened != nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(opened == nil)
    }

    @Test("a file that does not exist gives a clear error")
    func missing() async throws {
        let server = try FakeServer(serving: [:])
        defer { server.stop() }
        let client = client(server)
        defer { client.close() }
        await #expect(performing: { _ = try await client.open("share/missing.mkv") }, throws: {
            ($0 as? SMBError)?.code == .notFound
                && $0.localizedDescription == "The file or folder was not found."
        })
    }

    @Test("an error of the server reaches the caller as it is")
    func readError() async throws {
        // The server fails every read of a file whose name starts with "bad".
        let server = try FakeServer(serving: ["bad.mkv": Media.mkv])
        defer { server.stop() }
        let client = client(server)
        defer { client.close() }
        let file = try await client.open("share/bad.mkv")
        let source = SMBFileReader.source(for: file, format: .matroska, server: "test")
        await #expect(throws: SMBError.self) { _ = try await cache().movie(for: source) }
    }
}
