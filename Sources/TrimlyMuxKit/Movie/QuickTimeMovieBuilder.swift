import CoreMedia
import Foundation

/// Builds a ``MuxMovie`` from track descriptions and sample indexes: `ftyp` of
/// QuickTime, a `moov` with one `trak` per track, and the `mdat` header that
/// announces the source file's bytes, and the prefixed region, as its payload.
///
/// Sample descriptions are CoreMedia's own serialisation of the format
/// descriptions, in the flavour of a QuickTime movie. So the decoder configuration,
/// colour (`colr`, `mdcv`, `clli`), pixel aspect, clean aperture and audio cookies
/// are written exactly as AVFoundation reads them back.
///
/// The movie starts at the first presented video sample, or without video at the
/// first audio sample at or after zero. Each track gets an edit list: an empty edit
/// when it starts later, and a media edit that skips what is presented before the
/// start. The AAC priming packet that ffmpeg writes to Matroska sits at −1024.
enum QuickTimeMovieBuilder {
    private struct Track {
        var source: MovieTrackSource
        var index: TrackSampleIndex
        var tables: MovieTrackTables
        var sampleDescription: Data
        var trackID: UInt32
        var isEnabled: Bool
        var alternateGroup: Int16
        /// Movie-timescale lengths of the leading empty edit and the media edit.
        var emptyEdit: Int64 = 0
        var mediaEdit: Int64 = 0
        /// Media times the media edit starts and ends at.
        var editMediaTime: Int64 = 0
        var editMediaEnd: Int64 = 0
    }

    static let fileType: [UInt8] = Array("qt  ".utf8)

    /// How the header is produced. `.twoPass` is the original construction
    /// (measure with a zero base, then write again with the real one), kept
    /// only as the oracle `.single` is tested against.
    enum HeaderPasses { case single, twoPass }

    /// Builds the virtual movie of a source file of `sourceLength` bytes.
    ///
    /// - Parameters:
    ///   - tracks: each track's description and sample index, in track order.
    ///   - durationNs: the container's own duration, when it states one: it
    ///     trims the padding of a fixed-length audio codec's last packet.
    static func build(
        tracks sources: [(source: MovieTrackSource, index: TrackSampleIndex)],
        sourceLength: Int64,
        durationNs: Int64?,
        headerPasses: HeaderPasses = .single
    ) throws -> MuxMovie {
        guard !sources.isEmpty else { throw MuxError.noPlayableTracks }

        // The prefixed region: fixed by the tracks alone, not by the header.
        var region = PrefixedRegion()
        var regionStarts: [UInt64: [Int64]] = [:]
        for (source, track) in sources {
            guard let prefix = source.framePrefix else { continue }
            let rule = try region.add(prefix)
            regionStarts[source.number] = (0..<track.recordCount).map { i in
                region.append(rule: rule, sourceOffset: track.offsets[i], storedSize: track.sizes[i])
            }
        }

        var tracks: [Track] = []
        for (position, (source, track)) in sources.enumerated() {
            let prefixLength = Int64(source.framePrefix?.length ?? 0)
            let starts = regionStarts[source.number]
            let tables = try MovieTrackTables.make(
                source: source,
                index: track,
                payloadOffset: { i in starts.map { sourceLength + $0[i] } ?? track.offsets[i] },
                servedSize: { i in UInt32(clamping: Int64(track.sizes[i]) + prefixLength) }
            )
            tracks.append(Track(
                source: source,
                index: track,
                tables: tables,
                sampleDescription: try sampleDescription(source.formatDescription, isVideo: source.isVideo),
                trackID: UInt32(position + 1),
                isEnabled: false,
                alternateGroup: 0
            ))
        }
        chooseEnabledTracks(&tracks)

        // Timeline.
        let movieTimescale = movieTimescale(tracks.map(\.tables.mediaTimescale), videoFirst: tracks.first(where: \.source.isVideo)?.tables.mediaTimescale)
        let starts = tracks.map { $0.tables.absoluteNs(fromMedia: $0.tables.presentationStart) }
        let videoStarts = zip(tracks, starts).filter { $0.0.source.isVideo }.map(\.1)
        let originNs = videoStarts.min() ?? max(0, starts.min() ?? 0)
        var movieDuration: Int64 = 0
        for i in tracks.indices {
            let tables = tracks[i].tables
            let originMedia = tables.mediaUnits(fromAbsoluteNs: originNs)
            let start = max(tables.presentationStart, originMedia)
            var end = tables.presentationEnd
            // The last packet of a fixed-length audio codec is padded (FLAC,
            // ALAC, AC-3: the fixtures encode 96 000 samples into packets
            // ending at 96 768 / 98 304 / 96 512). Where Info/Duration falls
            // inside that last packet, it is the real end (Matroska's
            // Info/Duration).
            if !tracks[i].source.isVideo, let durationNs {
                let segmentEnd = tables.mediaUnits(fromAbsoluteNs: durationNs)
                if segmentEnd < end, end - segmentEnd < tracks[i].index.lastDuration { end = segmentEnd }
            }
            end = max(end, start + 1)
            tracks[i].editMediaTime = start
            tracks[i].editMediaEnd = end
            tracks[i].emptyEdit = starts[i] > originNs
                ? Int64((Double(starts[i] - originNs) * Double(movieTimescale) / 1e9).rounded()) : 0
            tracks[i].mediaEdit = max(1, Int64((Double(end - start) * Double(movieTimescale) / Double(tables.mediaTimescale)).rounded()))
            movieDuration = max(movieDuration, tracks[i].emptyEdit + tracks[i].mediaEdit)
        }

        let gaplessTag = MovieGaplessTag(audioTracks: tracks.filter { !$0.source.isVideo }.map { track in
            var isAAC = false
            if case .aac = track.source.codec { isAAC = true }
            return MovieGaplessTag.AudioTrack(
                isAAC: isAAC,
                timescale: track.tables.mediaTimescale,
                presented: track.editMediaTime..<track.editMediaEnd,
                mediaDuration: track.tables.mediaDuration
            )
        })

        // The header's length does not depend on the chunk offsets' values, so
        // it is written once with a zero base and the co64 entries are then
        // shifted by the header's own length (`payloadBase`).
        let headerData: Data
        switch headerPasses {
        case .single:
            var writer = try header(tracks: tracks, gaplessTag: gaplessTag, movieTimescale: movieTimescale, movieDuration: movieDuration,
                                    payloadBase: 0, payloadLength: sourceLength + region.length)
            try writer.rebaseMarkedU64s(by: UInt64(writer.count))
            headerData = writer.data
        case .twoPass:
            let probe = try header(tracks: tracks, gaplessTag: gaplessTag, movieTimescale: movieTimescale, movieDuration: movieDuration,
                                   payloadBase: 0, payloadLength: sourceLength + region.length)
            let final = try header(tracks: tracks, gaplessTag: gaplessTag, movieTimescale: movieTimescale, movieDuration: movieDuration,
                                   payloadBase: Int64(probe.count), payloadLength: sourceLength + region.length)
            guard final.count == probe.count else { throw MuxError.unrepresentable("header length changed") }
            headerData = final.data
        }
        return MuxMovie(
            header: headerData,
            sourceLength: sourceLength,
            prefixed: region,
            duration: CMTime(value: movieDuration, timescale: CMTimeScale(movieTimescale))
        )
    }

    /// The movie timescale: one every track's timescale divides (1000 and
    /// 48 000 → 48 000), so every edit is exact — at 1 ms an AAC edit ending at
    /// 2.005 333 s rounds away 16 samples. Falls back to the video's (or the
    /// first track's) when that would exceed 10 MHz (a ns video timescale).
    static func movieTimescale(_ timescales: [UInt32], videoFirst: UInt32?) -> UInt32 {
        func gcd(_ a: UInt64, _ b: UInt64) -> UInt64 { b == 0 ? a : gcd(b, a % b) }
        var lcm: UInt64 = 1
        for value in timescales where value > 0 {
            lcm = lcm / gcd(lcm, UInt64(value)) * UInt64(value)
            if lcm > 10_000_000 { return videoFirst ?? timescales[0] }
        }
        return UInt32(lcm)
    }

    /// One enabled track per media type: the preferred one (Matroska:
    /// FlagDefault and FlagEnabled), else the first of its type. Several tracks of a type
    /// share an alternate group, so players offer them as alternatives.
    private static func chooseEnabledTracks(_ tracks: inout [Track]) {
        for (isVideo, group) in [(true, Int16(1)), (false, Int16(2))] {
            let members = tracks.indices.filter { tracks[$0].source.isVideo == isVideo }
            guard let first = members.first else { continue }
            let chosen = members.first { tracks[$0].source.isPreferred } ?? first
            for i in members {
                tracks[i].isEnabled = i == chosen
                tracks[i].alternateGroup = members.count > 1 ? group : 0
            }
        }
    }

    /// The QuickTime-flavour sample description entry for `description`.
    static func sampleDescription(_ description: CMFormatDescription, isVideo: Bool) throws -> Data {
        var buffer: CMBlockBuffer?
        let status: OSStatus
        if isVideo {
            status = CMVideoFormatDescriptionCopyAsBigEndianImageDescriptionBlockBuffer(
                allocator: kCFAllocatorDefault,
                videoFormatDescription: description,
                stringEncoding: CFStringBuiltInEncodings.UTF8.rawValue,
                flavor: .quickTimeMovie,
                blockBufferOut: &buffer
            )
        } else {
            status = CMAudioFormatDescriptionCopyAsBigEndianSoundDescriptionBlockBuffer(
                allocator: kCFAllocatorDefault,
                audioFormatDescription: description,
                flavor: .quickTimeMovie,
                blockBufferOut: &buffer
            )
        }
        guard status == noErr, let buffer else {
            throw MuxError.malformed("sample description \(status)")
        }
        let length = CMBlockBufferGetDataLength(buffer)
        var data = Data(count: length)
        let copied = data.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return kCMBlockBufferBadLengthParameterErr }
            return CMBlockBufferCopyDataBytes(buffer, atOffset: 0, dataLength: length, destination: base)
        }
        guard copied == noErr, data.count >= 16 else { throw MuxError.malformed("sample description copy \(copied)") }
        // CoreMedia leaves data_reference_index at 0xFFFF for the writer to
        // fill in; AVFoundation then finds no data reference and every sample
        // read fails with -12848. Entry 1 is the 'alis'
        // self-reference below.
        data[data.startIndex + 14] = 0
        data[data.startIndex + 15] = 1
        return data
    }

    // MARK: - Boxes

    private static func header(
        tracks: [Track],
        gaplessTag: MovieGaplessTag?,
        movieTimescale: UInt32,
        movieDuration: Int64,
        payloadBase: Int64,
        payloadLength: Int64
    ) throws -> QuickTimeBoxWriter {
        var w = QuickTimeBoxWriter()
        try w.box("ftyp") { w in
            w.append(Data(fileType))
            w.u32(0x0000_0200)
            w.append(Data(fileType))
        }
        try w.box("moov") { w in
            let long = movieDuration > Int64(UInt32.max)
            try w.fullBox("mvhd", version: long ? 1 : 0) { w in
                if long { w.u64(0); w.u64(0); w.u32(movieTimescale); w.u64(UInt64(movieDuration)) }
                else { w.u32(0); w.u32(0); w.u32(movieTimescale); w.u32(UInt32(movieDuration)) }
                w.u32(0x0001_0000)   // rate 1.0
                w.u16(0x0100)        // volume 1.0
                w.zeros(10)
                w.identityMatrix()
                w.zeros(24)          // preview, poster, selection, current time
                w.u32(UInt32(tracks.count + 1))
            }
            for track in tracks {
                try trak(&w, track, movieTimescale: movieTimescale, payloadBase: payloadBase)
            }
            try gaplessTag?.write(to: &w)
        }
        // mdat with a 64-bit size: header + the file + the prefixed region.
        w.u32(1)
        w.fourCC("mdat")
        w.u64(UInt64(16 + payloadLength))
        return w
    }

    private static func trak(_ w: inout QuickTimeBoxWriter, _ track: Track, movieTimescale: UInt32, payloadBase: Int64) throws {
        let tables = track.tables
        let source = track.source
        let trackDuration = track.emptyEdit + track.mediaEdit
        try w.box("trak") { w in
            let long = trackDuration > Int64(UInt32.max)
            // Flags: enabled (1) | in movie (2) | in preview (4).
            try w.fullBox("tkhd", version: long ? 1 : 0, flags: (track.isEnabled ? 1 : 0) | 2 | 4) { w in
                if long { w.u64(0); w.u64(0); w.u32(track.trackID); w.u32(0); w.u64(UInt64(trackDuration)) }
                else { w.u32(0); w.u32(0); w.u32(track.trackID); w.u32(0); w.u32(UInt32(trackDuration)) }
                w.zeros(8)
                w.i16(0)                       // layer
                w.i16(track.alternateGroup)
                w.u16(source.isVideo ? 0 : 0x0100)
                w.u16(0)
                w.identityMatrix()
                let size = source.naturalSize
                w.u32(UInt32(clamping: Int((size.width * 65536).rounded())))
                w.u32(UInt32(clamping: Int((size.height * 65536).rounded())))
            }
            try w.box("edts") { w in
                let entries: [(duration: Int64, mediaTime: Int64)] =
                    (track.emptyEdit > 0 ? [(track.emptyEdit, Int64(-1))] : []) + [(track.mediaEdit, track.editMediaTime)]
                let long = entries.contains { $0.duration > Int64(UInt32.max) || $0.mediaTime > Int64(Int32.max) }
                try w.fullBox("elst", version: long ? 1 : 0) { w in
                    w.u32(UInt32(entries.count))
                    for entry in entries {
                        if long { w.u64(UInt64(entry.duration)); w.i64(entry.mediaTime) }
                        else { w.u32(UInt32(entry.duration)); w.i32(Int32(entry.mediaTime)) }
                        w.u32(0x0001_0000)     // media rate 1.0
                    }
                }
            }
            try w.box("mdia") { w in
                let long = tables.mediaDuration > Int64(UInt32.max)
                try w.fullBox("mdhd", version: long ? 1 : 0) { w in
                    if long { w.u64(0); w.u64(0); w.u32(tables.mediaTimescale); w.u64(UInt64(tables.mediaDuration)) }
                    else { w.u32(0); w.u32(0); w.u32(tables.mediaTimescale); w.u32(UInt32(tables.mediaDuration)) }
                    w.u16(packedLanguage(source.language))
                    w.u16(0)
                }
                try w.fullBox("hdlr") { w in
                    w.fourCC("mhlr")
                    w.fourCC(source.isVideo ? "vide" : "soun")
                    w.zeros(12)
                    w.u8(0)                     // empty name
                }
                try w.box("minf") { w in
                    if source.isVideo {
                        try w.fullBox("vmhd", flags: 1) { w in w.zeros(8) }
                    } else {
                        try w.fullBox("smhd") { w in w.zeros(4) }
                    }
                    try w.fullBox("hdlr") { w in
                        w.fourCC("dhlr")
                        w.fourCC("alis")
                        w.zeros(12)
                        w.u8(0)
                    }
                    try w.box("dinf") { w in
                        try w.fullBox("dref") { w in
                            w.u32(1)
                            try w.fullBox("alis", flags: 1) { _ in }   // self-contained
                        }
                    }
                    try stbl(&w, track, payloadBase: payloadBase)
                }
            }
        }
    }

    private static func stbl(_ w: inout QuickTimeBoxWriter, _ track: Track, payloadBase: Int64) throws {
        let tables = track.tables
        try w.box("stbl") { w in
            try w.fullBox("stsd") { w in
                w.u32(1)
                w.append(track.sampleDescription)
            }
            try w.fullBox("stts") { w in
                w.u32(UInt32(tables.timeToSample.count))
                for run in tables.timeToSample { w.u32(run.count); w.u32(run.delta) }
            }
            if !tables.compositionOffsets.isEmpty {
                // Offsets are never negative (decode ≤ presentation), so
                // version 0 — which every QuickTime reader knows — suffices.
                try w.fullBox("ctts") { w in
                    w.u32(UInt32(tables.compositionOffsets.count))
                    for run in tables.compositionOffsets { w.u32(run.count); w.i32(run.offset) }
                }
            }
            if let sync = tables.syncSamples {
                try w.fullBox("stss") { w in
                    w.u32(UInt32(sync.count))
                    for sample in sync { w.u32(sample) }
                }
            }
            try w.fullBox("stsc") { w in
                w.u32(UInt32(tables.chunkRuns.count))
                for run in tables.chunkRuns { w.u32(run.firstChunk); w.u32(run.samplesPerChunk); w.u32(1) }
            }
            try w.fullBox("stsz") { w in
                w.u32(tables.constantSize)
                w.u32(UInt32(clamping: tables.sampleCount))
                if tables.constantSize == 0 { for size in tables.sizes { w.u32(size) } }
            }
            try w.fullBox("co64") { w in
                w.u32(UInt32(tables.chunkOffsets.count))
                w.markU64Run(count: tables.chunkOffsets.count)
                for offset in tables.chunkOffsets { w.u64(UInt64(payloadBase + offset)) }
            }
            if case .aac = track.source.codec {
                // An AAC 'roll' group (every packet needs its predecessor,
                // roll distance −1). Without it AVFoundation assumes Apple's
                // 2112-frame priming on top of the edit list, and drops
                // 1088 frames of real audio after ffmpeg's 1024-frame priming;
                // with it the edit is honoured exactly. ffmpeg's own MOV
                // muxer writes the same group.
                try w.fullBox("sgpd", version: 1) { w in
                    w.fourCC("roll")
                    w.u32(2)                    // default_length
                    w.u32(1)
                    w.i16(-1)
                }
                try w.fullBox("sbgp") { w in
                    w.fourCC("roll")
                    w.u32(1)
                    w.u32(UInt32(clamping: tables.sampleCount))
                    w.u32(1)
                }
            }
        }
    }

    /// ISO 639-2/T packed into 15 bits; `nil` or anything that is not three
    /// letters is "und".
    static func packedLanguage(_ language: String?) -> UInt16 {
        let code = Array((language ?? "und").lowercased().utf8)
        guard code.count == 3, code.allSatisfy({ $0 >= 0x61 && $0 <= 0x7A }) else {
            return packedLanguage("und")
        }
        return UInt16(code[0] - 0x60) << 10 | UInt16(code[1] - 0x60) << 5 | UInt16(code[2] - 0x60)
    }
}
