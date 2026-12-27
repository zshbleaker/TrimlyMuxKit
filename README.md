# TrimlyMuxKit

Use AVFoundation and AVPlayer with formats they cannot open: MKV, WebM and raw
PCM. TrimlyMuxKit is for apps on iOS, macOS, tvOS and visionOS that play,
preview, analyze or export such files. It works while your app runs, without
transcoding and without temporary files. To AVFoundation the file is a QuickTime
movie.

## Quick start

### Play an MKV or WebM file

```swift
let asset = MuxAsset.make(url: movieURL)
let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
player.play()
```

`movieURL` is a file on a local or mounted volume, recognized by its extension.
A later version may recognize more; pass `format:` if you need a fixed list. The asset is an `AVURLAsset`,
so `AVAssetReader`, `AVAssetImageGenerator` and `AVAssetExportSession` work with
it too. For a file that is not Matroska, `MuxAsset.make` returns a plain
`AVURLAsset`.

On iOS, `AVAssetImageGenerator` can refuse VP9 with `AVError.noSourceTrack`
even when playback works. Use `CompressedFrameDecoder.images(asset:at:maximumSize:)`
for flat video. It tries the generator first and falls back to VideoToolbox on
that error. The fallback needs an available decoder and reads the first video
track directly, so it cannot reproduce a video composition.

### Index first, with progress

The first time a Matroska file is opened, all of it is scanned. To show how far
that is, do it before you make the asset:

```swift
let source = MuxSource(url: movieURL, format: .matroska)
_ = try await MuxMovieCache.shared.movie(for: source) { fraction in
    print("indexing \(Int(fraction * 100)) %")
}
let asset = MuxAsset.make(source: source)   // Opens at once.
```

Cancelling the task stops the scan, and the call throws `CancellationError`.
`MuxAsset.make` uses `MuxMovieCache.shared` unless you pass another cache, so an
app with a cache of its own passes it to every `make` call.

### Open raw PCM

A raw PCM file does not say what it holds, so you do:

```swift
let format = PCMFormat(encoding: .int16, sampleRate: 48_000, channels: 2)
let sound = MuxAsset.make(url: rawURL, format: .pcm(format))
let duration = try await sound.load(.duration)
```

### A source of your own

For a file on a server, in a container or anywhere else, conform to
`MuxByteReader`: a length, and a method that fills a buffer with the bytes at an
offset. It is synchronous and may block. The example
[`Examples/SMBPlayer`](Examples/SMBPlayer/README.md) reads files on an SMB share
with [TrimlySMBKit](https://github.com/zshbleaker/TrimlySMBKit). This is the
method of its reader, which hands the server's asynchronous read to the calling
thread:

```swift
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
```

A `MuxSource` around such a reader is what you make an asset of:

```swift
let source = SMBFileReader.source(for: file, format: format, server: server)
let item = AVPlayerItem(asset: MuxAsset.make(source: source, cache: cache))
```

The whole reader is in
[`SMBFileReader.swift`](Examples/SMBPlayer/Sources/SMBFileSource/SMBFileReader.swift).

### A resource loader of your own

A `MuxByteReader` blocks until it has the bytes. If your app already has a way to
deliver them when they arrive, such as a network layer with its own cache,
priorities and read-ahead, write the `AVAssetResourceLoaderDelegate` yourself and
answer from the movie. `MuxMovie.segments(in:)` says what a range of the movie is
made of, bytes in memory and ranges of your file, and
`MuxMovie.sourceOffset(at:)` turns a position in the movie into one in the file:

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

The whole loader, which never blocks, is
[`LoadAMovie.swift`](Snippets/LoadAMovie.swift), and
[Reading from a source of your own](Sources/TrimlyMuxKit/TrimlyMuxKit.docc/CustomSources.md#a-resource-loader-of-your-own)
explains it.

## How it works

A QuickTime movie is a header, which says where every frame is, and the frames.
TrimlyMuxKit makes that header in memory from an index of the source file, and
puts the source file behind it, byte for byte. AVFoundation asks for ranges of
this movie through a resource loader, and the library answers them from the header
and the source. Nothing is converted and nothing is written to disk.

For Matroska, the index comes from one read through the file. For raw PCM it
follows from the format and the length of the file.

## What it plays

| Container | Files |
| --- | --- |
| Matroska | MKV, MKA |
| WebM | WebM |
| Raw PCM | any name, in the format you state |

| Video in Matroska and WebM | Condition |
| --- | --- |
| H.264 | |
| HEVC | |
| ProRes | |
| VP9 | Needs a supplemental decoder of the system, which the library asks for. iOS, tvOS and visionOS offer it from 26.2. Without a decoder for it, VP9 does not play. |
| AV1 | Needs a device that decodes AV1 in hardware. |

| Audio in Matroska and WebM | |
| --- | --- |
| AAC, AC-3, E-AC-3, MP3, MP2 | |
| FLAC, ALAC, PCM (integer and float) | |
| Opus, Vorbis | |

Raw PCM is unsigned 8-bit, signed 16, 24 or 32-bit integer, or 32 or 64-bit
float, little or big-endian, with 1 to 64 channels and interleaved.

Left out of an asset:

- VP8, DTS and Dolby TrueHD tracks, and any codec not listed above.
- Tracks that are compressed on top of their codec, such as with zlib, or
  encrypted. Tracks that only had a few header bytes removed from each frame are
  played.
- Subtitles, chapters and attachments.

A film whose sound cannot be played opens silent. A file whose video cannot be
played does not open, rather than opening as a sound file.

## What to expect

- **The first opening of a Matroska file reads the whole file.** For a long film
  on a slow disk or a server this takes a while. Show
  [progress](#index-first-with-progress).
- **After that the index is cached**, in the directory `TrimlyMuxKit` in your
  app's `Caches`: about 1 to 2 MB for a film of two hours, 128 MB at most, and
  removed after 60 days without use. It still counts when the file is moved or
  renamed. You can choose the place and the limits.
- **A raw PCM file can hold 2³¹ − 1 frames**, about 12 hours at 48 kHz.
- **Big-endian `int32` and `float64` PCM exported to WAV through AVFoundation
  keeps 24 bits.** `PCMConverter` writes a WAV file that keeps them all.
- **A WAV file of more than 4 GB is written as RF64**, which a program that
  knows only plain WAV files does not read.
- **AVFoundation's errors are general**, such as that a file is damaged.
  `MuxMovieCache.movie(for:)` throws the actual one.
- **A Matroska file that is cut off**, or damaged after its header, plays up to
  there.

## What it does not do

- It does not transcode. What the system cannot decode does not play.
- It does not write MKV or WebM files.
- It has no networking. A URL that is not a file URL is left to AVFoundation; for
  a server, write a `MuxByteReader` or
  [a resource loader of your own](#a-resource-loader-of-your-own).
- It does not read Matroska's rotation and projection elements, and does not carry
  over the Dolby Vision configuration that Matroska keeps outside the video
  stream.
- It does not follow a file that is still being written.

## Requirements

- iOS 18, macOS 15, tvOS 18 or visionOS 2, or later.
- A Swift 6.2 toolchain or later.

The package brings its own privacy manifest.

## Installation

With SwiftPM, in `Package.swift`:

```swift
// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MyTool",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/zshbleaker/TrimlyMuxKit", from: "1.2.0"),
    ],
    targets: [
        .executableTarget(
            name: "MyTool",
            dependencies: [.product(name: "TrimlyMuxKit", package: "TrimlyMuxKit")]
        ),
    ]
)
```

In Xcode: File > Add Package Dependencies, enter
`https://github.com/zshbleaker/TrimlyMuxKit`, keep the rule Up to Next Major
Version from 1.2.0, and add the `TrimlyMuxKit` product to your target.

### A dynamic library

TrimlyMuxKit is built as a dynamic library, and what you ship has to contain it:

- Xcode embeds `TrimlyMuxKit.framework` in an app whose target depends on the
  package. If only a framework of yours links the package, check that the app
  embeds it.
- `swift build` puts `libTrimlyMuxKit.dylib` beside the executable. Keep them
  together when you copy a tool elsewhere.

## Documentation and examples

The DocC documentation in `Sources/TrimlyMuxKit/TrimlyMuxKit.docc` covers opening
files, indexing and caching, raw PCM, sources of your own and serving a movie
yourself. The programs in `Snippets/` run on a Mac:

```sh
swift run PlayMatroskaWithAVPlayer film.mkv
swift run OpenRawPCM take.pcm output-folder
swift run LoadAMovie film.mkv film.mov
```

## Building and testing

```sh
swift build
Tools/test.sh
```

The tests run on macOS. Those of the SMB example need `python3` for a fake server
on loopback, and fetch TrimlySMBKit. [CONTRIBUTING.md](CONTRIBUTING.md) has the
rest.

## Used in Trimly

[Trimly](https://apps.apple.com/app/id6773276396) uses this library throughout,
and the library continues to change with that app.

## License

TrimlyMuxKit is under the MIT license, see [LICENSE](LICENSE). It has no
dependencies. The SMB example depends on TrimlySMBKit, which has its own license
and contains libsmb2, under the LGPL.
