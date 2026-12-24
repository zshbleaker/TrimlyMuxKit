import Foundation
import Synchronization
import Testing
@testable import TrimlyMuxKit

@Suite("Scan gate")
struct ScanGateTests {
    /// The order in which slots were held, and whether two were held at once.
    private final class Order: Sendable {
        private struct State {
            var names: [String] = []
            var running = 0
            var overlapped = false
        }
        private let state = Mutex(State())
        var names: [String] { state.withLock { $0.names } }
        var overlapped: Bool { state.withLock { $0.overlapped } }
        func enter(_ name: String) {
            state.withLock {
                $0.names.append(name)
                $0.running += 1
                if $0.running > 1 { $0.overlapped = true }
            }
        }
        func leave() { state.withLock { $0.running -= 1 } }
    }

    /// Takes the slot of `group` and holds it until the barrier is released.
    private func hold(_ gate: ScanGate, _ group: String) async -> (Barrier, BlockingCall<Void>) {
        let barrier = Barrier()
        let call = BlockingCall { try gate.withSlot(group: group, isCancelled: { false }) { barrier.pass() } }
        #expect(await barrier.isHolding())
        return (barrier, call)
    }

    @Test("callers of one group never overlap, and are served in the order they come")
    func serial() async throws {
        let gate = ScanGate()
        let order = Order()
        let (barrier, first) = await hold(gate, "g")
        var calls: [BlockingCall<Void>] = []
        for (position, name) in ["b", "c", "d"].enumerated() {
            calls.append(BlockingCall {
                try gate.withSlot(group: "g", isCancelled: { false }) {
                    order.enter(name)
                    Thread.sleep(forTimeInterval: 0.02)
                    order.leave()
                }
            })
            #expect(await eventually { gate.occupancy(of: "g").waiting == position + 1 })
        }
        #expect(order.names.isEmpty)
        barrier.release()
        for call in [first] + calls { try #require(await call.finished()).get() }
        #expect(order.names == ["b", "c", "d"])
        #expect(!order.overlapped)
        #expect(gate.occupancy(of: "g") == (false, 0))
    }

    @Test("one that gives up leaves the queue and never runs")
    func cancelledWhileWaiting() async throws {
        let gate = ScanGate()
        let (barrier, holder) = await hold(gate, "g")
        let cancelled = Shared(false), ran = Shared(false)
        let waiter = BlockingCall {
            try gate.withSlot(group: "g", isCancelled: { cancelled.value }) { ran.value = true }
        }
        #expect(await eventually { gate.occupancy(of: "g").waiting == 1 })
        cancelled.value = true
        let result = try #require(await waiter.finished())
        #expect(throws: MuxError.cancelled) { try result.get() }
        #expect(!ran.value)
        #expect(gate.occupancy(of: "g") == (true, 0), "the slot is still taken, and nobody waits")
        barrier.release()
        _ = await holder.finished()
        #expect(gate.occupancy(of: "g") == (false, 0))
    }

    @Test("one that has given up already does not take a free slot")
    func cancelledBefore() {
        let gate = ScanGate()
        var ran = false
        #expect(throws: MuxError.cancelled) {
            try gate.withSlot(group: "g", isCancelled: { true }) { ran = true }
        }
        #expect(!ran)
        #expect(gate.occupancy(of: "g") == (false, 0))
    }

    @Test("the slot becomes free when the work throws")
    func releasedOnThrow() throws {
        struct Failure: Error {}
        let gate = ScanGate()
        #expect(throws: Failure.self) {
            try gate.withSlot(group: "g", isCancelled: { false }) { throw Failure() }
        }
        #expect(gate.occupancy(of: "g") == (false, 0))
        #expect(try gate.withSlot(group: "g", isCancelled: { false }) { 7 } == 7)
    }

    @Test("groups do not wait for each other")
    func groups() async throws {
        let gate = ScanGate()
        let (barrier, holder) = await hold(gate, "a")
        #expect(try gate.withSlot(group: "b", isCancelled: { false }) { 1 } == 1)
        barrier.release()
        _ = await holder.finished()
    }
}
