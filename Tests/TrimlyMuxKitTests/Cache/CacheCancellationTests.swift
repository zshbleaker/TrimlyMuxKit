import Foundation
import Testing
@testable import TrimlyMuxKit

/// What ``MuxMovieCache/movie(for:policy:progress:)`` throws when it is stopped. A scan
/// that is cancelled while it runs is in `SharedScanTests`.
@Suite("Movie cache, cancellation")
struct CacheCancellationTests {
    @Test("a task that is cancelled from the start gets a CancellationError, and nothing is opened")
    func cancelledTaskBefore() async {
        let opened = Shared(false)
        let file = MuxSource(name: "a", format: .matroska) {
            opened.value = true
            return MuxDataReader(Data())
        }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await MuxMovieCache(store: nil, log: .disabled).movie(for: file)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!opened.value)
    }

    @Test("a reader that says the work was stopped is heard, when the task was not cancelled")
    func readerStops() async throws {
        let file = MuxSource(name: "a", format: .matroska) { StoppingReader(length: 1 << 20) }
        await #expect(throws: MuxError.cancelled) { try await MuxMovieCache(store: nil, log: .disabled).movie(for: file) }
    }
}

/// Every read says that the work is to stop.
private struct StoppingReader: MuxByteReader {
    let length: Int64
    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int { throw MuxError.cancelled }
}
