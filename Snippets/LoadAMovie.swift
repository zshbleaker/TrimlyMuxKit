// A resource loader of your own, for a source that delivers bytes some time after it is
// asked, such as a connection or a download in progress. The loader never waits: what is
// in memory it answers at once, and the rest when it has arrived.
//
//   swift run LoadAMovie film.mkv film.mov

import AVFoundation
import TrimlyMuxKit

/// A file whose bytes arrive later. This one reads a local file on a queue of its own;
/// yours asks a server, or a cache that fills.
final class RemoteFile: Sendable {
    private let reader: MuxFileReader
    private let queue = DispatchQueue(label: "RemoteFile")

    init(url: URL) throws { reader = try MuxFileReader(url: url) }

    /// Returns at once. `completion` gets the bytes on `callbackQueue` when they are there.
    func read(
        at offset: Int64, count: Int, on callbackQueue: DispatchQueue,
        completion: @escaping @Sendable (Result<Data, any Error>) -> Void
    ) {
        queue.async { [reader] in
            let result = Result<Data, any Error> {
                var data = Data(count: count)
                let got = try data.withUnsafeMutableBytes { try reader.read(into: $0, at: offset) }
                return data.prefix(got)
            }
            callbackQueue.async { completion(result) }
        }
    }

    /// Where the player reads now, to fetch what comes after it ahead of time.
    func readAhead(from offset: Int64) {}
}

/// Answers AVFoundation from the movie and the file behind it.
// Safety: `requests` is touched only on the serial `queue`, on which AVFoundation calls
// the delegate and the file answers. The rest is immutable.
final class MovieLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    /// How much of the movie one answer covers at most.
    static let sliceLength: Int64 = 1 << 19

    let queue = DispatchQueue(label: "MovieLoader")
    private let movie: MuxMovie
    private let file: RemoteFile
    /// A request that was cancelled is no longer here, and what arrives for it is dropped.
    private var requests: [UUID: AVAssetResourceLoadingRequest] = [:]

    init(movie: MuxMovie, file: RemoteFile) {
        self.movie = movie
        self.file = file
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        if let info = loadingRequest.contentInformationRequest {
            info.contentType = AVFileType.mov.rawValue
            info.contentLength = movie.contentLength
            info.isByteRangeAccessSupported = true
        }
        let id = UUID()
        requests[id] = loadingRequest
        answer(id)
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        requests = requests.filter { $0.value !== loadingRequest }
    }

    /// Answers the next segment of a request.
    private func answer(_ id: UUID) {
        guard let request = requests[id] else { return }
        guard let data = request.dataRequest else { return finish(id) }
        let offset = data.currentOffset
        let end = data.requestsAllDataToEndOfResource
            ? movie.contentLength
            : min(movie.contentLength, data.requestedOffset + Int64(data.requestedLength))
        guard offset < end else { return finish(id) }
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
    }

    private func respond(_ id: UUID, with bytes: Data) {
        guard let data = requests[id]?.dataRequest else { return }
        // Nothing at all means that the file is shorter than it was.
        guard !bytes.isEmpty else { return finish(id, error: CocoaError(.fileReadCorruptFile)) }
        data.respond(with: bytes)
        // In a turn of its own, so that cancellations and other requests get theirs.
        queue.async { [weak self] in self?.answer(id) }
    }

    private func finish(_ id: UUID, error: (any Error)? = nil) {
        guard let request = requests.removeValue(forKey: id), !request.isCancelled else { return }
        if let error {
            request.finishLoading(with: error)
        } else {
            request.finishLoading()
        }
    }
}

guard CommandLine.arguments.count == 3 else {
    print("usage: LoadAMovie FILE OUTPUT.mov")
    exit(2)
}
let movieURL = URL(filePath: CommandLine.arguments[1])
let outputURL = URL(filePath: CommandLine.arguments[2])

// The scan reads with a reader that may block, such as one for the same server.
let movie = try await MuxMovieCache.shared.movie(for: MuxSource(url: movieURL, format: .matroska))

let loader = MovieLoader(movie: movie, file: try RemoteFile(url: movieURL))
// A scheme that AVFoundation does not know, so that it asks the delegate.
let asset = AVURLAsset(url: URL(string: "loadamovie://asset/movie.mov")!)
// AVFoundation holds the delegate weakly: keep it as long as you use the asset.
asset.resourceLoader.setDelegate(loader, queue: loader.queue)

// The asset is used as any other. Here it is exported as it is.
let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough)!
try await session.export(to: outputURL, as: .mov)
withExtendedLifetime(loader) {}
print("exported \(outputURL.lastPathComponent)")
