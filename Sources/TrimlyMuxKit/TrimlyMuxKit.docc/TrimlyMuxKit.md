# ``TrimlyMuxKit``

Use AVFoundation and AVPlayer with MKV, WebM and raw PCM.

## Overview

AVFoundation cannot open these files. TrimlyMuxKit gives it a QuickTime movie in
their place: a header made in memory, followed by the bytes of the source file
where they already are. Nothing is transcoded and no temporary file is written.

```swift
let asset = MuxAsset.make(url: movieURL)
let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
player.play()
```

The asset is an `AVURLAsset`, so `AVPlayer`, `AVAssetReader`,
`AVAssetImageGenerator` and `AVAssetExportSession` work with it.

On iOS, `AVAssetImageGenerator` can refuse VP9 with `AVError.noSourceTrack`
even when playback works. Use `CompressedFrameDecoder.images(asset:at:maximumSize:)`
for flat video. It tries the generator first and falls back to VideoToolbox on
that error. The fallback needs an available decoder and reads the first video
track directly, so it cannot reproduce a video composition.

## Topics

### Opening files

- <doc:OpeningFiles>
- ``MuxAsset``
- ``MuxSource``
- ``MuxFormat``
- ``MuxDecoders``

### Indexing and caching

- <doc:IndexingAndCaching>
- ``MuxMovieCache``
- ``MuxMovieCache/Policy``
- ``MuxIndexStore``
- ``MuxFileIndexStore``

### Raw PCM

- <doc:RawPCM>
- ``PCMFormat``
- ``PCMFormat/Encoding-swift.enum``
- ``PCMFormat/ByteOrder-swift.enum``
- ``PCMConverter``

### Reading from a source of your own

- <doc:CustomSources>
- ``MuxByteReader``
- ``MuxFileReader``
- ``MuxDataReader``

### Serving a movie yourself

- <doc:ServingAMovie>
- ``MuxMovie``
- ``MuxMovie/Segment``
- ``MatroskaFile``
- ``MatroskaFile/Track``
- ``MatroskaFile/Track/Kind-swift.enum``
- ``MatroskaFile/Video``
- ``MatroskaFile/Audio``
- ``MuxSampleIndex``

### Errors and logging

- ``MuxError``
- ``MuxLog``
- ``MuxLog/Level``
- ``MuxLog/Message``
