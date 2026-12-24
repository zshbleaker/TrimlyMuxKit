import AVFoundation
import Testing
@testable import TrimlyMuxKit

extension AVFoundationTests {
    /// Raw PCM through the same doors as Matroska.
    @Suite("PCM assets")
    struct PCMAssetTests {
        private let cache = MuxMovieCache(store: nil, log: .disabled)
        private let format = PCMFormat(encoding: .int24, byteOrder: .big, sampleRate: 48_000, channels: 2)

        @Test("a file plays when its format is stated, whatever its name", arguments: ["take.pcm", "take", "take.wav", "take.mkv"])
        func file(name: String) async throws {
            let source = PCMPattern(format: format).data(frames: 0..<30_000)
            try await withTemporaryDirectory { directory in
                let url = directory.appending(component: name)
                try source.write(to: url)
                let asset = MuxAsset.make(url: url, format: .pcm(format), cache: cache)
                #expect(MuxAsset.source(of: asset)?.format == .pcm(format))
                let (playable, duration) = try await asset.load(.isPlayable, .duration)
                #expect(playable)
                #expect(duration == CMTime(value: 30_000, timescale: 48_000))
                #expect(try await DecodedPCM.read(asset, as: .stored).bytes == source)
            }
        }

        @Test("a source of one's own plays")
        func customSource() async throws {
            let source = PCMPattern(format: format).data(frames: 0..<30_000)
            let asset = MuxAsset.make(source: MuxSource(name: "a", format: .pcm(format)) { MuxDataReader(source) }, cache: cache)
            #expect(try await DecodedPCM.read(asset, as: .stored).bytes == source)
        }

        @MainActor
        @Test("AVPlayer gets ready to play one")
        func player() async throws {
            let reader = PCMPatternReader(pattern: PCMPattern(format: format), length: 6 * 480_000)
            let item = AVPlayerItem(asset: MuxAsset.make(source: MuxSource(name: "a", format: .pcm(format)) { reader }, cache: cache))
            let player = AVPlayer(playerItem: item)
            #expect(await eventually { item.status != .unknown })
            #expect(item.status == .readyToPlay, "\(String(describing: item.error))")
            withExtendedLifetime(player) {}
        }

        @Test("a file that is gone fails to load and says so")
        func missingFile() async throws {
            let source = MuxSource(url: URL(filePath: "/nonexistent/take.pcm"), format: .pcm(format))
            await #expect(performing: { try await cache.movie(for: source) }, throws: {
                ($0 as NSError).domain == NSPOSIXErrorDomain && ($0 as NSError).code == Int(ENOENT)
            })
            await #expect(performing: { try await MuxAsset.make(source: source, cache: cache).load(.duration) }, throws: {
                ($0 as? URLError)?.code == .fileDoesNotExist
            })
        }

        @Test("a format or a file that cannot be used fails to load and says why", arguments: [
            (0, 100, MuxError.invalidPCMFormat("sample rate of 0 Hz"), AVError.fileFormatNotRecognized),
            (48_000, 3, .emptyPCM, .fileFailedToParse),
        ])
        func unusable(sampleRate: Int, byteCount: Int, error: MuxError, code: AVError.Code) async throws {
            let format = PCMFormat(encoding: .int16, sampleRate: sampleRate, channels: 2)
            let source = MuxSource(name: "a", format: .pcm(format)) { MuxDataReader(Data(count: byteCount)) }
            await #expect(throws: error) { try await cache.movie(for: source) }
            let call = BlockingCall { try cache.waitForMovie(for: source) }
            let result = try #require(await call.finished())
            #expect(throws: error) { try result.get() }
            await #expect(performing: { try await MuxAsset.make(source: source, cache: cache).load(.duration) }, throws: {
                ($0 as? AVError)?.code == code
            })
        }
    }
}
