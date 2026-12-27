import Foundation

/// A file to open: where its bytes come from, and what format they are in.
///
/// For a file on a local or mounted volume a URL is enough:
///
/// ```swift
/// let source = MuxSource(url: movieURL, format: .matroska)
/// ```
///
/// For anything else, say how to make a ``MuxByteReader``, and as much as you know
/// about the file:
///
/// ```swift
/// let source = MuxSource(
///     name: "clip.mkv",
///     format: .matroska,
///     identifier: "archive:42/clip.mkv",
///     modificationDate: entry.date,
///     scanGroup: "archive:42"
/// ) {
///     try ArchiveReader(entry)
/// }
/// ```
///
/// Making a source opens nothing.
public struct MuxSource: Sendable {
    /// The file name. It is part of the URL of an asset, and a ``MuxLog`` handler gets
    /// it. It decides nothing.
    public let name: String
    public let format: MuxFormat
    /// The file, for a source made from a URL.
    public let url: URL?
    /// What tells the file from others: a path, a URL, a key.
    ///
    /// ``MuxMovieCache`` finds the movie of a file it has opened before by this, the
    /// length and the modification date, without reading anything. If it is `nil`, the
    /// header of the file is read each time. Omit the identifier if the same
    /// location can refer to different files of equal length and date, including
    /// when the date is missing or the account changes.
    public let identifier: String?
    /// When the file was last changed, if known. `nil` for a source made from a URL,
    /// where it is taken from the file on opening.
    ///
    /// Disk lookup checks the date and header fingerprint. Without a date, a change
    /// that alters neither the length nor the header of the file goes unnoticed.
    public let modificationDate: Date?
    /// What the bytes come from, such as a disk or a server.
    ///
    /// Of the files with the same group only one is scanned at a time, since several
    /// scans at once would only slow each other down. `nil` means no limit. It is `nil`
    /// for a source made from a URL as well, where the volume is taken on opening.
    public let scanGroup: String?
    /// How many bytes a scan reads at once. A larger window suits a source with a long
    /// round trip.
    public let scanWindowSize: Int
    /// Names the source in a log. Random, so that it says nothing about the file.
    let logID = String(UInt32.random(in: 0x1000_0000 ... .max), radix: 16)

    private let opener: @Sendable () throws -> Opened

    /// What is known once the file is open.
    struct Opened: Sendable {
        let reader: any MuxByteReader
        let modificationDate: Date?
        let scanGroup: String?
    }

    /// A window that suits a disk.
    public static let defaultScanWindowSize = 256 << 10

    /// A file on a local or mounted volume.
    ///
    /// - Parameters:
    ///   - url: A file URL. If it has a security scope, that is held while the file is
    ///     open; you need not hold it yourself.
    ///   - format: What the file is, whatever its extension says.
    public init(url: URL, format: MuxFormat) {
        name = url.lastPathComponent
        self.format = format
        self.url = url
        identifier = url.path
        modificationDate = nil
        scanGroup = nil
        scanWindowSize = Self.defaultScanWindowSize
        // Date and volume come from the open descriptor, so they are those of the file
        // that is read, even if another one takes its place at this path meanwhile.
        opener = {
            let reader = try MuxFileReader(url: url)
            return Opened(reader: reader, modificationDate: reader.modificationDate, scanGroup: reader.volume)
        }
    }

    /// A file from a source of your own.
    ///
    /// - Parameters:
    ///   - name: See ``name``.
    ///   - format: What the file is.
    ///   - identifier: See ``identifier``.
    ///   - modificationDate: See ``modificationDate``.
    ///   - scanGroup: See ``scanGroup``.
    ///   - scanWindowSize: See ``scanWindowSize``.
    ///   - makeReader: Opens the file. It is called each time the source is opened, on
    ///     a thread where it may block.
    public init(
        name: String,
        format: MuxFormat,
        identifier: String? = nil,
        modificationDate: Date? = nil,
        scanGroup: String? = nil,
        scanWindowSize: Int = MuxSource.defaultScanWindowSize,
        makeReader: @escaping @Sendable () throws -> any MuxByteReader
    ) {
        self.name = name
        self.format = format
        url = nil
        self.identifier = identifier
        self.modificationDate = modificationDate
        self.scanGroup = scanGroup
        self.scanWindowSize = max(scanWindowSize, 1)
        opener = {
            Opened(reader: try makeReader(), modificationDate: modificationDate, scanGroup: scanGroup)
        }
    }

    /// Blocks as long as opening the file does.
    func open() throws -> Opened { try opener() }
}
