import CoreGraphics
import Foundation

/// What the reader-and-writer export (`VVideoTranscoder`) is to produce for one
/// request: the frame, how the source's pixels are laid into it, the video
/// bitrate and what becomes of the sound.
///
/// `AVAssetExportSession` takes a preset and nothing else: no frame of the
/// caller's, no bitrate per track, no sound settings. A request that names a
/// frame or says something about the sound is therefore exported by a reader
/// and a writer instead; every other request keeps the preset export.
struct VVideoTranscodePlan: Equatable {
    enum Audio: Equatable {
        /// No sound track in the output.
        case none
        /// The source's samples are copied as they are.
        case passthrough
        /// The sound is decoded and encoded again as AAC-LC.
        case encode(bitrate: Int, sampleRate: Int, channels: Int)
    }

    /// What the plan needs to know of the source's sound.
    struct SourceAudio: Equatable {
        let trackCount: Int
        let isAAC: Bool
        let sampleRate: Int
        let channels: Int
    }

    /// The output frame, upright: no rotation is left for a player to apply.
    let width: Int
    let height: Int
    /// Takes the source track's pixels into the output frame.
    let transform: CGAffineTransform
    let videoBitrate: Int
    let frameRate: Int
    let audio: Audio

    /// Sample rates AAC-LC is defined for.
    static let sampleRates = [8000, 11025, 12000, 16000, 22050, 24000, 32000, 44100, 48000]
    static let defaultStereoBitrate = 128_000
    static let defaultMonoBitrate = 64_000
    static let maximumFrameRate = 30

    /// Whether a request is exported by the reader and the writer.
    ///
    /// It is when it names a frame or says anything about the sound, and asks
    /// for nothing only the composition of the preset export does (a crop, a
    /// trim, a rotation of the caller's, colour changes, a frame rate, HEVC).
    static func handles(_ config: VVideoCompressionConfig) -> Bool {
        guard let advanced = config.advanced else { return false }

        let asksForIt =
            advanced.customWidth != nil || advanced.customHeight != nil ||
            advanced.audioBitrate != nil || advanced.audioChannels != nil ||
            advanced.audioSampleRate != nil || advanced.monoAudio == true ||
            advanced.removeAudio == true
        guard asksForIt else { return false }

        let hasCrop = advanced.cropRect.map { !$0.isFullFrame() } ?? false
        let needsThePresetExport =
            hasCrop ||
            advanced.trimStartMs != nil || advanced.trimEndMs != nil ||
            (advanced.rotation ?? 0) != 0 ||
            advanced.brightness != nil || advanced.contrast != nil ||
            advanced.saturation != nil ||
            advanced.frameRate != nil || advanced.reducedFrameRate != nil ||
            advanced.videoCodec == .h265
        return !needsThePresetExport
    }

    static func make(
        config: VVideoCompressionConfig,
        naturalSize: CGSize,
        preferredTransform: CGAffineTransform,
        nominalFrameRate: Float,
        defaultVideoBitrate: Int,
        sourceAudio: SourceAudio?
    ) -> VVideoTranscodePlan? {
        guard handles(config), let advanced = config.advanced else { return nil }

        // The frame as a player shows it: the track's pixels under its transform.
        let shown = CGRect(origin: .zero, size: naturalSize)
            .applying(preferredTransform)
            .standardized
        guard shown.width >= 1, shown.height >= 1 else { return nil }

        let (width, height) = outputSize(
            shown: shown.size,
            customWidth: advanced.customWidth,
            customHeight: advanced.customHeight,
            quality: config.quality
        )

        return VVideoTranscodePlan(
            width: width,
            height: height,
            transform: uprightTransform(
                preferredTransform: preferredTransform,
                shown: shown,
                width: width,
                height: height
            ),
            videoBitrate: advanced.videoBitrate ?? defaultVideoBitrate,
            frameRate: frameRate(nominal: nominalFrameRate),
            audio: audio(
                advanced: advanced,
                removesAudio: advanced.removeAudio == true || !config.includeAudio,
                source: sourceAudio
            )
        )
    }

    /// The frame asked for, in display orientation, each side brought down to
    /// a multiple of 16 as the preset export and Android do. With one side
    /// asked the other follows the picture's proportions. With none, the
    /// picture is fitted into the frame of the quality's preset, never
    /// enlarged, so a request that only speaks of the sound gets the frame it
    /// got before.
    static func outputSize(
        shown: CGSize,
        customWidth: Int?,
        customHeight: Int?,
        quality: VVideoCompressQuality
    ) -> (Int, Int) {
        let aspect = shown.width / shown.height
        switch (customWidth, customHeight) {
        case let (width?, height?):
            return (alignedTo16(width), alignedTo16(height))
        case let (width?, nil):
            return (alignedTo16(width), alignedTo16(Int((CGFloat(width) / aspect).rounded())))
        case let (nil, height?):
            return (alignedTo16(Int((CGFloat(height) * aspect).rounded())), alignedTo16(height))
        case (nil, nil):
            let box = presetBox(quality)
            // The preset's frame lies the way the picture does.
            let limit = aspect >= 1
                ? CGSize(width: box.0, height: box.1)
                : CGSize(width: box.1, height: box.0)
            let scale = min(1, min(limit.width / shown.width, limit.height / shown.height))
            return (even(shown.width * scale), even(shown.height * scale))
        }
    }

    /// Lays the source's pixels upright into the output frame: the track's own
    /// transform, moved so that the shown picture starts at the origin (some
    /// files carry a rotation without the shift that belongs to it), scaled to
    /// cover the frame and centred. The few pixels the rounding of a side to
    /// 16 takes are cut evenly from both edges; nothing is stretched and no
    /// bars are added.
    static func uprightTransform(
        preferredTransform: CGAffineTransform,
        shown: CGRect,
        width: Int,
        height: Int
    ) -> CGAffineTransform {
        let scale = max(CGFloat(width) / shown.width, CGFloat(height) / shown.height)
        return preferredTransform
            .concatenating(CGAffineTransform(translationX: -shown.minX, y: -shown.minY))
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(
                translationX: (CGFloat(width) - shown.width * scale) / 2,
                y: (CGFloat(height) - shown.height * scale) / 2
            ))
    }

    static func frameRate(nominal: Float) -> Int {
        guard nominal.isFinite, nominal >= 1 else { return maximumFrameRate }
        return min(maximumFrameRate, Int(nominal.rounded()))
    }

    /// The sound of the output. With nothing asked about it an AAC track is
    /// copied as it is, as Android copies it; anything asked re-encodes it.
    /// What the encoder of the device will not take at the asked sample rate
    /// and channels is settled when the export starts (`VVideoTranscoder`).
    static func audio(
        advanced: VVideoAdvancedConfig,
        removesAudio: Bool,
        source: SourceAudio?
    ) -> Audio {
        guard !removesAudio, let source = source, source.trackCount > 0 else { return .none }

        let asksAnything =
            advanced.audioBitrate != nil || advanced.audioChannels != nil ||
            advanced.audioSampleRate != nil || advanced.monoAudio == true
        if !asksAnything && source.isAAC && source.trackCount == 1 {
            return .passthrough
        }

        let wanted = advanced.audioChannels ?? (advanced.monoAudio == true ? 1 : source.channels)
        let channels = min(2, max(1, wanted))
        return .encode(
            bitrate: advanced.audioBitrate ?? (channels == 1 ? defaultMonoBitrate : defaultStereoBitrate),
            sampleRate: nearestSampleRate(advanced.audioSampleRate ?? source.sampleRate),
            channels: channels
        )
    }

    static func nearestSampleRate(_ rate: Int) -> Int {
        return sampleRates.min { abs($0 - rate) < abs($1 - rate) } ?? 44100
    }

    private static func presetBox(_ quality: VVideoCompressQuality) -> (CGFloat, CGFloat) {
        switch quality {
        case .high: return (1920, 1080)
        case .medium: return (1280, 720)
        case .low, .veryLow: return (640, 480)
        case .ultraLow: return (224, 128)
        }
    }

    private static func alignedTo16(_ side: Int) -> Int {
        return max(16, (side / 16) * 16)
    }

    private static func even(_ side: CGFloat) -> Int {
        return max(2, Int((side / 2).rounded()) * 2)
    }
}
