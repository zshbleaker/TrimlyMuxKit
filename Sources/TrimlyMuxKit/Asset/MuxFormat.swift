/// A format that AVFoundation cannot open and this library can.
public enum MuxFormat: Hashable, Sendable {
    /// Matroska: MKV, MKA and WebM.
    case matroska

    /// The format of files with this extension, in upper or lower case: `mkv`, `mka`
    /// or `webm`. `nil` for any other.
    public init?(pathExtension: String) {
        switch pathExtension.lowercased() {
        case "mkv", "mka", "webm": self = .matroska
        default: return nil
        }
    }
}
