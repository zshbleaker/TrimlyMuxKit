import AVFoundation
import Foundation
import Synchronization
import TrimlyMuxKit

// Tests that wait do so without blocking: a test runs in Swift's cooperative pool, and
// AVFoundation delivers no sample while all threads of that are blocked. What has to
// block runs on a thread of its own.

/// Whether `condition` becomes true. The deadline is there to find a hang, not to
/// measure speed.
func eventually(within seconds: Double = 60, _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while true {
        if condition() { return true }
        if ContinuousClock.now >= deadline { return false }
        try? await Task.sleep(for: .milliseconds(10))
    }
}

/// A value that several threads use.
final class Shared<Value: Sendable>: Sendable {
    private let storage: Mutex<Value>
    init(_ value: Value) { storage = Mutex(value) }
    var value: Value {
        get { storage.withLock { $0 } }
        set { storage.withLock { $0 = newValue } }
    }
    func update(_ body: @Sendable (inout Value) -> Void) { storage.withLock { body(&$0) } }
}

/// Collects what a progress handler is told.
final class ProgressLog: Sendable {
    private let values = Shared<[Double]>([])
    var all: [Double] { values.value }
    var handler: @Sendable (Double) -> Void { { [values] fraction in values.update { $0.append(fraction) } } }
}

/// Runs a call that blocks on a thread of its own.
final class BlockingCall<Value: Sendable>: Sendable {
    private let outcome = Shared<Result<Value, any Error>?>(nil)

    init(_ body: @escaping @Sendable () throws -> Value) {
        Thread.detachNewThread { [outcome] in outcome.value = Result { try body() } }
    }

    /// `nil` while the call runs.
    var result: Result<Value, any Error>? { outcome.value }
    var isRunning: Bool { result == nil }

    /// The result, `nil` if the call hangs.
    func finished() async -> Result<Value, any Error>? {
        _ = await eventually { !isRunning }
        return result
    }
}

/// Stops the first thread that comes by until it is released.
final class Barrier: Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let arrived = Atomic(false)

    /// Blocks the first time it is called, and never after.
    func pass() {
        guard !arrived.exchange(true, ordering: .acquiringAndReleasing) else { return }
        // The timeout is only there so that a test that fails does not leave a thread.
        _ = semaphore.wait(timeout: .now() + 120)
    }

    func isHolding() async -> Bool { await eventually { arrived.load(ordering: .acquiring) } }
    func release() { semaphore.signal() }
}

/// Stops the first read that begins at or after an offset until it is released, like a
/// source that has become slow.
final class HoldingReader: MuxByteReader {
    let barrier = Barrier()
    let bytesRead = Shared(0)
    private let base: MuxDataReader
    private let offset: Int64
    var length: Int64 { base.length }

    init(_ data: Data, holdingAt offset: Int64) {
        base = MuxDataReader(data)
        self.offset = offset
    }

    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int {
        if offset >= self.offset { barrier.pass() }
        let count = try base.read(into: buffer, at: offset)
        bytesRead.update { $0 += count }
        return count
    }
}

extension AVAssetReaderOutput {
    /// `copyNextSampleBuffer()` on another thread than the caller's. Await each call
    /// before the next.
    func nextSampleBuffer() async -> CMSampleBuffer? {
        // Safety: the caller waits, so only one thread uses the output at a time, and the
        // buffer is handed over.
        struct Transfer<Value>: @unchecked Sendable { let value: Value }
        let output = Transfer(value: self)
        return await withCheckedContinuation { (continuation: CheckedContinuation<Transfer<CMSampleBuffer?>, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Transfer(value: output.value.copyNextSampleBuffer()))
            }
        }.value
    }
}

/// Runs `body` with a new directory, and removes it after.
func withTemporaryDirectory<T>(_ body: (URL) async throws -> T) async throws -> T {
    let directory = FileManager.default.temporaryDirectory
        .appending(path: "TrimlyMuxKitTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    return try await body(directory)
}
