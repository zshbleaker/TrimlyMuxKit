# Raw PCM

Play, export and convert files that hold nothing but samples.

## Say what the file holds

A raw PCM file, often named `.pcm` or `.raw`, does not say what its samples are,
and neither does its name. So you pass a ``PCMFormat``:

```swift
let format = PCMFormat(encoding: .int16, sampleRate: 48_000, channels: 2)
let sound = MuxAsset.make(url: rawURL, format: .pcm(format))
let duration = try await sound.load(.duration)
```

The samples are interleaved. The encodings are unsigned 8-bit, signed 16, 24 and
32-bit integers and 32 and 64-bit floats, in either byte order. A format can have
1 to 64 channels and a sample rate of 1 to 3,000,000 Hz. A partial frame at the
end of the file is not played.

There is no scan: the movie follows from the format and the length of the file.
It may be larger than 4 GB.

## The limit of frames

A file may hold at most 2,147,483,647 frames (2³¹ − 1), one sample of every
channel each. That is about 12 hours at 48 kHz and 3 hours at 192 kHz. A longer
one fails with ``MuxError/unrepresentable(_:)``.

## Exporting

A passthrough export copies the samples into another file type:

```swift
let session = AVAssetExportSession(asset: sound, presetName: AVAssetExportPresetPassthrough)!
try await session.export(to: exportedURL, as: .wav)
```

AVFoundation reverses the byte order where the file type needs the other one. For
big-endian `int32` and `float64` samples written to WAV it keeps only 24
significant bits then. ``PCMConverter`` keeps all of them.

## A WAV file without AVFoundation

``PCMConverter`` writes a WAV file, little-endian, with every bit of the source.
A WAV file ends at 4 GB.

```swift
try PCMConverter.writeWAV(from: rawURL, format: format, to: convertedURL)
```

This call blocks until the file is written, so run it on a thread or a dispatch
queue of your own. For a source that you read yourself, there is an asynchronous
one. It asks for the source in ranges:

```swift
try await PCMConverter.writeWAV(byteCount: Int64(data.count), format: format, to: streamedURL) { range in
    data.subdata(in: Int(range.lowerBound)..<Int(range.upperBound))
}
```
