import Foundation

/// Why a file cannot be opened or converted.
///
/// An error that a ``MuxByteReader`` throws is passed on as it is.
public enum MuxError: Error, Equatable, Sendable {
    /// The file is of another format. For Matroska: it is not EBML, or its DocType
    /// is neither `matroska` nor `webm`.
    case unrecognizedFormat
    /// The file is damaged. The text says what is wrong, for a log.
    case malformed(String)
    /// The file ends inside something that is needed, which starts at `offset`.
    case truncated(offset: Int64)
    /// No track can be played: the system has no decoder for the codecs, the tracks
    /// are compressed or encrypted, or they hold no samples. A file with video of
    /// which none can be played counts as well, even if its sound could be, so that
    /// a film does not open as a sound file.
    case noPlayableTracks
    /// The work was asked to stop, by cancelling the task or by a closure that says so:
    /// a scan, the wait for one, or a conversion.
    case cancelled
    /// Only a cached index was asked for, and there is none.
    case indexNotCached
    /// The file does not fit into the structures of a QuickTime movie. The text
    /// says what does not fit, for a log.
    case unrepresentable(String)
    /// A ``PCMFormat`` cannot be used: its number of channels or its sample rate is
    /// out of range. The text says which, for a log.
    case invalidPCMFormat(String)
    /// A raw PCM file holds no whole frame.
    case emptyPCM
    /// The samples do not fit into a WAV file, which ends at 4 GB. A ``MuxMovie``
    /// can be larger, see ``MuxMovie/init(pcm:byteCount:)``.
    case tooLargeForWAV
}

extension MuxError: LocalizedError {
    /// A sentence in English.
    public var errorDescription: String? {
        switch self {
        case .unrecognizedFormat: "The file is not in the expected format."
        case .malformed: "The file is damaged."
        case .truncated: "The file is incomplete."
        case .noPlayableTracks: "The file has no video or audio that can be played."
        case .cancelled: "The operation was cancelled."
        case .indexNotCached: "The file has not been indexed yet."
        case .unrepresentable: "The file cannot be presented as a movie."
        case .invalidPCMFormat: "The number of channels or the sample rate is not supported."
        case .emptyPCM: "The file holds no sound."
        case .tooLargeForWAV: "The sound is too long for a WAV file."
        }
    }
}
