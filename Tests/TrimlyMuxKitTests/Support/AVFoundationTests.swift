import Testing

/// Holds every suite that reads or exports with AVFoundation, and runs their tests one
/// at a time.
///
/// In parallel, all cases of all these suites start at once, which makes well over a
/// hundred asset readers. From some number on, none of them delivers a sample any more
/// and `copyNextSampleBuffer()` never returns (macOS 27). A new suite that uses
/// AVFoundation belongs in here, too.
@Suite("AVFoundation", .serialized)
enum AVFoundationTests {}
