# Opening files

Make an asset of an MKV or WebM file and use it like any other.

## An asset of a file

``MuxAsset`` takes the URL of a file on a local or mounted volume:

```swift
let asset = MuxAsset.make(url: movieURL)
let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
player.play()
```

For a file URL ending in `mkv`, `mka` or `webm` you get the asset of the movie.
For any other URL you get a plain `AVURLAsset`, so the same call serves all your
files. ``MuxAsset/canOpen(_:)`` tells which of the two it will be. If the
extension does not say what a file is, pass `format:`.

A later version may recognize more extensions. An app that wants a fixed list
compares them itself and passes `format:`.

``MuxAsset`` takes its movies from ``MuxMovieCache/shared``, which stores indexes
in the user's `Caches`. If your app has a cache of its own, pass it in every call,
or it ends up with two stores.

Making the asset opens nothing. The first property you load opens the file. For a
Matroska file whose index is not cached, that scans the whole file first, which
takes a while for a long film. <doc:IndexingAndCaching> shows how to do that
beforehand, with progress.

If the URL has a security scope, the library holds it while the file is open.

## Thumbnails, reading and exports

The asset works with `AVAssetImageGenerator`, `AVAssetReader` and
`AVAssetExportSession`. A passthrough export to QuickTime copies the video and
audio as they are. Some file types refuse some codecs, for example MP4 refuses
Vorbis in passthrough.

On iOS, `AVAssetImageGenerator` can refuse VP9 with `AVError.noSourceTrack`
even when playback works. Use `CompressedFrameDecoder.images(asset:at:maximumSize:)`
for flat video. It tries the generator first and falls back to VideoToolbox on
that error. The fallback needs an available decoder and reads the first video
track directly, so it cannot reproduce a video composition.

A thumbnail of a file that was never opened costs a scan of all of it. For a list
of files, see ``MuxMovieCache/Policy/cachedOnly``.

## Errors

AVFoundation reports a file that cannot be opened with an error of its own, mostly
that the format is not supported or that the file is damaged. To get the actual
``MuxError``, or the error of your reader, call
``MuxMovieCache/movie(for:policy:progress:)`` before making the asset. The cache
also writes it to its ``MuxMovieCache/log``.

## Which tracks you get

Every track that can be played is in the asset, and one of each kind is enabled:
the one the file marks as default, else the first. Tracks that cannot be played
are left out, so a film with only DTS sound opens without sound. A file whose
video cannot be played does not open at all.

To see all tracks of a file, including those left out, use ``MatroskaFile``.

## The life of an asset

The asset opens its file once and closes it when it goes away. That also stops a
scan that only this asset was waiting for.

While AVFoundation loads a property it holds on to the asset, even after the task
that asked for it has been cancelled. To let go of an asset that is still loading,
call `cancelLoading()` on it.

``MuxAsset/source(of:)`` returns what an asset of the library was made from.
