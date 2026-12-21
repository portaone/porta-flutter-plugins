import AVFoundation
import CoreGraphics
import Foundation

/// Takes one frame from a video at an http or https link without downloading the file:
/// `AVURLAsset` reads the header and the key frame by HTTP range requests. The work is bounded
/// in time, and cancelled when the bound passes.
///
/// The link may carry a token in its query: nothing here logs it, nor an error, whose
/// `userInfo` quotes the failing URL.
enum VVideoRemoteFrame {
    /// How long a frame from a link may take before the call answers with an error.
    static let timeout: TimeInterval = 15

    enum Outcome {
        /// The frame, upright, with what the file states of the video (nil when it does not).
        case frame(CGImage, durationMs: Int?, width: Int?, height: Int?)
        /// The link answered an error, is not a video, or has no frame at that time.
        case failed
        /// Nothing within the bound; the loading and the generation were cancelled.
        case timedOut
    }

    /// Only http and https: the call is for remote files.
    static func remoteURL(_ string: String) -> URL? {
        guard let url = URL(string: string),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else { return nil }
        return url
    }

    /// `AVAssetImageGenerator.maximumSize` for the asked bounds: zero (the default) means the
    /// frame's own size; a side not asked is left unbounded.
    static func maximumSize(maxWidth: Int?, maxHeight: Int?) -> CGSize {
        if maxWidth == nil && maxHeight == nil { return .zero }
        let unbounded = CGFloat(Int32.max)
        return CGSize(
            width: maxWidth.map { CGFloat($0) } ?? unbounded,
            height: maxHeight.map { CGFloat($0) } ?? unbounded
        )
    }

    /// The natural size turned by the track's transform, in whole pixels.
    static func displaySize(natural: CGSize, transform: CGAffineTransform) -> (width: Int, height: Int) {
        let turned = natural.applying(transform)
        return (Int(abs(turned.width).rounded()), Int(abs(turned.height).rounded()))
    }

    static func milliseconds(_ time: CMTime) -> Int? {
        guard time.isNumeric else { return nil }
        let seconds = CMTimeGetSeconds(time)
        return seconds > 0 ? Int((seconds * 1000).rounded()) : nil
    }

    /// Calls [completion] once, on a background queue.
    static func load(
        url: URL,
        timeMs: Int,
        maximumSize: CGSize,
        timeout: TimeInterval = VVideoRemoteFrame.timeout,
        completion: @escaping (Outcome) -> Void
    ) {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = maximumSize

        let lock = NSLock()
        var answered = false
        // True for the first caller only; later outcomes are dropped.
        func answer(_ outcome: Outcome) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if answered { return false }
            answered = true
            completion(outcome)
            return true
        }

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
            if answer(.timedOut) {
                asset.cancelLoading()
                generator.cancelAllCGImageGeneration()
            }
        }

        asset.loadValuesAsynchronously(forKeys: ["tracks", "duration"]) {
            var error: NSError?
            guard asset.statusOfValue(forKey: "tracks", error: &error) == .loaded,
                  let track = asset.tracks(withMediaType: .video).first else {
                _ = answer(.failed)
                return
            }
            let size = displaySize(natural: track.naturalSize, transform: track.preferredTransform)
            let durationMs = asset.statusOfValue(forKey: "duration", error: nil) == .loaded
                ? milliseconds(asset.duration) : nil
            let time = CMTime(seconds: Double(timeMs) / 1000.0, preferredTimescale: 600)
            generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: time)]) { _, image, _, result, _ in
                guard result == .succeeded, let image = image else {
                    _ = answer(.failed)
                    return
                }
                _ = answer(.frame(
                    image,
                    durationMs: durationMs,
                    width: size.width > 0 ? size.width : nil,
                    height: size.height > 0 ? size.height : nil
                ))
            }
        }
    }
}
