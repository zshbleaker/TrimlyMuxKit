import Foundation

/// A movie that is being made, and everyone who waits for it.
///
/// It is made on the thread of the caller that came first. The others join it, and it
/// stops only when all of them have given up.
// Safety: `result`, `isScanning`, `callers` and `lastToken` are touched only while `condition` is
// held. It is also what `wait` blocks on, which a `Mutex` cannot do. `progress` is
// Sendable itself.
final class SharedBuild: @unchecked Sendable {
    private let condition = NSCondition()
    private var result: Result<MuxMovie, any Error>?
    private var isScanning = false
    /// Tells for each caller whether it has given up.
    private var callers: [UInt64: @Sendable () -> Bool] = [:]
    private var lastToken: UInt64 = 0
    let progress = ScanProgress()

    func addCaller(_ isCancelled: @escaping @Sendable () -> Bool) -> UInt64 {
        condition.withLock {
            lastToken += 1
            callers[lastToken] = isCancelled
            return lastToken
        }
    }

    func removeCaller(_ token: UInt64) {
        condition.withLock { callers[token] = nil }
    }

    /// Whether every caller has given up.
    var isAbandoned: Bool {
        // The closures are not the library's, so they run without the lock held.
        let callers = condition.withLock { Array(callers.values) }
        return callers.allSatisfy { $0() }
    }

    /// Says that there is no index, so that a scan comes next, or the wait for its turn.
    func beginScan() {
        condition.withLock {
            isScanning = true
            condition.broadcast()
        }
    }

    func finish(_ result: Result<MuxMovie, any Error>) {
        condition.withLock {
            self.result = result
            condition.broadcast()
        }
    }

    /// Waits for the result.
    ///
    /// Throws ``MuxError/cancelled`` once `isCancelled` returns true and, unless
    /// `includingScan`, ``MuxError/indexNotCached`` once it takes a scan.
    func wait(includingScan: Bool, isCancelled: () -> Bool) throws -> Result<MuxMovie, any Error> {
        condition.lock()
        defer { condition.unlock() }
        while true {
            if let result { return result }
            if isScanning, !includingScan { throw MuxError.indexNotCached }
            condition.unlock()
            let cancelled = isCancelled()
            condition.lock()
            if cancelled { throw MuxError.cancelled }
            if result == nil, includingScan || !isScanning { condition.wait(until: Date(timeIntervalSinceNow: 0.1)) }
        }
    }
}
