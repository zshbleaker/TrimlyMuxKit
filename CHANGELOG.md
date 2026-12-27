# Changelog

All notable changes to this package are described here. It follows
[Semantic Versioning](https://semver.org).

## [1.2.1] - 2026-12-27

Add MuxMovie.firstSegment(in:) for incremental readers and clarify identifier reuse.

## [1.2.0] - 2026-12-27

Adds CompressedFrameDecoder for still images, with a VideoToolbox fallback
when the system image generator refuses a VP9 track on iOS.

## [1.1.2] - 2026-12-26

### Added

- `PCMConverter` writes a WAV file of more than 4 GB, as RF64 (EBU Tech 3306).
  Up to that size the files are those of 1.1.1, byte for byte.

### Changed

- `MuxError.tooLargeForWAV` is not thrown any more. The case stays, so that code
  which handles it compiles.

## [1.1.1] - 2026-12-25

### Changed

- Reading the ProRes flavour from a Matroska file moved from the codec types to
  the Matroska reader. Behaviour and interface are those of 1.1.0.

## [1.1.0] - 2026-12-25

### Added

- `MuxFileIndexStore.init` takes `fileExtension`, to go on using indexes that a
  directory holds under another extension than `muxindex`.
- `PCMFormat.frames(in:)`: the frames that belong to a time range, those that a
  passthrough export to WAV takes of it.
- `PCMFormat.passthroughKeepsEverySample(writing:)`: whether AVFoundation writes
  the samples with all their bits.
- Documentation and a program, `Snippets/LoadAMovie.swift`, for a resource loader
  of your own that answers from `MuxMovie.segments(in:)`.

### Fixed

- `MuxFileIndexStore` removed a folder in its directory, with all it held, if the
  folder's name ended in `.muxindex` and it was old or the store was full.

## [1.0.1] - 2026-12-24

### Changed

- The library product is dynamic. Xcode embeds `TrimlyMuxKit.framework` in an app
  whose target depends on the package, and `swift build` makes
  `libTrimlyMuxKit.dylib`. The code and the interface are those of 1.0.0.

## [1.0.0] - 2026-12-24

### Added

- `MuxAsset`: an `AVURLAsset` of an MKV, MKA, WebM or raw PCM file, from a URL or
  from a source of your own, for `AVPlayer`, `AVAssetReader`,
  `AVAssetImageGenerator` and `AVAssetExportSession`.
- Video in H.264, HEVC, ProRes, VP9 and AV1, and audio in AAC, AC-3, E-AC-3, MP3,
  MP2, FLAC, ALAC, Opus, Vorbis and PCM, in Matroska and WebM. VP9 and AV1 depend
  on the device.
- `MuxMovieCache`: indexing with progress and cancellation, one scan for all who
  ask for a file, one at a time for each disk or server, and indexes kept on disk
  by `MuxFileIndexStore` or a `MuxIndexStore` of your own.
- `MuxByteReader` and `MuxSource` for files that are not on a volume.
- `MatroskaFile` and `MuxMovie`, to read what a file holds and to serve its movie
  yourself.
- `PCMFormat` for raw PCM, and `PCMConverter` to write it as a WAV file.
- `MuxError` and `MuxFormat` may gain cases in minor versions.
- DocC documentation, programs in `Snippets/` and an SMB player in
  `Examples/SMBPlayer`.

[1.1.2]: https://github.com/zshbleaker/TrimlyMuxKit/releases/tag/1.1.2
[1.1.1]: https://github.com/zshbleaker/TrimlyMuxKit/releases/tag/1.1.1
[1.1.0]: https://github.com/zshbleaker/TrimlyMuxKit/releases/tag/1.1.0
[1.0.1]: https://github.com/zshbleaker/TrimlyMuxKit/releases/tag/1.0.1
[1.0.0]: https://github.com/zshbleaker/TrimlyMuxKit/releases/tag/1.0.0
