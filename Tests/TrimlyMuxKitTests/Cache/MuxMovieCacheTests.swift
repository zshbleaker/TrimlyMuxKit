import CoreMedia
import Foundation
import Testing
@testable import TrimlyMuxKit

/// Small windows, so that the number of bytes read tells a look at the header from a
/// scan.
private let window = 4 << 10

private func source(
    _ reader: any MuxByteReader, name: String = "a.mkv", identifier: String? = nil,
    modificationDate: Date? = nil, group: String? = nil
) -> MuxSource {
    MuxSource(
        name: name, format: .matroska, identifier: identifier, modificationDate: modificationDate,
        scanGroup: group, scanWindowSize: window
    ) { reader }
}

private func memoryCache() -> MuxMovieCache { MuxMovieCache(store: nil, log: .disabled) }

/// Memory, stored index, scan.
@Suite("Movie cache")
struct MuxMovieCacheTests {
    @Test("both ways of asking give the movie of the file", arguments: ["h264_bframes_aac.mkv", "prores_pcm.mkv"])
    func movie(name: String) async throws {
        let (demuxer, index) = try MKVFixtures.index(name)
        let expected = try MKVMovieBuilder.build(demuxer: demuxer, index: index).header
        let file = MuxSource(url: MKVFixtures.url(name), format: .matroska)
        #expect(try await memoryCache().movie(for: file).header == expected)
        let cache = memoryCache()
        let call = BlockingCall { try cache.waitForMovie(for: file) }
        #expect(try #require(await call.finished()).get().header == expected)
    }

    @Test("a second cache with the same store makes the movie without a scan")
    func storedIndex() async throws {
        let data = try MKVFixtures.data("prores_pcm.mkv")
        try await withTemporaryDirectory { directory in
            let store = MuxFileIndexStore(directory: directory)
            let scanning = CountingReader(data)
            let progress = ProgressLog()
            let scanned = try await MuxMovieCache(store: store, log: .disabled)
                .movie(for: source(scanning), progress: progress.handler)
            #expect(scanning.bytesRead > data.count / 2)
            #expect(progress.all.last == 1)

            let second = MuxMovieCache(store: store, log: .disabled)
            let reading = CountingReader(data)
            let silent = ProgressLog()
            let stored = try await second.movie(for: source(reading), policy: .cachedOnly, progress: silent.handler)
            #expect(reading.bytesRead < data.count / 10, "read \(reading.bytesRead) of \(data.count)")
            #expect(stored.header == scanned.header)
            #expect(silent.all.isEmpty, "no scan, no progress")

            // Now from memory, for which the store is not needed.
            try FileManager.default.removeItem(at: directory)
            let again = CountingReader(data)
            _ = try await second.movie(for: source(again), policy: .cachedOnly, progress: silent.handler)
            #expect(again.bytesRead < data.count / 10)
            #expect(silent.all.isEmpty)
        }
    }

    @Test("a known identifier finds the movie in memory without reading a byte")
    func identifier() async throws {
        let data = try MKVFixtures.data("h264_mp3.mkv")
        let cache = memoryCache()
        let date = Date(timeIntervalSince1970: 100)
        let built = try await cache.movie(
            for: source(MuxDataReader(data), identifier: "/v/a.mkv", modificationDate: date)
        )
        let second = CountingReader(data)
        let found = try await cache.movie(for: source(second, identifier: "/v/a.mkv", modificationDate: date))
        #expect(second.bytesRead == 0)
        #expect(found.header == built.header)

        // With another date or length it is another file, whose header is read as for any
        // first opening. The same goes for a source that does not say what it is.
        for other in [
            (data, "/v/a.mkv", date.addingTimeInterval(1)), (data + [0], "/v/a.mkv", date), (data, nil, date),
        ] as [(Data, String?, Date)] {
            let reader = CountingReader(other.0)
            _ = try await cache.movie(for: source(reader, identifier: other.1, modificationDate: other.2))
            #expect(reader.bytesRead > 0)
        }
    }

    @Test("a file found once under another identifier is known under both")
    func twoIdentifiers() async throws {
        let data = try MKVFixtures.data("h264_mp3.mkv")
        let cache = memoryCache()
        for identifier in ["a", "b"] {
            _ = try await cache.movie(for: source(MuxDataReader(data), identifier: identifier))
        }
        let reader = CountingReader(data)
        for identifier in ["a", "b"] { _ = try await cache.movie(for: source(reader, identifier: identifier)) }
        #expect(reader.bytesRead == 0)
    }

    @Test("memory keeps the movies used last, and always one")
    func memoryLimit() async throws {
        let cache = MuxMovieCache(store: nil, memoryLimit: 1, log: .disabled)
        let first = MuxDataReader(try MKVFixtures.data("h264_mp3.mkv"))
        let second = MuxDataReader(try MKVFixtures.data("h264_flac.mkv"))
        _ = try await cache.movie(for: source(first, identifier: "1"))
        _ = try await cache.movie(for: source(first, identifier: "1"), policy: .cachedOnly)
        _ = try await cache.movie(for: source(second, identifier: "2"))
        _ = try await cache.movie(for: source(second, identifier: "2"), policy: .cachedOnly)
        await #expect(throws: MuxError.indexNotCached) {
            try await cache.movie(for: source(first, identifier: "1"), policy: .cachedOnly)
        }
    }

    @Test("asked for a cached index only, it never scans")
    func cachedOnly() async throws {
        let data = try MKVFixtures.data("h264_flac.mkv")
        let cache = memoryCache()
        let reader = CountingReader(data)
        let progress = ProgressLog()
        await #expect(throws: MuxError.indexNotCached) {
            try await cache.movie(for: source(reader), policy: .cachedOnly, progress: progress.handler)
        }
        #expect(reader.bytesRead < data.count / 4)
        #expect(progress.all.isEmpty)
        _ = try await cache.movie(for: source(reader))
        _ = try await cache.movie(for: source(reader), policy: .cachedOnly)
    }

    @Test("raw PCM takes no scan: nothing is read, stored, waited for or reported")
    func pcm() async throws {
        let store = HoldingStore(nil)
        let cache = MuxMovieCache(store: store, log: .disabled)
        let format = PCMFormat(encoding: .int16, sampleRate: 48_000, channels: 2)
        let reader = CountingReader(Data(count: 4_096))
        let file = MuxSource(name: "a", format: .pcm(format), identifier: "a", scanGroup: "disk") { reader }
        let progress = ProgressLog()
        let barrier = Barrier()
        let scan = BlockingCall { try cache.gate.withSlot(group: "disk", isCancelled: { false }) { barrier.pass() } }
        #expect(await barrier.isHolding())
        for policy in [MuxMovieCache.Policy.cachedOnly, .scanIfNeeded] {
            let movie = try await cache.movie(for: file, policy: policy, progress: progress.handler)
            #expect(try movie.header == MuxMovie(pcm: format, byteCount: 4_096).header)
        }
        #expect(scan.isRunning)
        barrier.release()
        #expect(reader.bytesRead == 0 && store.loads.value == 0 && progress.all.isEmpty)
        // Another format of the same file is another movie.
        let mono = PCMFormat(encoding: .int16, sampleRate: 48_000, channels: 1)
        let other = MuxSource(name: "a", format: .pcm(mono), identifier: "a") { reader }
        #expect(try await cache.movie(for: other).duration == CMTime(value: 2_048, timescale: 48_000))
    }

    @Test("what cannot be opened says why")
    func failures() async throws {
        struct Offline: Error {}
        let cache = memoryCache()
        await #expect(throws: MuxError.unrecognizedFormat) {
            try await cache.movie(for: source(MuxDataReader(Data(repeating: 0x42, count: 4096))))
        }
        await #expect(throws: MuxError.noPlayableTracks) {
            try await cache.movie(for: MuxSource(url: MKVFixtures.url("vp8_opus.webm"), format: .matroska))
        }
        await #expect(throws: Offline.self) {
            try await cache.movie(for: MuxSource(name: "a", format: .matroska) { throw Offline() })
        }
    }

    @Test("a call that is cancelled from the start opens nothing")
    func cancelledBefore() throws {
        let opened = Shared(false)
        let file = MuxSource(name: "a", format: .matroska) {
            opened.value = true
            return MuxDataReader(Data())
        }
        #expect(throws: MuxError.cancelled) { try memoryCache().waitForMovie(for: file, isCancelled: { true }) }
        #expect(!opened.value)
    }

    @Test("a task that is cancelled from the start gets a CancellationError, and nothing is opened")
    func cancelledTaskBefore() async {
        let opened = Shared(false)
        let file = MuxSource(name: "a", format: .matroska) {
            opened.value = true
            return MuxDataReader(Data())
        }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await memoryCache().movie(for: file)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!opened.value)
    }

    @Test("a reader that says the work was stopped is heard, when the task was not cancelled")
    func readerStops() async throws {
        let file = source(StoppingReader(length: 1 << 20))
        await #expect(throws: MuxError.cancelled) { try await memoryCache().movie(for: file) }
    }
}

/// Several callers at once.
@Suite("Movie cache, shared scans")
struct SharedScanTests {
    /// A scan that is held in the middle by a handler of its progress.
    private func heldScan(
        _ cache: MuxMovieCache, _ reader: any MuxByteReader, group: String? = nil,
        isCancelled: @escaping @Sendable () -> Bool = { false }, log: ProgressLog = ProgressLog()
    ) async -> (Barrier, BlockingCall<MuxMovie>) {
        let barrier = Barrier()
        let call = BlockingCall {
            try cache.waitForMovie(for: source(reader, group: group), isCancelled: isCancelled) { fraction in
                log.handler(fraction)
                barrier.pass()
            }
        }
        #expect(await barrier.isHolding())
        return (barrier, call)
    }

    private func reader(_ name: String = "prores_pcm.mkv") throws -> CountingReader {
        CountingReader(try MKVFixtures.data(name))
    }

    @Test("callers of one file share its scan, and all hear its progress")
    func sharing() async throws {
        let cache = memoryCache()
        let owner = ProgressLog(), joiner = ProgressLog()
        let (barrier, first) = await heldScan(cache, try reader(), log: owner)
        let second = try reader()
        let joined = Task { try await cache.movie(for: source(second), progress: joiner.handler) }
        // It hears at once how far the scan is, so then it has joined.
        #expect(await eventually { !joiner.all.isEmpty })
        #expect(joiner.all == owner.all)
        barrier.release()
        let header = try #require(await first.finished()).get().header
        #expect(try await joined.value.header == header)
        #expect(owner.all.last == 1 && owner.all == owner.all.sorted())
        #expect(joiner.all.last == 1 && joiner.all == joiner.all.sorted())
        #expect(second.bytesRead < Int(second.length) / 10, "the second did not scan")
    }

    @Test("one that joined can give up without disturbing the scan")
    func joinerGivesUp() async throws {
        let cache = memoryCache()
        let (barrier, first) = await heldScan(cache, try reader())
        let log = ProgressLog()
        let other = try reader()
        let joined = Task { try await cache.movie(for: source(other), progress: log.handler) }
        #expect(await eventually { !log.all.isEmpty })
        joined.cancel()
        await #expect(throws: CancellationError.self) { try await joined.value }
        #expect(first.isRunning)
        barrier.release()
        _ = try #require(await first.finished()).get()
    }

    @Test("the scan goes on for the others when the one that began it gives up")
    func ownerGivesUp() async throws {
        let cache = memoryCache()
        let cancelled = Shared(false)
        let (barrier, first) = await heldScan(cache, try reader(), isCancelled: { cancelled.value })
        let log = ProgressLog()
        let other = try reader()
        let joined = Task { try await cache.movie(for: source(other), progress: log.handler) }
        #expect(await eventually { !log.all.isEmpty })
        cancelled.value = true
        barrier.release()
        _ = try await joined.value
        #expect(other.bytesRead < Int(other.length) / 10)
        _ = await first.finished()
    }

    @Test("the scan stops when all have given up, which is not held against the file")
    func allGiveUp() async throws {
        let cache = memoryCache()
        let cancelled = Shared(false)
        let scanning = try reader()
        let (barrier, first) = await heldScan(cache, scanning, isCancelled: { cancelled.value })
        let log = ProgressLog()
        let other = try reader()
        let joined = Task { try await cache.movie(for: source(other), progress: log.handler) }
        #expect(await eventually { !log.all.isEmpty })
        cancelled.value = true
        joined.cancel()
        await #expect(throws: CancellationError.self) { try await joined.value }
        barrier.release()
        let result = try #require(await first.finished())
        #expect(throws: MuxError.cancelled) { try result.get() }
        #expect(scanning.bytesRead < Int(scanning.length))
        _ = try await cache.movie(for: source(scanning))
    }

    /// As when the source of the first caller is closed: its reader throws, though
    /// others still wait.
    @Test("one that waited begins anew when the scan was cancelled under it")
    func retries() async throws {
        let cache = memoryCache()
        let data = try MKVFixtures.data("prores_pcm.mkv")
        let failing = CancelledReader(data, from: Int64(data.count / 2))
        let first = BlockingCall { try cache.waitForMovie(for: source(failing)) }
        #expect(await failing.barrier.isHolding())
        let log = ProgressLog()
        let joined = Task { try await cache.movie(for: source(MuxDataReader(data)), progress: log.handler) }
        #expect(await eventually { !log.all.isEmpty })
        failing.barrier.release()
        _ = try await joined.value
        let result = try #require(await first.finished())
        #expect(throws: MuxError.cancelled) { try result.get() }
    }

    @Test("one that may scan does so when the one it waited for was not to")
    func joinsCachedOnly() async throws {
        let store = HoldingStore(nil)
        let cache = MuxMovieCache(store: store, log: .disabled)
        let flac = try reader("h264_flac.mkv")
        let first = Task { try await cache.movie(for: source(flac), policy: .cachedOnly) }
        #expect(await store.barrier.isHolding())
        let second = Task { try await cache.movie(for: source(flac)) }
        try await Task.sleep(for: .milliseconds(200))
        store.barrier.release()
        await #expect(throws: MuxError.indexNotCached) { try await first.value }
        _ = try await second.value
    }

    @Test("asked for a cached index only, it does not wait for the scan of another, which goes on")
    func cachedOnlyLeavesScan() async throws {
        let cache = memoryCache()
        let (barrier, first) = await heldScan(cache, try reader(), group: "disk")
        let log = ProgressLog()
        let other = try reader()
        let asking = BlockingCall {
            try cache.waitForMovie(for: source(other, group: "disk"), policy: .cachedOnly, progress: log.handler)
        }
        #expect(await eventually(within: 10) { !asking.isRunning })
        #expect(first.isRunning)
        barrier.release()
        let result = try #require(await asking.finished())
        #expect(throws: MuxError.indexNotCached) { try result.get() }
        #expect(log.all.isEmpty)
        _ = try #require(await first.finished()).get()
        _ = try await cache.movie(for: source(other), policy: .cachedOnly)
    }

    @Test("nor does it wait for a scan that waits for its turn")
    func cachedOnlyLeavesQueue() async throws {
        let cache = memoryCache()
        let (barrier, first) = await heldScan(cache, try reader(), group: "disk")
        let flac = try reader("h264_flac.mkv")
        let waiting = Task { try await cache.movie(for: source(flac, group: "disk")) }
        #expect(await eventually { cache.gate.occupancy(of: "disk").waiting == 1 })
        let asking = BlockingCall { try cache.waitForMovie(for: source(flac, group: "disk"), policy: .cachedOnly) }
        #expect(await eventually(within: 10) { !asking.isRunning })
        #expect(first.isRunning)
        #expect(cache.gate.occupancy(of: "disk").waiting == 1)
        barrier.release()
        let result = try #require(await asking.finished())
        #expect(throws: MuxError.indexNotCached) { try result.get() }
        _ = try #require(await first.finished()).get()
        _ = try await waiting.value
    }

    @Test("it leaves when the scan begins, but shares the look into the store before")
    func cachedOnlySharesStore() async throws {
        let data = try MKVFixtures.data("prores_pcm.mkv")
        let index = try MKVFixtures.index("prores_pcm.mkv").1.encoded()
        for stored in [index, nil] {
            let store = HoldingStore(stored)
            let cache = MuxMovieCache(store: store, log: .disabled)
            let scanning = HoldingReader(data, holdingAt: Int64(data.count / 2))
            let first = Task { try await cache.movie(for: source(scanning)) }
            #expect(await store.barrier.isHolding())
            let asking = BlockingCall { try cache.waitForMovie(for: source(MuxDataReader(data)), policy: .cachedOnly) }
            try await Task.sleep(for: .milliseconds(200))
            #expect(asking.isRunning)
            store.barrier.release()
            if stored == nil { #expect(await scanning.barrier.isHolding()) }
            #expect(await eventually(within: 10) { !asking.isRunning })
            scanning.barrier.release()
            let result = try #require(await asking.finished())
            if stored == nil {
                #expect(throws: MuxError.indexNotCached) { try result.get() }
            } else {
                #expect(throws: Never.self) { try result.get() }
            }
            #expect(store.loads.value == 1)
            _ = try await first.value
        }
    }

    @Test("cancelling a task ends its scan")
    func taskCancellation() async throws {
        let data = try MKVFixtures.data("prores_pcm.mkv")
        let reader = HoldingReader(data, holdingAt: Int64(data.count / 4))
        let cache = memoryCache()
        let task = Task { try await cache.movie(for: source(reader)) }
        #expect(await reader.barrier.isHolding())
        task.cancel()
        reader.barrier.release()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(reader.bytesRead.value < data.count)
    }

    // MARK: One scan per group

    @Test("two scans of one group run one after the other")
    func sameGroup() async throws {
        let cache = memoryCache()
        let (barrier, first) = await heldScan(cache, try reader(), group: "disk")
        let log = ProgressLog()
        let flac = try reader("h264_flac.mkv")
        let second = Task { try await cache.movie(for: source(flac, group: "disk"), progress: log.handler) }
        #expect(await eventually { cache.gate.occupancy(of: "disk").waiting == 1 })
        try await Task.sleep(for: .milliseconds(300))
        #expect(log.all.isEmpty)
        barrier.release()
        _ = try #require(await first.finished()).get()
        _ = try await second.value
        #expect(log.all.last == 1)
    }

    @Test("a scan of another group, or of none, does not wait", arguments: ["server", nil])
    func otherGroup(group: String?) async throws {
        let cache = memoryCache()
        let (barrier, first) = await heldScan(cache, try reader(), group: "disk")
        _ = try await cache.movie(for: source(try reader("h264_flac.mkv"), group: group))
        #expect(first.isRunning)
        barrier.release()
        _ = try #require(await first.finished()).get()
    }

    @Test("one that gives up while it waits for its turn never scans")
    func givesUpWaiting() async throws {
        let cache = memoryCache()
        let (barrier, first) = await heldScan(cache, try reader(), group: "disk")
        let log = ProgressLog()
        let flac = try reader("h264_flac.mkv")
        let waiting = Task { try await cache.movie(for: source(flac, group: "disk"), progress: log.handler) }
        #expect(await eventually { cache.gate.occupancy(of: "disk").waiting == 1 })
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        #expect(log.all.isEmpty)
        #expect(first.isRunning)
        barrier.release()
        _ = try #require(await first.finished()).get()
    }

    @Test("what needs no scan does not wait for one")
    func noScanNoWait() async throws {
        let cache = memoryCache()
        let known = try reader("h264_flac.mkv")
        _ = try await cache.movie(for: source(known, group: "disk"))
        let (barrier, first) = await heldScan(cache, try reader(), group: "disk")
        _ = try await cache.movie(for: source(known, group: "disk"))
        await #expect(throws: MuxError.indexNotCached) {
            try await cache.movie(for: source(try reader("h264_mp3.mkv"), group: "disk"), policy: .cachedOnly)
        }
        #expect(first.isRunning)
        barrier.release()
        _ = try #require(await first.finished()).get()
    }

    @Test("files on one volume are of one group, which the open file tells")
    func volume() throws {
        let files = try ["h264_flac.mkv", "prores_pcm.mkv"].map {
            let file = MuxSource(url: MKVFixtures.url($0), format: .matroska)
            #expect(file.scanGroup == nil && file.modificationDate == nil)
            return try file.open()
        }
        #expect(files[0].scanGroup != nil)
        #expect(files[0].scanGroup == files[1].scanGroup)
        #expect(files.allSatisfy { $0.modificationDate != nil })
    }
}

/// Holds the first look into the store until it is released.
private final class HoldingStore: MuxIndexStore {
    let barrier = Barrier()
    let loads = Shared(0)
    private let index: Data?

    init(_ index: Data?) { self.index = index }

    func load(key: String) -> Data? {
        loads.update { $0 += 1 }
        barrier.pass()
        return index
    }

    func save(_ data: Data, key: String) {}
    func remove(key: String) {}
}

/// Stops at an offset until it is released, and then is cancelled.
private final class CancelledReader: MuxByteReader {
    let barrier = Barrier()
    private let base: MuxDataReader
    private let offset: Int64
    var length: Int64 { base.length }

    init(_ data: Data, from offset: Int64) {
        base = MuxDataReader(data)
        self.offset = offset
    }

    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int {
        if offset >= self.offset {
            barrier.pass()
            throw MuxError.cancelled
        }
        return try base.read(into: buffer, at: offset)
    }
}

/// Every read says that the work is to stop.
private struct StoppingReader: MuxByteReader {
    let length: Int64
    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int { throw MuxError.cancelled }
}
