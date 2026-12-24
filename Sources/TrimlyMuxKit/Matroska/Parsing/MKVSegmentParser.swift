import Foundation

/// Opens a Matroska file: the EBML header, then the header elements of the Segment
/// (SeekHead, Info, Tracks).
///
/// It stops at the first Cluster and reaches an Info or Tracks stored after the
/// clusters through the SeekHead, so opening never walks cluster data.
///
/// The Cues are not read either. The index comes from walking every cluster, so cue
/// points are only needed to find the first Cluster when the head of the Segment
/// yields none, because of a damaged element before it. ffmpeg and mkvmerge write
/// the Cues at the end of the file, where they take megabytes for a long film;
/// reading them on opening would cost a read of the tail, over a network too.
enum MKVSegmentParser {
    /// Header elements larger than this are treated as damage rather than read.
    static let maxHeaderElementSize: Int64 = 64 << 20

    static func parse(_ reader: any MuxByteReader) throws -> MKVContainer {
        let ebml = try EBML.readHeader(reader, at: 0)
        guard ebml.id == EBMLID.ebml, let ebmlSize = ebml.size, ebmlSize < 4096 else {
            throw MuxError.unrecognizedFormat
        }
        var docType = "matroska"
        try EBML.forEachChild(of: reader.readExactly(at: ebml.dataOffset, count: Int(ebmlSize))) { id, payload, _ in
            if id == EBMLID.docType { docType = EBML.string(payload) }
        }
        guard docType == "matroska" || docType == "webm" else { throw MuxError.unrecognizedFormat }

        // Skip anything (Void, a second EBML header) until the Segment.
        var offset = ebml.dataOffset + ebmlSize
        var segment: EBMLElementHeader?
        while offset < reader.length {
            let header = try EBML.readHeader(reader, at: offset)
            if header.id == EBMLID.segment { segment = header; break }
            guard let end = header.dataEnd else { break }
            offset = end
        }
        guard let segment else { throw MuxError.malformed("no Segment") }

        var container = MKVContainer(
            docType: docType,
            timestampScale: 1_000_000,
            durationNs: nil,
            title: nil,
            dateUTC: nil,
            tracks: [],
            cues: [],
            segmentDataOffset: segment.dataOffset,
            segmentEnd: min(segment.dataEnd ?? reader.length, reader.length),
            firstClusterOffset: nil
        )

        var seekTargets: [UInt32: Int64] = [:]
        var parsed: Set<UInt32> = []
        var durationTicks: Double?
        /// Where the Cues element sits, if seen; read only when needed.
        var cuesHeader: EBMLElementHeader?

        func handle(_ header: EBMLElementHeader) throws {
            guard let size = header.size, size <= maxHeaderElementSize else { return }
            switch header.id {
            case EBMLID.seekHead:
                let data = try reader.readData(at: header.dataOffset, count: Int(size))
                try parseSeekHead(data, segmentDataOffset: segment.dataOffset, into: &seekTargets)
            case EBMLID.info:
                let data = try reader.readExactly(at: header.dataOffset, count: Int(size))
                try parseInfo(data, into: &container, durationTicks: &durationTicks)
            case EBMLID.tracks:
                let data = try reader.readExactly(at: header.dataOffset, count: Int(size))
                container.tracks = try parseTracks(data)
            case EBMLID.cues:
                cuesHeader = header
            default:
                return
            }
            parsed.insert(header.id)
        }

        // 1. Walk the head of the Segment up to the first Cluster.
        offset = segment.dataOffset
        while offset < container.segmentEnd {
            let header: EBMLElementHeader
            do { header = try EBML.readHeader(reader, at: offset) } catch { break }
            if header.id == EBMLID.cluster {
                container.firstClusterOffset = header.offset
                break
            }
            try handle(header)
            guard let end = header.dataEnd else { break }
            offset = end
        }

        // 2. Info / Tracks the SeekHead points at that were not before the
        //    clusters (and a second SeekHead, which may name them).
        for id in [EBMLID.seekHead, EBMLID.info, EBMLID.tracks] where !parsed.contains(id) {
            guard let target = seekTargets[id], target < reader.length,
                  let header = try? EBML.readHeader(reader, at: target), header.id == id
            else { continue }
            try? handle(header)
        }

        guard parsed.contains(EBMLID.tracks) else { throw MuxError.malformed("no Tracks") }
        let scale = container.timestampScale
        if let durationTicks {
            let ns = (durationTicks * Double(scale)).rounded()
            if ns > 0, ns <= Double(MKVContainer.maxTimeNs) { container.durationNs = Int64(ns) }
        }

        // 3. No Cluster in the head: the Cues (inline, or where the SeekHead
        //    says) are the only way to find one.
        if container.firstClusterOffset == nil {
            if cuesHeader == nil, let target = seekTargets[EBMLID.cues], target < reader.length,
               let header = try? EBML.readHeader(reader, at: target), header.id == EBMLID.cues {
                cuesHeader = header
            }
            if let cuesHeader, let size = cuesHeader.size, size <= maxHeaderElementSize {
                // A cut-off file can still carry the start of its Cues; keep
                // whatever complete cue points there are.
                let data = try reader.readData(at: cuesHeader.dataOffset, count: Int(size))
                container.cues = cuePoints(
                    parseCues(data, segmentDataOffset: segment.dataOffset),
                    scale: scale, fileLength: reader.length
                )
            }
            container.firstClusterOffset = container.cues.map(\.clusterOffset).min()
        }
        return container
    }

    /// Cue points in nanoseconds, in range of the file, sorted; damaged
    /// values are dropped.
    static func cuePoints(
        _ ticks: [(ticks: Int64, track: UInt64, cluster: Int64)],
        scale: Int64,
        fileLength: Int64
    ) -> [MKVCuePoint] {
        ticks
            .compactMap { cue in
                MKVContainer.nanoseconds(ticks: cue.ticks, scale: scale).map {
                    MKVCuePoint(timeNs: $0, track: cue.track, clusterOffset: cue.cluster)
                }
            }
            .filter { $0.clusterOffset < fileLength }
            .sorted { ($0.timeNs, $0.clusterOffset) < ($1.timeNs, $1.clusterOffset) }
    }

    // MARK: - Header elements

    static func parseSeekHead(
        _ data: Data,
        segmentDataOffset: Int64,
        into targets: inout [UInt32: Int64]
    ) throws {
        try EBML.forEachChild(of: data) { id, payload, _ in
            guard id == EBMLID.seek else { return }
            var seekID: UInt32?
            var position: Int64?
            try EBML.forEachChild(of: payload) { childID, value, _ in
                switch childID {
                case EBMLID.seekID: seekID = UInt32(truncatingIfNeeded: EBML.uint(value))
                case EBMLID.seekPosition: position = MKVContainer.offset(segmentDataOffset, plus: EBML.int64(value))
                default: break
                }
            }
            if let seekID, let position, targets[seekID] == nil {
                targets[seekID] = position
            }
        }
    }

    static func parseInfo(
        _ data: Data,
        into container: inout MKVContainer,
        durationTicks: inout Double?
    ) throws {
        try EBML.forEachChild(of: data) { id, payload, _ in
            switch id {
            case EBMLID.timestampScale:
                // Up to one second per tick; anything else is damage.
                if let scale = EBML.int64(payload), (1...1_000_000_000).contains(scale) {
                    container.timestampScale = scale
                }
            case EBMLID.duration:
                durationTicks = EBML.float(payload)
            case EBMLID.title:
                let title = EBML.string(payload)
                container.title = title.isEmpty ? nil : title
            case EBMLID.dateUTC:
                // Nanoseconds since 2001-01-01T00:00:00 UTC — the same epoch as
                // `Date(timeIntervalSinceReferenceDate:)`.
                container.dateUTC = Date(timeIntervalSinceReferenceDate: Double(EBML.int(payload)) / 1e9)
            default:
                break
            }
        }
    }

    static func parseCues(
        _ data: Data,
        segmentDataOffset: Int64
    ) -> [(ticks: Int64, track: UInt64, cluster: Int64)] {
        var result: [(ticks: Int64, track: UInt64, cluster: Int64)] = []
        try? EBML.forEachChild(of: data) { id, payload, _ in
            guard id == EBMLID.cuePoint else { return }
            var time: Int64?
            var positions: [(UInt64, Int64)] = []
            try EBML.forEachChild(of: payload) { childID, value, _ in
                switch childID {
                case EBMLID.cueTime:
                    time = EBML.int64(value)
                case EBMLID.cueTrackPositions:
                    var track: UInt64?
                    var cluster: Int64?
                    try EBML.forEachChild(of: value) { positionID, positionValue, _ in
                        switch positionID {
                        case EBMLID.cueTrack: track = EBML.uint(positionValue)
                        case EBMLID.cueClusterPosition:
                            cluster = MKVContainer.offset(segmentDataOffset, plus: EBML.int64(positionValue))
                        default: break
                        }
                    }
                    if let track, let cluster { positions.append((track, cluster)) }
                default:
                    break
                }
            }
            guard let time else { return }
            for (track, cluster) in positions {
                result.append((time, track, cluster))
            }
        }
        return result
    }

    static func parseTracks(_ data: Data) throws -> [MKVTrack] {
        var tracks: [MKVTrack] = []
        var numbers: Set<UInt64> = []
        try EBML.forEachChild(of: data) { id, payload, _ in
            // Blocks name their track by its number: a second track with the same
            // one is damage, and has no blocks of its own.
            guard id == EBMLID.trackEntry, let track = try parseTrackEntry(payload),
                  numbers.insert(track.number).inserted
            else { return }
            tracks.append(track)
        }
        return tracks
    }

    private static func parseTrackEntry(_ data: Data) throws -> MKVTrack? {
        var track = MKVTrack(number: 0)
        try EBML.forEachChild(of: data) { id, payload, _ in
            switch id {
            case EBMLID.trackNumber: track.number = EBML.uint(payload)
            case EBMLID.trackUID: track.uid = EBML.uint(payload)
            case EBMLID.trackType: track.type = MKVTrackType(rawValue: Int(clamping: EBML.uint(payload)))
            case EBMLID.flagEnabled: track.isEnabled = EBML.uint(payload) != 0
            case EBMLID.flagDefault: track.isDefault = EBML.uint(payload) != 0
            case EBMLID.flagForced: track.isForced = EBML.uint(payload) != 0
            case EBMLID.defaultDuration:
                let value = MKVContainer.durationNs(payload) ?? 0
                track.defaultDurationNs = value > 0 ? value : nil
            case EBMLID.name: track.name = EBML.string(payload)
            case EBMLID.language: track.language = EBML.string(payload)
            case EBMLID.languageBCP47: track.languageBCP47 = EBML.string(payload)
            case EBMLID.codecID: track.codecID = EBML.string(payload)
            case EBMLID.codecPrivate: track.codecPrivate = payload
            case EBMLID.codecDelay: track.codecDelayNs = MKVContainer.durationNs(payload) ?? 0
            case EBMLID.seekPreRoll: track.seekPreRollNs = MKVContainer.durationNs(payload) ?? 0
            case EBMLID.video: track.video = try parseVideo(payload)
            case EBMLID.audio: track.audio = try parseAudio(payload)
            case EBMLID.contentEncodings: track.contentEncodings = try parseContentEncodings(payload)
            default: break
            }
        }
        return track.number == 0 ? nil : track
    }

    private static func parseVideo(_ data: Data) throws -> VideoTrackSettings {
        var video = VideoTrackSettings()
        try EBML.forEachChild(of: data) { id, payload, _ in
            // QuickTime sizes are 16.16 fixed point: no real frame is wider.
            let value = EBML.clampedInt(payload, limit: Int(UInt16.max))
            switch id {
            case EBMLID.pixelWidth: video.pixelWidth = value
            case EBMLID.pixelHeight: video.pixelHeight = value
            case EBMLID.displayWidth: video.displayWidth = value
            case EBMLID.displayHeight: video.displayHeight = value
            case EBMLID.displayUnit: video.displayUnit = value
            case EBMLID.pixelCropLeft: video.cropLeft = value
            case EBMLID.pixelCropRight: video.cropRight = value
            case EBMLID.pixelCropTop: video.cropTop = value
            case EBMLID.pixelCropBottom: video.cropBottom = value
            case EBMLID.flagInterlaced: video.interlaced = value
            case EBMLID.fieldOrder: video.fieldOrder = value
            case EBMLID.colour: video.colour = try parseColour(payload)
            default: break
            }
        }
        return video
    }

    private static func parseColour(_ data: Data) throws -> VideoColour {
        var colour = VideoColour()
        try EBML.forEachChild(of: data) { id, payload, _ in
            let value = EBML.clampedInt(payload, limit: Int(Int32.max))
            switch id {
            case EBMLID.matrixCoefficients: colour.matrixCoefficients = value
            case EBMLID.range: colour.range = value
            case EBMLID.transferCharacteristics: colour.transferCharacteristics = value
            case EBMLID.primaries: colour.primaries = value
            case EBMLID.maxCLL: colour.maxCLL = value
            case EBMLID.maxFALL: colour.maxFALL = value
            case EBMLID.masteringMetadata:
                var m = MasteringMetadata()
                try EBML.forEachChild(of: payload) { childID, child, _ in
                    let v = EBML.float(child)
                    switch childID {
                    case EBMLID.primaryRChromaticityX: m.redX = v
                    case EBMLID.primaryRChromaticityY: m.redY = v
                    case EBMLID.primaryGChromaticityX: m.greenX = v
                    case EBMLID.primaryGChromaticityY: m.greenY = v
                    case EBMLID.primaryBChromaticityX: m.blueX = v
                    case EBMLID.primaryBChromaticityY: m.blueY = v
                    case EBMLID.whitePointChromaticityX: m.whiteX = v
                    case EBMLID.whitePointChromaticityY: m.whiteY = v
                    case EBMLID.luminanceMax: m.luminanceMax = v
                    case EBMLID.luminanceMin: m.luminanceMin = v
                    default: break
                    }
                }
                colour.mastering = m
            default:
                break
            }
        }
        return colour
    }

    private static func parseAudio(_ data: Data) throws -> AudioTrackSettings {
        var audio = AudioTrackSettings()
        try EBML.forEachChild(of: data) { id, payload, _ in
            switch id {
            case EBMLID.samplingFrequency: audio.samplingFrequency = EBML.float(payload)
            case EBMLID.outputSamplingFrequency: audio.outputSamplingFrequency = EBML.float(payload)
            case EBMLID.channels: audio.channels = max(1, EBML.clampedInt(payload, limit: Int(UInt8.max)))
            case EBMLID.bitDepth: audio.bitDepth = EBML.clampedInt(payload, limit: Int(UInt8.max))
            default: break
            }
        }
        return audio
    }

    private static func parseContentEncodings(_ data: Data) throws -> [MKVContentEncoding] {
        var encodings: [MKVContentEncoding] = []
        try EBML.forEachChild(of: data) { id, payload, _ in
            guard id == EBMLID.contentEncoding else { return }
            var order = 0
            var scope = 1
            var type = 0
            var algo = 0
            var settings = Data()
            var sawCompression = false
            try EBML.forEachChild(of: payload) { childID, value, _ in
                switch childID {
                case EBMLID.contentEncodingOrder: order = Int(clamping: EBML.uint(value))
                case EBMLID.contentEncodingScope: scope = Int(clamping: EBML.uint(value))
                case EBMLID.contentEncodingType: type = Int(clamping: EBML.uint(value))
                case EBMLID.contentCompression:
                    sawCompression = true
                    try EBML.forEachChild(of: value) { compID, compValue, _ in
                        switch compID {
                        case EBMLID.contentCompAlgo: algo = Int(clamping: EBML.uint(compValue))
                        case EBMLID.contentCompSettings: settings = compValue
                        default: break
                        }
                    }
                case EBMLID.contentEncryption:
                    type = 1
                default:
                    break
                }
            }
            let kind: MKVContentEncoding.Kind
            switch (type, sawCompression, algo) {
            case (0, true, 0): kind = .zlib
            case (0, true, 3): kind = .headerStripping(settings)
            default: kind = .unsupported
            }
            encodings.append(MKVContentEncoding(order: order, scope: scope, kind: kind))
        }
        return encodings
    }
}
