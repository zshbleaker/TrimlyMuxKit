// Opens a raw PCM file, which does not say what it holds, and writes it, and a part of
// it, as other files.
//
//   swift run OpenRawPCM take.pcm output-directory
//
// It takes the file to be 16-bit, little-endian, 48 kHz stereo. Change `format` to
// what your file holds.

import AVFoundation
import TrimlyMuxKit

guard CommandLine.arguments.count == 3 else {
    print("usage: OpenRawPCM FILE OUTPUT-DIRECTORY")
    exit(2)
}
let rawURL = URL(filePath: CommandLine.arguments[1])
let directory = URL(filePath: CommandLine.arguments[2], directoryHint: .isDirectory)

let format = PCMFormat(encoding: .int16, sampleRate: 48_000, channels: 2)
let sound = MuxAsset.make(url: rawURL, format: .pcm(format))
let duration = try await sound.load(.duration)
print(String(format: "%.2f s", duration.seconds))

// A passthrough export copies the samples into a file of another kind.
let exportedURL = directory.appending(path: "exported.wav")
let session = AVAssetExportSession(asset: sound, presetName: AVAssetExportPresetPassthrough)!
try await session.export(to: exportedURL, as: .wav)

// The converter writes a WAV file without AVFoundation, and keeps every bit. This
// call blocks until the file is written.
let convertedURL = directory.appending(path: "converted.wav")
try PCMConverter.writeWAV(from: rawURL, format: format, to: convertedURL)

// The same from anything that can deliver ranges of bytes.
let data = try Data(contentsOf: rawURL, options: .mappedIfSafe)
let streamedURL = directory.appending(path: "streamed.wav")
try await PCMConverter.writeWAV(byteCount: Int64(data.count), format: format, to: streamedURL) { range in
    data.subdata(in: Int(range.lowerBound)..<Int(range.upperBound))
}

// A part of the file as a WAV file, with the samples of the source, bit for bit.
let part = CMTimeRange(start: CMTime(value: 151, timescale: 600), duration: CMTime(value: 301, timescale: 600))
let frames = format.frames(in: part).clamped(to: 0..<(try format.frameCount(byteCount: Int64(data.count))))
let clipURL = directory.appending(path: "clip.wav")
if format.passthroughKeepsEverySample(writing: .little) {
    // A range of whole frames, so that AVFoundation has no choice in what it takes.
    let scale = CMTimeScale(format.sampleRate)
    let clip = AVAssetExportSession(asset: sound, presetName: AVAssetExportPresetPassthrough)!
    clip.timeRange = CMTimeRange(
        start: CMTime(value: frames.lowerBound, timescale: scale),
        end: CMTime(value: frames.upperBound, timescale: scale)
    )
    try await clip.export(to: clipURL, as: .wav)
} else {
    let start = Int(frames.lowerBound) * format.bytesPerFrame
    try await PCMConverter.writeWAV(byteCount: Int64(frames.count * format.bytesPerFrame), format: format, to: clipURL) { range in
        data.subdata(in: start + Int(range.lowerBound)..<start + Int(range.upperBound))
    }
}

// The virtual movie on its own, for example to serve it yourself.
let byteCount = Int64(data.count)
let movie = try MuxMovie(pcm: format, byteCount: byteCount)
print("a movie of \(movie.contentLength) bytes, of which \(movie.header.count) are in memory")
