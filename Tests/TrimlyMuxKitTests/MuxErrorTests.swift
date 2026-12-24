import Foundation
import Testing
import TrimlyMuxKit

@Suite("Errors")
struct MuxErrorTests {
    @Test("every error has a sentence", arguments: [
        MuxError.unrecognizedFormat, .malformed("x"), .truncated(offset: 1), .noPlayableTracks, .cancelled,
        .indexNotCached, .unrepresentable("x"), .invalidPCMFormat("x"), .emptyPCM, .tooLargeForWAV,
    ])
    func errorSentences(error: MuxError) throws {
        let sentence = try #require(error.errorDescription)
        #expect(sentence.hasSuffix(".") && sentence.first?.isUppercase == true)
        #expect((error as any Error).localizedDescription == sentence)
        #expect((error as NSError).localizedDescription == sentence)
    }
}
