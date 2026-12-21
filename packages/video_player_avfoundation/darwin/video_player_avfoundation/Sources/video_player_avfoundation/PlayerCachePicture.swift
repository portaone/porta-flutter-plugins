// Copyright 2013 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

#if os(iOS)
  import Flutter
#elseif os(macOS)
  import FlutterMacOS
#endif

// What the app reads of the cache itself, beside a player: bytes of a key, and a still picture of
// content that has one. Both go through the cache, so what they fetch is kept and a player then
// reads it from the device.

extension PlayerCache {
  /// The bytes of [key] from [position], [count] of them or fewer where the content ends, from the
  /// pieces alone; nil when they are not all here.
  func bytes(key: String, position: Int64, count: Int64) -> Data? {
    dispatchPrecondition(condition: .onQueue(queue))
    guard let entry = entries[key] else { return nil }
    validate(entry)
    guard let length = entry.length else { return nil }
    let end = min(length, position + count)
    guard position <= end else { return nil }
    guard position < end else { return Data() }
    guard entry.pieces.covers(position..<end) else { return nil }
    var data = Data(capacity: Int(end - position))
    var at = position
    while at < end {
      guard let piece = entry.pieces.piece(containing: at),
        let chunk = read(entry, piece: piece.start, at: at - piece.start,
          count: Int(min(Int64(Self.readChunk), min(piece.end, end) - at))),
        !chunk.isEmpty
      else { return nil }
      data.append(chunk)
      at += Int64(chunk.count)
    }
    return data
  }

  /// Answers the channel's "read": with a link, what is missing of the range is fetched into the
  /// cache first, by its ranges, and its answer tells the length of the content when it is not
  /// known yet; without one only what is here is read.
  func read(
    key: String, url: URL?, position: Int64, count: Int64, reply: @escaping (Any?) -> Void
  ) {
    dispatchPrecondition(condition: .onQueue(queue))
    func answer() {
      if let data = bytes(key: key, position: position, count: count) {
        reply(FlutterStandardTypedData(bytes: data))
      } else {
        reply(nil)
      }
    }
    guard let url else { return answer() }
    fill(key: key, url: url, position: position, length: count) { filled in
      guard filled else {
        return reply(FlutterError(code: "player_cache", message: "NotRead", details: nil))
      }
      answer()
    }
  }

  /// Answers the channel's "picture": the picture at [timeMs] of the content of [key], read through
  /// the cache by an asset of its own over [url], written as a JPEG into [path], its longest side
  /// at most [maxSide] (0: as it is). Nil when the content has no picture there; a `FlutterError`
  /// when it could not be read, which may pass.
  func picture(
    key: String, url: URL, path: String, maxSide: Int, timeMs: Int64,
    reply: @escaping (Any?) -> Void
  ) {
    dispatchPrecondition(condition: .onQueue(queue))
    guard directory != nil else {
      return reply(FlutterError(code: "player_cache", message: "NotOpen", details: nil))
    }
    let asset = urlAsset(url: url, options: [Self.headersOption: [Self.keyHeader: key]])
    guard let loader = objc_getAssociatedObject(asset, Self.loaderKey) as? PlayerCacheLoader else {
      return reply(FlutterError(code: "player_cache", message: "NotOpen", details: nil))
    }
    // Only what the picture needs: the bytes a player would read next are not fetched for it.
    loader.exact = true
    PlayerCachePicture.take(asset: asset, maxSide: maxSide, timeMs: timeMs, path: path) {
      [weak self] outcome in
      guard let self else { return reply(nil) }
      self.queue.async {
        // The asset lives until the answer: its loader is what the reads went through.
        withExtendedLifetime(asset) {
          switch outcome {
          case .taken(let width, let height, let durationMs):
            reply([
              "width": NSNumber(value: width), "height": NSNumber(value: height),
              "durationMs": durationMs.map { NSNumber(value: $0) } ?? NSNull(),
            ])
          case .noPicture where !loader.readFailed:
            reply(nil)
          case .noPicture, .failed:
            Self.log.debug("No picture was taken: the content was not read")
            reply(FlutterError(code: "player_cache", message: "NotRead", details: nil))
          }
        }
      }
    }
  }
}

/// A still picture of an asset that has one, taken by `AVAssetImageGenerator` and written as a
/// JPEG. Bounded in time, and cancelled when the bound passes.
enum PlayerCachePicture {
  /// How long the making of one picture may take, the reads of the network included.
  static var timeout: TimeInterval = 15

  /// JPEG at 90, as the frames taken from a link before, which a thumbnail is then made from.
  static let quality = 0.9

  enum Outcome {
    /// Written; the picture's size, and the asset's length in time when it states it.
    case taken(width: Int, height: Int, durationMs: Int?)
    /// The asset has no picture there, or could not be read: the caller tells which.
    case noPicture
    /// Not within the bound of time, or not written.
    case failed
  }

  /// What one picture holds until it is answered, and lets go of then: the bound of time waits
  /// on, so what it holds would otherwise live as long as the bound, reads of the asset included.
  private final class Pending {
    private let lock = NSLock()
    private var done: ((Outcome) -> Void)?
    private var asset: AVURLAsset?
    private var generator: AVAssetImageGenerator?

    init(
      _ asset: AVURLAsset, _ generator: AVAssetImageGenerator,
      _ done: @escaping (Outcome) -> Void
    ) {
      self.asset = asset
      self.generator = generator
      self.done = done
    }

    /// Answers [outcome] if nothing was answered yet, and lets go of all; the asset and the
    /// generator, for the caller to stop, when it did.
    func answer(_ outcome: Outcome) -> (AVURLAsset, AVAssetImageGenerator)? {
      lock.lock()
      guard let done, let asset, let generator else {
        lock.unlock()
        return nil
      }
      self.done = nil
      self.asset = nil
      self.generator = nil
      lock.unlock()
      done(outcome)
      return (asset, generator)
    }
  }

  /// Calls [done] once, on a queue of its choosing.
  static func take(
    asset: AVURLAsset, maxSide: Int, timeMs: Int64, path: String,
    done: @escaping (Outcome) -> Void
  ) {
    let generator = AVAssetImageGenerator(asset: asset)
    // Upright, by the transform the track states.
    generator.appliesPreferredTrackTransform = true
    if maxSide > 0 { generator.maximumSize = CGSize(width: maxSide, height: maxSide) }
    // The generator has to live while it works: [pending] holds it until the answer.
    let pending = Pending(asset, generator, done)

    func finish(_ outcome: Outcome) {
      // What AVFoundation still reads for it is not wanted any more.
      pending.answer(outcome)?.0.cancelLoading()
    }

    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
      if let stopped = pending.answer(.failed) {
        stopped.0.cancelLoading()
        stopped.1.cancelAllCGImageGeneration()
      }
    }

    asset.loadValuesAsynchronously(forKeys: ["tracks", "duration"]) {
      [weak asset, weak generator] in
      guard let asset, let generator else { return }
      var error: NSError?
      guard asset.statusOfValue(forKey: "tracks", error: &error) == .loaded,
        !asset.tracks(withMediaType: .video).isEmpty
      else {
        finish(.noPicture)
        return
      }
      let durationMs = asset.statusOfValue(forKey: "duration", error: nil) == .loaded
        ? milliseconds(asset.duration) : nil
      let time = CMTime(value: timeMs, timescale: 1000)
      generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: time)]) {
        _, image, _, result, _ in
        guard result == .succeeded, let image else {
          finish(.noPicture)
          return
        }
        guard write(image, to: URL(fileURLWithPath: path)) else {
          finish(.failed)
          return
        }
        finish(.taken(width: image.width, height: image.height, durationMs: durationMs))
      }
    }
  }

  static func milliseconds(_ time: CMTime) -> Int? {
    guard time.isNumeric else { return nil }
    let seconds = CMTimeGetSeconds(time)
    return seconds > 0 ? Int((seconds * 1000).rounded()) : nil
  }

  /// Writes [image] as a JPEG into [url]; on a failure nothing is left there.
  static func write(_ image: CGImage, to url: URL) -> Bool {
    guard
      let destination = CGImageDestinationCreateWithURL(
        url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
    else { return false }
    CGImageDestinationAddImage(
      destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    if CGImageDestinationFinalize(destination) { return true }
    try? FileManager.default.removeItem(at: url)
    return false
  }
}
