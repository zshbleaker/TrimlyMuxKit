import AVFoundation
import UniformTypeIdentifiers

/// Answers AVFoundation's requests for the bytes of a movie.
///
/// All reading blocks, on a serial queue of its own. The first request waits there
/// for the movie, which is there at once if the index is cached, and otherwise takes a
/// scan of the file.
// Safety: a subclass of `NSObject` cannot be checked. `stopped` is guarded by
// `stopLock`. `prepared` and `active` are touched only on the serial `queue`, which is
// also the one the delegate is called on. The rest is immutable.
final class MuxResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    /// How much is answered per turn of the queue. In between, other requests get their
    /// turn (a seek beside the decoder's reading) and cancellations are noticed.
    static let sliceLength: Int64 = 1 << 20

    let source: MuxSource
    let queue = DispatchQueue(label: "TrimlyMuxKit.asset", qos: .userInitiated)
    private let cache: MuxMovieCache
    private let stopLock = NSLock()
    private var stopped = false

    private typealias Opened = (movie: MuxMovie, reader: any MuxByteReader)
    private var prepared: Result<Opened, any Error>?
    private var active: [ObjectIdentifier: AVAssetResourceLoadingRequest] = [:]

    init(source: MuxSource, cache: MuxMovieCache) {
        self.source = source
        self.cache = cache
    }

    var isStopped: Bool { stopLock.withLock { stopped } }

    /// Ends every request and a scan in progress.
    func stopServing() {
        let isFirst = stopLock.withLock {
            defer { stopped = true }
            return !stopped
        }
        guard isFirst else { return }
        queue.async { [self] in
            let requests = active.values
            active.removeAll()
            for request in requests where !request.isCancelled {
                request.finishLoading(with: CocoaError(.userCancelled))
            }
        }
    }

    // MARK: AVAssetResourceLoaderDelegate, on `queue`

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard !isStopped else { return false }
        active[ObjectIdentifier(loadingRequest)] = loadingRequest
        schedule(loadingRequest)
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        active[ObjectIdentifier(loadingRequest)] = nil
    }

    // MARK: Serving, on `queue`

    private func schedule(_ request: AVAssetResourceLoadingRequest) {
        queue.async { [weak self, weak request] in
            guard let self, let request else { return }
            serve(request)
        }
    }

    /// Opens the file on the first request.
    private func prepare() throws -> Opened {
        if let prepared { return try prepared.get() }
        let result = Result {
            try cache.open(source, isCancelled: { [weak self] in self?.isStopped ?? true })
        }
        // That a scan was stopped says nothing about the file, so it is not kept.
        if case .failure(MuxError.cancelled) = result { return try result.get() }
        if case .failure(let error) = result {
            cache.log.log(.warning, source, "cannot be opened: \(MuxLog.describe(error))")
        }
        prepared = result
        return try result.get()
    }

    /// Answers the next slice of `request`.
    private func serve(_ request: AVAssetResourceLoadingRequest) {
        let key = ObjectIdentifier(request)
        guard active[key] === request else { return }
        if request.isCancelled {
            active[key] = nil
            return
        }
        guard !isStopped else { return finish(request, error: CocoaError(.userCancelled)) }
        do {
            let (movie, reader) = try prepare()
            guard !request.isCancelled else {
                active[key] = nil
                return
            }
            if let info = request.contentInformationRequest, info.contentType == nil {
                info.contentType = UTType.quickTimeMovie.identifier
                info.contentLength = movie.contentLength
                info.isByteRangeAccessSupported = true
                info.isEntireLengthAvailableOnDemand = true
            }
            guard let data = request.dataRequest else { return finish(request) }
            let offset = data.currentOffset
            let end = data.requestsAllDataToEndOfResource
                ? movie.contentLength
                : min(movie.contentLength, data.requestedOffset + Int64(data.requestedLength))
            guard offset < end else { return finish(request) }
            let bytes = try movie.read(offset..<min(end, offset + Self.sliceLength), from: reader)
            guard !bytes.isEmpty else { return finish(request) }
            data.respond(with: bytes)
            if offset + Int64(bytes.count) >= end { finish(request) } else { schedule(request) }
        } catch {
            finish(request, error: error)
        }
    }

    private func finish(_ request: AVAssetResourceLoadingRequest, error: (any Error)? = nil) {
        active[ObjectIdentifier(request)] = nil
        guard !request.isCancelled else { return }
        if let error {
            request.finishLoading(with: (error as? MuxError)?.assetError ?? error)
        } else {
            request.finishLoading()
        }
    }
}

extension MuxError {
    /// What AVFoundation is told.
    ///
    /// Of an error it keeps the number only, and looks that up in its own lists. An error
    /// of this library would come out as whatever the system has under a small number,
    /// such as "No such process" (macOS 27).
    var assetError: AVError {
        switch self {
        case .unrecognizedFormat, .noPlayableTracks, .unrepresentable, .invalidPCMFormat, .tooLargeForWAV, .indexNotCached:
            AVError(.fileFormatNotRecognized)
        case .malformed, .truncated, .emptyPCM:
            AVError(.fileFailedToParse)
        case .cancelled:
            AVError(.operationCancelled)
        }
    }
}
