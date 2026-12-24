import AudioToolbox
import CoreMedia
import Foundation

/// Makes the `CMFormatDescription` of a track.
///
/// Video carries its configuration record as a sample description atom, as in an
/// MP4. Colour comes from the bitstream first: CoreMedia's own parameter set parser
/// reads the VUI of the SPS and the SEI units an hvcC carries (transfer, primaries,
/// matrix, mastering display, content light level). The container's Colour then
/// overrides whatever it states. So an HDR source stays HDR even when the muxer
/// wrote no complete Colour; ffmpeg, for one, may write the matrix only.
///
/// Audio cookies are in the forms CoreAudio accepts, checked with
/// `kAudioFormatProperty_FormatInfo`: an ES_Descriptor for AAC, a whole `dfLa` box
/// for FLAC, the ALACSpecificConfig, a whole `dac3` / `dec3` box for AC-3 and E-AC-3
/// (``AC3Config``), and CodecPrivate itself for Opus (`OpusHead`) and Vorbis (the
/// Xiph-laced headers), which are the cookies CoreAudio reads from Ogg.
///
/// VP9 gets a `vpcC` built from its first key frame (``VP9Configuration``). The
/// `av1C` of AV1 is its CodecPrivate.
enum FormatDescriptionBuilder {
    /// `firstFrame` is the start of the track's first stored frame, for the
    /// codecs that need it (`MuxCodec.firstFrameProbeLength`).
    static func make(_ track: TrackCodecParameters, firstFrame: Data? = nil) throws -> CMFormatDescription {
        track.codec.isVideo
            ? try video(track, firstFrame: firstFrame)
            : try audio(track, firstFrame: firstFrame)
    }

    // MARK: - Video

    /// What CoreMedia reads out of the H.264 / HEVC parameter sets (VUI colour,
    /// field and chroma facts, and — from an hvcC's SEI — HDR metadata), or
    /// nothing when they do not parse.
    static func bitstreamExtensions(_ track: TrackCodecParameters) -> [CFString: Any] {
        let codec = track.codec
        guard let record = track.codecPrivate else { return [:] }
        let parsed: (sets: [Data], lengthSize: Int)?
        switch codec {
        case .h264: parsed = CodecConfigurationRecord.parameterSets(avcC: record)
        case .hevc: parsed = CodecConfigurationRecord.parameterSets(hvcC: record)
        default: parsed = nil
        }
        guard let parsed, !parsed.sets.isEmpty else { return [:] }
        let buffers = parsed.sets.map { set -> UnsafeMutablePointer<UInt8> in
            let pointer = UnsafeMutablePointer<UInt8>.allocate(capacity: max(set.count, 1))
            set.copyBytes(to: pointer, count: set.count)
            return pointer
        }
        defer { buffers.forEach { $0.deallocate() } }
        let pointers = buffers.map { UnsafePointer($0) }
        let sizes = parsed.sets.map(\.count)
        var description: CMFormatDescription?
        let status: OSStatus
        if case .hevc = codec {
            status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: kCFAllocatorDefault, parameterSetCount: pointers.count,
                parameterSetPointers: pointers, parameterSetSizes: sizes,
                nalUnitHeaderLength: Int32(parsed.lengthSize), extensions: nil,
                formatDescriptionOut: &description
            )
        } else {
            status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault, parameterSetCount: pointers.count,
                parameterSetPointers: pointers, parameterSetSizes: sizes,
                nalUnitHeaderLength: Int32(parsed.lengthSize), formatDescriptionOut: &description
            )
        }
        guard status == noErr, let description,
              let extensions = CMFormatDescriptionGetExtensions(description) as? [CFString: Any]
        else { return [:] }
        // The file's own configuration record is written instead of CoreMedia's
        // re-serialisation of it.
        return extensions.filter { $0.key != kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms }
    }

    static func videoExtensions(_ track: TrackCodecParameters, firstFrame: Data? = nil) -> [CFString: Any] {
        let codec = track.codec
        var ext = bitstreamExtensions(track)
        switch codec {
        case .vp9:
            let config = vp9Configuration(track, firstFrame: firstFrame)
            ext[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = ["vpcC": config.vpcC as CFData]
            ext.merge(colourExtensions(config.colour)) { _, new in new }
        case .av1:
            if let av1C = track.codecPrivate {
                ext[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = ["av1C": av1C as CFData]
            }
        case .h264:
            if let avcC = track.codecPrivate {
                ext[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = ["avcC": avcC as CFData]
            }
        case .hevc:
            if let hvcC = track.codecPrivate {
                ext[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = ["hvcC": hvcC as CFData]
            }
        default:
            break
        }
        guard let video = track.video else { return ext }
        let width = video.pixelWidth - video.cropLeft - video.cropRight
        let height = video.pixelHeight - video.cropTop - video.cropBottom
        if width > 0, height > 0, width != video.pixelWidth || height != video.pixelHeight {
            ext[kCMFormatDescriptionExtension_CleanAperture] = [
                kCMFormatDescriptionKey_CleanApertureWidth: width,
                kCMFormatDescriptionKey_CleanApertureHeight: height,
                kCMFormatDescriptionKey_CleanApertureHorizontalOffset: Double(video.cropLeft - video.cropRight) / 2,
                kCMFormatDescriptionKey_CleanApertureVerticalOffset: Double(video.cropTop - video.cropBottom) / 2,
            ] as [CFString: Any]
        }
        if let par = pixelAspectRatio(video), par.0 != par.1 {
            ext[kCMFormatDescriptionExtension_PixelAspectRatio] = [
                kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing: par.0,
                kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing: par.1,
            ] as [CFString: Any]
        }
        if video.interlaced == 1 {
            ext[kCMFormatDescriptionExtension_FieldCount] = 2
            // Matroska FieldOrder numbers are QuickTime's 'fiel' detail
            // values; ffmpeg's MOV muxer writes them through unchanged.
            let detail: [Int: CFString] = [
                1: kCMFormatDescriptionFieldDetail_TemporalTopFirst,
                6: kCMFormatDescriptionFieldDetail_TemporalBottomFirst,
                9: kCMFormatDescriptionFieldDetail_SpatialFirstLineEarly,
                14: kCMFormatDescriptionFieldDetail_SpatialFirstLineLate,
            ]
            if let value = detail[video.fieldOrder] {
                ext[kCMFormatDescriptionExtension_FieldDetail] = value
            }
        }
        if let colour = video.colour {
            ext.merge(colourExtensions(colour)) { _, new in new }
        }
        return ext
    }

    /// Pixel aspect ratio from the display size, reduced. Only meaningful when
    /// DisplayUnit is pixels (0) or an aspect ratio (3).
    static func pixelAspectRatio(_ video: VideoTrackSettings) -> (Int, Int)? {
        guard video.displayUnit == 0 || video.displayUnit == 3,
              let dw = video.displayWidth, let dh = video.displayHeight, dw > 0, dh > 0
        else { return nil }
        let w = video.pixelWidth - video.cropLeft - video.cropRight
        let h = video.pixelHeight - video.cropTop - video.cropBottom
        guard w > 0, h > 0 else { return nil }
        var num = dw * h
        var den = dh * w
        let divisor = gcd(num, den)
        num /= divisor
        den /= divisor
        return (num, den)
    }

    /// Size presented to the user: display size in pixels, else the cropped size.
    static func naturalSize(_ video: VideoTrackSettings) -> CGSize {
        let w = video.pixelWidth - video.cropLeft - video.cropRight
        let h = video.pixelHeight - video.cropTop - video.cropBottom
        if let (num, den) = pixelAspectRatio(video), num != den {
            return CGSize(width: (Double(w) * Double(num) / Double(den)).rounded(), height: Double(h))
        }
        return CGSize(width: w, height: h)
    }

    static func colourExtensions(_ colour: VideoColour) -> [CFString: Any] {
        var ext: [CFString: Any] = [:]
        let primaries: [Int: CFString] = [
            1: kCMFormatDescriptionColorPrimaries_ITU_R_709_2, 5: kCMFormatDescriptionColorPrimaries_EBU_3213,
            6: kCMFormatDescriptionColorPrimaries_SMPTE_C, 9: kCMFormatDescriptionColorPrimaries_ITU_R_2020,
            11: kCMFormatDescriptionColorPrimaries_DCI_P3, 12: kCMFormatDescriptionColorPrimaries_P3_D65,
        ]
        let transfer: [Int: CFString] = [
            1: kCMFormatDescriptionTransferFunction_ITU_R_709_2, 6: kCMFormatDescriptionTransferFunction_ITU_R_709_2,
            7: kCMFormatDescriptionTransferFunction_SMPTE_240M_1995, 8: kCMFormatDescriptionTransferFunction_Linear,
            13: kCMFormatDescriptionTransferFunction_sRGB, 14: kCMFormatDescriptionTransferFunction_ITU_R_2020,
            15: kCMFormatDescriptionTransferFunction_ITU_R_2020, 16: kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ,
            17: kCMFormatDescriptionTransferFunction_SMPTE_ST_428_1, 18: kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG,
        ]
        let matrix: [Int: CFString] = [
            1: kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2, 5: kCMFormatDescriptionYCbCrMatrix_ITU_R_601_4,
            6: kCMFormatDescriptionYCbCrMatrix_ITU_R_601_4, 7: kCMFormatDescriptionYCbCrMatrix_SMPTE_240M_1995,
            9: kCMFormatDescriptionYCbCrMatrix_ITU_R_2020, 10: kCMFormatDescriptionYCbCrMatrix_ITU_R_2020,
        ]
        if let value = colour.primaries.flatMap({ primaries[$0] }) {
            ext[kCMFormatDescriptionExtension_ColorPrimaries] = value
        }
        if let value = colour.transferCharacteristics.flatMap({ transfer[$0] }) {
            ext[kCMFormatDescriptionExtension_TransferFunction] = value
        }
        if let value = colour.matrixCoefficients.flatMap({ matrix[$0] }) {
            ext[kCMFormatDescriptionExtension_YCbCrMatrix] = value
        }
        switch colour.range {
        case 1: ext[kCMFormatDescriptionExtension_FullRangeVideo] = false
        case 2: ext[kCMFormatDescriptionExtension_FullRangeVideo] = true
        default: break
        }
        if let m = colour.mastering, m.luminanceMax > 0 {
            ext[kCMFormatDescriptionExtension_MasteringDisplayColorVolume] = masteringDisplayColorVolume(m) as CFData
        }
        if colour.maxCLL != nil || colour.maxFALL != nil {
            var bytes = Data()
            bytes.appendBigEndian(UInt16(clamping: colour.maxCLL ?? 0))
            bytes.appendBigEndian(UInt16(clamping: colour.maxFALL ?? 0))
            ext[kCMFormatDescriptionExtension_ContentLightLevelInfo] = bytes as CFData
        }
        return ext
    }

    /// The 24-byte SMPTE ST 2086 payload in HEVC SEI order: G, B, R
    /// primaries and white point in 0.00002 units, luminance in 0.0001 cd/m².
    static func masteringDisplayColorVolume(_ m: MasteringMetadata) -> Data {
        // Floats from the file may be NaN, infinite or absurd: saturate.
        func fixed(_ value: Double, scale: Double, max limit: Double) -> Double {
            value.isNaN ? 0 : min(max((value * scale).rounded(), 0), limit)
        }
        func chroma(_ value: Double) -> UInt16 { UInt16(fixed(value, scale: 50000, max: Double(UInt16.max))) }
        func luminance(_ value: Double) -> UInt32 { UInt32(fixed(value, scale: 10000, max: Double(UInt32.max))) }
        var data = Data()
        for value in [m.greenX, m.greenY, m.blueX, m.blueY, m.redX, m.redY, m.whiteX, m.whiteY] {
            data.appendBigEndian(chroma(value))
        }
        data.appendBigEndian(luminance(m.luminanceMax))
        data.appendBigEndian(luminance(m.luminanceMin))
        return data
    }

    static func vp9Configuration(_ track: TrackCodecParameters, firstFrame: Data?) -> VP9Configuration {
        VP9Configuration.make(
            keyFrame: firstFrame,
            video: track.video,
            framesPerSecond: track.frameDurationNs.flatMap { $0 > 0 ? 1e9 / Double($0) : nil }
        )
    }

    private static func video(_ track: TrackCodecParameters, firstFrame: Data?) throws -> CMFormatDescription {
        let codec = track.codec
        let codecType: CMVideoCodecType
        switch codec {
        case .h264: codecType = kCMVideoCodecType_H264
        case .hevc: codecType = kCMVideoCodecType_HEVC
        case .prores(let fourCC): codecType = fourCC
        case .vp9: codecType = kCMVideoCodecType_VP9
        case .av1: codecType = kCMVideoCodecType_AV1
        default: throw MuxError.noPlayableTracks
        }
        var description: CMFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: codecType,
            width: Int32(clamping: track.video?.pixelWidth ?? 0),
            height: Int32(clamping: track.video?.pixelHeight ?? 0),
            extensions: videoExtensions(track, firstFrame: firstFrame) as CFDictionary,
            formatDescriptionOut: &description
        )
        guard status == noErr, let description else {
            throw MuxError.malformed("video format description \(status)")
        }
        return description
    }

    // MARK: - Audio

    /// The magic cookie handed to CoreAudio, `nil` for self-describing codecs.
    static func magicCookie(_ track: TrackCodecParameters, firstFrame: Data? = nil) -> Data? {
        let codec = track.codec
        switch codec {
        case .ac3, .eac3:
            guard let firstFrame else { return nil }
            if case .eac3 = codec { return AC3Config.box(firstFrame: firstFrame, enhanced: true) }
            return AC3Config.box(firstFrame: firstFrame, enhanced: false)
        case .aac(let config):
            return config.esdsCookie
        case .flac:
            guard let streamInfo = CodecConfigurationRecord.flacStreamInfo(track.codecPrivate) else { return nil }
            // 'dfLa' FullBox: size, type, version/flags, then the STREAMINFO
            // metadata block marked as the last one.
            var box = Data()
            box.appendBigEndian(UInt32(8 + 4 + 4 + streamInfo.count))
            box.append(contentsOf: Array("dfLa".utf8))
            box.append(contentsOf: [0, 0, 0, 0, 0x80, 0, 0, UInt8(streamInfo.count)])
            box.append(streamInfo)
            return box
        case .alac:
            return CodecConfigurationRecord.alacConfig(track.codecPrivate)
        case .opus, .vorbis:
            return track.codecPrivate
        default:
            return nil
        }
    }

    static func basicDescription(_ track: TrackCodecParameters) -> AudioStreamBasicDescription {
        let codec = track.codec
        let audio = track.audio ?? AudioTrackSettings()
        let channels = UInt32(max(audio.channels, 1))
        var asbd = AudioStreamBasicDescription()
        asbd.mSampleRate = audio.samplingFrequency
        asbd.mChannelsPerFrame = channels
        switch codec {
        case .aac(let config):
            asbd.mFormatID = config.formatID
            asbd.mSampleRate = Double(config.outputSampleRate)
        case .ac3: asbd.mFormatID = kAudioFormatAC3
        case .eac3: asbd.mFormatID = kAudioFormatEnhancedAC3
        case .flac: asbd.mFormatID = kAudioFormatFLAC
        case .alac: asbd.mFormatID = kAudioFormatAppleLossless
        case .mp3: asbd.mFormatID = kAudioFormatMPEGLayer3
        case .mp2: asbd.mFormatID = kAudioFormatMPEGLayer2
        case .opus:
            asbd.mFormatID = kAudioFormatOpus
            asbd.mSampleRate = Double(OpusHeader.sampleRate)
            if let head = track.codecPrivate.flatMap(OpusHeader.init) { asbd.mChannelsPerFrame = UInt32(head.channels) }
        case .vorbis: asbd.mFormatID = MuxCodec.vorbisFormatID
        case .pcm(let layout):
            asbd.mFormatID = kAudioFormatLinearPCM
            var flags: AudioFormatFlags = kAudioFormatFlagIsPacked
            flags |= layout.isFloat ? kAudioFormatFlagIsFloat : kAudioFormatFlagIsSignedInteger
            if layout.isBigEndian { flags |= kAudioFormatFlagIsBigEndian }
            // 8-bit Matroska PCM is unsigned, like WAV.
            if layout.bitsPerChannel == 8, !layout.isFloat { flags &= ~kAudioFormatFlagIsSignedInteger }
            asbd.mFormatFlags = flags
            asbd.mBitsPerChannel = UInt32(layout.bitsPerChannel)
            asbd.mBytesPerFrame = UInt32(layout.bitsPerChannel / 8) * channels
            asbd.mBytesPerPacket = asbd.mBytesPerFrame
            asbd.mFramesPerPacket = 1
            return asbd
        case .h264, .hevc, .prores, .vp9, .av1:
            break
        }
        asbd.mFramesPerPacket = UInt32(codec.framesPerPacket(sampleRate: asbd.mSampleRate) ?? 0)
        return asbd
    }

    private static func audio(_ track: TrackCodecParameters, firstFrame: Data?) throws -> CMFormatDescription {
        let codec = track.codec
        var asbd = basicDescription(track)
        let cookie = magicCookie(track, firstFrame: firstFrame)
        if let cookie, codec != .ac3, codec != .eac3 {
            // Let CoreAudio fill flags / frames-per-packet from the cookie.
            var filled = asbd
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            let status = cookie.withUnsafeBytes {
                AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, UInt32(cookie.count), $0.baseAddress, &size, &filled)
            }
            if status == noErr, filled.mSampleRate > 0 {
                filled.mChannelsPerFrame = filled.mChannelsPerFrame == 0 ? asbd.mChannelsPerFrame : filled.mChannelsPerFrame
                // Variable-length packets: the sample table states each one's
                // length, so the description must not claim a constant one.
                if codec == .opus || codec == .vorbis { filled.mFramesPerPacket = 0 }
                asbd = filled
            }
        }
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = channelLayoutTag(codec: codec, channels: Int(asbd.mChannelsPerFrame))
        let layoutSize = layout.mChannelLayoutTag == kAudioChannelLayoutTag_Unknown
            ? 0 : MemoryLayout<AudioChannelLayout>.size
        var description: CMAudioFormatDescription?
        let status = withUnsafePointer(to: &layout) { layoutPointer in
            (cookie ?? Data()).withUnsafeBytes { cookieBytes in
                CMAudioFormatDescriptionCreate(
                    allocator: kCFAllocatorDefault,
                    asbd: &asbd,
                    layoutSize: layoutSize,
                    layout: layoutSize == 0 ? nil : layoutPointer,
                    magicCookieSize: cookie?.count ?? 0,
                    magicCookie: cookie == nil ? nil : cookieBytes.baseAddress,
                    extensions: nil,
                    formatDescriptionOut: &description
                )
            }
        }
        guard status == noErr, let description else {
            throw MuxError.malformed("audio format description \(status)")
        }
        return description
    }

    /// Only layouts we can state with certainty; everything else lets the
    /// decoder decide (AC-3 / E-AC-3 / AAC read it from the bitstream).
    static func channelLayoutTag(codec: MuxCodec, channels: Int) -> AudioChannelLayoutTag {
        switch channels {
        case 1: return kAudioChannelLayoutTag_Mono
        case 2: return kAudioChannelLayoutTag_Stereo
        default: break
        }
        guard case .aac = codec else { return kAudioChannelLayoutTag_Unknown }
        switch channels {
        case 3: return kAudioChannelLayoutTag_AAC_3_0
        case 4: return kAudioChannelLayoutTag_AAC_4_0
        case 5: return kAudioChannelLayoutTag_AAC_5_0
        case 6: return kAudioChannelLayoutTag_AAC_5_1
        case 7: return kAudioChannelLayoutTag_AAC_6_1
        case 8: return kAudioChannelLayoutTag_AAC_7_1
        default: return kAudioChannelLayoutTag_Unknown
        }
    }

    private static func gcd(_ a: Int, _ b: Int) -> Int {
        var (a, b) = (abs(a), abs(b))
        while b != 0 { (a, b) = (b, a % b) }
        return max(a, 1)
    }
}

private extension Data {
    mutating func appendBigEndian<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }
}
