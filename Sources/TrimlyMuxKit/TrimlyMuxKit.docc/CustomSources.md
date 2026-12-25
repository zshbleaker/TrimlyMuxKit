# Reading from a source of your own

Play a file from a server, a container or anywhere else that can give you bytes.

## A reader

``MuxByteReader`` has a length and one method, which fills a buffer with the bytes
at an offset. It returns fewer bytes than the buffer holds only at the end of the
file.

The method is synchronous and may block as long as it takes. It may be called from
several threads at once, so do not keep a shared file position. The library calls
it on dispatch queues for an asset and for
``MuxMovieCache/movie(for:policy:progress:)``. Where you call it yourself, through
``MatroskaFile`` or ``MuxMovie/read(_:from:)``, do it on a thread of your own, not
on Swift's cooperative pool.

## A source

A ``MuxSource`` says how to open the reader, and what else you know about the
file:

| | What it is for |
| --- | --- |
| `name` | The end of the asset's URL, and for a log handler. It decides nothing. |
| `identifier` | Finds the movie in memory without reading the file again. |
| `modificationDate` | A cached index is not used once it has changed. |
| `scanGroup` | Files of one group, such as one server, are scanned one at a time. |
| `scanWindowSize` | How much a scan reads at once. Larger suits a long round trip. |

``MuxAsset/make(source:options:cache:)`` makes an asset of it.

## A file on an SMB server

The package in `Examples/SMBPlayer` reads files of an SMB share with
[TrimlySMBKit](https://github.com/zshbleaker/TrimlySMBKit). Its
`SMBFileReader.swift` can be copied into an app. The server's reads are
asynchronous and a ``MuxByteReader`` blocks, so the reader starts a task and waits
for it:

```swift
public nonisolated final class SMBFileReader: MuxByteReader {
    private let file: SMBFile
    private let priority: SMBPriority

    public var length: Int64 { file.size }

    public init(_ file: SMBFile, priority: SMBPriority = .playback) {
        self.file = file
        self.priority = priority
    }

    public func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int {
        guard offset >= 0 else { throw SMBError(.failed, posixCode: EINVAL) }
        var filled = 0
        // `SMBFile.read` returns all of a range inside the file or throws, so one
        // round does it. The loop is what `MuxByteReader` asks of any source: fewer
        // bytes than the buffer holds only at the end of the file.
        while filled < buffer.count, offset + Int64(filled) < file.size {
            let start = offset + Int64(filled)
            let range = start..<(start + Int64(buffer.count - filled))
            let data = try Self.wait { [file, priority] in
                try await file.read(range, priority: priority)
            }
            if data.isEmpty { break }
            data.withUnsafeBytes { bytes in
                UnsafeMutableRawBufferPointer(rebasing: buffer[filled...]).copyMemory(from: bytes)
            }
            filled += data.count
        }
        return filled
    }

    /// Runs `operation` in a task and blocks the calling thread until it is done. The
    /// time limits of `SMBConfiguration` end a read that the server does not answer.
    private static func wait<T: Sendable>(
        for operation: @escaping @Sendable () async throws -> T
    ) throws -> T {
        let outcome = Outcome<T>()
        let done = DispatchSemaphore(value: 0)
        Task {
            do {
                let value = try await operation()
                outcome.result.withLock { $0 = .success(value) }
            } catch {
                outcome.result.withLock { $0 = .failure(error) }
            }
            done.signal()
        }
        done.wait()
        return try outcome.result.withLock { $0! }.get()
    }

    private final class Outcome<T: Sendable>: Sendable {
        let result = Mutex<Result<T, any Error>?>(nil)
    }
}
```

Waiting for a task like this is safe only because the thread that waits is not one
of the cooperative pool, which the task needs to go on. The same applies to your
own code: if all threads of the pool are blocked, for example in
`copyNextSampleBuffer()` calls made from tasks, no read finishes.

The source of an open file, with a line for each choice:

```swift
public static func source(
    for file: SMBFile, format: MuxFormat, server: String, priority: SMBPriority = .playback
) -> MuxSource {
    MuxSource(
        // For the asset's URL and for a log handler.
        name: file.path.name,
        format: format,
        // Finds the movie of this file in memory again without reading anything.
        identifier: "smb://\(server)/\(file.path)",
        // A cached index is not used once the file has changed.
        modificationDate: file.item.modificationDate,
        // One scan at a time for each server, as two would share the link.
        scanGroup: "smb://\(server)",
        // A scan waits a round trip for each window, so a large one fills more of
        // the link than the 256 KB that suit a disk.
        scanWindowSize: 1 << 20
    ) {
        SMBFileReader(file, priority: priority)
    }
}
```

## A resource loader of your own

``MuxAsset`` answers AVFoundation on a queue of its own, where reading blocks. If
your app already delivers bytes when they arrive, such as through a network layer
with its own cache, priorities and read-ahead, keep that and write the
`AVAssetResourceLoaderDelegate` yourself. The library makes the movie, your loader
serves it. The program `Snippets/LoadAMovie.swift` is a complete one that never
blocks.

Make the movie with a ``MuxMovieCache``, which scans with a ``MuxSource`` and keeps
the index, or with ``MuxMovie/init(pcm:byteCount:)`` for raw PCM. Then give an
asset a URL of a scheme of your own, so that AVFoundation asks your delegate for
everything:

```swift
// The scan reads with a reader that may block, such as one for the same server.
let movie = try await MuxMovieCache.shared.movie(for: MuxSource(url: movieURL, format: .matroska))

let loader = MovieLoader(movie: movie, file: try RemoteFile(url: movieURL))
// A scheme that AVFoundation does not know, so that it asks the delegate.
let asset = AVURLAsset(url: URL(string: "loadamovie://asset/movie.mov")!)
// AVFoundation holds the delegate weakly: keep it as long as you use the asset.
asset.resourceLoader.setDelegate(loader, queue: loader.queue)
```

AVFoundation first asks what it is dealing with. It is a QuickTime movie, as long
as the movie and not as long as your file:

```swift
if let info = loadingRequest.contentInformationRequest {
    info.contentType = AVFileType.mov.rawValue
    info.contentLength = movie.contentLength
    info.isByteRangeAccessSupported = true
}
```

Then it asks for ranges of the movie, and every offset of a request is one of the
movie. ``MuxMovie/segments(in:)`` takes a range apart into bytes that are in
memory, which you answer at once, and ranges of your file, which you answer when
they are there. ``MuxMovie/sourceOffset(at:)`` is for the rest of your app, which
knows the file and not the movie: it says where in the file a position of the
movie is read from, to aim a read-ahead, to protect what is being read from
eviction, or to show what is buffered. For bytes that are in memory it gives the
position in the file that comes next, so 0 for the header.

```swift
// The request is at `offset` of the movie. Whatever fetches and caches the file
// thinks in offsets of the file.
file.readAhead(from: movie.sourceOffset(at: offset))
switch movie.segments(in: offset..<min(end, offset + Self.sliceLength)).first {
case .bytes(let bytes)?:
    respond(id, with: bytes)
case .source(let start, let count)?:
    file.read(at: start, count: count, on: queue) { [weak self] result in
        switch result {
        case .success(let bytes): self?.respond(id, with: bytes)
        case .failure(let error): self?.finish(id, error: error)
        }
    }
case nil:
    finish(id)
}
```

The range that a stretch of the movie comes from is not a range of the file of the
same length: the samples of one track can lie far apart. So ask
``MuxMovie/segments(in:)`` what to read, and do not add a length to
``MuxMovie/sourceOffset(at:)``.

Some things to keep in mind:

- A request can ask for everything to the end. Answer it in slices, and forget it
  when the delegate is told that it is cancelled. What arrives for it later is
  dropped.
- `isEntireLengthAvailableOnDemand` on the content information request says that
  any range can be had at once. AVFoundation then asks shortly before it needs the
  bytes and keeps little ahead, so a late answer stalls the picture. Set it only if
  your source is quick or you buffer yourself.
- ``MuxMovie/contentLength`` and the movie belong to the file as it was scanned. If
  the file changes, make them anew.

## Errors

An error that your reader throws is passed on as it is by
``MuxMovieCache/movie(for:policy:progress:)``. A scan stops between two clusters
of the file at the earliest, so a read in progress is not interrupted. To end one,
let the reader throw ``MuxError/cancelled``. If other calls share that scan, they
begin it anew with their own readers.

A task that is cancelled gets a `CancellationError` from that method. It gets
``MuxError/cancelled`` only if it was not cancelled and the reader threw it.
