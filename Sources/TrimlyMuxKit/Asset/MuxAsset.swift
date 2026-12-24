import AVFoundation
import ObjectiveC

/// Makes assets of files that AVFoundation cannot open.
///
/// ```swift
/// let asset = MuxAsset.make(url: movieURL)
/// let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
/// ```
///
/// A raw PCM file does not say what it holds. So pass its format:
///
/// ```swift
/// let format = PCMFormat(encoding: .int16, sampleRate: 48_000, channels: 2)
/// let sound = MuxAsset.make(url: rawURL, format: .pcm(format))
/// ```
///
/// To AVFoundation such an asset is a QuickTime movie, so `AVPlayer`,
/// `AVAssetReader`, `AVAssetImageGenerator` and `AVAssetExportSession` all work with
/// it. Nothing is converted and no file is written: the asset reads from the source
/// file when AVFoundation asks for data.
///
/// Making an asset opens nothing yet. The first property you load opens the file,
/// and fails if that fails. If the cache has no index of a Matroska file, it is
/// scanned first, which for a long film takes a while. To show progress or to be able to stop,
/// call ``MuxMovieCache/movie(for:policy:progress:)`` before.
///
/// AVFoundation reports such a failure with an error of its own, mostly that the format is
/// not supported or the file is damaged. ``MuxMovieCache/movie(for:policy:progress:)``
/// throws the actual one, and ``MuxMovieCache/log`` gets it.
///
/// A scan that an asset began ends when the asset goes away. While AVFoundation loads a
/// property it holds on to the asset, also after the task that asked for it has been
/// cancelled. Call `cancelLoading()` on the asset to end that.
public enum MuxAsset {
    /// The scheme of the assets' URLs, which only their resource loader can read.
    static let scheme = "trimlymuxkit"

    // Safety: only the address is used, as the key of an associated object. The value is
    // never read or written.
    private nonisolated(unsafe) static var anchorKey: UInt8 = 0

    /// Whether ``make(url:format:options:cache:)`` recognizes files with this extension.
    ///
    /// A later version may recognize more. An app that wants a fixed list compares the
    /// extensions itself and passes `format:`.
    public static func canOpen(pathExtension: String) -> Bool {
        MuxFormat(pathExtension: pathExtension) != nil
    }

    /// Whether ``make(url:format:options:cache:)`` opens this URL itself when it is not
    /// told the format: a file URL with an extension it recognizes. A later version may
    /// recognize more, see ``canOpen(pathExtension:)``.
    public static func canOpen(_ url: URL) -> Bool {
        url.isFileURL && canOpen(pathExtension: url.pathExtension)
    }

    /// The asset of a file on a local or mounted volume.
    ///
    /// - Parameters:
    ///   - url: The file. If the URL has a security scope, it is held while the asset
    ///     has the file open.
    ///   - format: What the file is. If `nil`, the extension decides, and for a URL that
    ///     ``canOpen(_:)`` does not recognize you get a plain `AVURLAsset`.
    ///   - options: Options for `AVURLAsset`.
    ///   - cache: Where the movie of the file comes from. ``MuxMovieCache/shared`` stores
    ///     indexes in the user's `Caches`. An app with a cache of its own passes it in
    ///     every call, or it ends up with two stores.
    public static func make(
        url: URL,
        format: MuxFormat? = nil,
        options: [String: Any]? = nil,
        cache: MuxMovieCache = .shared
    ) -> AVURLAsset {
        let known = canOpen(url) ? MuxFormat(pathExtension: url.pathExtension) : nil
        guard let format = format ?? known else { return AVURLAsset(url: url, options: options) }
        return make(source: MuxSource(url: url, format: format), options: options, cache: cache)
    }

    /// The asset of any source.
    ///
    /// - Parameters:
    ///   - source: The file. It is opened once for the asset, and closed when the asset
    ///     goes away.
    ///   - options: Options for `AVURLAsset`.
    ///   - cache: Where the movie of the file comes from. It is ``MuxMovieCache/shared``
    ///     unless you pass your own, as for ``make(url:format:options:cache:)``.
    public static func make(
        source: MuxSource,
        options: [String: Any]? = nil,
        cache: MuxMovieCache = .shared
    ) -> AVURLAsset {
        let loader = MuxResourceLoader(source: source, cache: cache)
        let asset = AVURLAsset(url: assetURL(name: source.name), options: options)
        asset.resourceLoader.setDelegate(loader, queue: loader.queue)
        // The resource loader holds its delegate weakly. The asset keeps it.
        objc_setAssociatedObject(asset, &anchorKey, Anchor(loader: loader), .OBJC_ASSOCIATION_RETAIN)
        return asset
    }

    /// What an asset was made from, `nil` for an asset that this library did not make.
    public static func source(of asset: AVAsset) -> MuxSource? {
        (objc_getAssociatedObject(asset, &anchorKey) as? Anchor)?.loader.source
    }

    /// A URL that no other asset has. It ends in the file name, which some of
    /// AVFoundation's messages and metadata show.
    private static func assetURL(name: String) -> URL {
        let name = name.components(separatedBy: CharacterSet(charactersIn: "/\\?%#:\0")).joined(separator: "_")
        let base = URL(string: "\(scheme)://asset/\(UUID().uuidString)")!
        return base.appending(path: name.isEmpty ? "media" : name, directoryHint: .notDirectory)
    }

    /// Lives as long as the asset, and stops the loader with it. That also stops a scan
    /// that nobody else waits for.
    private final class Anchor: Sendable {
        let loader: MuxResourceLoader
        init(loader: MuxResourceLoader) { self.loader = loader }
        deinit { loader.stopServing() }
    }
}
