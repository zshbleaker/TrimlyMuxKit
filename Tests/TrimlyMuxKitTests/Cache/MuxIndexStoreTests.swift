import Foundation
import Synchronization
import Testing
@testable import TrimlyMuxKit

@Suite("Index store in files")
struct MuxFileIndexStoreTests {
    private let day: TimeInterval = 24 * 60 * 60

    private func setLastUse(_ store: MuxFileIndexStore, _ key: String, ago: TimeInterval) throws {
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -ago)], ofItemAtPath: store.fileURL(key: key).path
        )
    }

    private func lastUse(_ store: MuxFileIndexStore, _ key: String) throws -> Date {
        let attributes = try FileManager.default.attributesOfItem(atPath: store.fileURL(key: key).path)
        return try #require(attributes[.modificationDate] as? Date)
    }

    private func files(in directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path)
    }

    @Test("what was saved is loaded, also by another store of the same directory")
    func roundTrip() async throws {
        try await withTemporaryDirectory { directory in
            let store = MuxFileIndexStore(directory: directory)
            #expect(try store.load(key: "k") == nil)
            try store.save(Data([1, 2, 3]), key: "k")
            #expect(try MuxFileIndexStore(directory: directory).load(key: "k") == Data([1, 2, 3]))
            try store.save(Data([4]), key: "k")
            #expect(try store.load(key: "k") == Data([4]))
            #expect(try store.load(key: "other") == nil)
            try store.remove(key: "k")
            #expect(try store.load(key: "k") == nil)
            try store.remove(key: "k")
        }
    }

    @Test("the directory is made by the first save, not before")
    func lazy() async throws {
        try await withTemporaryDirectory { directory in
            let parent = directory.appending(path: "a")
            let store = MuxFileIndexStore(directory: parent.appending(path: "b"))
            _ = try store.load(key: "k")
            try store.remove(key: "k")
            #expect(!FileManager.default.fileExists(atPath: parent.path))
            try store.save(Data([1]), key: "k")
            #expect(try store.load(key: "k") == Data([1]))
            // As when the system empties Caches while the app runs.
            try FileManager.default.removeItem(at: parent)
            #expect(try store.load(key: "k") == nil)
            try store.save(Data([2]), key: "k")
            #expect(try store.load(key: "k") == Data([2]))
        }
    }

    @Test("any key stays inside the directory", arguments: ["../out", "a/b", "", "é\0", String(repeating: "x", count: 5000)])
    func keys(key: String) async throws {
        try await withTemporaryDirectory { directory in
            let store = MuxFileIndexStore(directory: directory)
            try store.save(Data([1]), key: key)
            #expect(try store.load(key: key) == Data([1]))
            #expect(try files(in: directory).count == 1)
        }
    }

    @Test("beyond the limit the ones not used for longest go")
    func eviction() async throws {
        try await withTemporaryDirectory { directory in
            let store = MuxFileIndexStore(directory: directory, byteLimit: 3000)
            let data = Data(repeating: 7, count: 1000)
            for (key, age) in [("a", 5.0), ("b", 4), ("c", 3)] {
                try store.save(data, key: key)
                try setLastUse(store, key, ago: age * day)
            }
            _ = try store.load(key: "a")   // Now b is the oldest.
            try store.save(data, key: "d")
            #expect(try store.load(key: "b") == nil)
            for key in ["a", "c", "d"] { #expect(try store.load(key: key) == data) }
        }
    }

    @Test("what was not used for too long goes, on loading it and on the next save")
    func expiry() async throws {
        try await withTemporaryDirectory { directory in
            let store = MuxFileIndexStore(directory: directory, maximumAge: 10 * day)
            for key in ["a", "b", "c"] { try store.save(Data([1]), key: key) }
            for (key, age) in [("a", 11.0), ("b", 11), ("c", 9)] { try setLastUse(store, key, ago: age * day) }
            #expect(try store.load(key: "a") == nil)
            #expect(try files(in: directory).count == 2)
            try store.save(Data([1]), key: "d")
            #expect(try files(in: directory).count == 2)
            #expect(try store.load(key: "c") != nil)
        }
    }

    @Test("loading counts as use, but is noted at most once an hour")
    func use() async throws {
        try await withTemporaryDirectory { directory in
            let store = MuxFileIndexStore(directory: directory)
            try store.save(Data([1]), key: "k")
            try setLastUse(store, "k", ago: 30 * 60)
            _ = try store.load(key: "k")
            #expect(try lastUse(store, "k").timeIntervalSinceNow < -29 * 60)
            try setLastUse(store, "k", ago: 2 * day)
            _ = try store.load(key: "k")
            #expect(try lastUse(store, "k").timeIntervalSinceNow > -5 * 60)
        }
    }

    @Test("files of others are left alone")
    func foreignFiles() async throws {
        try await withTemporaryDirectory { directory in
            let store = MuxFileIndexStore(directory: directory, byteLimit: 10, maximumAge: day)
            let foreign = directory.appending(path: "notes.txt")
            try Data(repeating: 1, count: 100).write(to: foreign)
            try FileManager.default.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: foreign.path)
            try store.save(Data([1]), key: "k")
            #expect(try store.load(key: "k") == Data([1]))
            #expect(FileManager.default.fileExists(atPath: foreign.path))
        }
    }

    @Test("a folder is not a file of the store, whatever it is called")
    func folders() async throws {
        try await withTemporaryDirectory { directory in
            let store = MuxFileIndexStore(directory: directory, byteLimit: 10, maximumAge: day)
            let folder = directory.appending(path: "old.muxindex")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data([1]).write(to: folder.appending(path: "inside"))
            try FileManager.default.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: folder.path)
            try store.save(Data([1]), key: "k")
            #expect(FileManager.default.fileExists(atPath: folder.appending(path: "inside").path))
        }
    }

    /// The names are on the disks of users. SHA-256 of "k", written out.
    private let hashOfK = "8254c329a92850f6d539dd376f4816ee2764517da5e0235514af433164480d7a"

    @Test("a file is named by the hash of the key and the extension of the store")
    func names() async throws {
        try await withTemporaryDirectory { directory in
            try MuxFileIndexStore(directory: directory).save(Data([1]), key: "k")
            #expect(try files(in: directory) == ["\(hashOfK).muxindex"])
            let other = MuxFileIndexStore(directory: directory, fileExtension: "mkvindex")
            #expect(try other.load(key: "k") == nil)
            try other.save(Data([2]), key: "k")
            #expect(try files(in: directory).sorted() == ["\(hashOfK).mkvindex", "\(hashOfK).muxindex"])
            #expect(try MuxFileIndexStore(directory: directory).load(key: "k") == Data([1]))
        }
    }

    @Test("a store finds what was written under its names before")
    func earlierFiles() async throws {
        try await withTemporaryDirectory { directory in
            try Data([7]).write(to: directory.appending(path: "\(hashOfK).my_index-2"))
            #expect(try MuxFileIndexStore(directory: directory, fileExtension: "my_index-2").load(key: "k") == Data([7]))
        }
    }

    @Test("only files with the store's own extension are counted and removed")
    func otherExtensions() async throws {
        try await withTemporaryDirectory { directory in
            let store = MuxFileIndexStore(directory: directory, fileExtension: "mkvindex", byteLimit: 10, maximumAge: day)
            let others = ["a.muxindex", "b.json", "c", "d.mkvindex.bak"]
            for name in others + ["old.mkvindex"] {
                let url = directory.appending(path: name)
                try Data(repeating: 1, count: 100).write(to: url)
                try FileManager.default.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: url.path)
            }
            // Within the limit, so the large files of others do not count.
            try store.save(Data([1]), key: "k")
            #expect(try files(in: directory).sorted() == (others + ["\(hashOfK).mkvindex"]).sorted())
        }
    }

    @Test("with an extension that cannot be one nothing is stored, and nothing touched", arguments: [
        "", ".", "..", ".mkvindex", "a.b", "a/b", "/", "/../../x", "a\0b", "a b", "é",
    ])
    func unusableExtension(fileExtension: String) async throws {
        try await withTemporaryDirectory { directory in
            let inner = directory.appending(path: "store")
            try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: false)
            let others = ["plain", "old.muxindex", "x.b", "\(hashOfK).", "\(hashOfK).a"]
            for name in others {
                let url = inner.appending(path: name)
                try Data(repeating: 1, count: 100).write(to: url)
                try FileManager.default.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: url.path)
            }
            let store = MuxFileIndexStore(directory: inner, fileExtension: fileExtension, byteLimit: 10, maximumAge: day)
            #expect(try store.load(key: "k") == nil)
            #expect(throws: CocoaError.self) { try store.save(Data([1]), key: "k") }
            try store.remove(key: "k")
            #expect(try files(in: inner).sorted() == others.sorted())
            #expect(try files(in: directory) == ["store"])
        }
    }

    @Test("stores of one directory work side by side, and nobody sees half a file")
    func concurrency() async throws {
        try await withTemporaryDirectory { directory in
            await withTaskGroup(of: Bool.self) { group in
                for task in 0..<8 {
                    group.addTask {
                        let store = MuxFileIndexStore(directory: directory, byteLimit: 200_000)
                        return (0..<40).allSatisfy { step in
                            let key = "k\((task + step) % 5)"
                            do {
                                try store.save(Data(repeating: UInt8(task), count: 50_000), key: key)
                                if step % 7 == 0 { try store.remove(key: key) }
                                guard let data = try store.load(key: key) else { return true }
                                return data.count == 50_000 && Set(data).count == 1
                            } catch { return false }
                        }
                    }
                }
                for await isGood in group { #expect(isGood) }
            }
        }
    }
}

/// How the cache uses a store.
@Suite("Index store and cache")
struct IndexStoreUseTests {
    private final class MemoryStore: MuxIndexStore {
        let entries = Shared<[String: Data]>([:])
        func load(key: String) -> Data? { entries.value[key] }
        func save(_ data: Data, key: String) { entries.update { $0[key] = data } }
        func remove(key: String) { entries.update { $0[key] = nil } }
    }

    private struct FailingStore: MuxIndexStore {
        func load(key: String) throws -> Data? { throw CocoaError(.fileReadNoPermission) }
        func save(_ data: Data, key: String) throws { throw CocoaError(.fileWriteOutOfSpace) }
        func remove(key: String) throws { throw CocoaError(.fileWriteNoPermission) }
    }

    private func source(_ reader: any MuxByteReader, modificationDate: Date? = nil) -> MuxSource {
        MuxSource(name: "a.mkv", format: .matroska, modificationDate: modificationDate, scanWindowSize: 4 << 10) { reader }
    }

    /// The keys are on the disks of users. A change to them loses every index stored.
    @Test("the key is the length, the date in milliseconds and the fingerprint of the header")
    func keyAlgorithm() {
        func key(_ length: Int64, _ date: Date?, _ fingerprint: UInt64) -> String {
            MuxIndexKey.matroska(fileLength: length, modificationDate: date, headerFingerprint: fingerprint)
        }
        #expect(key(100, Date(timeIntervalSince1970: 5), 7) == "mkv-100-5000-7")
        #expect(key(101, Date(timeIntervalSince1970: 5.0016), 0xABCDEF) == "mkv-101-5002-abcdef")
        #expect(key(5_000_000_000, Date(timeIntervalSince1970: -1), .max) == "mkv-5000000000--1000-ffffffffffffffff")
        #expect(key(100, nil, 7) == "mkv-100---7")
        #expect(key(100, Date(timeIntervalSince1970: .infinity), 7) == "mkv-100---7")
    }

    @Test("the key of a file does not change", arguments: [
        ("h264_bframes_aac.mkv", "mkv-90716-1700000000250-267d09445f03da41"), ("vp9_opus.webm", "mkv-74827-1700000000250-db75023f3fff160b"),
    ])
    func keyOfFile(name: String, key: String) async throws {
        let store = MemoryStore()
        let date = Date(timeIntervalSince1970: 1_700_000_000.25)
        _ = try await MuxMovieCache(store: store, log: .disabled)
            .movie(for: source(MuxDataReader(try MKVFixtures.data(name)), modificationDate: date))
        #expect(store.entries.value.keys.sorted() == [key])
    }

    @Test("an entry that is damaged or of another file is removed and made anew", arguments: [0, 1, 2])
    func damaged(kind: Int) async throws {
        let data = try MKVFixtures.data("aac_only.mka")
        let store = MemoryStore()
        _ = try await MuxMovieCache(store: store, log: .disabled).movie(for: source(MuxDataReader(data)))
        let (key, good) = try #require(store.entries.value.first)
        let bad = switch kind {
        case 0: Data("garbage".utf8)
        case 1: good.prefix(good.count / 2)
        default: try MKVFixtures.index("h264_mp3.mkv").1.encoded()
        }
        store.save(Data(bad), key: key)
        await #expect(throws: MuxError.indexNotCached) {
            try await MuxMovieCache(store: store, log: .disabled)
                .movie(for: source(MuxDataReader(data)), policy: .cachedOnly)
        }
        #expect(store.entries.value.isEmpty)
        store.save(Data(bad), key: key)
        _ = try await MuxMovieCache(store: store, log: .disabled).movie(for: source(MuxDataReader(data)))
        #expect(store.entries.value == [key: good])
    }

    @Test("a store that fails does not keep a file from opening")
    func failingStore() async throws {
        let messages = Shared<[MuxLog.Message]>([])
        let cache = MuxMovieCache(store: FailingStore(), log: MuxLog { message in messages.update { $0.append(message) } })
        let data = try MKVFixtures.data("aac_only.mka")
        _ = try await cache.movie(for: source(MuxDataReader(data)))
        #expect(messages.value.filter { $0.level == .warning }.count == 2)
        // And a miss is a miss.
        await #expect(throws: MuxError.indexNotCached) {
            try await MuxMovieCache(store: FailingStore(), log: .disabled)
                .movie(for: source(MuxDataReader(data)), policy: .cachedOnly)
        }
    }

    @Test("a directory that cannot be written does not keep a file from opening")
    func unwritable() async throws {
        try await withTemporaryDirectory { directory in
            // A file where the directory should be.
            let occupied = directory.appending(path: "store")
            try Data().write(to: occupied)
            let cache = MuxMovieCache(store: MuxFileIndexStore(directory: occupied), log: .disabled)
            _ = try await cache.movie(for: source(MuxDataReader(try MKVFixtures.data("aac_only.mka"))))
        }
    }
}
