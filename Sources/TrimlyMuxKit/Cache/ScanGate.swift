import Foundation

/// Lets one scan per group run at a time.
///
/// A scan reads a whole file from front to back. Several at once on one disk are not
/// several fast reads but seeks, and on one network link they share its bandwidth. A
/// group is whatever the caller says, such as a volume or a server. Callers are served
/// in the order they come, and one that gives up leaves the queue.
///
/// Waiting blocks the thread.
// Safety: `groups` and `lastTicket` are touched only while `condition` is held. A
// `Mutex` cannot be waited on.
final class ScanGate: @unchecked Sendable {
    /// How often a caller that waits looks whether it is cancelled. A free slot wakes
    /// it at once.
    static let pollInterval: TimeInterval = 0.1

    private struct Group {
        var isBusy = false
        var queue: [UInt64] = []
    }

    private let condition = NSCondition()
    private var groups: [String: Group] = [:]
    private var lastTicket: UInt64 = 0

    /// Runs `body` once the slot of `group` is free, and holds the slot meanwhile.
    ///
    /// Throws ``MuxError/cancelled`` without running `body` if `isCancelled` returns
    /// true before that. `isCancelled` is called without the lock held.
    func withSlot<T>(group: String, isCancelled: () -> Bool, _ body: () throws -> T) throws -> T {
        try acquire(group, isCancelled: isCancelled)
        defer { release(group) }
        return try body()
    }

    /// Whether the slot of `group` is taken, and how many callers wait for it.
    func occupancy(of group: String) -> (isBusy: Bool, waiting: Int) {
        condition.withLock {
            let state = groups[group]
            return (state?.isBusy ?? false, state?.queue.count ?? 0)
        }
    }

    private func acquire(_ group: String, isCancelled: () -> Bool) throws {
        // Who has given up already does not take the slot, free or not.
        if isCancelled() { throw MuxError.cancelled }
        condition.lock()
        defer { condition.unlock() }
        lastTicket += 1
        let ticket = lastTicket
        groups[group, default: Group()].queue.append(ticket)
        while !take(group, ticket: ticket) {
            condition.unlock()
            let cancelled = isCancelled()
            condition.lock()
            if cancelled {
                groups[group]?.queue.removeAll { $0 == ticket }
                dropIfIdle(group)
                condition.broadcast()   // The next in line may be first now.
                throw MuxError.cancelled
            }
            // The slot may have become free while the lock was not held.
            if take(group, ticket: ticket) { return }
            condition.wait(until: Date(timeIntervalSinceNow: Self.pollInterval))
        }
    }

    /// Takes the slot if it is free and `ticket` is first in line. Lock held.
    private func take(_ group: String, ticket: UInt64) -> Bool {
        guard let state = groups[group], !state.isBusy, state.queue.first == ticket else { return false }
        groups[group]?.isBusy = true
        groups[group]?.queue.removeFirst()
        return true
    }

    private func release(_ group: String) {
        condition.withLock {
            groups[group]?.isBusy = false
            dropIfIdle(group)
            condition.broadcast()
        }
    }

    /// Lock held.
    private func dropIfIdle(_ group: String) {
        if let state = groups[group], !state.isBusy, state.queue.isEmpty { groups[group] = nil }
    }
}
