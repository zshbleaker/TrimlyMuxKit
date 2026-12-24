import Foundation

/// The configuration box of an AC-3 or E-AC-3 track.
///
/// These tracks carry no CodecPrivate in Matroska; an MP4 or MOV describes them
/// with a `dac3` / `dec3` box (ETSI TS 102 366 Annex F), built here from the first
/// syncframe. Without the box CoreMedia serialises an E-AC-3 description but cannot
/// read it back (-12714), and AVFoundation then drops the whole track from the
/// movie. With the full box as the magic cookie it is written inside the QuickTime
/// `wave` atom and survives the round trip.
enum AC3Config {
    /// The full 'dac3' (AC-3) or 'dec3' (E-AC-3) box for the stream whose
    /// first syncframe is `frame`, or `nil` when it is not a syncframe.
    static func box(firstFrame frame: Data, enhanced: Bool) -> Data? {
        let payload = enhanced ? dec3Payload(frame) : dac3Payload(frame)
        guard let payload else { return nil }
        var box = Data()
        withUnsafeBytes(of: UInt32(8 + payload.count).bigEndian) { box.append(contentsOf: $0) }
        box.append(contentsOf: Array((enhanced ? "dec3" : "dac3").utf8))
        box.append(payload)
        return box
    }

    /// fscod 2, bsid 5, bsmod 3, acmod 3, lfeon 1, bit_rate_code 5, reserved 5.
    static func dac3Payload(_ frame: Data) -> Data? {
        var bits = BitReader(frame)
        guard bits.next(16) == 0x0B77 else { return nil }
        bits.skip(16)                       // crc1
        let fscod = bits.next(2)
        let frmsizecod = bits.next(6)
        let bsid = bits.next(5)
        let bsmod = bits.next(3)
        let acmod = bits.next(3)
        if acmod & 1 != 0, acmod != 1 { bits.skip(2) }   // cmixlev
        if acmod & 4 != 0 { bits.skip(2) }                // surmixlev
        if acmod == 2 { bits.skip(2) }                    // dsurmod
        let lfeon = bits.next(1)
        guard !bits.isPastEnd, fscod != 3, bsid <= 10 else { return nil }
        var out = BitWriter()
        out.write(fscod, 2); out.write(bsid, 5); out.write(bsmod, 3); out.write(acmod, 3)
        out.write(lfeon, 1); out.write(frmsizecod >> 1, 5); out.write(0, 5)
        return out.data
    }

    /// One independent substream without dependents: data_rate 13,
    /// num_ind_sub 3, then fscod 2, bsid 5, reserved 1, asvc 1, bsmod 3,
    /// acmod 3, lfeon 1, reserved 3, num_dep_sub 4, reserved 1.
    static func dec3Payload(_ frame: Data) -> Data? {
        var bits = BitReader(frame)
        guard bits.next(16) == 0x0B77 else { return nil }
        bits.skip(2)                        // strmtyp
        bits.skip(3)                        // substreamid
        let frmsiz = bits.next(11)
        let fscod = bits.next(2)
        let sampleRate: Int
        let blocks: Int
        if fscod == 3 {
            let fscod2 = bits.next(2)
            guard fscod2 < 3 else { return nil }
            sampleRate = [24000, 22050, 16000][fscod2]
            blocks = 6
        } else {
            sampleRate = [48000, 44100, 32000][fscod]
            blocks = [1, 2, 3, 6][bits.next(2)]
        }
        let acmod = bits.next(3)
        let lfeon = bits.next(1)
        let bsid = bits.next(5)
        guard !bits.isPastEnd, bsid > 10, bsid <= 16 else { return nil }
        let frameBytes = (frmsiz + 1) * 2
        let dataRate = frameBytes * 8 * sampleRate / (blocks * 256) / 1000
        var out = BitWriter()
        out.write(min(dataRate, 0x1FFF), 13); out.write(0, 3)
        out.write(fscod, 2); out.write(bsid, 5); out.write(0, 1); out.write(0, 1)
        out.write(0, 3)                     // bsmod: main service
        out.write(acmod, 3); out.write(lfeon, 1); out.write(0, 3); out.write(0, 4); out.write(0, 1)
        return out.data
    }
}
