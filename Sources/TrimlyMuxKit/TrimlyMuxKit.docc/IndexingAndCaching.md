# Indexing and caching

The first opening of a Matroska file scans it. Show how far that is, stop it, and
decide where the result is kept.

## Why there is a scan

A QuickTime header lists where every frame is. A Matroska file has no such list,
so the library reads through the file once and notes it: an index, a
``MuxSampleIndex``. From an index the movie is made in a moment.

The scan reads block headers from start to end and skips what it can of the
frames, so it takes about as long as reading the file does. Raw PCM needs none.

## Index first, with progress

``MuxMovieCache/movie(for:policy:progress:)`` scans if it has to. The asset that
you make afterwards, with the same cache, opens at once:

```swift
let source = MuxSource(url: movieURL, format: .matroska)
_ = try await MuxMovieCache.shared.movie(for: source) { fraction in
    print("indexing \(Int(fraction * 100)) %")
}
let asset = MuxAsset.make(source: source)   // Opens at once.
```

The progress handler is called on any thread. It is not called when there is
nothing to scan.

Cancel the task to stop the scan. The call then throws `CancellationError`:

```swift
let indexing = Task {
    try await cache.movie(for: source) { fraction in
        print("indexing \(Int(fraction * 100)) %")
    }
}
// Cancel the task to stop the scan: `indexing.cancel()`.
let movie = try await indexing.value
```

Callers that ask for the same file share one scan. All of them hear its progress,
and it stops when all of them have given up. The scan reads with the reader of the
call that began it. If that reader throws ``MuxError/cancelled``, the other calls
begin the scan anew with their own readers. Files of the same
``MuxSource/scanGroup``, which for local files is the volume, are scanned one
after the other.

## Where the index is kept

``MuxMovieCache/shared`` stores indexes in the directory `TrimlyMuxKit` in the
user's `Caches`. An index of a film of two hours takes 1 to 2 MB. When the indexes
take more than 128 MB, those used longest ago are removed, and so is one that was
not used for 60 days. The system may empty `Caches`, and the file is then scanned
again.

Make a cache of your own to change the place or the limits:

```swift
let store = MuxFileIndexStore(
    directory: directory,
    byteLimit: 32 << 20,            // 32 MB of indexes,
    maximumAge: 7 * 24 * 60 * 60    // each kept for a week after its last use.
)
let cache = MuxMovieCache(store: store, memoryLimit: 16 << 20)
```

A store names its files after the SHA-256 of their key, with the extension
`muxindex`. If a directory of yours already holds indexes under another extension,
pass it as `fileExtension`, and they are found.

Pass it to every call of ``MuxAsset/make(url:format:options:cache:)``. A call
without it uses ``MuxMovieCache/shared``, and then there are two stores. With
`store: nil` the index is not kept beyond the life of the cache.

The cache also keeps movies in memory, 64 MB of them by default. Their headers are
what takes the room, about 8 MB for a film of two hours. The one used last is
kept in any case.

A stored index is found by the length of the file, its modification date and its
header, not by its name. So it survives moving and renaming, and a file that has
changed is scanned again.

## A store of your own

``MuxIndexStore`` has three methods. This one keeps indexes in memory:

```swift
final class MemoryIndexStore: MuxIndexStore {
    private let entries = Mutex<[String: Data]>([:])

    func load(key: String) throws -> Data? { entries.withLock { $0[key] } }
    func save(_ data: Data, key: String) throws { entries.withLock { $0[key] = data } }
    func remove(key: String) throws { entries.withLock { $0[key] = nil } }
}
```

The data is opaque, and an entry that is damaged or of an older version is made
anew, so a store need not check anything.

## Only what is cached

For a list of thumbnails, scanning every file is too much. With
``MuxMovieCache/Policy/cachedOnly`` the call fails instead, and never waits for a
scan:

```swift
func thumbnail(of source: MuxSource, cache: MuxMovieCache) async throws -> CGImage? {
    do {
        _ = try await cache.movie(for: source, policy: .cachedOnly)
    } catch MuxError.indexNotCached {
        return nil
    }
    let generator = AVAssetImageGenerator(asset: MuxAsset.make(source: source, cache: cache))
    return try await generator.image(at: .zero).image
}
```

On iOS, `AVAssetImageGenerator` can refuse VP9 with `AVError.noSourceTrack`
even when playback works. Use `CompressedFrameDecoder.images(asset:at:maximumSize:)`
for flat video. It tries the generator first and falls back to VideoToolbox on
that error. The fallback needs an available decoder and reads the first video
track directly, so it cannot reproduce a video composition.

## Seeing what happens

The cache logs to the unified logging system. To get the messages yourself:

```swift
cache.log = MuxLog(minimumLevel: .debug) { message in
    print(message.text)
}
```

The text of a message holds no path or file name, see ``MuxLog``.
