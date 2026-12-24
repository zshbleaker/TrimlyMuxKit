import Foundation
import Testing

/// The command-line player, run against the fake server.
@Suite("SMBPlayer", .serialized, .timeLimit(.minutes(3)), .enabled(if: FakeServer.isSupported, "needs the fake SMB server"))
struct PlayerTests {
    #if os(macOS)
    /// Runs the player, and returns its exit status and all it printed.
    private func run(_ arguments: [String], port: UInt16, cache: URL) async throws -> (Int32, String) {
        let process = Process(), output = Pipe()
        process.executableURL = Products.directory.appending(path: "SMBPlayer")
        process.arguments = ["--mute", "--cache", cache.path] + arguments
        process.environment = ProcessInfo.processInfo.environment.merging(
            ["SMB_HOST": "127.0.0.1", "SMB_PORT": "\(port)", "SMB_USER": "someone", "SMB_PASSWORD": "not-to-be-seen"]
        ) { _, new in new }
        process.standardOutput = output
        process.standardError = output
        let status = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
                return
            }
            // It gives up by itself; this is for one that never gets that far.
            DispatchQueue.global().asyncAfter(deadline: .now() + 120) {
                if process.isRunning { process.terminate() }
            }
        }
        let printed = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(!printed.contains("not-to-be-seen"))
        return (status, printed)
    }
    #endif

    @Test("plays MKV and WebM to their end, after indexing them", arguments: ["clip.mkv", "clip.webm"])
    func plays(name: String) async throws {
        #if os(macOS)
        let server = try FakeServer(serving: [name: name.hasSuffix("webm") ? Media.webm : Media.mkv])
        defer { server.stop() }
        try await withTemporaryDirectory { cache in
            let (status, printed) = try await run(["share/\(name)"], port: server.port, cache: cache)
            #expect(status == 0, "\(printed)")
            #expect(printed.contains("indexing 100 %"), "\(printed)")
            #expect(printed.contains("played 2.0 s"), "\(printed)")
            #expect(!printed.contains(", 0 video frames"), "\(printed)")
        }
        #endif
    }

    @Test("plays raw PCM in a stated format")
    func playsRawPCM() async throws {
        #if os(macOS)
        try await withTemporaryDirectory { directory in
            let url = directory.appending(path: "take.pcm")
            try Media.makeRawPCM(at: url)
            let server = try FakeServer(serving: ["take.pcm": url])
            defer { server.stop() }
            let (status, printed) = try await run(
                ["--pcm", Media.format, "share/take.pcm"], port: server.port, cache: directory
            )
            #expect(status == 0, "\(printed)")
            #expect(printed.contains("played 1.0 s, 0 video frames"), "\(printed)")
        }
        #endif
    }

    @Test("says why it cannot play", arguments: [
        (["share/missing.mkv"], Int32(1), "The file or folder was not found."),
        (["share/take.bin"], 1, "for a raw PCM file, pass --pcm"),
        (["--password", "x", "share/clip.mkv"], 2, "unknown option --password"),
        (["--pcm", "int16,48000", "share/take.pcm"], 2, "not a PCM format"),
    ])
    func fails(arguments: [String], expected: Int32, message: String) async throws {
        #if os(macOS)
        let server = try FakeServer(serving: [:])
        defer { server.stop() }
        try await withTemporaryDirectory { cache in
            let (status, printed) = try await run(arguments, port: server.port, cache: cache)
            #expect(status == expected, "\(printed)")
            #expect(printed.contains(message), "\(printed)")
        }
        #endif
    }
}
