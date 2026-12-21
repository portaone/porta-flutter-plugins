import CoreGraphics
import XCTest
@testable import v_video_compressor

final class VVideoTranscodePlanTests: XCTestCase {
    private let stereoAAC = VVideoTranscodePlan.SourceAudio(trackCount: 1, isAAC: true, sampleRate: 48000, channels: 2)

    private func config(
        _ advanced: [String: Any]?,
        quality: String = "MEDIUM",
        includeAudio: Bool = true
    ) throws -> VVideoCompressionConfig {
        var map: [String: Any] = ["quality": quality, "includeAudio": includeAudio]
        if let advanced = advanced { map["advanced"] = advanced }
        return try VVideoCompressionConfig.fromMap(map)
    }

    private func plan(
        _ advanced: [String: Any],
        natural: CGSize = CGSize(width: 1920, height: 1080),
        transform: CGAffineTransform = .identity,
        audio: VVideoTranscodePlan.SourceAudio? = nil,
        quality: String = "MEDIUM"
    ) throws -> VVideoTranscodePlan? {
        return VVideoTranscodePlan.make(
            config: try config(advanced, quality: quality),
            naturalSize: natural,
            preferredTransform: transform,
            nominalFrameRate: 30,
            defaultVideoBitrate: 1_800_000,
            sourceAudio: audio ?? stereoAAC
        )
    }

    /// Where the transform puts the corners of the source's pixels.
    private func corners(_ plan: VVideoTranscodePlan, natural: CGSize) -> CGRect {
        return CGRect(origin: .zero, size: natural).applying(plan.transform).standardized
    }

    // MARK: - Which requests it takes

    func testARequestThatNamesNoFrameAndNoSoundKeepsThePresetExport() throws {
        XCTAssertFalse(VVideoTranscodePlan.handles(try config(nil)))
        XCTAssertFalse(VVideoTranscodePlan.handles(try config([:])))
        XCTAssertFalse(VVideoTranscodePlan.handles(try config(["videoBitrate": 2_000_000])))
        XCTAssertFalse(VVideoTranscodePlan.handles(try config(nil, includeAudio: false)))
    }

    func testAFrameOrAnythingAboutTheSoundTakesTheReaderAndWriter() throws {
        for advanced: [String: Any] in [
            ["customWidth": 720, "customHeight": 1280],
            ["customWidth": 640],
            ["audioBitrate": 32000],
            ["audioChannels": 1],
            ["audioSampleRate": 22050],
            ["monoAudio": true],
            ["removeAudio": true],
            ["customWidth": 720, "customHeight": 1280, "autoCorrectOrientation": true],
        ] {
            XCTAssertTrue(VVideoTranscodePlan.handles(try config(advanced)), "\(advanced)")
        }
    }

    func testWhatOnlyTheCompositionDoesStaysWithThePresetExport() throws {
        let size: [String: Any] = ["customWidth": 720, "customHeight": 1280]
        for extra: [String: Any] in [
            ["trimStartMs": 1000],
            ["trimEndMs": 5000],
            ["rotation": 90],
            ["brightness": 0.2],
            ["frameRate": 24.0],
            ["reducedFrameRate": 15.0],
            ["videoCodec": "H265"],
            ["cropRect": ["left": 0.1, "top": 0.1, "right": 0.9, "bottom": 0.9]],
        ] {
            let advanced = size.merging(extra) { _, new in new }
            XCTAssertFalse(VVideoTranscodePlan.handles(try config(advanced)), "\(extra)")
        }
        // A rotation of nothing and a crop of the whole frame ask for nothing.
        XCTAssertTrue(VVideoTranscodePlan.handles(try config(size.merging(["rotation": 0]) { _, new in new })))
    }

    // MARK: - The frame

    func testAnAskedFrameIsBroughtDownToMultiplesOf16() throws {
        let made = try XCTUnwrap(try plan(["customWidth": 360, "customHeight": 640], natural: CGSize(width: 1080, height: 1920)))
        XCTAssertEqual(made.width, 352)
        XCTAssertEqual(made.height, 640)
    }

    func testOneAskedSideTakesTheOtherFromThePicture() throws {
        let made = try XCTUnwrap(try plan(["customWidth": 640]))
        XCTAssertEqual(made.width, 640)
        XCTAssertEqual(made.height, 352)
    }

    func testWithNoFrameAskedThePictureIsFittedIntoThePresetsFrame() throws {
        let wide = try XCTUnwrap(try plan(["removeAudio": true]))
        XCTAssertEqual([wide.width, wide.height], [1280, 720])

        // An upright picture gets the preset's frame stood on end.
        let rotated = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 1080, ty: 0)
        let tall = try XCTUnwrap(try plan(["removeAudio": true], transform: rotated))
        XCTAssertEqual([tall.width, tall.height], [720, 1280])

        // Never enlarged.
        let small = try XCTUnwrap(try plan(["removeAudio": true], natural: CGSize(width: 640, height: 360)))
        XCTAssertEqual([small.width, small.height], [640, 360])
    }

    // MARK: - Upright pixels

    func testAnUnrotatedPictureIsOnlyScaled() throws {
        let natural = CGSize(width: 1920, height: 1080)
        let made = try XCTUnwrap(try plan(["customWidth": 1280, "customHeight": 720], natural: natural))
        let laid = corners(made, natural: natural)
        XCTAssertEqual(laid.minX, 0, accuracy: 0.01)
        XCTAssertEqual(laid.minY, 0, accuracy: 0.01)
        XCTAssertEqual(laid.width, 1280, accuracy: 0.01)
        XCTAssertEqual(laid.height, 720, accuracy: 0.01)
    }

    func testARotatedPictureFillsTheUprightFrameInBothDirections() throws {
        let natural = CGSize(width: 1920, height: 1080)
        let quarterTurns = [
            // as a phone's camera writes an upright video: 90 degrees with its shift
            CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 1080, ty: 0),
            // the other way round
            CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 1920),
            // a rotation written without the shift that belongs to it
            CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 0, ty: 0),
            CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 0),
        ]
        for transform in quarterTurns {
            let made = try XCTUnwrap(
                try plan(["customWidth": 720, "customHeight": 1280], natural: natural, transform: transform)
            )
            XCTAssertEqual([made.width, made.height], [720, 1280])
            let laid = corners(made, natural: natural)
            XCTAssertEqual(laid.minX, 0, accuracy: 0.01, "\(transform)")
            XCTAssertEqual(laid.minY, 0, accuracy: 0.01, "\(transform)")
            XCTAssertEqual(laid.width, 720, accuracy: 0.01, "\(transform)")
            XCTAssertEqual(laid.height, 1280, accuracy: 0.01, "\(transform)")
        }
    }

    func testTheDirectionOfTheRotationIsKept() throws {
        let natural = CGSize(width: 1920, height: 1080)
        // Turned a quarter clockwise, the source's top left corner is shown top right.
        let clockwise = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 1080, ty: 0)
        let made = try XCTUnwrap(
            try plan(["customWidth": 720, "customHeight": 1280], natural: natural, transform: clockwise)
        )
        let topLeft = CGPoint.zero.applying(made.transform)
        XCTAssertEqual(topLeft.x, 720, accuracy: 0.01)
        XCTAssertEqual(topLeft.y, 0, accuracy: 0.01)

        let upsideDown = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 1920, ty: 1080)
        let flipped = try XCTUnwrap(
            try plan(["customWidth": 1280, "customHeight": 720], natural: natural, transform: upsideDown)
        )
        let corner = CGPoint.zero.applying(flipped.transform)
        XCTAssertEqual(corner.x, 1280, accuracy: 0.01)
        XCTAssertEqual(corner.y, 720, accuracy: 0.01)
    }

    func testTheRoundingOfASideCutsEvenlyAndStretchesNothing() throws {
        // 1080x1920 into 352x640: the picture is laid 360 wide and loses 4 on each side.
        let natural = CGSize(width: 1080, height: 1920)
        let made = try XCTUnwrap(try plan(["customWidth": 360, "customHeight": 640], natural: natural))
        let laid = corners(made, natural: natural)
        XCTAssertEqual(laid.width, 360, accuracy: 0.01)
        XCTAssertEqual(laid.height, 640, accuracy: 0.01)
        XCTAssertEqual(laid.minX, -4, accuracy: 0.01)
        XCTAssertEqual(laid.minY, 0, accuracy: 0.01)
    }

    // MARK: - Bitrate and frame rate

    func testTheVideoBitrateIsTheAskedOneOrTheQualitys() throws {
        XCTAssertEqual(try plan(["customWidth": 640, "videoBitrate": 474_000])?.videoBitrate, 474_000)
        XCTAssertEqual(try plan(["customWidth": 640])?.videoBitrate, 1_800_000)
    }

    func testTheFrameRateIsTheSourcesUpTo30() {
        XCTAssertEqual(VVideoTranscodePlan.frameRate(nominal: 29.97), 30)
        XCTAssertEqual(VVideoTranscodePlan.frameRate(nominal: 24), 24)
        XCTAssertEqual(VVideoTranscodePlan.frameRate(nominal: 60), 30)
        XCTAssertEqual(VVideoTranscodePlan.frameRate(nominal: 0), 30)
    }

    // MARK: - The sound

    func testNothingAskedAboutTheSoundCopiesAnAACTrack() throws {
        XCTAssertEqual(try plan(["customWidth": 640])?.audio, .passthrough)
    }

    func testASoundThatIsNotAACOrHasSeveralTracksIsEncoded() throws {
        let pcm = VVideoTranscodePlan.SourceAudio(trackCount: 1, isAAC: false, sampleRate: 44100, channels: 2)
        XCTAssertEqual(
            try plan(["customWidth": 640], audio: pcm)?.audio,
            .encode(bitrate: 128_000, sampleRate: 44100, channels: 2)
        )
        let two = VVideoTranscodePlan.SourceAudio(trackCount: 2, isAAC: true, sampleRate: 48000, channels: 2)
        XCTAssertEqual(
            try plan(["customWidth": 640], audio: two)?.audio,
            .encode(bitrate: 128_000, sampleRate: 48000, channels: 2)
        )
    }

    func testAskedSoundSettingsAreTaken() throws {
        XCTAssertEqual(
            try plan(["audioBitrate": 128_000])?.audio,
            .encode(bitrate: 128_000, sampleRate: 48000, channels: 2)
        )
        XCTAssertEqual(
            try plan(["audioBitrate": 32000, "audioChannels": 1, "audioSampleRate": 22050])?.audio,
            .encode(bitrate: 32000, sampleRate: 22050, channels: 1)
        )
        XCTAssertEqual(
            try plan(["audioChannels": 1])?.audio,
            .encode(bitrate: 64_000, sampleRate: 48000, channels: 1)
        )
        XCTAssertEqual(
            try plan(["monoAudio": true])?.audio,
            .encode(bitrate: 64_000, sampleRate: 48000, channels: 1)
        )
        // More than two channels come down to two; an odd rate to the nearest AAC has.
        let surround = VVideoTranscodePlan.SourceAudio(trackCount: 1, isAAC: true, sampleRate: 48000, channels: 6)
        XCTAssertEqual(
            try plan(["audioSampleRate": 20000], audio: surround)?.audio,
            .encode(bitrate: 128_000, sampleRate: 22050, channels: 2)
        )
    }

    func testRemovedOrMissingSoundLeavesNone() throws {
        XCTAssertEqual(try plan(["removeAudio": true, "audioBitrate": 32000])?.audio, VVideoTranscodePlan.Audio.none)

        let silent = VVideoTranscodePlan.make(
            config: try config(["customWidth": 640]),
            naturalSize: CGSize(width: 1920, height: 1080),
            preferredTransform: .identity,
            nominalFrameRate: 30,
            defaultVideoBitrate: 1_800_000,
            sourceAudio: nil
        )
        XCTAssertEqual(silent?.audio, VVideoTranscodePlan.Audio.none)

        let excluded = VVideoTranscodePlan.make(
            config: try config(["customWidth": 640], includeAudio: false),
            naturalSize: CGSize(width: 1920, height: 1080),
            preferredTransform: .identity,
            nominalFrameRate: 30,
            defaultVideoBitrate: 1_800_000,
            sourceAudio: stereoAAC
        )
        XCTAssertEqual(excluded?.audio, VVideoTranscodePlan.Audio.none)
    }
}
