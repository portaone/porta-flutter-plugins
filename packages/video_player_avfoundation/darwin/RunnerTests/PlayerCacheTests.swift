// Copyright 2013 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import AVFoundation
import Foundation
import Testing
import UniformTypeIdentifiers

@testable import video_player_avfoundation

#if os(iOS)
  import Flutter
#elseif os(macOS)
  import FlutterMacOS
#endif

// Tests of the player's cache this fork adds: the arithmetic of the pieces, and the store over
// real files in a temporary folder. The loading path through AVFoundation and the network is
// checked by running a player, not here.

struct PlayerCachePiecesTests {
  private func pieces(_ runs: [(Int64, Int64)]) -> PlayerCachePieces {
    var pieces = PlayerCachePieces()
    for (start, length) in runs {
      let ok1 = pieces.insert(at: start)
      #expect(ok1)
      let ok2 = pieces.setLength(of: start, to: length)
      #expect(ok2)
    }
    return pieces
  }

  @Test func insertRefusesAByteAlreadyHeld() {
    var map = pieces([(0, 10), (20, 5)])
    let ok3 = map.insert(at: 0)
    #expect(!ok3)
    let ok4 = map.insert(at: 5)
    #expect(!ok4)
    let ok5 = map.insert(at: 20)
    #expect(!ok5)
    let ok6 = map.insert(at: -1)
    #expect(!ok6)
    let ok7 = map.insert(at: 10)
    #expect(ok7)
    let ok8 = map.insert(at: 25)
    #expect(ok8)
    #expect(map.all.map(\.start) == [0, 10, 20, 25])
  }

  @Test func aPieceCannotGrowIntoTheNext() {
    var map = pieces([(0, 0), (10, 5)])
    let ok9 = map.setLength(of: 0, to: 11)
    #expect(!ok9)
    let ok10 = map.setLength(of: 0, to: 10)
    #expect(ok10)
    let ok11 = map.setLength(of: 3, to: 1)
    #expect(!ok11)
  }

  @Test func aReadGoesOnAcrossTouchingPieces() {
    let map = pieces([(0, 2), (2, 98), (150, 50)])
    #expect(map.contiguousEnd(from: 0) == 100)
    #expect(map.contiguousEnd(from: 50) == 100)
    #expect(map.contiguousEnd(from: 100) == 100)
    #expect(map.contiguousEnd(from: 160) == 200)
  }

  @Test func aDownloadStopsAtTheNextPieceEvenAnEmptyOne() {
    var map = pieces([(0, 10)])
    #expect(map.nextStart(after: 0) == nil)
    let ok12 = map.insert(at: 500)
    #expect(ok12)
    #expect(map.nextStart(after: 10) == 500)
    #expect(map.nextStart(after: 500) == nil)
    // An empty piece holds nothing.
    #expect(map.contiguousEnd(from: 500) == 500)
  }

  @Test func countsAndGaps() {
    let map = pieces([(0, 100), (200, 100), (400, 50)])
    #expect(map.totalBytes == 250)
    #expect(map.cachedBytes(below: 250) == 150)
    #expect(map.cachedBytes(below: 1000) == 250)
    #expect(map.covers(0..<100))
    #expect(!map.covers(0..<101))
    #expect(map.covers(220..<300))
    #expect(map.covers(5..<5))
    #expect(map.gaps(in: 0..<500) == [100..<200, 300..<400, 450..<500])
    #expect(map.gaps(in: 50..<250) == [100..<200])
    #expect(map.gaps(in: 0..<100).isEmpty)
  }

  @Test func removeDropsOnePiece() {
    var map = pieces([(0, 10), (10, 10)])
    map.remove(at: 0)
    #expect(map.all == [PlayerCachePieces.Piece(start: 10, length: 10)])
    #expect(map.contiguousEnd(from: 0) == 0)
  }
}

struct PlayerCacheStoreTests {
  private let folder: URL
  private let cache = PlayerCache()
  private let content = Data((0..<3000).map { UInt8($0 % 251) })

  init() throws {
    folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("player_cache_tests_\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  }

  /// Leaves in the folder what an earlier run would have: the index of [key] and its pieces.
  private func lay(_ key: String, length: Int, runs: [(Int, Int)], used: Date? = nil) throws {
    let stem = PlayerCache.stem(of: key)
    let index = folder.appendingPathComponent(stem + ".index")
    let json: [String: Any] = ["key": key, "length": length, "type": "video/mp4"]
    try JSONSerialization.data(withJSONObject: json).write(to: index)
    for (start, count) in runs {
      try content.subdata(in: start..<(start + count))
        .write(to: folder.appendingPathComponent("\(stem).\(start).data"))
    }
    if let used {
      try FileManager.default.setAttributes([.modificationDate: used], ofItemAtPath: index.path)
    }
  }

  private func onQueue<T>(_ body: () -> T) -> T { cache.queue.sync(execute: body) }

  private func open(maxBytes: Int64 = 1 << 30) -> Bool {
    onQueue { cache.open(directory: folder, maxBytes: maxBytes) }
  }

  private func files() -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
  }

  @Test func whatAnEarlierRunKeptIsFoundAndWrittenOutWhole() throws {
    try lay("a", length: 3000, runs: [(0, 2), (2, 1000), (1002, 1998)])
    #expect(open())
    let state = onQueue { cache.state("a") }
    #expect(state.length == 3000)
    #expect(state.cached == 3000)

    let target = folder.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: target) }
    #expect(onQueue { cache.save(key: "a", to: target) })
    #expect(try Data(contentsOf: target) == content)
  }

  @Test func contentWithAGapIsNotWrittenOutAndLeavesNoFile() throws {
    try lay("a", length: 3000, runs: [(0, 1000), (1500, 1500)])
    #expect(open())
    #expect(onQueue { cache.state("a") }.cached == 2500)
    let target = folder.appendingPathComponent("out")
    #expect(!onQueue { cache.save(key: "a", to: target) })
    #expect(!FileManager.default.fileExists(atPath: target.path))
  }

  @Test func aPieceRemovedFromOutsideIsNoLongerCounted() throws {
    try lay("a", length: 3000, runs: [(0, 1000), (1000, 2000)])
    #expect(open())
    let stem = PlayerCache.stem(of: "a")
    try FileManager.default.removeItem(at: folder.appendingPathComponent("\(stem).1000.data"))
    #expect(onQueue { cache.state("a") }.cached == 1000)
    let target = folder.appendingPathComponent("out")
    #expect(!onQueue { cache.save(key: "a", to: target) })
    #expect(!FileManager.default.fileExists(atPath: target.path))
  }

  @Test func theWholeFolderRemovedFromOutsideLeavesNothingCounted() throws {
    try lay("a", length: 3000, runs: [(0, 3000)])
    #expect(open())
    try FileManager.default.removeItem(at: folder)
    #expect(onQueue { cache.state("a") }.cached == 0)
  }

  @Test func aPieceWithoutAnIndexIsRemovedAtOpen() throws {
    try content.write(to: folder.appendingPathComponent("0123456789abcdef0123456789abcdef.0.data"))
    try lay("a", length: 3000, runs: [(0, 10)])
    #expect(open())
    #expect(files() == ["\(PlayerCache.stem(of: "a")).0.data", "\(PlayerCache.stem(of: "a")).index"])
  }

  @Test func forgetRemovesTheFilesOfItsKeysOnly() throws {
    try lay("a", length: 3000, runs: [(0, 10)])
    try lay("b", length: 3000, runs: [(0, 20), (100, 5)])
    #expect(open())
    onQueue { cache.forget(["b", "unknown"]) }
    #expect(onQueue { cache.state("b") }.length == nil)
    #expect(onQueue { cache.state("a") }.cached == 10)
    #expect(files().allSatisfy { $0.hasPrefix(PlayerCache.stem(of: "a")) })
    onQueue { cache.clear() }
    #expect(files().isEmpty)
  }

  @Test func theBoundRemovesWhatWasUsedLongestAgo() throws {
    try lay("old", length: 3000, runs: [(0, 1000)], used: Date(timeIntervalSinceNow: -3600))
    try lay("new", length: 3000, runs: [(0, 1000)], used: Date(timeIntervalSinceNow: -60))
    #expect(open(maxBytes: 1500))
    #expect(onQueue { cache.state("old") }.length == nil)
    #expect(onQueue { cache.state("new") }.cached == 1000)
  }

  @Test func aPlayerWithoutTheKeyHeaderGetsTheAssetAsUpstreamMakesIt() {
    let url = URL(string: "https://example.com/v.mp4")!
    let options = [PlayerCache.headersOption: ["Authorization": "x"]]
    let asset = cache.urlAsset(url: url, options: options)
    #expect(asset.url == url)
  }

  @Test func theKeyHeaderIsNeverPassedOnEvenWithTheCacheClosed() {
    let url = URL(string: "https://example.com/v.mp4")!
    let asset = cache.urlAsset(
      url: url, options: [PlayerCache.headersOption: ["X-Player-Cache-Key": "a"]])
    // Closed: read as upstream does, from the real URL.
    #expect(asset.url == url)
  }

  @Test func withTheCacheOpenTheKeyHeaderMakesAPrivateURL() {
    #expect(open())
    let url = URL(string: "https://example.com/v.mp4?token=secret")!
    let asset = cache.urlAsset(
      url: url, options: [PlayerCache.headersOption: ["x-player-cache-key": "a"]])
    #expect(asset.url.scheme == PlayerCache.scheme)
    #expect(!asset.url.absoluteString.contains("secret"))
    #expect(asset.resourceLoader.delegate != nil)
  }
}

extension PlayerCache {
  /// The download whose task has [id].
  fileprivate func fetch(of id: Int) -> PlayerCacheFetch? {
    fetches.values.first { $0.dataTask?.taskIdentifier == id }
  }
}

/// A download as the cache drives it, run by the test instead of the network.
private final class FakeDataTask: PlayerCacheDataTask {
  let taskIdentifier: Int
  let request: URLRequest
  var resumed = 0
  var suspended = false
  var cancelled = false

  init(_ id: Int, _ request: URLRequest) {
    taskIdentifier = id
    self.request = request
  }

  func resume() {
    resumed += 1
    suspended = false
  }

  func suspend() { suspended = true }
  func cancel() { cancelled = true }
}

/// A read as AVFoundation asks one, recording what it was given.
private final class RecordingSink: PlayerCacheSink {
  let wantsInfo = false
  let hasRange = true
  let start: Int64
  let end: Int64?
  let wantsBytes = true
  var received = 0
  var data = Data()
  var finished = false
  var error: Error?

  init(start: Int64, end: Int64? = nil) {
    self.start = start
    self.end = end
  }

  func info(length: Int64, type: String?) {}
  func bytes(_ data: Data) {
    received += data.count
    self.data.append(data)
  }
  func finish(_ error: Error?) {
    finished = true
    self.error = error
  }
}

/// The run-on of a download after AVFoundation cancelled its read: bounded in bytes and in time,
/// taken up by the next read from where it is, stopped with its player.
struct PlayerCacheRunOnTests {
  private let folder: URL
  private let cache = PlayerCache()
  private let url = URL(string: "https://example.com/v.mp4")!
  private let length: Int64 = 3000
  private final class Made { var tasks: [FakeDataTask] = [] }
  private let made = Made()

  init() throws {
    folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("player_cache_runon_\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let made = self.made
    cache.makeDataTask = { request, _ in
      let task = FakeDataTask(made.tasks.count + 1, request)
      made.tasks.append(task)
      return task
    }
    cache.runOnBytes = 100
    cache.runOnTime = .milliseconds(150)
    let folder = self.folder
    let cache = self.cache
    let opened = cache.queue.sync { cache.open(directory: folder, maxBytes: 1 << 30) }
    #expect(opened)
  }

  private func onQueue<T>(_ body: () -> T) -> T { cache.queue.sync(execute: body) }

  /// Runs what the queue has scheduled since.
  private func settle() { cache.queue.sync {} }

  private func read(from start: Int64, to end: Int64? = nil, group: Int = 1) -> (
    PlayerCacheTask, RecordingSink
  ) {
    let sink = RecordingSink(start: start, end: end)
    let task = PlayerCacheTask(key: "a", url: url, headers: [:], sink: sink, group: group)
    onQueue { cache.start(task) }
    settle()
    return (task, sink)
  }

  private func fetch(of id: Int) -> PlayerCacheFetch? { onQueue { cache.fetch(of: id) } }

  /// The server answers the download [id] from [first] on.
  private func respond(_ id: Int, from first: Int64) {
    let response = HTTPURLResponse(
      url: url, statusCode: 206, httpVersion: nil,
      headerFields: [
        "Content-Range": "bytes \(first)-\(length - 1)/\(length)", "Content-Type": "video/mp4",
      ])!
    guard let fetch = fetch(of: id) else { return }
    let allowed = onQueue { cache.received(response, for: fetch) }
    #expect(allowed)
  }

  private func bytes(_ id: Int, _ count: Int) {
    guard let fetch = fetch(of: id) else { return }
    onQueue { cache.received(Data(repeating: 7, count: count), for: fetch) }
    settle()
  }

  private func cached() -> Int64 { onQueue { cache.state("a").cached } }

  /// A read from 0 that got 1000 bytes, then was cancelled by AVFoundation.
  private func cancelledAfter1000() -> PlayerCacheTask {
    let (task, _) = read(from: 0)
    respond(1, from: 0)
    bytes(1, 1000)
    onQueue { cache.cancel(task) }
    settle()
    return task
  }

  @Test func aCancelledReadLeavesItsDownloadRunningOnToItsBoundThenHeld() {
    _ = cancelledAfter1000()
    let task = made.tasks[0]
    #expect(!task.cancelled)
    #expect(fetch(of: 1)?.owner == nil)

    bytes(1, 50)
    #expect(!task.suspended)
    bytes(1, 60)
    // 100 bytes past the cancel: held, its connection kept.
    #expect(task.suspended)
    #expect(!task.cancelled)
    #expect(cached() == 1110)
  }

  @Test func theNextReadGoesOnWithItInsteadOfANewRequest() {
    _ = cancelledAfter1000()
    bytes(1, 120)
    #expect(made.tasks[0].suspended)

    // AVPlayer asks again from where it was given bytes.
    let (next, sink) = read(from: 1000)
    settle()
    #expect(made.tasks.count == 1)
    #expect(!made.tasks[0].suspended)
    #expect(made.tasks[0].resumed == 2)
    #expect(fetch(of: 1)?.owner === next)
    // The bytes that came meanwhile from the cache, the rest from the same download.
    #expect(sink.received == 120)
    bytes(1, 500)
    #expect(sink.received == 620)
  }

  @Test func notTakenUpInTimeItStops() async throws {
    _ = cancelledAfter1000()
    try await Task.sleep(nanoseconds: 400_000_000)
    settle()
    #expect(made.tasks[0].cancelled)
    #expect(fetch(of: 1) == nil)
    // What it brought stays.
    #expect(cached() == 1000)
  }

  @Test func aReadFarAwayOpensItsOwnRequestAndLeavesTheOtherBounded() {
    _ = cancelledAfter1000()
    let (_, _) = read(from: 2500)
    #expect(made.tasks.count == 2)
    #expect(made.tasks[1].request.value(forHTTPHeaderField: "Range") == "bytes=2500-2999")
    // Held at once: the link is for the read the player waits for now.
    #expect(made.tasks[0].suspended)
    #expect(!made.tasks[0].cancelled)
    // A few bytes on the way when it was held are still kept.
    bytes(1, 20)
    #expect(cached() == 1020)
  }

  @Test func theEndOfItsPlayerStopsIt() {
    _ = cancelledAfter1000()
    onQueue { cache.stopRunningOn(group: 2) }
    #expect(!made.tasks[0].cancelled)
    onQueue { cache.stopRunningOn(group: 1) }
    #expect(made.tasks[0].cancelled)
    #expect(fetch(of: 1) == nil)
  }

  @Test func aKeyKeepsOnlyAFewRunningOn() {
    for start in [Int64(0), 1000, 2000] {
      let (task, _) = read(from: start)
      let id = made.tasks.count
      respond(id, from: start)
      bytes(id, 10)
      onQueue { cache.cancel(task) }
      settle()
    }
    #expect(made.tasks.map(\.cancelled) == [true, false, false])
  }

  @Test func aReadOfAPartAsksForWhatFollowsAndTheNextReadGoesOnWithIt() {
    let (_, first) = read(from: 0, to: 500)
    #expect(made.tasks[0].request.value(forHTTPHeaderField: "Range") == "bytes=0-")
    respond(1, from: 0)
    bytes(1, 800)
    // The read got what it asked, and no more; the rest is kept.
    #expect(first.received == 500)
    #expect(first.finished)
    #expect(!made.tasks[0].cancelled)
    #expect(cached() == 800)

    let (_, second) = read(from: 500, to: 1000)
    bytes(1, 300)
    #expect(second.received == 500)
    #expect(second.finished)
    #expect(made.tasks.count == 1)
  }

  @Test func aFillAsksForItsRangeOnlyAndDoesNotRunOn() {
    let sink = PlayerCacheFillSink(start: 0, end: 500) { _ in }
    let task = PlayerCacheTask(key: "a", url: url, headers: [:], sink: sink)
    onQueue { cache.start(task) }
    settle()
    #expect(made.tasks[0].request.value(forHTTPHeaderField: "Range") == "bytes=0-499")
  }

  @Test func aRefusedLinkIsToldAndWhatIsKeptStays() {
    _ = cancelledAfter1000()
    let (task, _) = read(from: 2000)
    var refused = 0
    onQueue { task.onRefused = { refused += 1 } }
    let response = HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: [:])!
    guard let fetch = fetch(of: 2) else {
      Issue.record("no download for the read")
      return
    }
    let allowed = onQueue { cache.received(response, for: fetch) }
    #expect(!allowed)
    #expect(refused == 1)
    #expect(cached() == 1000)
  }

  @Test func otherFailuresAreNotTakenForARefusedLink() {
    let (task, _) = read(from: 0)
    var refused = 0
    onQueue { task.onRefused = { refused += 1 } }
    let response = HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: [:])!
    guard let fetch = fetch(of: 1) else { return }
    _ = onQueue { cache.received(response, for: fetch) }
    #expect(refused == 0)
  }

  @Test func anExactReadAsksOnlyItsRangeInBoundedRunsAndDoesNotRunOn() {
    let sink = RecordingSink(start: 100, end: nil)
    let task = PlayerCacheTask(key: "a", url: url, headers: [:], sink: sink, group: 1)
    task.exact = true
    onQueue { cache.start(task) }
    settle()
    // Not to the end, as a player's read: the run of an exact read at most.
    #expect(
      made.tasks[0].request.value(forHTTPHeaderField: "Range")
        == "bytes=100-\(100 + PlayerCache.exactRun - 1)")
    respond(1, from: 100)
    bytes(1, 50)
    onQueue { cache.cancel(task) }
    settle()
    #expect(made.tasks[0].cancelled)
    #expect(fetch(of: 1) == nil)
    #expect(cached() == 50)
  }

  @Test func aForgottenKeyStopsItAtItsNextBytes() {
    _ = cancelledAfter1000()
    onQueue { cache.forget(["a"]) }
    bytes(1, 10)
    #expect(made.tasks[0].cancelled)
    #expect(fetch(of: 1) == nil)
  }
}

/// What the app reads of the cache beside a player: bytes of a key, fetched into the cache when a
/// link is given, the length of the content taken from the answer.
struct PlayerCacheReadTests {
  private let folder: URL
  private let cache = PlayerCache()
  private let url = URL(string: "https://example.com/v.mp4")!
  private let length: Int64 = 3000
  private final class Made { var tasks: [FakeDataTask] = [] }
  private let made = Made()

  init() throws {
    folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("player_cache_read_\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let made = self.made
    cache.makeDataTask = { request, _ in
      let task = FakeDataTask(made.tasks.count + 1, request)
      made.tasks.append(task)
      return task
    }
    let folder = self.folder
    let cache = self.cache
    let opened = cache.queue.sync { cache.open(directory: folder, maxBytes: 1 << 30) }
    #expect(opened)
  }

  private func onQueue<T>(_ body: () -> T) -> T { cache.queue.sync(execute: body) }
  private func settle() { cache.queue.sync {} }

  private final class Reply {
    var answered = false
    var value: Any?
    var data: Data? { (value as? FlutterStandardTypedData)?.data }
  }

  private func read(_ position: Int64, _ count: Int64, link: URL?) -> Reply {
    let reply = Reply()
    onQueue {
      cache.read(key: "a", url: link, position: position, count: count) {
        reply.answered = true
        reply.value = $0
      }
    }
    settle()
    return reply
  }

  /// The server answers download [id] with [count] bytes from [first], of a content of [length].
  private func serve(_ id: Int, from first: Int64, count: Int, status: Int = 206) {
    let response = HTTPURLResponse(
      url: url, statusCode: status, httpVersion: nil,
      headerFields: [
        "Content-Range": "bytes \(first)-\(first + Int64(count) - 1)/\(length)",
        "Content-Type": "video/mp4",
      ])!
    guard let fetch = onQueue({ cache.fetch(of: id) }) else {
      Issue.record("no download \(id)")
      return
    }
    guard onQueue({ cache.received(response, for: fetch) }) else { return }
    onQueue { cache.received(Data((0..<count).map { UInt8((Int(first) + $0) % 251) }), for: fetch) }
    onQueue { cache.completed(fetch, error: nil) }
    settle()
  }

  @Test func aReadByALinkAsksItsRangeKeepsItAndLearnsTheLength() {
    let reply = read(0, 500, link: url)
    #expect(made.tasks.count == 1)
    #expect(made.tasks[0].request.value(forHTTPHeaderField: "Range") == "bytes=0-499")
    serve(1, from: 0, count: 500)

    let data = reply.data
    #expect(data?.count == 500)
    #expect(data?.first == 0)
    #expect(data?.last == UInt8(499 % 251))
    let state = onQueue { cache.state("a") }
    #expect(state.length == 3000)
    #expect(state.cached == 500)
  }

  @Test func aReadWithoutALinkAnswersOnlyWhatIsHere() {
    _ = read(0, 500, link: url)
    serve(1, from: 0, count: 500)

    let held = read(100, 50, link: nil)
    #expect(held.data?.count == 50)
    let missing = read(400, 200, link: nil)
    #expect(missing.answered)
    #expect(missing.value == nil)
    #expect(made.tasks.count == 1)
  }

  @Test func aReadOfWhatIsHereAsksNothing() {
    _ = read(0, 500, link: url)
    serve(1, from: 0, count: 500)
    let again = read(10, 100, link: url)
    #expect(made.tasks.count == 1)
    #expect(again.data?.count == 100)
  }

  @Test func aReadLongerThanTheBoundIsRefusedBeforeAnythingIsMade() {
    let reply = Reply()
    onQueue {
      cache.handle("read", ["key": "a", "position": 0, "length": NSNumber(value: Int64.max)]) {
        reply.value = $0
      }
    }
    #expect((reply.value as? FlutterError)?.message == "BadArguments")
  }

  @Test func theAppsFillsHaveASessionOfTheirOwn() async {
    // Not the stand-in of the other tests: the cache as it is made.
    let cache = PlayerCache()
    // Nothing listens there; a session lists a task once it was started.
    let nowhere = URLRequest(url: URL(string: "http://127.0.0.1:1/")!)
    let fill = cache.makeDataTask(nowhere, 0) as? URLSessionDataTask
    let play = cache.makeDataTask(nowhere, 1) as? URLSessionDataTask
    defer {
      fill?.cancel()
      play?.cancel()
    }
    #expect(fill != nil && play != nil)
    for task in [fill, play] {
      task?.resume()
      task?.suspend()
    }
    let fills = await cache.fillSession.allTasks
    let plays = await cache.session.allTasks
    #expect(fills.contains { $0 === fill } && !fills.contains { $0 === play })
    #expect(plays.contains { $0 === play } && !plays.contains { $0 === fill })
  }

  @Test func aRefusedReadAnswersAnError() {
    let reply = read(0, 500, link: url)
    let response = HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: [:])!
    guard let fetch = onQueue({ cache.fetch(of: 1) }) else {
      Issue.record("no download")
      return
    }
    _ = onQueue { cache.received(response, for: fetch) }
    settle()
    #expect((reply.value as? FlutterError)?.code == "player_cache")
  }
}

/// What a clear, a forget or another folder does to work already running, and what the cache
/// answers about it: nothing is written back, and nothing is claimed that is not kept.
struct PlayerCacheRunningWorkTests {
  private let root: URL
  private let folder: URL
  private let cache = PlayerCache()
  private let url = URL(string: "https://example.com/v.mp4")!
  private let length: Int64 = 3000
  private let content = Data((0..<3000).map { UInt8($0 % 251) })
  private final class Made { var tasks: [FakeDataTask] = [] }
  private let made = Made()

  init() throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("player_cache_work_\(UUID().uuidString)", isDirectory: true)
    folder = root.appendingPathComponent("a", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let made = self.made
    cache.makeDataTask = { request, _ in
      let task = FakeDataTask(made.tasks.count + 1, request)
      made.tasks.append(task)
      return task
    }
    let opened = open(folder)
    #expect(opened)
  }

  private func onQueue<T>(_ body: () -> T) -> T { cache.queue.sync(execute: body) }
  private func settle() { cache.queue.sync {} }

  private func open(_ folder: URL) -> Bool {
    onQueue { cache.open(directory: folder, maxBytes: 1 << 30) }
  }

  private func fetch(of id: Int) -> PlayerCacheFetch? {
    onQueue { cache.fetch(of: id) }
  }

  /// The server answers download [id] from [first], of a content of [total] bytes.
  private func respond(
    _ id: Int, from first: Int64, total: Int64? = nil, status: Int = 206,
    type: String = "video/mp4", allowed: Bool = true
  ) {
    let total = total ?? length
    var fields = ["Content-Type": type]
    if status == 206 {
      fields["Content-Range"] = "bytes \(first)-\(total - 1)/\(total)"
    } else {
      fields["Content-Length"] = "\(total)"
    }
    let response = HTTPURLResponse(
      url: url, statusCode: status, httpVersion: nil, headerFields: fields)!
    guard let fetch = fetch(of: id) else {
      Issue.record("no download \(id)")
      return
    }
    let answer = onQueue { cache.received(response, for: fetch) }
    #expect(answer == allowed)
  }

  /// [count] bytes of the content from [first] arrive for download [id].
  private func bytes(_ id: Int, from first: Int, _ count: Int) {
    guard let fetch = fetch(of: id) else { return }
    let data = content.subdata(in: first..<min(content.count, first + count))
    onQueue { cache.received(data, for: fetch) }
    settle()
  }

  private func complete(_ id: Int, error: Error? = nil) {
    guard let fetch = fetch(of: id) else { return }
    onQueue { cache.completed(fetch, error: error) }
    settle()
  }

  private func files(in folder: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
  }

  private final class Answer { var value: Bool? }

  private func fill(_ key: String, from position: Int64, length: Int64?) -> Answer {
    let answer = Answer()
    onQueue {
      cache.fill(key: key, url: url, position: position, length: length) { answer.value = $0 }
    }
    settle()
    return answer
  }

  private func read(_ key: String, from start: Int64, group: Int = 1) -> (
    PlayerCacheTask, RecordingSink
  ) {
    let sink = RecordingSink(start: start)
    let task = PlayerCacheTask(key: key, url: url, headers: [:], sink: sink, group: group)
    onQueue { cache.start(task) }
    settle()
    return (task, sink)
  }

  /// Puts bytes [from] until [to] under [key] by a fill, as a player's read would keep them.
  private func keep(_ key: String, _ from: Int64, _ to: Int64) {
    let answer = fill(key, from: from, length: to - from)
    let id = made.tasks.count
    respond(id, from: from)
    bytes(id, from: Int(from), Int(to - from))
    complete(id)
    #expect(answer.value == true)
  }

  /// Answers in full every download made after the first [after] ones, as long as new ones come.
  private func answerTheRest(after: Int) {
    var answered = after
    while made.tasks.count > answered {
      answered += 1
      guard fetch(of: answered) != nil else { continue }
      let range = made.tasks[answered - 1].request.value(forHTTPHeaderField: "Range")!
      let start = Int64(range.dropFirst("bytes=".count).split(separator: "-")[0])!
      respond(answered, from: start)
      bytes(answered, from: Int(start), Int(length - start))
      complete(answered)
    }
  }

  @Test func aFillRunningWhenTheCacheIsClearedKeepsNothingAndAnswersFalse() {
    keep("a", 1000, 2000)
    // The fill reads the gap before the piece, and would go on after it.
    let answer = fill("a", from: 0, length: 3000)
    let first = made.tasks.count
    respond(first, from: 0)
    bytes(first, from: 0, 500)
    onQueue { cache.clear() }
    bytes(first, from: 500, 500)
    complete(first)
    // Whatever it asks next is answered in full.
    answerTheRest(after: first)
    #expect(onQueue { cache.state("a") }.cached == 0)
    #expect(files(in: folder).isEmpty)
    #expect(answer.value == false)
  }

  @Test func aReadRunningWhenItsKeyIsForgottenKeepsNothingMore() {
    keep("a", 1000, 2000)
    let (_, sink) = read("a", from: 0)
    let first = made.tasks.count
    respond(first, from: 0)
    bytes(first, from: 0, 500)
    onQueue { cache.forget(["a"]) }
    bytes(first, from: 500, 500)
    complete(first)
    // The read goes on past where the piece was, from the network.
    answerTheRest(after: first)
    #expect(sink.received == 3000)
    #expect(onQueue { cache.state("a") }.cached == 0)
    #expect(files(in: folder).isEmpty)
  }

  @Test func aReadOfTheFirstFolderWritesNothingIntoTheNextOne() {
    keep("a", 1000, 2000)
    let (_, sink) = read("a", from: 0)
    respond(made.tasks.count, from: 0)
    bytes(made.tasks.count, from: 0, 500)
    let next = root.appendingPathComponent("b", isDirectory: true)
    #expect(open(next))
    let first = made.tasks.count
    bytes(first, from: 500, 500)
    complete(first)
    // The read goes on past the piece of the first folder, from the network.
    answerTheRest(after: first)
    #expect(sink.received == 3000)
    #expect(files(in: next).isEmpty)
    #expect(onQueue { cache.state("a") }.cached == 0)
  }

  @Test func aPlayerMadeBeforeAClearKeepsNothingItReadsAfter() {
    let asset = cache.urlAsset(
      url: url, options: [PlayerCache.headersOption: [PlayerCache.keyHeader: "a"]])
    let loader = objc_getAssociatedObject(asset, PlayerCache.loaderKey) as? PlayerCacheLoader
    #expect(loader != nil && loader?.epoch == cache.epoch)
    onQueue { cache.clear() }
    #expect(loader?.epoch != cache.epoch)

    // Its next read, as its loader starts it now.
    let sink = RecordingSink(start: 0)
    let task = PlayerCacheTask(key: "a", url: url, headers: [:], sink: sink, group: 1)
    task.kept = false
    onQueue { cache.start(task) }
    respond(1, from: 0)
    bytes(1, from: 0, 3000)
    #expect(sink.received == 3000)
    #expect(onQueue { cache.state("a") }.cached == 0)
    #expect(files(in: folder).isEmpty)
  }

  @Test func aFillWhoseBytesWereNotKeptAnswersFalse() {
    let answer = fill("a", from: 0, length: 1000)
    respond(1, from: 0)
    bytes(1, from: 0, 400)
    onQueue { cache.forget(["a"]) }
    bytes(1, from: 400, 600)
    complete(1)
    #expect(answer.value == false)
  }

  @Test func aPieceWhoseWriteFailedLeavesNoFile() throws {
    let (_, sink) = read("a", from: 0)
    respond(1, from: 0)
    bytes(1, from: 0, 500)
    #expect(files(in: folder).contains { $0.hasSuffix(".0.data") })
    // The disk refuses the next write.
    guard let fetch = fetch(of: 1) else { return }
    onQueue { _ = Darwin.close(fetch.fd) }
    bytes(1, from: 500, 500)
    // The player still gets its bytes; the piece and its file are gone.
    #expect(sink.received == 1000)
    #expect(!files(in: folder).contains { $0.hasSuffix(".data") })
    #expect(onQueue { cache.state("a") }.cached == 0)
  }

  @Test func aFailedOpenLeavesTheCacheClosed() throws {
    // A folder under a file cannot be made.
    let blocker = root.appendingPathComponent("file")
    try Data([1]).write(to: blocker)
    #expect(!open(blocker.appendingPathComponent("cache", isDirectory: true)))
    #expect(!cache.isOpen)
    let asset = cache.urlAsset(
      url: url, options: [PlayerCache.headersOption: [PlayerCache.keyHeader: "a"]])
    #expect(asset.url == url)
  }

  @Test func aNetworkFailureReachesThePlayerWithoutTheLink() {
    let (_, sink) = read("a", from: 0)
    let failure = URLError(
      .timedOut,
      userInfo: [
        NSURLErrorFailingURLStringErrorKey: "https://example.com/v.mp4?token=secret",
        NSURLErrorFailingURLErrorKey: URL(string: "https://example.com/v.mp4?token=secret")!,
      ])
    complete(1, error: failure)
    #expect(sink.finished)
    let error = sink.error as NSError?
    #expect(error?.domain == NSURLErrorDomain)
    #expect(error?.code == URLError.timedOut.rawValue)
    // Nothing beyond the domain and the code: the user info of a URL error names the link.
    #expect(error?.userInfo.isEmpty == true)
  }

  @Test func aServerThatIgnoresTheRangeIsReadFromThePosition() throws {
    let (_, sink) = read("a", from: 1000)
    #expect(made.tasks[0].request.value(forHTTPHeaderField: "Range") == "bytes=1000-")
    respond(1, from: 0, status: 200)
    bytes(1, from: 0, 3000)
    #expect(sink.data == content.subdata(in: 1000..<3000))
    let state = onQueue { cache.state("a") }
    #expect(state.length == 3000)
    #expect(state.cached == 2000)
  }

  @Test func contentWhoseLengthChangedKeepsOnlyTheNewBytes() {
    keep("a", 0, 1000)
    let (_, _) = read("a", from: 2000)
    // Another content now answers under the same key.
    respond(made.tasks.count, from: 2000, total: 4000)
    let state = onQueue { cache.state("a") }
    #expect(state.length == 4000)
    #expect(state.cached == 0)
    #expect(files(in: folder).filter { $0.hasSuffix(".data") }.count == 1)
  }

  @Test func aReadJustAheadOfARunningDownloadWaitsForIt() {
    let (_, _) = read("a", from: 0)
    respond(1, from: 0, total: 10_000_000)
    bytes(1, from: 0, 1000)
    // Within the window: no request of its own.
    let (near, nearSink) = read("a", from: 100_000)
    #expect(made.tasks.count == 1)
    #expect(near.fetch == nil)
    #expect(!nearSink.finished)
    // Past it: a request of its own.
    let (_, _) = read("a", from: 1_000_000)
    #expect(made.tasks.count == 2)
  }
}

/// The picture's bound of time, and what it keeps after it answered. One at a time: the bound is
/// a setting of all pictures.
@Suite(.serialized) struct PlayerCachePictureTests {
  private let folder: URL
  private let cache = PlayerCache()
  private final class Made { var tasks: [FakeDataTask] = [] }
  private let made = Made()

  init() throws {
    folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("player_cache_picture_\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let made = self.made
    cache.makeDataTask = { request, _ in
      let task = FakeDataTask(made.tasks.count + 1, request)
      made.tasks.append(task)
      return task
    }
    let folder = self.folder
    let cache = self.cache
    let opened = cache.queue.sync { cache.open(directory: folder, maxBytes: 1 << 30) }
    #expect(opened)
  }

  private final class Reply {
    var value: Any?
    var answered = false
  }

  @Test func aPictureNotTakenInItsBoundOfTimeAnswersAFailure() async throws {
    // The server never answers.
    let saved = PlayerCachePicture.timeout
    PlayerCachePicture.timeout = 0.3
    defer { PlayerCachePicture.timeout = saved }
    let reply = Reply()
    let cache = self.cache
    let path = folder.appendingPathComponent("frame.jpg").path
    cache.queue.sync {
      cache.picture(
        key: "a", url: URL(string: "https://example.com/v.mp4")!, path: path, maxSide: 0,
        timeMs: 0
      ) {
        reply.value = $0
        reply.answered = true
      }
    }
    for _ in 0..<50 where !cache.queue.sync(execute: { reply.answered }) {
      try await Task.sleep(nanoseconds: 100_000_000)
    }
    #expect(cache.queue.sync { reply.answered })
    #expect((cache.queue.sync { reply.value } as? FlutterError)?.code == "player_cache")
  }

  private final class Weak { weak var asset: AVURLAsset? }

  @Test func thePictureLetsItsAssetGoOnceAnswered() async throws {
    // Bytes that are no media: answered at once, with no picture.
    let file = folder.appendingPathComponent("not_media.mp4")
    try Data(repeating: 1, count: 4096).write(to: file)
    let held = Weak()
    let path = folder.appendingPathComponent("frame.jpg").path
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
      let asset = AVURLAsset(url: file)
      held.asset = asset
      PlayerCachePicture.take(asset: asset, maxSide: 0, timeMs: 0, path: path) { _ in
        done.resume()
      }
    }
    for _ in 0..<20 where held.asset != nil {
      try await Task.sleep(nanoseconds: 100_000_000)
    }
    #expect(held.asset == nil)
  }
}

/// An ask for the type and the length, as AVFoundation makes first.
private final class InfoSink: PlayerCacheSink {
  let wantsInfo = true
  let hasRange = false
  let start: Int64 = 0
  let end: Int64? = 0
  let wantsBytes = true
  var length: Int64?
  var type: String?
  var told = false
  var finished = false

  func info(length: Int64, type: String?) {
    self.length = length
    self.type = type
    told = true
  }
  func bytes(_ data: Data) {}
  func finish(_ error: Error?) { finished = true }
}

/// The type told to AVFoundation: the server's when it names one, else what the first bytes show.
struct PlayerCacheTypeTests {
  private let folder: URL
  private let cache = PlayerCache()
  private let url = URL(string: "https://example.com/v")!
  private final class Made { var tasks: [FakeDataTask] = [] }
  private let made = Made()
  /// The start of an MPEG-4 file: its file type box.
  private let head = Data(
    [0, 0, 0, 0x1c] + Array("ftypmp42".utf8) + [0, 0, 0, 1] + Array("mp41".utf8))

  init() throws {
    folder = FileManager.default.temporaryDirectory
      .appendingPathComponent("player_cache_type_\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let made = self.made
    cache.makeDataTask = { request, _ in
      let task = FakeDataTask(made.tasks.count + 1, request)
      made.tasks.append(task)
      return task
    }
    let folder = self.folder
    let cache = self.cache
    let opened = cache.queue.sync { cache.open(directory: folder, maxBytes: 1 << 30) }
    #expect(opened)
  }

  private func onQueue<T>(_ body: () -> T) -> T { cache.queue.sync(execute: body) }

  @Test func theFirstBytesTellTheKindsAServerMayNotName() {
    #expect(PlayerCache.type(ofHead: head) == UTType.mpeg4Movie.identifier)
    let movie = Data([0, 0, 0, 0x14] + Array("ftypqt  ".utf8) + [0, 0, 2, 0])
    #expect(PlayerCache.type(ofHead: movie) == UTType.quickTimeMovie.identifier)
    let sound = Data([0, 0, 0, 0x20] + Array("ftypM4A ".utf8) + [0, 0, 0, 0])
    #expect(PlayerCache.type(ofHead: sound) == UTType.mpeg4Audio.identifier)
    let tagged = Data(Array("ID3".utf8) + [4, 0, 0, 0])
    #expect(PlayerCache.type(ofHead: tagged) == UTType.mp3.identifier)
    #expect(PlayerCache.type(ofHead: Data(repeating: 7, count: 16)) == nil)
    #expect(PlayerCache.type(ofHead: Data([0, 0])) == nil)
  }

  /// Asks the type and the length; answers download 1 with [type], then the first bytes.
  private func ask(serverType type: String) -> (InfoSink, Bool) {
    let sink = InfoSink()
    let task = PlayerCacheTask(key: "a", url: url, headers: [:], sink: sink, group: 1)
    onQueue { cache.start(task) }
    #expect(made.tasks.first?.request.value(forHTTPHeaderField: "Range") == "bytes=0-15")
    let response = HTTPURLResponse(
      url: url, statusCode: 206, httpVersion: nil,
      headerFields: ["Content-Range": "bytes 0-15/5000", "Content-Type": type])!
    guard let fetch = onQueue({ cache.fetch(of: 1) }) else {
      Issue.record("no download")
      return (sink, false)
    }
    let toldAtResponse = onQueue { () -> Bool in
      _ = cache.received(response, for: fetch)
      return sink.told
    }
    onQueue { cache.received(head, for: fetch) }
    return (sink, toldAtResponse)
  }

  @Test func aTypeTheServerNamesIsToldAtOnce() {
    let (sink, toldAtResponse) = ask(serverType: "video/mp4")
    #expect(toldAtResponse)
    #expect(sink.type == UTType.mpeg4Movie.identifier)
    #expect(sink.length == 5000)
    #expect(sink.finished)
  }

  @Test func aGenericTypeIsToldAsWhatTheFirstBytesShow() {
    let (sink, toldAtResponse) = ask(serverType: "application/octet-stream")
    #expect(!toldAtResponse)
    #expect(sink.told)
    #expect(sink.type == UTType.mpeg4Movie.identifier)
    #expect(sink.length == 5000)
    #expect(sink.finished)
    // Kept: the next ask is told from the cache, without a request.
    let again = InfoSink()
    let task = PlayerCacheTask(key: "a", url: url, headers: [:], sink: again, group: 1)
    onQueue { cache.start(task) }
    #expect(again.type == UTType.mpeg4Movie.identifier)
    #expect(made.tasks.count == 1)
  }

  @Test func bytesThatShowNoKnownKindAreToldWithNoType() {
    let sink = InfoSink()
    let task = PlayerCacheTask(key: "b", url: url, headers: [:], sink: sink, group: 1)
    onQueue { cache.start(task) }
    let response = HTTPURLResponse(
      url: url, statusCode: 206, httpVersion: nil,
      headerFields: [
        "Content-Range": "bytes 0-15/5000", "Content-Type": "application/octet-stream",
      ])!
    guard let fetch = onQueue({ cache.fetch(of: 1) }) else { return }
    _ = onQueue { cache.received(response, for: fetch) }
    onQueue { cache.received(Data(repeating: 7, count: 16), for: fetch) }
    #expect(sink.told)
    #expect(sink.type == nil)
  }
}
