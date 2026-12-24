import Foundation

/// Keeps the indexes of files that were scanned, so that they open at once the next
/// time.
///
/// ``MuxFileIndexStore`` keeps them in a directory. Implement the protocol to keep them
/// elsewhere, for example in a cache your app has already.
///
/// The data is opaque. An entry that turns out to be of another version or damaged is
/// removed and made anew, so a store need not check anything.
///
/// The methods are called on the thread that opens a file. They may block, but the file
/// opens only after they return. If one throws, that is logged and the file opens as if
/// there were no store.
public protocol MuxIndexStore: Sendable {
    /// The data saved for `key`, `nil` if there is none.
    ///
    /// - Parameter key: Letters, digits and hyphens. It identifies the content of the
    ///   file by its length, its modification date and its header, so it stays the same
    ///   when the file is moved, and it holds neither name nor path.
    func load(key: String) throws -> Data?

    /// Saves `data` for `key` in place of what is there.
    func save(_ data: Data, key: String) throws

    /// Removes what is there for `key`, if anything.
    func remove(key: String) throws
}

/// The keys of a ``MuxIndexStore``.
enum MuxIndexKey {
    /// The algorithm must not change: every index stored so far would be lost.
    static func matroska(fileLength: Int64, modificationDate: Date?, headerFingerprint: UInt64) -> String {
        "mkv-\(fileLength)-\(stamp(modificationDate))-\(String(headerFingerprint, radix: 16))"
    }

    /// The date in milliseconds, or a hyphen when there is none.
    static func stamp(_ date: Date?) -> String {
        date.flatMap { Int64(exactly: ($0.timeIntervalSince1970 * 1000).rounded()) }.map(String.init) ?? "-"
    }
}
