import CoreGraphics
import Foundation
import Testing
@testable import TrimlyMuxKit

/// The track list of files that hold more than the fixtures do, built in memory.
@Suite("Track list of a Matroska file")
struct MatroskaTrackTests {
    private typealias B = EBMLBytes

    private func tracks(_ entries: [UInt8]...) throws -> [MatroskaFile.Track] {
        let elements = entries.flatMap { B.element(EBMLID.trackEntry, $0) }
        return try MatroskaFile(reader: MuxDataReader(B.file(B.element(EBMLID.tracks, elements)))).tracks
    }

    @Test("subtitles and unknown kinds are listed, and not playable")
    func otherKinds() throws {
        let tracks = try tracks(
            B.uint(EBMLID.trackNumber, 7) + B.uint(EBMLID.trackType, 0x11) + B.string(EBMLID.codecID, "S_TEXT/UTF8")
                + B.string(EBMLID.name, "Forced") + B.string(EBMLID.language, "ger") + B.uint(EBMLID.flagDefault, 0),
            B.uint(EBMLID.trackNumber, 9) + B.uint(EBMLID.trackType, 0x21) + B.uint(EBMLID.flagEnabled, 0)
        )
        #expect(tracks.map(\.number) == [7, 9])
        #expect(tracks.map(\.kind) == [.subtitle, .other])
        #expect(tracks.map(\.isPlayable) == [false, false])
        #expect(tracks[0].name == "Forced")
        #expect(tracks[0].language == "ger")
        #expect(tracks.map(\.isDefault) == [false, true])
        #expect(tracks.map(\.isEnabled) == [true, false])
        #expect(tracks[0].video == nil && tracks[0].audio == nil)
    }

    @Test("a BCP 47 tag goes before the older code, and no language is English")
    func language() throws {
        let tracks = try tracks(
            B.uint(EBMLID.trackNumber, 1) + B.string(EBMLID.language, "por") + B.string(EBMLID.languageBCP47, "pt-BR"),
            B.uint(EBMLID.trackNumber, 2)
        )
        #expect(tracks.map(\.language) == ["pt-BR", "eng"])
    }

    @Test("the display size has square pixels, after cropping")
    func displaySize() throws {
        let video = B.uint(EBMLID.pixelWidth, 720) + B.uint(EBMLID.pixelHeight, 576)
        let common = B.uint(EBMLID.trackNumber, 1) + B.uint(EBMLID.trackType, 1) + B.string(EBMLID.codecID, "V_MPEG2")
        let wide = try #require(try tracks(common + B.element(EBMLID.video,
            video + B.uint(EBMLID.displayWidth, 1024) + B.uint(EBMLID.displayHeight, 576))).first)
        #expect(wide.video?.width == 720)
        #expect(wide.video?.displaySize == CGSize(width: 1024, height: 576))
        #expect(wide.video?.frameRate == nil)
        #expect(!wide.isPlayable)
        // More cropped than there is: damage.
        let nothing = try #require(try tracks(common + B.element(EBMLID.video, video + B.uint(EBMLID.pixelCropLeft, 800))).first)
        #expect(nothing.video?.displaySize.width == 0)
    }

    @Test("a compressed track is not playable; one with stripped headers is")
    func encodings() throws {
        func track(_ number: UInt64, algorithm: UInt64) -> [UInt8] {
            B.uint(EBMLID.trackNumber, number) + B.uint(EBMLID.trackType, 2) + B.string(EBMLID.codecID, "A_MPEG/L3")
                + B.element(EBMLID.audio, B.float(EBMLID.samplingFrequency, 48_000))
                + B.element(EBMLID.contentEncodings, B.element(EBMLID.contentEncoding,
                    B.element(EBMLID.contentCompression, B.uint(EBMLID.contentCompAlgo, algorithm))))
        }
        #expect(try tracks(track(1, algorithm: 0), track(2, algorithm: 3)).map(\.isPlayable) == [false, true])
    }
}
