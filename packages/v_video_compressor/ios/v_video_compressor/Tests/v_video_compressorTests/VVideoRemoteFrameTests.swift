import AVFoundation
import CoreGraphics
import XCTest
@testable import v_video_compressor

final class VVideoRemoteFrameTests: XCTestCase {
    func testRemoteURLTakesHttpAndHttpsOnly() {
        XCTAssertNotNil(VVideoRemoteFrame.remoteURL("https://files.example/v.mp4?token=a%2Fb"))
        XCTAssertNotNil(VVideoRemoteFrame.remoteURL("HTTP://10.0.2.2:8765/v.mp4"))
        XCTAssertNil(VVideoRemoteFrame.remoteURL("file:///tmp/v.mp4"))
        XCTAssertNil(VVideoRemoteFrame.remoteURL("/tmp/v.mp4"))
        XCTAssertNil(VVideoRemoteFrame.remoteURL("ftp://files.example/v.mp4"))
        XCTAssertNil(VVideoRemoteFrame.remoteURL("https:///v.mp4"))
    }

    func testMaximumSizeLeavesASideNotAskedUnbounded() {
        XCTAssertEqual(VVideoRemoteFrame.maximumSize(maxWidth: nil, maxHeight: nil), .zero)
        XCTAssertEqual(VVideoRemoteFrame.maximumSize(maxWidth: 320, maxHeight: 240), CGSize(width: 320, height: 240))
        let widthOnly = VVideoRemoteFrame.maximumSize(maxWidth: 320, maxHeight: nil)
        XCTAssertEqual(widthOnly.width, 320)
        XCTAssertGreaterThan(widthOnly.height, 100_000)
    }

    func testDisplaySizeTurnsByTheTrackTransform() {
        let natural = CGSize(width: 1920, height: 1080)
        let quarter = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 1080, ty: 0)
        XCTAssertTrue(VVideoRemoteFrame.displaySize(natural: natural, transform: quarter) == (1080, 1920))
        XCTAssertTrue(VVideoRemoteFrame.displaySize(natural: natural, transform: .identity) == (1920, 1080))
    }

    func testMillisecondsOfADuration() {
        XCTAssertEqual(VVideoRemoteFrame.milliseconds(CMTime(value: 15, timescale: 1)), 15_000)
        XCTAssertNil(VVideoRemoteFrame.milliseconds(.invalid))
        XCTAssertNil(VVideoRemoteFrame.milliseconds(.zero))
    }

    func testThumbnailResultSendsVideoFieldsOnlyWhenRead() {
        var result = VVideoThumbnailResult(
            thumbnailPath: "/t.jpg", width: 200, height: 112, fileSizeBytes: 1000, format: .jpeg, timeMs: 0
        )
        XCTAssertNil(result.toMap()["videoDurationMs"])
        result.videoDurationMs = 61_000
        result.videoWidth = 1080
        result.videoHeight = 1920
        XCTAssertEqual(result.toMap()["videoDurationMs"] as? Int, 61_000)
        XCTAssertEqual(result.toMap()["videoWidth"] as? Int, 1080)
        XCTAssertEqual(result.toMap()["videoHeight"] as? Int, 1920)
    }
}
