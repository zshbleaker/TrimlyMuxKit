# Serving a movie yourself

Use the virtual movie without ``MuxAsset``, for example behind an HTTP server.

## When you need this

``MuxAsset`` already serves a movie to AVFoundation through a resource loader.
This is for other consumers of byte ranges, and for looking at what a file holds.
For an `AVAssetResourceLoaderDelegate` of your own, see
<doc:CustomSources#A-resource-loader-of-your-own>.

## Read the header, make the movie

```swift
let reader = try MuxFileReader(url: movieURL)
let file = try MatroskaFile(reader: reader)
for track in file.tracks {
    print(track.number, track.kind, track.codecID, track.isPlayable)
}
let index = try file.makeIndex()
let movie = try file.makeMovie(index: index)
```

All of this blocks as long as the reader does, so run it on a thread of your own.
Before AVFoundation opens a VP9 movie made this way, call
``MuxDecoders/registerSupplementalDecoders()``. ``MuxMovieCache`` does that itself.

For raw PCM there is nothing to read:

```swift
let movie = try MuxMovie(pcm: format, byteCount: byteCount)
```

## Keep the index

``MuxMovieCache`` stores indexes for you. Without it, store
``MuxSampleIndex/encoded()`` and make the movie from it the next time:

```swift
let stored = try index.encoded()
if let restored = MuxSampleIndex(encoded: stored) {
    _ = try file.makeMovie(index: restored)
}
```

An index belongs to the file it was made from. The library cannot tell whether a
file changed in a way that keeps its length, so keep something that identifies the
file beside it, such as its modification date.

## Serve byte ranges

Announce ``MuxMovie/contentLength`` bytes of type `com.apple.quicktime-movie` and
accept byte ranges. ``MuxMovie/read(_:from:)`` returns the bytes of a range:

```swift
var offset: Int64 = 0
while offset < movie.contentLength {
    let range = offset..<min(offset + 1 << 20, movie.contentLength)
    try output.write(contentsOf: movie.read(range, from: reader))
    offset = range.upperBound
}
```

Where reading is asynchronous, ``MuxMovie/segments(in:)`` says what a range is
made of: bytes that are in memory, and ranges of the source file.

```swift
func answer(
    _ range: Range<Int64>,
    of movie: MuxMovie,
    fetch: (_ offset: Int64, _ count: Int) async throws -> Data,
    send: (Data) async throws -> Void
) async throws {
    for segment in movie.segments(in: range) {
        switch segment {
        case .bytes(let data):
            try await send(data)
        case .source(let offset, let count):
            try await send(try await fetch(offset, count))
        }
    }
}
```
