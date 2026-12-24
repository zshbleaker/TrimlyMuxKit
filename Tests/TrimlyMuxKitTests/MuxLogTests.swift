import AVFoundation
import Foundation
import Testing
@testable import TrimlyMuxKit

@Suite("Logging")
struct MuxLogTests {
    private final class Messages: Sendable {
        private let storage = Shared<[MuxLog.Message]>([])
        var all: [MuxLog.Message] { storage.value }
        func log(_ minimumLevel: MuxLog.Level) -> MuxLog {
            MuxLog(minimumLevel: minimumLevel) { [storage] message in storage.update { $0.append(message) } }
        }
        func contains(_ text: String) -> Bool { all.contains { $0.text.contains(text) } }
    }

    @Test("messages below the minimum level are neither written nor built")
    func minimumLevel() {
        let messages = Messages()
        let log = messages.log(.warning)
        var built = 0
        func text() -> String {
            built += 1
            return "text"
        }
        for level in [MuxLog.Level.debug, .info, .warning, .error] { log.log(level, nil, text()) }
        #expect(messages.all.map(\.level) == [.warning, .error])
        #expect(built == 2)
        MuxLog.disabled.log(.error, nil, text())
        #expect(built == 2)
        #expect([MuxLog.Level.error, .debug, .warning, .info].sorted() == [.debug, .info, .warning, .error])
        #expect(MuxLog.system.minimumLevel == .info)
    }

    @Test("a cache says what it does, and which source it is about, without its name in the text")
    func messages() async throws {
        let messages = Messages()
        try await withTemporaryDirectory { directory in
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appending(path: "secret holiday.mkv")
            try MKVFixtures.data("prores_pcm.mkv").write(to: url)
            let store = MuxFileIndexStore(directory: directory.appending(path: "indexes"))
            let file = MuxSource(url: url, format: .matroska)
            for _ in 0..<2 { _ = try await MuxMovieCache(store: store, log: messages.log(.debug)).movie(for: file) }
            #expect(messages.contains("indexed in "))
            #expect(messages.contains("header "))
            #expect(messages.contains("index from the store"))
            #expect(messages.contains("VP9 decoder available"))
            #expect(messages.contains("%"))

            // Errors of the system name the file. The log must not.
            struct Failing: MuxIndexStore {
                let url: URL
                var error: CocoaError { CocoaError(.fileReadNoPermission, userInfo: [NSFilePathErrorKey: url.path]) }
                func load(key: String) throws -> Data? { throw error }
                func save(_ data: Data, key: String) throws { throw error }
                func remove(key: String) throws { throw error }
            }
            _ = try await MuxMovieCache(store: Failing(url: url), log: messages.log(.debug)).movie(for: file)
            #expect(messages.contains("\(NSCocoaErrorDomain) 257"))
            try FileManager.default.removeItem(at: url)
            let gone = MuxAsset.make(source: file, cache: MuxMovieCache(store: nil, log: messages.log(.debug)))
            await #expect(throws: (any Error).self) { _ = try await gone.load(.tracks) }
            #expect(messages.contains("cannot be opened: \(NSPOSIXErrorDomain) 2"))

            for message in messages.all {
                #expect(!message.text.contains("secret") && !message.text.contains("/"), "\(message.text)")
                if message.text.hasPrefix("[") {
                    #expect(message.text.hasPrefix("[\(file.logID)] "))
                    #expect(message.sourceName == "secret holiday.mkv")
                } else {
                    #expect(message.sourceName == nil)
                }
            }
        }
    }

    @Test("tracks that are left out are named by their codec")
    func skippedTracks() async throws {
        // An MP3 track that plays, and one of a codec that nothing decodes.
        let other = EBMLBytes.element(EBMLID.trackEntry,
            EBMLBytes.uint(EBMLID.trackNumber, 2) + EBMLBytes.uint(EBMLID.trackType, 2) + EBMLBytes.string(EBMLID.codecID, "A_DTS"))
        let first = EBMLBytes.element(EBMLID.trackEntry,
            EBMLBytes.uint(EBMLID.trackNumber, 1) + EBMLBytes.uint(EBMLID.trackType, 2) + EBMLBytes.string(EBMLID.codecID, "A_MPEG/L3")
                + EBMLBytes.element(EBMLID.audio, EBMLBytes.float(EBMLID.samplingFrequency, 48000) + EBMLBytes.uint(EBMLID.channels, 2)))
        let data = EBMLBytes.file(
            EBMLBytes.element(EBMLID.tracks, first + other) + EBMLBytes.cluster(timestamp: 0, EBMLBytes.simpleBlock())
        )
        let messages = Messages()
        let cache = MuxMovieCache(store: nil, log: messages.log(.info))
        _ = try await cache.movie(for: MuxSource(name: "a", format: .matroska) { MuxDataReader(data) })
        #expect(messages.contains("#2 A_DTS"))
    }

    @Test("the log of a cache can be changed")
    func setting() async throws {
        let messages = Messages()
        let cache = MuxMovieCache(store: nil, log: .disabled)
        cache.log = messages.log(.info)
        _ = try await cache.movie(for: MuxSource(url: MKVFixtures.url("aac_only.mka"), format: .matroska))
        #expect(messages.contains("indexed in "))
    }
}
