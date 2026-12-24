// Reads what is in a Matroska file, makes its virtual movie and serves the bytes of
// that movie, here into a .mov file, the way an HTTP server would into a response.
//
//   swift run ServeAMovie film.mkv film.mov

import Foundation
import TrimlyMuxKit

guard CommandLine.arguments.count == 3 else {
    print("usage: ServeAMovie FILE OUTPUT.mov")
    exit(2)
}
let movieURL = URL(filePath: CommandLine.arguments[1])
let outputURL = URL(filePath: CommandLine.arguments[2])

// Without the movie cache, ask for the VP9 decoder yourself.
MuxDecoders.registerSupplementalDecoders()

let reader = try MuxFileReader(url: movieURL)
let file = try MatroskaFile(reader: reader)
for track in file.tracks {
    print(track.number, track.kind, track.codecID, track.isPlayable)
}
let index = try file.makeIndex()
let movie = try file.makeMovie(index: index)

// An index is worth keeping: with it, the movie is made without reading the media.
let stored = try index.encoded()
if let restored = MuxSampleIndex(encoded: stored) {
    _ = try file.makeMovie(index: restored)
}

guard FileManager.default.createFile(atPath: outputURL.path, contents: nil) else { exit(1) }
let output = try FileHandle(forWritingTo: outputURL)
// `read` does it all for a reader that may block.
var offset: Int64 = 0
while offset < movie.contentLength {
    let range = offset..<min(offset + 1 << 20, movie.contentLength)
    try output.write(contentsOf: movie.read(range, from: reader))
    offset = range.upperBound
}
try output.close()

/// Where reading is asynchronous, take a range apart and fetch what is in the file.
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

var served = Data()
try await answer(0..<movie.contentLength, of: movie) { offset, count in
    var data = Data(count: count)
    _ = try data.withUnsafeMutableBytes { try reader.read(into: $0, at: offset) }
    return data
} send: {
    served.append($0)
}
print("served \(served.count) of \(movie.contentLength) bytes")
