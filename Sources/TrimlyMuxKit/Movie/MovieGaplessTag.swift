import Foundation

/// The `iTunSMPB` item that states how much of a movie's AAC audio is encoder
/// priming and padding. Apple's own encoder writes the same one.
///
/// AVFoundation takes the duration of AAC audio as the media less Apple's 2112
/// priming frames, whatever the edit list says, unless this item states otherwise.
/// After the 1024 frames of priming that ffmpeg writes, that is 1088 frames short.
/// It is more than a packet, so the last packet lies past the asset's end, and an
/// `AVAssetReader` without a `timeRange` returns it or not depending on timing: on
/// macOS 27.3 about 2 % of reads lost it, and none did with the item. ffmpeg's own
/// audio-only MOVs lose it in the same way.
///
/// The item applies to the whole movie: its priming is taken off every audio track.
/// Beside an AAC track it cut the length of 1024 frames off a FLAC track. So it is
/// written only when one statement is true of all of them.
struct MovieGaplessTag: Equatable, Sendable {
    /// One audio track, in its media timescale.
    struct AudioTrack: Equatable, Sendable {
        var isAAC: Bool
        var timescale: UInt32
        /// The media range the edit list presents, and the media's length.
        var presented: Range<Int64>
        var mediaDuration: Int64
    }

    var priming: UInt32
    var padding: UInt32
    var validFrames: Int64

    /// The statement for a movie with these audio tracks; `nil` when there is
    /// none, or when no single one fits. Tracks of different lengths take the
    /// longest: the item bounds the movie, each edit list its own track.
    init?(audioTracks: [AudioTrack]) {
        guard let first = audioTracks.first,
              audioTracks.allSatisfy({
                  $0.isAAC && $0.timescale == first.timescale && $0.presented.lowerBound == first.presented.lowerBound
              }),
              let longest = audioTracks.max(by: { $0.presented.count < $1.presented.count }),
              !longest.presented.isEmpty,
              let priming = UInt32(exactly: longest.presented.lowerBound),
              let padding = UInt32(exactly: max(0, longest.mediaDuration - longest.presented.upperBound))
        else { return nil }
        self.priming = priming
        self.padding = padding
        validFrames = longest.presented.upperBound - longest.presented.lowerBound
    }

    /// The item's text: twelve hexadecimal fields, of which the second to
    /// fourth are priming, padding and valid frames; the rest are unused.
    var text: String {
        func hex(_ value: UInt64, digits: Int) -> String {
            let digitsOnly = String(value, radix: 16, uppercase: true)
            return String(repeating: "0", count: max(0, digits - digitsOnly.count)) + digitsOnly
        }
        let unused = hex(0, digits: 8)
        let fields = [unused, hex(UInt64(priming), digits: 8), hex(UInt64(padding), digits: 8),
                      hex(UInt64(validFrames), digits: 16)] + Array(repeating: unused, count: 8)
        return fields.map { " " + $0 }.joined()
    }

    /// `udta/meta/ilst/----`, the iTunes flavour (`meta` is a full box:
    /// AVFoundation ignores the item in QuickTime's plain one).
    func write(to w: inout QuickTimeBoxWriter) throws {
        try w.box("udta") { w in
            try w.fullBox("meta") { w in
                try w.fullBox("hdlr") { w in
                    w.zeros(4)
                    w.fourCC("mdir")
                    w.fourCC("appl")
                    w.zeros(8)
                    w.u8(0)                     // empty name
                }
                try w.box("ilst") { w in
                    try w.box("----") { w in
                        try w.fullBox("mean") { w in w.append(Data("com.apple.iTunes".utf8)) }
                        try w.fullBox("name") { w in w.append(Data("iTunSMPB".utf8)) }
                        try w.box("data") { w in
                            w.u32(1)            // UTF-8
                            w.u32(0)            // locale
                            w.append(Data(text.utf8))
                        }
                    }
                }
            }
        }
    }
}
