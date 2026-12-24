/// A format that AVFoundation cannot open and this library can.
///
/// A later minor version may add cases, so a `switch` over them needs an
/// `@unknown default`.
#if hasAttribute(nonexhaustive)
@nonexhaustive
#endif
public enum MuxFormat: Hashable, Sendable {
    /// Matroska: MKV, MKA and WebM.
    case matroska
    /// Raw PCM: a file that holds nothing but samples. It does not say what they are,
    /// nor does its extension, so you have to.
    case pcm(PCMFormat)

    /// The format of files with this extension, in upper or lower case: `mkv`, `mka`
    /// or `webm`. `nil` for any other.
    ///
    /// A later version may recognize more extensions. For a fixed list, compare the
    /// extension yourself.
    public init?(pathExtension: String) {
        switch pathExtension.lowercased() {
        case "mkv", "mka", "webm": self = .matroska
        default: return nil
        }
    }
}
