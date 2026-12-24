import VideoToolbox

/// Decoders that the system has, but gives only to a process that asks for them.
public enum MuxDecoders {
    /// Asks for the supplemental decoders, which today means VP9.
    ///
    /// Without this a VP9 track is there but "cannot be decoded" (error -12906).
    /// ``MuxMovieCache`` calls it before it makes a movie, and with it every asset of
    /// ``MuxAsset``. Call it yourself only if you make a ``MuxMovie`` without the
    /// cache, any time before AVFoundation opens it. Calling it again does nothing.
    ///
    /// On iOS, tvOS and visionOS the system offers this from version 26.2 on. Before
    /// that, and on devices without a decoder for it, VP9 does not play.
    public static func registerSupplementalDecoders() {
        _ = registered
    }

    private static let registered: Void = {
        if #available(iOS 26.2, tvOS 26.2, visionOS 26.2, *) {
            VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9)
        }
    }()

    /// Whether the process has a VP9 decoder, after asking for it. It is the first
    /// thing to know about a WebM that does not play.
    static var decodesVP9: Bool {
        registerSupplementalDecoders()
        return VTIsHardwareDecodeSupported(kCMVideoCodecType_VP9)
    }
}
