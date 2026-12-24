import AVFoundation
import Foundation
import Testing

/// Files of the tests: the library's fixtures, and raw PCM made here.
enum Media {
    static let format = "int24,48000,2,big"

    static func fixture(_ path: String) -> URL {
        var root = URL(filePath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() } // the file, the target, Tests, SMBPlayer, Examples
        return root.appending(path: "Tests/TrimlyMuxKitTests/Fixtures/\(path)")
    }

    static var mkv: URL { fixture("MKV/h264_bframes_aac.mkv") }
    static var webm: URL { fixture("WebM/vp9_opus.webm") }

    /// One second of noise in ``format``, always the same.
    static func makeRawPCM(at url: URL) throws {
        var state: UInt64 = 1
        let bytes = (0..<48_000 * 6).map { _ -> UInt8 in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return UInt8(truncatingIfNeeded: state >> 56)
        }
        try Data(bytes).write(to: url)
    }
}

/// Runs `body` with a new directory, and removes it after.
func withTemporaryDirectory<T>(_ body: (URL) async throws -> T) async throws -> T {
    let directory = URL.temporaryDirectory.appending(path: "SMBPlayerTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    return try await body(directory)
}

/// The fake server of TrimlySMBKit's tests, from the package's checkout. It listens on
/// loopback only and accepts any login.
final class FakeServer {
    struct Missing: Error {}

    static var isSupported: Bool {
        #if os(macOS)
        true
        #else
        false
        #endif
    }

    let port: UInt16

    #if os(macOS)
    private let process = Process()

    /// Serves each file of `files` under its name, on every share.
    init(serving files: [String: URL]) throws {
        let input = Pipe(), output = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = ["python3", try Self.script().path, "--port", "0", "--control", "0", "--exit-with-parent", "--rtt", "2"]
            + files.flatMap { ["--content", "\($0.key)=\($0.value.path)"] }
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DYLD_") }
        process.standardInput = input
        process.standardOutput = output
        try process.run()

        // One line, "ready PORT CONTROL", or nothing if the script fails.
        let words = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self).split(separator: " ")
        guard words.count == 3, let port = UInt16(words[1]) else {
            process.terminate()
            throw Missing()
        }
        self.port = port
        // `Tools/test.sh` looks for this line, to know that these tests ran.
        print("fake SMB server listening on port \(port)")
    }

    func stop() {
        process.terminate()
        let deadline = ContinuousClock.now + .seconds(5)
        while process.isRunning, ContinuousClock.now < deadline { usleep(10_000) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }

    /// The checkout is in the build directory, which the tests run from.
    private static func script() throws -> URL {
        var directory = Products.directory
        while directory.pathComponents.count > 1 {
            let script = directory.appending(path: "checkouts/TrimlySMBKit/Tools/fake-smb-server.py")
            if FileManager.default.fileExists(atPath: script.path) { return script }
            directory.deleteLastPathComponent()
        }
        throw Missing()
    }
    #else
    init(serving files: [String: URL]) throws { throw Missing() }
    func stop() {}
    #endif
}

/// Where the built programs are.
enum Products {
    private final class Marker {}
    static var directory: URL { Bundle(for: Marker.self).bundleURL.deletingLastPathComponent() }
}

/// What AVFoundation decodes from an asset: every pixel of the pictures, and the
/// sound as 32-bit samples.
struct Decoded: Equatable {
    var frames = 0
    var picture = Data()
    var sound = Data()

    static func read(_ asset: AVAsset) async throws -> Decoded {
        let tracks = try await asset.load(.tracks)
        nonisolated(unsafe) let input = (asset: asset, tracks: tracks)
        // On a thread of its own: `copyNextSampleBuffer` blocks, and while it waits,
        // the SMB reader needs a thread of the cooperative pool.
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(with: Result { try decode(input.asset, input.tracks) })
            }
        }
    }

    private static func decode(_ asset: AVAsset, _ tracks: [AVAssetTrack]) throws -> Decoded {
        var decoded = Decoded()
        for track in tracks {
            let isVideo = track.mediaType == .video
            let settings: [String: Any] = isVideo
                ? [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                : [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: false,
                   AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
            reader.add(output)
            guard reader.startReading() else { throw try #require(reader.error) }
            while let buffer = output.copyNextSampleBuffer() {
                if isVideo, let image = CMSampleBufferGetImageBuffer(buffer) {
                    decoded.frames += 1
                    decoded.picture += pixels(image)
                } else if !isVideo, let block = CMSampleBufferGetDataBuffer(buffer) {
                    decoded.sound += try block.dataBytes()
                }
            }
            if let error = reader.error { throw error }
        }
        return decoded
    }

    /// The rows without their padding.
    private static func pixels(_ image: CVImageBuffer) -> Data {
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let base = CVPixelBufferGetBaseAddress(image)!
        let stride = CVPixelBufferGetBytesPerRow(image)
        var data = Data()
        for row in 0..<CVPixelBufferGetHeight(image) {
            data.append(base.advanced(by: row * stride).assumingMemoryBound(to: UInt8.self), count: CVPixelBufferGetWidth(image) * 4)
        }
        return data
    }
}
