import Testing

/// Holds every suite that reads or exports with AVFoundation, and runs their tests one
/// at a time.
///
/// In parallel, all cases of all these suites start at once, which makes well over a
/// hundred asset readers. From some number on, none of them delivers a sample any more
/// and `copyNextSampleBuffer()` never returns (macOS 27). The VideoToolbox fallback
/// suite belongs in here too: it opens the same kind of readers. A new suite that
/// uses AVFoundation belongs in here as well.
@Suite("AVFoundation", .serialized)
enum AVFoundationTests {}
