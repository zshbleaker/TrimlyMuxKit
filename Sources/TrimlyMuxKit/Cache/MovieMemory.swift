import Foundation

/// The movies that ``MuxMovieCache`` keeps in memory, and those being made.
struct MovieMemory {
    /// Finds a movie without reading the file.
    ///
    /// A file that is rewritten in place with the same length and the same date to the
    /// millisecond is taken for the old one, for as long as that is in memory. The
    /// stored indexes are not reached this way.
    struct Locator: Hashable {
        let identifier: String
        let format: MuxFormat
        let length: Int64
        let modificationDate: String
    }

    /// Movies being made, by key.
    var builds: [String: SharedBuild] = [:]
    private let limit: Int
    private var movies: [String: MuxMovie] = [:]
    /// The keys of `movies`, the one used last at the end.
    private var recency: [String] = []
    /// The keys of `movies`, by where the file is.
    private var keys: [Locator: String] = [:]

    init(limit: Int) { self.limit = limit }

    mutating func movie(at locator: Locator) -> MuxMovie? {
        keys[locator].flatMap { movie(key: $0) }
    }

    mutating func movie(key: String) -> MuxMovie? {
        guard let movie = movies[key] else { return nil }
        touch(key)
        return movie
    }

    /// Notes that the file at `locator` is the one with `key`, if its movie is here.
    mutating func associate(_ locator: Locator, key: String) {
        if movies[key] != nil { keys[locator] = key }
    }

    /// Keeps `movie`, and drops the ones not used for longest beyond the limit. The one
    /// just added stays in any case.
    mutating func insert(_ movie: MuxMovie, key: String) {
        movies[key] = movie
        touch(key)
        var total = movies.values.reduce(0) { $0 + Self.cost($1) }
        while total > limit, recency.count > 1 {
            let oldest = recency.removeFirst()
            if let dropped = movies.removeValue(forKey: oldest) { total -= Self.cost(dropped) }
            keys = keys.filter { $0.value != oldest }
        }
    }

    private mutating func touch(_ key: String) {
        recency.removeAll { $0 == key }
        recency.append(key)
    }

    private static func cost(_ movie: MuxMovie) -> Int {
        movie.header.count + movie.prefixed.starts.count * 24
    }
}
