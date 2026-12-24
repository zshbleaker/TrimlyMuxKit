import CoreMedia
import Foundation
import Synchronization

/// Makes the ``MuxMovie`` of a file, and remembers how.
///
/// Making a movie takes an index of the file, and making the index takes a scan of the
/// whole file. So the cache looks in memory first, then for a stored index, and scans
/// only if there is neither. ``MuxAsset`` gets its movies here as well. Everything that
/// uses the same cache shares its movies.
///
/// To scan a file before you make an asset of it, with progress:
///
/// ```swift
/// let source = MuxSource(url: movieURL, format: .matroska)
/// _ = try await MuxMovieCache.shared.movie(for: source) { fraction in
///     print("\(Int(fraction * 100)) %")
/// }
/// let asset = MuxAsset.make(source: source)   // Opens at once.
/// ```
///
/// Calls for the same file share one scan. All of them get its progress, and it stops
/// when all of them are cancelled. The scan reads with the reader of the call that began
/// it. If that reader throws ``MuxError/cancelled``, as it may when its own source is
/// being closed, the other calls begin the scan anew with their own readers. Files of the same ``MuxSource/scanGroup``, which for
/// local files is the volume, are scanned one after the other.
///
/// All of this is for Matroska. The movie of a raw PCM file follows from the format and
/// the length of the file, so it is made anew each time, without a scan.
public final class MuxMovieCache: Sendable {
    /// The cache used unless you pass another one. It stores indexes in the directory
    /// `TrimlyMuxKit` in the user's `Caches`, with the limits of ``MuxFileIndexStore``.
    public static let shared = MuxMovieCache(
        store: MuxFileIndexStore(directory: .cachesDirectory.appending(path: "TrimlyMuxKit", directoryHint: .isDirectory))
    )

    /// 64 MB.
    public static let defaultMemoryLimit = 64 << 20

    /// What to do when there is no index of a file.
    public enum Policy: Hashable, Sendable {
        /// Scan the file.
        case scanIfNeeded
        /// Throw ``MuxError/indexNotCached``. This suits a list of thumbnails, where
        /// reading each file from front to back would be out of proportion. The header
        /// of the file may still be read. It never waits for a scan: if the file is being
        /// scanned for another caller, or is about to be, this throws as well, and the
        /// scan goes on. A raw PCM file needs no index, so its movie is always returned.
        case cachedOnly
    }

    private let store: (any MuxIndexStore)?
    private let memory: Mutex<MovieMemory>
    let gate = ScanGate()
    private let logSetting: Mutex<MuxLog>
    private let didLogDecoders = Atomic(false)

    /// - Parameters:
    ///   - store: Keeps the indexes. `nil` keeps none beyond the life of the cache.
    ///   - memoryLimit: How many bytes the movies in memory may take together. The one
    ///     used last is kept in any case.
    ///   - log: See ``log``.
    public init(
        store: (any MuxIndexStore)?,
        memoryLimit: Int = MuxMovieCache.defaultMemoryLimit,
        log: MuxLog = .system
    ) {
        self.store = store
        memory = Mutex(MovieMemory(limit: memoryLimit))
        logSetting = Mutex(log)
    }

    /// Where the cache, and the assets that use it, write what they do.
    public var log: MuxLog {
        get { logSetting.withLock { $0 } }
        set { logSetting.withLock { $0 = newValue } }
    }

    /// The movie of a file.
    ///
    /// The calling thread is not blocked. Cancelling the task ends the call, unless it
    /// is the one that runs a scan and others wait for that too; then it ends with the
    /// scan.
    ///
    /// - Parameters:
    ///   - source: The file.
    ///   - policy: What to do when there is no index.
    ///   - progress: Gets how much of the scan is done, from 0 to 1, on some thread. It
    ///     is not called if there is no scan.
    /// - Throws: `CancellationError` when the task was cancelled, ``MuxError``, or what
    ///   the reader of the source throws. That includes ``MuxError/cancelled`` from the
    ///   reader, if the task itself was not cancelled.
    public func movie(
        for source: MuxSource,
        policy: Policy = .scanIfNeeded,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> MuxMovie {
        do {
            return try await BlockingWork.run { isCancelled in
                try self.waitForMovie(for: source, policy: policy, isCancelled: isCancelled, progress: progress)
            }
        } catch MuxError.cancelled where Task.isCancelled {
            throw CancellationError()
        }
    }

    /// The movie of a file, for a thread or a dispatch queue of your own, which is
    /// blocked meanwhile.
    ///
    /// Use it where work runs on threads anyway, or where something other than the
    /// cancellation of a task has to stop it. Otherwise use
    /// ``movie(for:policy:progress:)``.
    ///
    /// - Parameters:
    ///   - source: The file.
    ///   - policy: What to do when there is no index.
    ///   - isCancelled: Asked again and again, on any thread. Once it returns `true`, the
    ///     call throws ``MuxError/cancelled``, unless it is the one that runs a scan and
    ///     others wait for that too. A read in progress is not interrupted; for that,
    ///     let the reader throw ``MuxError/cancelled``.
    ///   - progress: Gets how much of the scan is done, from 0 to 1, on some thread. It
    ///     is not called if there is no scan.
    /// - Throws: ``MuxError``, with ``MuxError/cancelled`` once `isCancelled` returns
    ///   `true`, or what the reader of the source throws.
    @available(*, noasync, message: "This blocks the thread. Use movie(for:policy:progress:).")
    public func waitForMovie(
        for source: MuxSource,
        policy: Policy = .scanIfNeeded,
        isCancelled: @escaping @Sendable () -> Bool = { false },
        progress: (@Sendable (Double) -> Void)? = nil
    ) throws -> MuxMovie {
        try open(source, policy: policy, isCancelled: isCancelled, progress: progress).movie
    }

    /// ``waitForMovie(for:policy:isCancelled:progress:)``, with the reader the movie is
    /// to be read from.
    func open(
        _ source: MuxSource,
        policy: Policy = .scanIfNeeded,
        isCancelled: @escaping @Sendable () -> Bool,
        progress: (@Sendable (Double) -> Void)? = nil
    ) throws -> (movie: MuxMovie, reader: any MuxByteReader) {
        if isCancelled() { throw MuxError.cancelled }
        let file = try source.open()
        let request = Request(
            source: source, file: file, policy: policy, log: log, isCancelled: isCancelled, progress: progress
        )
        let movie = switch source.format {
        case .matroska: try matroskaMovie(request)
        // Made from two numbers, in no time. So it is not kept in memory, where it would
        // only push out movies that took a scan.
        case .pcm(let format): try MuxMovie(pcm: format, byteCount: file.reader.length)
        }
        return (movie, file.reader)
    }

    /// One call for a movie.
    private struct Request {
        let source: MuxSource
        let file: MuxSource.Opened
        let policy: Policy
        let log: MuxLog
        let isCancelled: @Sendable () -> Bool
        let progress: (@Sendable (Double) -> Void)?

        var locator: MovieMemory.Locator? {
            source.identifier.map {
                MovieMemory.Locator(
                    identifier: $0, format: source.format, length: file.reader.length,
                    modificationDate: MuxIndexKey.stamp(file.modificationDate)
                )
            }
        }

        func log(_ level: MuxLog.Level, _ text: @autoclosure () -> String) {
            log.log(level, source, text())
        }
    }
}

// MARK: - Matroska

extension MuxMovieCache {
    private func matroskaMovie(_ request: Request) throws -> MuxMovie {
        prepareDecoders(request.log)
        // One file gets several assets: for the player, thumbnails, a waveform, an
        // export. After the first, none of them should have to read the file only to find
        // the movie that is in memory.
        let locator = request.locator
        if let locator, let movie = memory.withLock({ $0.movie(at: locator) }) { return movie }

        let reader = CachingReader(request.file.reader, windowSize: request.source.scanWindowSize)
        let demuxer = try MKVDemuxer(reader: reader)
        let key = MuxIndexKey.matroska(
            fileLength: reader.length,
            modificationDate: request.file.modificationDate,
            headerFingerprint: try demuxer.headerFingerprint()
        )
        let movie = try sharedMovie(key: key, request) { build in
            try makeMatroskaMovie(demuxer, key: key, request, build)
        }
        if let locator { memory.withLock { $0.associate(locator, key: key) } }
        return movie
    }

    private func prepareDecoders(_ log: MuxLog) {
        MuxDecoders.registerSupplementalDecoders()
        if !didLogDecoders.exchange(true, ordering: .relaxed) {
            log.log(.info, nil, "VP9 decoder available: \(MuxDecoders.decodesVP9)")
        }
    }

    /// From the stored index, or else from a scan.
    private func makeMatroskaMovie(
        _ demuxer: MKVDemuxer, key: String, _ request: Request, _ build: SharedBuild
    ) throws -> MuxMovie {
        if let index = storedIndex(key: key, for: demuxer, request) {
            do {
                let movie = try MKVMovieBuilder.build(demuxer: demuxer, index: index)
                request.log(.info, "index from the store, \(Self.summary(index)), header \(movie.header.count) bytes")
                return movie
            } catch {
                // An index is stored only after a movie was made of it. So this one is
                // damaged in a way that does not show, or reading failed. A scan
                // settles both, and replaces the index if it succeeds.
                request.log(.warning, "stored index not usable: \(MuxLog.describe(error))")
            }
        }
        guard request.policy == .scanIfNeeded else { throw MuxError.indexNotCached }
        build.beginScan()

        if !demuxer.skippedTracks.isEmpty {
            let skipped = demuxer.skippedTracks.map { "#\($0.number) \($0.codecID)" }.joined(separator: ", ")
            request.log(.info, "leaves out tracks that cannot be played: \(skipped)")
        }
        let (index, duration) = try inTurn(request, build) {
            let clock = ContinuousClock()
            let start = clock.now
            var logged = 0
            let index = try demuxer.buildIndex(
                progress: { fraction in
                    build.progress.send(fraction)
                    let tenths = Int(fraction * 10)
                    guard tenths > logged, tenths < 10 else { return }
                    logged = tenths
                    request.log(.debug, "indexing, \(tenths * 10)%")
                },
                isCancelled: { build.isAbandoned }
            )
            return (index, start.duration(to: clock.now))
        }
        let movie = try MKVMovieBuilder.build(demuxer: demuxer, index: index)
        request.log(
            .info,
            "indexed in \(Self.seconds(duration / .seconds(1))), \(Self.summary(index)), "
                + "header \(movie.header.count) bytes, duration \(Self.seconds(movie.duration.seconds))"
        )
        do {
            try store?.save(try index.encoded(), key: key)
        } catch {
            request.log(.warning, "index not stored: \(MuxLog.describe(error))")
        }
        return movie
    }

    private func storedIndex(key: String, for demuxer: MKVDemuxer, _ request: Request) -> MuxSampleIndex? {
        guard let store else { return nil }
        do {
            guard let data = try store.load(key: key) else { return nil }
            if let index = MuxSampleIndex(encoded: data), demuxer.matches(index) { return index }
            request.log(.info, "stored index is damaged or of another version")
            try store.remove(key: key)
        } catch {
            request.log(.warning, "index store failed: \(MuxLog.describe(error))")
        }
        return nil
    }

    /// Runs `scan` when no other scan of the same group is running.
    private func inTurn<T>(_ request: Request, _ build: SharedBuild, _ scan: () throws -> T) throws -> T {
        guard let group = request.file.scanGroup else { return try scan() }
        if gate.occupancy(of: group).isBusy { request.log(.info, "waits for another scan of the same group") }
        return try gate.withSlot(group: group, isCancelled: { build.isAbandoned }, scan)
    }

    private static func summary(_ index: MuxSampleIndex) -> String {
        index.tracks.map { "#\($0.trackNumber) \($0.sampleCount) samples" }.joined(separator: ", ")
    }

    private static func seconds(_ value: Double) -> String { String(format: "%.2f s", value) }
}

// MARK: - Sharing

extension MuxMovieCache {
    private enum Step {
        case found(MuxMovie)
        case join(SharedBuild, caller: UInt64)
        case make(SharedBuild)
    }

    /// The movie from memory, or from `make`, which runs once for all callers that ask
    /// for `key` meanwhile.
    private func sharedMovie(
        key: String, _ request: Request, make: (SharedBuild) throws -> MuxMovie
    ) throws -> MuxMovie {
        while true {
            if request.isCancelled() { throw MuxError.cancelled }
            let step: Step = memory.withLock { memory in
                if let movie = memory.movie(key: key) { return .found(movie) }
                if let build = memory.builds[key] {
                    return .join(build, caller: build.addCaller(request.isCancelled))
                }
                let build = SharedBuild()
                _ = build.addCaller(request.isCancelled)
                memory.builds[key] = build
                return .make(build)
            }
            switch step {
            case .found(let movie):
                return movie
            case .join(let build, let caller):
                // One that does not wait for a scan is not to hear of it either.
                let mayScan = request.policy == .scanIfNeeded
                let observer = mayScan ? request.progress.map { build.progress.add($0) } : nil
                defer {
                    build.removeCaller(caller)
                    if let observer { build.progress.remove(observer) }
                }
                let result = try build.wait(includingScan: mayScan, isCancelled: request.isCancelled)
                switch result {
                case .failure(MuxError.cancelled):
                    continue   // The others gave up, just before this one came.
                case .failure(MuxError.indexNotCached) where mayScan:
                    continue   // The other one was not to scan. This one is.
                default:
                    return try result.get()
                }
            case .make(let build):
                let observer = request.progress.map { build.progress.add($0) }
                let result = Result { try make(build) }
                if let observer { build.progress.remove(observer) }
                memory.withLock { memory in
                    memory.builds[key] = nil
                    if case .success(let movie) = result { memory.insert(movie, key: key) }
                }
                build.finish(result)
                return try result.get()
            }
        }
    }
}
