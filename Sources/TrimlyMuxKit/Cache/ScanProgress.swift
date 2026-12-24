import Synchronization

/// The progress of one scan, passed on to every caller that waits for it, not only to
/// the one whose thread it runs on.
final class ScanProgress: Sendable {
    typealias Handler = @Sendable (Double) -> Void

    private struct State {
        var observers: [UInt64: Observer] = [:]
        var lastToken: UInt64 = 0
        var latest: Double?
    }

    private let state = Mutex(State())

    /// Adds `handler`. If the scan is already under way, it is told at once how far.
    func add(_ handler: @escaping Handler) -> UInt64 {
        let observer = Observer(handler)
        let (token, latest) = state.withLock { state in
            state.lastToken += 1
            state.observers[state.lastToken] = observer
            return (state.lastToken, state.latest)
        }
        if let latest { observer.tell(latest) }
        return token
    }

    func remove(_ token: UInt64) {
        state.withLock { $0.observers[token] = nil }
    }

    /// Tells everyone `fraction`, limited to 0...1, unless it is no step forward.
    /// Handlers run without the lock held, so one may remove itself.
    func send(_ fraction: Double) {
        guard fraction.isFinite else { return }
        let fraction = min(max(fraction, 0), 1)
        let observers: [Observer] = state.withLock { state in
            if let latest = state.latest, fraction <= latest { return [] }
            state.latest = fraction
            return Array(state.observers.values)
        }
        for observer in observers { observer.tell(fraction) }
    }

    /// One handler. A caller that joins gets the latest fraction on its own thread,
    /// while the scan's thread may already have the next one for it. The lock keeps the
    /// two in order.
    private final class Observer: Sendable {
        private let last = Mutex(-1.0)
        private let handler: Handler

        init(_ handler: @escaping Handler) { self.handler = handler }

        func tell(_ fraction: Double) {
            last.withLock { last in
                guard fraction > last else { return }
                last = fraction
                handler(fraction)
            }
        }
    }
}
