import Foundation

/// Vorbis as Matroska stores it: CodecPrivate holds the three header packets
/// (identification, comment, setup) in Xiph lacing, the same bytes CoreAudio takes
/// as the magic cookie of an Ogg Vorbis file.
///
/// Only the identification header is read, to check the private data and to get the
/// rate and the channels.
struct VorbisHeaders: Equatable, Sendable {
    var channels: Int
    var sampleRate: Int

    init?(codecPrivate data: Data) {
        let b = [UInt8](data)
        // Xiph lacing: packet count − 1, then every size but the last as a run
        // of 255s ended by a smaller byte.
        guard b.count > 1, b[0] == 2 else { return nil }
        var i = 1
        var sizes: [Int] = []
        for _ in 0..<2 {
            var size = 0
            while i < b.count, b[i] == 255 { size += 255; i += 1 }
            guard i < b.count else { return nil }
            size += Int(b[i])
            i += 1
            sizes.append(size)
        }
        // Identification header (Vorbis I spec §4.2.2): type 1, "vorbis",
        // version 0, channels, rate (little-endian), bitrates, block sizes, framing.
        let id = Array(b.dropFirst(i).prefix(sizes[0]))
        guard sizes[0] >= 30, sizes.reduce(i, +) < b.count, id.count >= 30,
              id[0] == 1, id[1..<7].elementsEqual("vorbis".utf8),
              id[7..<11].allSatisfy({ $0 == 0 }), id[11] > 0
        else { return nil }
        channels = Int(id[11])
        sampleRate = Int(id[12]) | Int(id[13]) << 8 | Int(id[14]) << 16 | Int(id[15]) << 24
        guard sampleRate > 0 else { return nil }
    }
}
