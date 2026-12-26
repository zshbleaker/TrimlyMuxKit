// Plays an MKV or WebM file with AVPlayer, after indexing it with progress.
//
//   swift run PlayMatroskaWithAVPlayer film.mkv
//   swift run PlayMatroskaWithAVPlayer --no-index film.mkv    # let the asset index it

import AVFoundation
import TrimlyMuxKit

/// All that it takes. The asset indexes the file when it is first loaded.
@MainActor func play(_ movieURL: URL) -> AVPlayer {
    let asset = MuxAsset.make(url: movieURL)
    let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
    player.play()
    return player
}

/// The same, with the index made beforehand, to show how far it is.
@MainActor func playAfterIndexing(_ movieURL: URL) async throws -> AVPlayer {
    let source = MuxSource(url: movieURL, format: .matroska)
    _ = try await MuxMovieCache.shared.movie(for: source) { fraction in
        print("indexing \(Int(fraction * 100)) %")
    }
    let asset = MuxAsset.make(source: source)   // Opens at once.
    let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
    player.play()
    return player
}

var arguments = Array(CommandLine.arguments.dropFirst())
let indexesFirst = arguments.first != "--no-index"
if !indexesFirst { arguments.removeFirst() }
guard arguments.count == 1 else {
    print("usage: PlayMatroskaWithAVPlayer [--no-index] FILE")
    exit(2)
}
let movieURL = URL(filePath: arguments[0])

let player: AVPlayer
do {
    player = try await indexesFirst ? playAfterIndexing(movieURL) : play(movieURL)
} catch {
    print("cannot open: \(error.localizedDescription)")
    exit(1)
}

// Until the end of the file, or for a minute.
let item = player.currentItem!
let deadline = ContinuousClock.now + .seconds(60)
while item.status != .failed, ContinuousClock.now < deadline {
    if item.status == .readyToPlay, item.currentTime() >= item.duration { break }
    try await Task.sleep(for: .milliseconds(20))
}
if let error = item.error {
    print("cannot play: \(error.localizedDescription)")
    exit(1)
}
guard item.status == .readyToPlay, item.currentTime() >= item.duration else {
    print("playback timed out")
    exit(1)
}
print(String(format: "played %.1f s", item.currentTime().seconds))
