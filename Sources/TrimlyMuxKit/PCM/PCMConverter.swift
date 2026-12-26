import Foundation

/// Writes raw PCM as a WAV file, for where a file is needed, for example to pass it
/// on to another program.
///
/// To play, read or export raw PCM no file is needed, see ``MuxAsset``.
///
/// The samples stay what they are. Only their byte order becomes little-endian, which
/// is the only one a WAV file has. A partial frame at the end of the source is left
/// out.
///
/// The sizes in a WAV file end at 4 GB. A longer one is written as RF64 (EBU Tech
/// 3306), which is a WAV file with sizes of 64 bits, also named `.wav`. AVFoundation
/// reads it. A program that knows only plain WAV files does not.
///
/// The file is written beside its destination and renamed when it is complete,
/// replacing what is there. If anything fails, or the conversion is cancelled,
/// nothing is left behind and an existing file stays. The directory has to exist. The
/// memory needed does not depend on the length of the file.
public enum PCMConverter {
    /// Converts a file on disk.
    ///
    /// It blocks until the file is written. Call it from a thread or a dispatch queue
    /// of your own.
    ///
    /// - Parameters:
    ///   - source: The raw PCM file. If its URL is security-scoped, access is started
    ///     and stopped here.
    ///   - format: What the samples in it are.
    ///   - destination: Where the WAV file goes.
    ///   - isCancelled: Asked again and again. Return `true` to stop. By default it is
    ///     whether the current task is cancelled, if there is one.
    /// - Throws: ``MuxError/invalidPCMFormat(_:)``, ``MuxError/emptyPCM``,
    ///   ``MuxError/truncated(offset:)`` if the file gets shorter meanwhile,
    ///   ``MuxError/cancelled``, and what reading and writing throw.
    public static func writeWAV(
        from source: URL,
        format: PCMFormat,
        to destination: URL,
        isCancelled: () -> Bool = { Task.isCancelled }
    ) throws {
        try format.validate()
        let isSecurityScoped = source.startAccessingSecurityScopedResource()
        defer { if isSecurityScoped { source.stopAccessingSecurityScopedResource() } }

        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let byteCount = Int64(clamping: try input.seekToEnd())
        try input.seek(toOffset: 0)

        let layout = try WAVLayout(format: format, byteCount: byteCount)
        let writer = try WAVFileWriter(layout: layout, destination: destination)
        do {
            var offset: Int64 = 0
            while let range = layout.chunk(at: offset) {
                if isCancelled() { throw MuxError.cancelled }
                // `FileHandle` may autorelease what it read, which would otherwise pile
                // up until the end.
                try autoreleasepool {
                    guard let samples = try input.read(upToCount: range.count), samples.count == range.count else {
                        throw MuxError.truncated(offset: offset)
                    }
                    try writer.append(samples)
                }
                offset = range.upperBound
            }
            if isCancelled() { throw MuxError.cancelled }
            try writer.finish()
        } catch {
            writer.discard()
            throw error
        }
    }

    /// Converts what a closure delivers, for example from a server.
    ///
    /// ```swift
    /// try await PCMConverter.writeWAV(byteCount: file.size, format: format, to: url) { range in
    ///     try await connection.read(file, range)
    /// }
    /// ```
    ///
    /// To convert a part of a source, pass the length of that part, and add to each
    /// range where it starts, which has to be the start of a frame.
    ///
    /// The next piece is asked for when the one before is written. The file is written
    /// on a dispatch queue, so a slow disk does not hold up other tasks.
    ///
    /// - Parameters:
    ///   - byteCount: The length of the source in bytes.
    ///   - format: What the samples in it are.
    ///   - destination: Where the WAV file goes.
    ///   - read: Returns the bytes of the source in a range, all of them. The ranges
    ///     follow each other, and have a length of about 2 MB.
    /// - Throws: ``MuxError/invalidPCMFormat(_:)``, ``MuxError/emptyPCM``,
    ///   ``MuxError/truncated(offset:)`` if `read` returns too few bytes,
    ///   ``MuxError/malformed(_:)`` if it returns too many, `CancellationError` if the
    ///   task is cancelled, and what `read` and writing throw.
    public static func writeWAV(
        byteCount: Int64,
        format: PCMFormat,
        to destination: URL,
        read: (Range<Int64>) async throws -> Data
    ) async throws {
        let layout = try WAVLayout(format: format, byteCount: byteCount)
        try Task.checkCancellation()
        let file = WAVFileQueue()
        do {
            try await file.open(layout: layout, destination: destination)
            var offset: Int64 = 0
            while let range = layout.chunk(at: offset) {
                try Task.checkCancellation()
                let samples = try await read(range)
                guard samples.count >= range.count else { throw MuxError.truncated(offset: offset) }
                // More than was asked for is not the start of the range with something
                // after it, but likely another range, such as the whole file.
                guard samples.count == range.count else {
                    throw MuxError.malformed("\(samples.count) bytes for a range of \(range.count)")
                }
                try await file.append(samples)
                offset = range.upperBound
            }
            try Task.checkCancellation()
            try await file.finish()
        } catch {
            await file.discard()
            // `read` may use what stops with `MuxError.cancelled`.
            if case MuxError.cancelled = error { try Task.checkCancellation() }
            throw error
        }
    }
}
