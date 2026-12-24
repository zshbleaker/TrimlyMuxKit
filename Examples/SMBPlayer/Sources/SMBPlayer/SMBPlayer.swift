// Plays an MKV, WebM or raw PCM file that is on an SMB server with AVPlayer.
//
//   SMB_HOST=nas.local SMB_USER=me SMB_PASSWORD=... swift run SMBPlayer "Movies/film.mkv"

import AVFoundation
import Foundation
import SMBFileSource
import TrimlyMuxKit
import TrimlySMBKit

@main
struct SMBPlayer {
    static func main() async {
        if CommandLine.arguments.contains("--help") {
            print(Arguments.usage)
            return
        }
        let arguments: Arguments
        do {
            arguments = try Arguments(
                Array(CommandLine.arguments.dropFirst()), environment: ProcessInfo.processInfo.environment
            )
        } catch {
            complain(error.localizedDescription)
            complain(Arguments.usage)
            exit(2)
        }
        do {
            try await play(arguments)
        } catch {
            // Errors of the server come through the library as they are.
            complain("cannot play \(arguments.path): \(error.localizedDescription)")
            exit(1)
        }
    }

    private static func complain(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }

    @MainActor
    private static func play(_ arguments: Arguments) async throws {
        let client = SMBClient(
            host: arguments.host,
            port: arguments.port,
            credentials: SMBCredentials(user: arguments.user, password: arguments.password)
        )
        defer { client.close() }
        // One round trip, which also tells the size and the modification date.
        let file = try await client.open(SMBPath(arguments.path))

        let cache = arguments.cacheDirectory.map { MuxMovieCache(store: MuxFileIndexStore(directory: $0)) } ?? .shared
        guard let format = arguments.pcm.map(MuxFormat.pcm)
            ?? MuxFormat(pathExtension: (file.path.name as NSString).pathExtension)
        else { throw Arguments.Invalid(reason: "for a raw PCM file, pass --pcm") }
        let server = "\(arguments.user)@\(arguments.host):\(arguments.port)"

        if format == .matroska {
            try await index(file, server: server, cache: cache)
        }
        let source = SMBFileReader.source(for: file, format: format, server: server)
        let item = AVPlayerItem(asset: MuxAsset.make(source: source, cache: cache))
        try await play(item, seconds: arguments.seconds, isMuted: arguments.isMuted)
    }

    /// Scans the file, unless there is an index already. Nobody can press play before
    /// it is done, but somebody is waiting: `.interactive`.
    private static func index(_ file: SMBFile, server: String, cache: MuxMovieCache) async throws {
        let source = SMBFileReader.source(for: file, format: .matroska, server: server, priority: .interactive)
        _ = try await cache.movie(for: source) { fraction in
            print("\rindexing \(Int(fraction * 100)) %", terminator: fraction < 1 ? "" : "\n")
            fflush(stdout)
        }
    }

    @MainActor
    private static func play(_ item: AVPlayerItem, seconds: Double, isMuted: Bool) async throws {
        // Counts the pictures that arrive, since there is no window to show them in.
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: nil)
        item.add(output)
        let player = AVPlayer(playerItem: item)
        player.isMuted = isMuted
        player.play()

        var frames = 0
        let deadline = ContinuousClock.now + .seconds(seconds)
        while item.status != .failed, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            let time = item.currentTime()
            if output.hasNewPixelBuffer(forItemTime: time),
               output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) != nil {
                frames += 1
            }
            if item.status == .readyToPlay, time >= item.duration { break }
        }
        player.pause()
        if let error = item.error { throw error }
        let played = String(format: "%.1f", item.currentTime().seconds)
        print("played \(played) s, \(frames) video frames")
    }
}
