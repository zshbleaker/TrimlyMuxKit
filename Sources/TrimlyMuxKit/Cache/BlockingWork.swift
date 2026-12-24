import Dispatch
import Synchronization

/// Runs work that blocks without holding a thread of Swift's cooperative pool.
///
/// The pool has as many threads as there are processors and adds none for one that
/// is blocked. If enough of them wait for something that itself needs the pool,
/// nothing goes on in the whole process. The global dispatch queues do add threads.
enum BlockingWork {
    /// Runs `body` on a global queue while the caller is suspended. `body` gets a
    /// closure that tells whether the calling task has been cancelled.
    static func run<T: Sendable>(
        _ body: @escaping @Sendable (_ isCancelled: @escaping @Sendable () -> Bool) throws -> T
    ) async throws -> T {
        let flag = Flag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result { try body { flag.isSet } })
                }
            }
        } onCancel: {
            flag.set()
        }
    }

    private final class Flag: Sendable {
        private let value = Atomic(false)
        var isSet: Bool { value.load(ordering: .acquiring) }
        func set() { value.store(true, ordering: .releasing) }
    }
}
