import Foundation
import Testing
@testable import TrimlyMuxKit

@Suite("Scan progress")
struct ScanProgressTests {
    @Test("everyone is told each fraction")
    func tellsAll() {
        let progress = ScanProgress()
        let a = ProgressLog(), b = ProgressLog()
        _ = progress.add(a.handler)
        _ = progress.add(b.handler)
        progress.send(0.25)
        progress.send(0.5)
        #expect(a.all == [0.25, 0.5])
        #expect(b.all == [0.25, 0.5])
    }

    @Test("one that joins late starts from where the scan is, one that joins early waits")
    func joining() {
        let progress = ScanProgress()
        let early = ProgressLog(), late = ProgressLog()
        _ = progress.add(early.handler)
        #expect(early.all.isEmpty)
        progress.send(0.1)
        progress.send(0.4)
        _ = progress.add(late.handler)
        #expect(late.all == [0.4])
        progress.send(0.6)
        #expect(late.all == [0.4, 0.6])
    }

    @Test("one that was removed is not told again")
    func removal() {
        let progress = ScanProgress()
        let kept = ProgressLog(), removed = ProgressLog()
        _ = progress.add(kept.handler)
        let token = progress.add(removed.handler)
        progress.send(0.2)
        progress.remove(token)
        progress.send(0.3)
        #expect(kept.all == [0.2, 0.3])
        #expect(removed.all == [0.2])
    }

    @Test("progress never goes back, repeats or leaves 0...1")
    func monotonic() {
        let progress = ScanProgress()
        let log = ProgressLog()
        _ = progress.add(log.handler)
        for fraction in [0.5, 0.3, 0.5, .nan, -1, 2, 1] { progress.send(fraction) }
        #expect(log.all == [0.5, 1])
    }

    @Test("a handler may remove itself")
    func removesItself() {
        let progress = ScanProgress()
        let log = ProgressLog()
        let token = Shared<UInt64?>(nil)
        token.value = progress.add { fraction in
            log.handler(fraction)
            if let token = token.value { progress.remove(token) }
        }
        progress.send(0.1)
        progress.send(0.2)
        #expect(log.all == [0.1])
    }

    /// The one that joins is told the latest fraction on its own thread, while the
    /// scan's thread goes on.
    @Test("one that joins while the scan goes on hears the fractions in order")
    func joiningConcurrently() async throws {
        for _ in 0..<200 {
            let progress = ScanProgress()
            progress.send(0)
            let log = ProgressLog()
            async let sending: Void = { for step in 1...20 { progress.send(Double(step) / 20) } }()
            async let joining = progress.add(log.handler)
            _ = await (sending, joining)
            #expect(log.all == log.all.sorted())
            #expect(log.all.last == 1)
        }
    }
}
