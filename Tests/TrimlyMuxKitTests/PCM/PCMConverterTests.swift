import Foundation
import Testing
@testable import TrimlyMuxKit

@Suite("WAV conversion", .timeLimit(.minutes(2)))
struct PCMConverterTests {
    private static let stereo = PCMFormat(encoding: .int16, sampleRate: 44_100, channels: 2)

    /// Several pieces and half a sample too much for 2 × 16 bits.
    private static let source = PCMPattern(format: stereo).data(frames: 0..<1_310_720) + Data([1, 2, 3])

    private func files(in directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }

    private func slice(_ data: Data, _ range: Range<Int64>) -> Data {
        data.subdata(in: Int(range.lowerBound)..<Int(range.upperBound))
    }

    @Test("the whole file, byte for byte")
    func fileBytes() async throws {
        try await withTemporaryDirectory { directory in
            let output = directory.appending(component: "out.wav")
            // Two frames of three bytes per sample, and one byte too much.
            let format = PCMFormat(encoding: .int24, byteOrder: .big, sampleRate: 48_000, channels: 2)
            let source = Data([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13])
            try await PCMConverter.writeWAV(byteCount: 13, format: format, to: output) { slice(source, $0) }
            let riffSize: [UInt8] = [48, 0, 0, 0]
            let description: [UInt8] = [
                16, 0, 0, 0, 1, 0, 2, 0, 0x80, 0xBB, 0, 0, 0, 0x65, 4, 0, 6, 0, 24, 0,
            ]
            let data: [UInt8] = [12, 0, 0, 0, 3, 2, 1, 6, 5, 4, 9, 8, 7, 12, 11, 10]
            let expected = Data(Array("RIFF".utf8) + riffSize + Array("WAVEfmt ".utf8) + description + Array("data".utf8) + data)
            expectSame(try Data(contentsOf: output), expected)
        }
    }

    @Test("a file and a closure give the same WAV", arguments: PCMFormat.layouts(sampleRate: 48_000, channels: 6))
    func bothForms(format: PCMFormat) async throws {
        try await withTemporaryDirectory { directory in
            let raw = directory.appending(component: "in.pcm")
            try Self.source.write(to: raw)
            let fromFile = directory.appending(component: "file.wav")
            let fromClosure = directory.appending(component: "closure.wav")
            try PCMConverter.writeWAV(from: raw, format: format, to: fromFile)
            var ranges: [Range<Int64>] = []
            try await PCMConverter.writeWAV(byteCount: Int64(Self.source.count), format: format, to: fromClosure) {
                ranges.append($0)
                return slice(Self.source, $0)
            }

            let wav = try Data(contentsOf: fromFile)
            expectSame(try Data(contentsOf: fromClosure), wav)
            let width = format.encoding.bytesPerSample
            var samples = Array(Self.source.prefix(Self.source.count / format.bytesPerFrame * format.bytesPerFrame))
            if format.byteOrder == .big {
                for start in stride(from: 0, to: samples.count, by: width) { samples[start..<(start + width)].reverse() }
            }
            #expect(wav.count == 44 + samples.count)
            #expect(wav.dropFirst(44).elementsEqual(samples))
            #expect(try files(in: directory) == ["closure.wav", "file.wav", "in.pcm"])

            // In order, without gaps, one piece of whole frames at a time.
            #expect(ranges.count == 3)
            #expect(ranges.first?.lowerBound == 0 && ranges.last?.upperBound == Int64(samples.count))
            #expect(zip(ranges, ranges.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound })
            #expect(ranges.allSatisfy { $0.count <= 2 << 20 && $0.count % format.bytesPerFrame == 0 })
        }
    }

    @Test("no whole frame", arguments: [0, 1, 3])
    func empty(byteCount: Int) async throws {
        try await withTemporaryDirectory { directory in
            let raw = directory.appending(component: "in.pcm")
            let output = directory.appending(component: "out.wav")
            try Data(count: byteCount).write(to: raw)
            #expect(throws: MuxError.emptyPCM) { try PCMConverter.writeWAV(from: raw, format: Self.stereo, to: output) }
            await #expect(throws: MuxError.emptyPCM) {
                try await PCMConverter.writeWAV(byteCount: Int64(byteCount), format: Self.stereo, to: output) { slice(Data(count: byteCount), $0) }
            }
            #expect(try files(in: directory) == ["in.pcm"])
        }
    }

    @Test("up to the limit of 32 bits it is a plain WAV, above it RF64")
    func header() throws {
        let format = PCMFormat(encoding: .int24, byteOrder: .big, sampleRate: 96_000, channels: 2)
        let plain = try WAVLayout(format: format, byteCount: 4_294_967_250)
        #expect(plain.sourceByteCount == 4_294_967_250)
        #expect(plain.header.count == 44)
        #expect(plain.header.prefix(8) == Data(Array("RIFF".utf8) + [0xF6, 0xFF, 0xFF, 0xFF]))
        #expect(plain.header.suffix(4) == Data([0xD2, 0xFF, 0xFF, 0xFF]))

        // One frame more, which makes 0x2AAA_AAA4 of them.
        let long = try WAVLayout(format: format, byteCount: 4_294_967_256)
        #expect(long.sourceByteCount == 4_294_967_256)
        let unknown: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF]
        let sizes: [UInt8] = [
            28, 0, 0, 0,
            0x20, 0, 0, 0, 1, 0, 0, 0,  // the file without its first 8 bytes
            0xD8, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0,  // the samples in bytes
            0xA4, 0xAA, 0xAA, 0x2A, 0, 0, 0, 0,  // the frames
            0, 0, 0, 0,  // no sizes of other chunks
        ]
        let description: [UInt8] = [16, 0, 0, 0, 1, 0, 2, 0, 0, 0x77, 1, 0, 0, 0xCA, 8, 0, 6, 0, 24, 0]
        let expected = Array("RF64".utf8) + unknown + Array("WAVEds64".utf8) + sizes
            + Array("fmt ".utf8) + description + Array("data".utf8) + unknown
        #expect(Array(long.header) == expected)
    }

    @Test("the limit is the same for every length of a frame")
    func limit() throws {
        let mono = PCMFormat(encoding: .uint8, sampleRate: 8_000, channels: 1)
        let limit = Int64(UInt32.max) - 44
        #expect(try WAVLayout(format: mono, byteCount: limit).header.count == 44)
        #expect(try WAVLayout(format: mono, byteCount: limit + 1).header.count == 80)
        // No length is too much, and none overflows.
        #expect(try WAVLayout(format: mono, byteCount: .max).sourceByteCount == .max)
    }

    /// Stops after the first piece, so nothing near 4 GB is written.
    @Test("a source of more than 4 GB is converted")
    func beyond4GB() async throws {
        struct Enough: Error {}
        let byteCount: Int64 = 5_000_000_000
        let header = try WAVLayout(format: Self.stereo, byteCount: byteCount).header
        try await withTemporaryDirectory { directory in
            func firstBytes() throws -> Data {
                let name = try files(in: directory).first { $0.hasSuffix(".partial") }
                let file = try FileHandle(forReadingFrom: directory.appending(component: name ?? "none"))
                defer { try? file.close() }
                return try file.read(upToCount: 84) ?? Data()
            }
            await #expect(throws: Enough.self) {
                try await PCMConverter.writeWAV(byteCount: byteCount, format: Self.stereo, to: directory.appending(component: "a.wav")) {
                    guard $0.lowerBound == 0 else {
                        #expect(try firstBytes() == header + Data([7, 7, 7, 7]))
                        throw Enough()
                    }
                    return Data(repeating: 7, count: $0.count)
                }
            }

            let raw = directory.appending(component: "in.pcm")
            try Data(repeating: 7, count: 4).write(to: raw)
            // A sparse file, which takes no space.
            truncate(raw.path, off_t(byteCount))
            var asked = 0
            #expect(throws: MuxError.cancelled) {
                try PCMConverter.writeWAV(from: raw, format: Self.stereo, to: directory.appending(component: "b.wav")) {
                    asked += 1
                    guard asked == 2 else { return false }
                    #expect((try? firstBytes()) == header + Data([7, 7, 7, 7]))
                    return true
                }
            }
            #expect(asked == 2)
            #expect(try files(in: directory) == ["in.pcm"])
        }
    }

    @Test("the closure has to return what was asked for")
    func wrongLength() async throws {
        try await withTemporaryDirectory { directory in
            let output = directory.appending(component: "out.wav")
            let byteCount = Int64(Self.source.count)
            await #expect(throws: MuxError.truncated(offset: 2 << 20)) {
                try await PCMConverter.writeWAV(byteCount: byteCount, format: Self.stereo, to: output) {
                    $0.lowerBound == 0 ? slice(Self.source, $0) : slice(Self.source, $0).dropLast()
                }
            }
            await #expect(throws: MuxError.malformed("\(byteCount) bytes for a range of 2097152")) {
                try await PCMConverter.writeWAV(byteCount: byteCount, format: Self.stereo, to: output) { _ in Self.source }
            }
            let left = try files(in: directory)
            #expect(left.isEmpty)
        }
    }

    @Test("a file that gets shorter meanwhile")
    func shrinkingFile() async throws {
        try await withTemporaryDirectory { directory in
            let raw = directory.appending(component: "in.pcm")
            try Self.source.write(to: raw)
            #expect(throws: MuxError.truncated(offset: 2 << 20)) {
                try PCMConverter.writeWAV(from: raw, format: Self.stereo, to: directory.appending(component: "out.wav")) {
                    truncate(raw.path, 3 << 20)
                    return false
                }
            }
            #expect(try files(in: directory) == ["in.pcm"])
        }
    }

    @Test("an error passes through, and the file that was there stays")
    func readFails() async throws {
        try await withTemporaryDirectory { directory in
            let output = directory.appending(component: "out.wav")
            try Data("before".utf8).write(to: output)
            await #expect(throws: URLError(.timedOut)) {
                try await PCMConverter.writeWAV(byteCount: Int64(Self.source.count), format: Self.stereo, to: output) {
                    guard $0.lowerBound == 0 else { throw URLError(.timedOut) }
                    return slice(Self.source, $0)
                }
            }
            #expect(try files(in: directory) == ["out.wav"])
            #expect(try Data(contentsOf: output) == Data("before".utf8))
        }
    }

    @Test("cancelling leaves nothing behind", arguments: [1, 2, 3])
    func cancelled(piece: Int) async throws {
        try await withTemporaryDirectory { directory in
            let raw = directory.appending(component: "in.pcm")
            let output = directory.appending(component: "out.wav")
            try Self.source.write(to: raw)
            // The source has three pieces; cancelled during the last, it still stops.
            let task = Task {
                var pieces = 0
                try await PCMConverter.writeWAV(byteCount: Int64(Self.source.count), format: Self.stereo, to: output) {
                    pieces += 1
                    if pieces == piece { withUnsafeCurrentTask { $0?.cancel() } }
                    return slice(Self.source, $0)
                }
            }
            await #expect(throws: CancellationError.self) { try await task.value }

            var asked = 0
            #expect(throws: MuxError.cancelled) {
                try PCMConverter.writeWAV(from: raw, format: Self.stereo, to: output) {
                    asked += 1
                    return asked > piece
                }
            }
            #expect(try files(in: directory) == ["in.pcm"])
        }
    }

    @Test("what the read closure throws to stop depends on whether the task was cancelled", arguments: [false, true])
    func readStops(cancels: Bool) async throws {
        try await withTemporaryDirectory { directory in
            let output = directory.appending(component: "out.wav")
            let task = Task {
                try await PCMConverter.writeWAV(byteCount: 4, format: Self.stereo, to: output) { _ in
                    if cancels { withUnsafeCurrentTask { $0?.cancel() } }
                    throw MuxError.cancelled
                }
            }
            if cancels {
                await #expect(throws: CancellationError.self) { try await task.value }
            } else {
                await #expect(throws: MuxError.cancelled) { try await task.value }
            }
            let left = try files(in: directory)
            #expect(left.isEmpty)
        }
    }

    @Test("a cancelled task stops the conversion of a file, too")
    func cancelledTask() async throws {
        try await withTemporaryDirectory { directory in
            let raw = directory.appending(component: "in.pcm")
            try Self.source.write(to: raw)
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                try PCMConverter.writeWAV(from: raw, format: Self.stereo, to: directory.appending(component: "out.wav"))
            }
            await #expect(throws: MuxError.cancelled) { try await task.value }
            #expect(try files(in: directory) == ["in.pcm"])
        }
    }

    @Test("a destination that cannot be written")
    func badDestination() async throws {
        try await withTemporaryDirectory { directory in
            let missing = directory.appending(components: "missing", "out.wav")
            await #expect(throws: (any Error).self) {
                try await PCMConverter.writeWAV(byteCount: 4, format: Self.stereo, to: missing) { slice(Self.source, $0) }
            }
            // A directory cannot be replaced by a file. It fails only at the end.
            let occupied = directory.appending(component: "out.wav", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: occupied, withIntermediateDirectories: false)
            await #expect(throws: POSIXError.self) {
                try await PCMConverter.writeWAV(byteCount: 4, format: Self.stereo, to: occupied) { slice(Self.source, $0) }
            }
            #expect(try files(in: directory) == ["out.wav"])
        }
    }

    @Test("several conversions may have the same destination")
    func concurrentWriters() async throws {
        try await withTemporaryDirectory { directory in
            let output = directory.appending(component: "out.wav")
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<12 {
                    group.addTask {
                        try await PCMConverter.writeWAV(byteCount: Int64(Self.source.count), format: Self.stereo, to: output) {
                            Self.source.subdata(in: Int($0.lowerBound)..<Int($0.upperBound))
                        }
                    }
                }
                try await group.waitForAll()
            }
            #expect(try Data(contentsOf: output).count == 44 + 1_310_720 * 4)
            #expect(try files(in: directory) == ["out.wav"])
        }
    }
}
