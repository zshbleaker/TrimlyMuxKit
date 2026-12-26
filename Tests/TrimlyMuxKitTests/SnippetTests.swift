import AVFoundation
import Foundation
import Testing
@testable import TrimlyMuxKit

private let root: URL = {
    var url = URL(filePath: #filePath)
    for _ in 0..<3 { url.deleteLastPathComponent() } // the target, Tests, the package
    return url
}()

/// The code that the README and the documentation show is code that compiles.
@Suite("Code in the documentation")
struct DocumentationCodeTests {
    /// Programs that `swift build` or the example package compile.
    static let sources = [
        "Snippets/PlayMatroskaWithAVPlayer.swift", "Snippets/OpenRawPCM.swift", "Snippets/IndexAndCache.swift",
        "Snippets/ServeAMovie.swift", "Snippets/LoadAMovie.swift", "Examples/SMBPlayer/Sources/SMBFileSource/SMBFileReader.swift",
        "Examples/SMBPlayer/Sources/SMBPlayer/SMBPlayer.swift",
    ]

    static let documents = ["README.md"]
        + ((try? FileManager.default.contentsOfDirectory(atPath: root.appending(path: "Sources/TrimlyMuxKit/TrimlyMuxKit.docc").path)) ?? [])
            .filter { $0.hasSuffix(".md") }.sorted().map { "Sources/TrimlyMuxKit/TrimlyMuxKit.docc/\($0)" }

    /// The lines without their indentation, which differs between a block and its source.
    private static func lines(_ text: some StringProtocol) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// The Swift blocks of a Markdown file, without the manifest that shows how to
    /// depend on the package.
    private static func blocks(of document: String) throws -> [[String]] {
        var blocks: [[String]] = []
        var block: [String]?
        for line in try lines(String(contentsOf: root.appending(path: document), encoding: .utf8)) {
            if line == "```swift" {
                block = []
            } else if line == "```", let finished = block {
                if !finished.contains(where: { $0.contains(".package(url:") }) { blocks.append(finished) }
                block = nil
            } else {
                block?.append(line)
            }
        }
        return blocks
    }

    @Test("every block of Swift is part of a program", arguments: documents)
    func blocksAreCompiled(document: String) throws {
        let sources = try Self.sources.map { try Self.lines(String(contentsOf: root.appending(path: $0), encoding: .utf8)) }
        for block in try Self.blocks(of: document) {
            let isFound = sources.contains { source in
                source.indices.contains { source[$0...].starts(with: block) }
            }
            #expect(isFound, "\(document) shows code that is in no program:\n\(block.joined(separator: "\n"))")
        }
    }

    @Test("the documents do show code")
    func showsCode() throws {
        #expect(Self.documents.count > 5)
        #expect(try Self.documents.flatMap(Self.blocks).count > 10)
    }
}

#if os(macOS)
extension AVFoundationTests {
    /// The programs in `Snippets`, run on the fixtures.
    @Suite("Snippets", .timeLimit(.minutes(5)))
    struct SnippetTests {
        private final class Marker {}

        /// Runs a snippet with `home` as the user's home, so that the index it keeps
        /// does not end up in the real `Caches`.
        private func run(_ name: String, _ arguments: [String], home: URL) async throws -> String {
            // SwiftPM builds snippets along with the tests, into the same folder.
            let products = Bundle(for: Marker.self).bundleURL.deletingLastPathComponent()
            let process = Process(), output = Pipe()
            process.executableURL = products.appending(path: name)
            process.arguments = arguments
            process.environment = ProcessInfo.processInfo.environment
                .merging(["CFFIXED_USER_HOME": home.path]) { _, new in new }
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
                DispatchQueue.global().asyncAfter(deadline: .now() + 120) {
                    if process.isRunning { process.terminate() }
                }
            }
            let printed = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            #expect(status == 0, "\(name): \(printed)")
            return printed
        }

        // The player clock can advance past the end before the poll observes it.
        // The snippet prints tenths of a second.
        private func reachedEnd(_ output: String) -> Bool {
            output.split(separator: "\n").contains { $0 == "played 2.0 s" || $0 == "played 2.1 s" }
        }

        @Test("PlayMatroskaWithAVPlayer plays a file to its end")
        func play() async throws {
            try await withTemporaryDirectory { home in
                let indexed = try await run("PlayMatroskaWithAVPlayer", [MKVFixtures.url("h264_bframes_aac.mkv").path], home: home)
                #expect(indexed.contains("indexing 100 %"), "\(indexed)")
                #expect(reachedEnd(indexed), "\(indexed)")
                // A virtual machine has no VP9 decoder.
                let name = MuxDecoders.decodesVP9 ? "vp9_opus.webm" : "h264_bframes_aac.mkv"
                let direct = try await run("PlayMatroskaWithAVPlayer", ["--no-index", MKVFixtures.url(name).path], home: home)
                #expect(reachedEnd(direct), "\(direct)")
            }
        }

        @Test("OpenRawPCM writes three files with the same samples, and a part of them")
        func rawPCM() async throws {
            try await withTemporaryDirectory { directory in
                let format = PCMFormat(encoding: .int16, sampleRate: 48_000, channels: 2)
                let samples = PCMPattern(format: format).data(frames: 0..<48_000)
                let url = directory.appending(path: "take.pcm")
                try samples.write(to: url)
                let printed = try await run("OpenRawPCM", [url.path, directory.path], home: directory)
                #expect(printed.contains("1.00 s"), "\(printed)")
                for name in ["exported.wav", "converted.wav", "streamed.wav"] {
                    let asset = AVURLAsset(url: directory.appending(path: name))
                    expectSame(try await DecodedPCM.read(asset, as: .stored).bytes, samples, name)
                }
                // From 151/600 s on, for 301/600 s.
                let clip = AVURLAsset(url: directory.appending(path: "clip.wav"))
                expectSame(try await DecodedPCM.read(clip, as: .stored).bytes, PCMPattern(format: format).data(frames: 12_080..<36_160))
            }
        }

        @Test("IndexAndCache makes a thumbnail only once there is an index")
        func cache() async throws {
            try await withTemporaryDirectory { directory in
                let indexes = directory.appending(path: "indexes")
                let printed = try await run(
                    "IndexAndCache", [MKVFixtures.url("h264_bframes_aac.mkv").path, indexes.path], home: directory
                )
                #expect(printed.contains("thumbnail before indexing: false"), "\(printed)")
                #expect(printed.contains("thumbnail after indexing: true"), "\(printed)")
                #expect(try FileManager.default.contentsOfDirectory(atPath: indexes.path).count == 1)
            }
        }

        /// ProRes, whose frames are put together from bytes in memory and bytes of the file.
        @Test("LoadAMovie answers AVFoundation from a file whose bytes arrive later")
        func load() async throws {
            try await withTemporaryDirectory { directory in
                let movie = directory.appending(path: "loaded.mov")
                let printed = try await run("LoadAMovie", [MKVFixtures.url("prores_pcm.mkv").path, movie.path], home: directory)
                #expect(printed.contains("exported"), "\(printed)")
                let exported = AVURLAsset(url: movie)
                #expect(try await AssetProbe.decodedVideoFrames(exported) == 60)
                let source = MuxAsset.make(url: MKVFixtures.url("prores_pcm.mkv"), cache: MuxMovieCache(store: nil))
                let expected = try await AssetProbe.decodedAudioFrames(source)
                #expect(try await AssetProbe.decodedAudioFrames(exported) == expected)
            }
        }

        @Test("ServeAMovie serves a movie that AVFoundation reads")
        func serve() async throws {
            try await withTemporaryDirectory { directory in
                let movie = directory.appending(path: "served.mov")
                let printed = try await run("ServeAMovie", [MKVFixtures.url("prores_pcm.mkv").path, movie.path], home: directory)
                #expect(printed.contains("V_PRORES"), "\(printed)")
                #expect(try await AssetProbe.decodedVideoFrames(AVURLAsset(url: movie)) == 60)
            }
        }
    }
}
#endif
