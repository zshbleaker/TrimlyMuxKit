import Foundation

/// Reads a source file on a local or mounted volume.
///
/// The file is open for as long as the reader lives. If `url` has a security scope,
/// the reader holds that too, because it usually outlives the scope that its creator
/// has.
///
/// Reading blocks as long as the volume takes, which for a server or a disk that has
/// to spin up can be seconds.
public final class MuxFileReader: MuxByteReader {
    public let length: Int64
    /// When the file was last changed, as of opening it.
    let modificationDate: Date
    /// The volume the file is on.
    let volume: String
    private let descriptor: Int32
    /// The URL whose security scope is held.
    private let scope: URL?

    /// Opens the file.
    ///
    /// - Parameter url: A file URL.
    /// - Throws: An error of `NSPOSIXErrorDomain` if the file cannot be opened.
    public init(url: URL) throws {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        let scope = url.startAccessingSecurityScopedResource() ? url : nil
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        var info = stat()
        guard descriptor >= 0, fstat(descriptor, &info) == 0 else {
            let code = errno
            if descriptor >= 0 { close(descriptor) }
            scope?.stopAccessingSecurityScopedResource()
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        self.scope = scope
        self.descriptor = descriptor
        length = Int64(info.st_size)
        volume = "dev:\(info.st_dev)"
        let modified = info.st_mtimespec
        modificationDate = Date(
            timeIntervalSince1970: TimeInterval(modified.tv_sec) + TimeInterval(modified.tv_nsec) / 1e9
        )
    }

    deinit {
        close(descriptor)
        scope?.stopAccessingSecurityScopedResource()
    }

    public func read(into buffer: UnsafeMutableRawBufferPointer, at offset: Int64) throws -> Int {
        guard offset >= 0 else { throw MuxError.truncated(offset: offset) }
        guard let base = buffer.baseAddress else { return 0 }
        var filled = 0
        while filled < buffer.count {
            // `pread` takes the offset, so concurrent reads share no file position.
            let count = pread(descriptor, base + filled, buffer.count - filled, offset + Int64(filled))
            if count < 0 {
                if errno == EINTR { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            if count == 0 { break }
            filled += count
        }
        return filled
    }
}
