// A cache of your own: where the indexes go, how a scan is watched and stopped, and
// how to make a thumbnail only of a file that has an index.
//
//   swift run IndexAndCache film.mkv cache-directory

import AVFoundation
import Synchronization
import TrimlyMuxKit

/// Keeps indexes wherever you like. This one keeps them in memory.
final class MemoryIndexStore: MuxIndexStore {
    private let entries = Mutex<[String: Data]>([:])

    func load(key: String) throws -> Data? { entries.withLock { $0[key] } }
    func save(_ data: Data, key: String) throws { entries.withLock { $0[key] = data } }
    func remove(key: String) throws { entries.withLock { $0[key] = nil } }
}

/// A thumbnail, or `nil` for a file that would have to be scanned first.
func thumbnail(of source: MuxSource, cache: MuxMovieCache) async throws -> CGImage? {
    do {
        _ = try await cache.movie(for: source, policy: .cachedOnly)
    } catch MuxError.indexNotCached {
        return nil
    }
    let generator = AVAssetImageGenerator(asset: MuxAsset.make(source: source, cache: cache))
    return try await generator.image(at: .zero).image
}

guard CommandLine.arguments.count == 3 else {
    print("usage: IndexAndCache FILE CACHE-DIRECTORY")
    exit(2)
}
let movieURL = URL(filePath: CommandLine.arguments[1])
let directory = URL(filePath: CommandLine.arguments[2], directoryHint: .isDirectory)

let store = MuxFileIndexStore(
    directory: directory,
    byteLimit: 32 << 20,            // 32 MB of indexes,
    maximumAge: 7 * 24 * 60 * 60    // each kept for a week after its last use.
)
let cache = MuxMovieCache(store: store, memoryLimit: 16 << 20)
cache.log = MuxLog(minimumLevel: .debug) { message in
    print(message.text)
}

let source = MuxSource(url: movieURL, format: .matroska)
print("thumbnail before indexing:", try await thumbnail(of: source, cache: cache) != nil)

let indexing = Task {
    try await cache.movie(for: source) { fraction in
        print("indexing \(Int(fraction * 100)) %")
    }
}
// Cancel the task to stop the scan: `indexing.cancel()`.
let movie = try await indexing.value
print(String(format: "duration %.2f s", movie.duration.seconds))
print("thumbnail after indexing:", try await thumbnail(of: source, cache: cache) != nil)

// The same with a store of your own.
let other = MuxMovieCache(store: MemoryIndexStore())
_ = try await other.movie(for: source)
