import CryptoKit
import Foundation

/// Keeps indexes as files in a directory.
///
/// An index takes about 2 MB for a film of two hours, and some KB for a short clip. When
/// the files take more than ``byteLimit``, those not used for longest are removed.
///
/// Several stores, also in different processes, may use the same directory. Files that
/// are not the store's own are left alone. Choose a directory whose content may be lost
/// and is not backed up, such as one in `Caches`.
public struct MuxFileIndexStore: MuxIndexStore {
    public static let defaultByteLimit: Int64 = 128 << 20
    /// 60 days.
    public static let defaultMaximumAge: TimeInterval = 60 * 24 * 60 * 60

    static let pathExtension = "muxindex"
    /// How far the date of the last use may lag behind. Without that, each opening of a
    /// file would write to the disk.
    static let useDateTolerance: TimeInterval = 60 * 60

    public let directory: URL
    /// How many bytes the indexes may take together.
    public let byteLimit: Int64
    /// After how many seconds without use an index is removed.
    public let maximumAge: TimeInterval

    /// Does not touch the disk. The directory is created when the first index is saved.
    public init(
        directory: URL,
        byteLimit: Int64 = MuxFileIndexStore.defaultByteLimit,
        maximumAge: TimeInterval = MuxFileIndexStore.defaultMaximumAge
    ) {
        self.directory = directory
        self.byteLimit = byteLimit
        self.maximumAge = maximumAge
    }

    public func load(key: String) throws -> Data? {
        let url = fileURL(key: key)
        // The modification date of a file is the date of its last use.
        guard let lastUse = Self.values(of: url)?.lastUse else { return nil }
        let now = Date()
        guard now.timeIntervalSince(lastUse) <= maximumAge else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return nil   // Another process has just removed it.
        }
        if now.timeIntervalSince(lastUse) >= Self.useDateTolerance {
            try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
        }
        return data
    }

    public func save(_ data: Data, key: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: fileURL(key: key), options: .atomic)
        // Listing the directory each time is fine: before each save a whole file was
        // scanned.
        cleanUp()
    }

    public func remove(key: String) throws {
        do {
            try FileManager.default.removeItem(at: fileURL(key: key))
        } catch CocoaError.fileNoSuchFile {
            // Nothing to remove.
        }
    }

    /// Keys are hashed, so any text can be one, whatever it would mean in a path.
    func fileURL(key: String) -> URL {
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: "\(hash).\(Self.pathExtension)", directoryHint: .notDirectory)
    }

    /// Removes what is too old, and then what is beyond the limit, the least recently
    /// used first. Another process may do the same meanwhile, so a file that is gone is
    /// no failure.
    private func cleanUp() {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(Self.keys),
            options: .skipsHiddenFiles
        )) ?? []
        var files: [(url: URL, size: Int64, lastUse: Date)] = urls
            .filter { $0.pathExtension == Self.pathExtension }
            .compactMap { url in Self.values(of: url).map { (url, $0.size, $0.lastUse) } }
            .sorted { $0.lastUse > $1.lastUse }
        var total = files.reduce(0) { $0 + $1.size }
        let oldest = Date(timeIntervalSinceNow: -maximumAge)
        while let file = files.last, file.lastUse < oldest || total > byteLimit {
            try? FileManager.default.removeItem(at: file.url)
            total -= file.size
            files.removeLast()
        }
    }

    private static let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]

    private static func values(of url: URL) -> (size: Int64, lastUse: Date)? {
        guard let values = try? url.resourceValues(forKeys: keys),
              let lastUse = values.contentModificationDate
        else { return nil }
        return (Int64(values.fileSize ?? 0), lastUse)
    }
}
