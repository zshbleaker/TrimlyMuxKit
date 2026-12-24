import Foundation

/// A minimal box reader for the tests: type → payload ranges, by path.
struct BoxTree {
    let data: Data
    private(set) var boxes: [(path: String, range: Range<Int>)] = []

    init(_ data: Data) {
        self.data = data
        walk(0..<data.count, path: "")
    }

    private mutating func walk(_ range: Range<Int>, path: String) {
        var i = range.lowerBound
        while i + 8 <= range.upperBound {
            var size = Int(u32(i))
            let type = String(decoding: data[(data.startIndex + i + 4)..<(data.startIndex + i + 8)], as: UTF8.self)
            var header = 8
            if size == 1 { size = Int(u64(i + 8)); header = 16 }
            guard size >= header else { return }
            let full = path + "/" + type
            boxes.append((full, (i + header)..<min(i + size, range.upperBound)))
            if ["moov", "trak", "edts", "mdia", "minf", "dinf", "stbl"].contains(type) {
                walk((i + header)..<(i + size), path: full)
            }
            if type == "mdat" { return }
            i += size
        }
    }

    func u32(_ offset: Int) -> UInt32 {
        data[(data.startIndex + offset)..<(data.startIndex + offset + 4)].reduce(0) { $0 << 8 | UInt32($1) }
    }

    func u64(_ offset: Int) -> UInt64 {
        data[(data.startIndex + offset)..<(data.startIndex + offset + 8)].reduce(0) { $0 << 8 | UInt64($1) }
    }

    func all(_ path: String) -> [Range<Int>] { boxes.filter { $0.path == path }.map(\.range) }
}
