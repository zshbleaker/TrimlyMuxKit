import AVFoundation
import Foundation
import Testing
@testable import TrimlyMuxKit

extension AVFoundationTests {
    @Suite("MuxAsset")
    struct MuxAssetTests {
        private let cache = MuxMovieCache(store: nil, log: .disabled)

        // MARK: What is opened

        @Test("the extension tells the format", arguments: [
            ("mkv", true), ("MKV", true), ("mka", true), ("webm", true), ("WebM", true),
            ("mov", false), ("mp4", false), ("mk3d", false), ("mks", false), ("pcm", false), ("", false),
        ])
        func extensions(pathExtension: String, known: Bool) {
            #expect((MuxFormat(pathExtension: pathExtension) == .matroska) == known)
            #expect(MuxAsset.canOpen(pathExtension: pathExtension) == known)
            #expect(MuxAsset.canOpen(URL(filePath: "/a/clip").appendingPathExtension(pathExtension)) == known)
        }

        @Test("a URL that is no file is left to AVFoundation")
        func remoteURL() throws {
            let url = try #require(URL(string: "https://example.com/clip.mkv"))
            #expect(!MuxAsset.canOpen(url))
            let asset = MuxAsset.make(url: url, cache: cache)
            #expect(asset.url == url)
            #expect(MuxAsset.source(of: asset) == nil)
        }

        @Test("a file of another kind gives a plain asset, with the options")
        func plainAsset() async throws {
            let reader = MuxDataReader(try MKVFixtures.data("h264_bframes_aac.mkv"))
            let movie = try await cache.movie(for: MuxSource(name: "a", format: .matroska) { reader })
            try await withTemporaryDirectory { directory in
                let url = directory.appending(path: "clip.mov")
                try movie.read(0..<movie.contentLength, from: reader).write(to: url)
                let asset = MuxAsset.make(url: url, options: forbidsReferences, cache: cache)
                #expect(asset.url == url)
                #expect(MuxAsset.source(of: asset) == nil)
                #expect(asset.referenceRestrictions == .forbidAll)
                #expect(try await asset.load(.isPlayable))
            }
        }

        /// An option that can be seen on the asset.
        private var forbidsReferences: [String: any Sendable] {
            [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue]
        }

        @Test("an asset of the library knows its source")
        func source() throws {
            let url = MKVFixtures.url("aac_only.mka")
            let asset = MuxAsset.make(url: url, options: forbidsReferences, cache: cache)
            #expect(asset.referenceRestrictions == .forbidAll)
            #expect(asset.url.scheme == MuxAsset.scheme)
            #expect(asset.url.lastPathComponent == "aac_only.mka")
            let source = try #require(MuxAsset.source(of: asset))
            #expect(source.url == url)
            #expect(source.format == .matroska)
            #expect(source.name == "aac_only.mka")
            #expect(MuxAsset.make(url: url, cache: cache).url != asset.url)
        }

        @Test("any name makes a URL", arguments: ["", "a/b\\c?d%e#f:g.mkv", "Ein Film – 映画.mkv", "."])
        func names(name: String) async throws {
            let data = try MKVFixtures.data("aac_only.mka")
            let asset = MuxAsset.make(source: MuxSource(name: name, format: .matroska) { MuxDataReader(data) }, cache: cache)
            #expect(asset.url.scheme == MuxAsset.scheme)
            #expect(try await asset.load(.isPlayable))
        }

        @Test("a stated format counts, not the extension")
        func statedFormat() async throws {
            try await withTemporaryDirectory { directory in
                let url = directory.appending(path: "download.tmp")
                try MKVFixtures.data("h264_flac.mkv").write(to: url)
                let asset = MuxAsset.make(url: url, format: .matroska, cache: cache)
                #expect(try await asset.load(.isPlayable))
            }
        }

        // MARK: Serving

        @Test("a source of one's own plays, also with frames that need bytes in front")
        func customSource() async throws {
            let data = try MKVFixtures.data("prores_pcm.mkv")
            let source = MuxSource(name: "a.mkv", format: .matroska) { MuxDataReader(data) }
            let asset = MuxAsset.make(source: source, cache: cache)
            #expect(MuxAsset.source(of: asset)?.url == nil)
            #expect(try await AssetProbe.decodedVideoFrames(asset) == 60)
            let (rms, frames, _) = try await AssetProbe.audioRMS(asset)
            #expect(rms > 0.07 && rms < 0.11)
            #expect(frames == 96000)
        }

        @MainActor
        @Test("AVPlayer gets ready to play one")
        func player() async throws {
            let item = AVPlayerItem(asset: MuxAsset.make(url: MKVFixtures.url("h264_bframes_aac.mkv"), cache: cache))
            let player = AVPlayer(playerItem: item)
            let deadline = ContinuousClock.now + .seconds(60)
            while item.status == .unknown, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            #expect(item.status == .readyToPlay, "\(String(describing: item.error))")
            withExtendedLifetime(player) {}
        }

        @Test("an error of the reader ends the loading")
        func readerFails() async throws {
            struct Offline: Error {}
            let source = MuxSource(name: "a.mkv", format: .matroska) { throw Offline() }
            await #expect(throws: (any Error).self) {
                _ = try await MuxAsset.make(source: source, cache: cache).load(.tracks)
            }
        }

        // MARK: Lifetime

        @Test("when an asset goes away its reader does too")
        func releasesReader() async throws {
            let data = try MKVFixtures.data("h264_flac.mkv")
            let made = Shared<[WeakReader]>([])
            let source = MuxSource(name: "a.mkv", format: .matroska) {
                let reader = CountingReader(data)
                made.update { $0.append(WeakReader(reader)) }
                return reader
            }
            do {
                let asset = MuxAsset.make(source: source, cache: cache)
                #expect(try await asset.load(.isPlayable))
                #expect(made.value.count == 1)
                #expect(made.value.first?.reader != nil)
            }
            #expect(await eventually { made.value.allSatisfy { $0.reader == nil } })
        }

        @Test("when an asset goes away its scan stops, and the file still opens later")
        func stopsScan() async throws {
            let data = try MKVFixtures.data("prores_pcm.mkv")
            let reader = HoldingReader(data, holdingAt: Int64(data.count / 4))
            let held = MuxSource(
                name: "a.mkv", format: .matroska, identifier: "a", scanGroup: "g", scanWindowSize: 4 << 10
            ) { reader }
            var asset: AVURLAsset? = MuxAsset.make(source: held, cache: cache)
            let loader = try #require(asset?.resourceLoader.delegate as? MuxResourceLoader)
            let loading = Task { [asset] in _ = try await asset?.load(.tracks) }
            #expect(await reader.barrier.isHolding())
            // AVFoundation holds on to an asset while it loads something, and goes on when
            // only the task is cancelled.
            asset?.cancelLoading()
            asset = nil
            await #expect(throws: (any Error).self) { try await loading.value }
            #expect(await eventually { loader.isStopped })
            let readBefore = reader.bytesRead.value
            reader.barrier.release()
            #expect(await eventually { !cache.gate.occupancy(of: "g").isBusy })
            #expect(reader.bytesRead.value - readBefore < data.count / 4, "the scan went on")

            let again = MuxSource(name: "a.mkv", format: .matroska, identifier: "a") { MuxDataReader(data) }
            #expect(try await MuxAsset.make(source: again, cache: cache).load(.isPlayable))
        }
    }
}

// Safety: a weak reference may be read from any thread.
private struct WeakReader: @unchecked Sendable {
    weak var reader: CountingReader?
    init(_ reader: CountingReader) { self.reader = reader }
}
