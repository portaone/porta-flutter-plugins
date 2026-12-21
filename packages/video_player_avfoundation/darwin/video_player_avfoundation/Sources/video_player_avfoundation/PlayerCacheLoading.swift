// Copyright 2013 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import AVFoundation
import Foundation
import UniformTypeIdentifiers

// How the player's cache of this fork (PlayerCache) serves a read: the resource loader that
// AVFoundation hands the loads of a cached asset to, the task that serves one load, and the
// downloads that fetch the missing bytes. Everything runs on PlayerCache.queue.

/// The resource loader of one cached asset. AVFoundation asks it for the content's type and length
/// first, then for many ranges, some overlapping, some cancelled when the player seeks or has
/// enough; each becomes a [PlayerCacheTask].
final class PlayerCacheLoader: NSObject, AVAssetResourceLoaderDelegate {
  private let cache: PlayerCache
  private let key: String
  private let url: URL
  private let headers: [String: String]
  private var tasks: [ObjectIdentifier: PlayerCacheTask] = [:]
  /// Tells the downloads of this loader from those of others, so they go with it.
  let group = PlayerCacheLoader.nextGroup()
  /// The cache's epoch when the asset was made: after a clear or another folder, what the player
  /// reads is not kept, rather than written back.
  let epoch: Int
  /// The asset this loader reads for, named in [PlayerCache.linkRefused].
  weak var asset: AVURLAsset?
  private var refusalPosted = false
  /// Whether its reads ask the server only for what AVFoundation asked, in bounded runs, and stop
  /// when cancelled: for an asset read for a picture, which wants a few boxes and a frame, not the
  /// bytes a player would want next.
  var exact = false
  /// Whether a read of this loader failed - the network, the server - rather than the content
  /// being what it is: what tells a picture not taken for now from content that has none.
  private(set) var readFailed = false

  private static let groupLock = NSLock()
  private static var lastGroup = 0

  private static func nextGroup() -> Int {
    groupLock.lock()
    defer { groupLock.unlock() }
    lastGroup += 1
    return lastGroup
  }

  init(cache: PlayerCache, key: String, url: URL, headers: [String: String]) {
    self.cache = cache
    self.key = key
    self.url = url
    self.headers = headers
    epoch = cache.epoch
  }

  deinit {
    // The asset is gone: what AVFoundation did not cancel ends now, and so does every download
    // left running on for its next read, which will not come.
    let left = Array(tasks.values)
    let cache = self.cache
    let group = self.group
    cache.queue.async {
      left.forEach { cache.cancel($0) }
      cache.stopRunningOn(group: group)
    }
  }

  func resourceLoader(
    _ resourceLoader: AVAssetResourceLoader,
    shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
  ) -> Bool {
    guard cache.directory != nil else { return false }
    if refusalPosted {
      // The link is refused: AVPlayer asks again and again, and the server would say the same.
      // The player is being told; until it opens a fresh link nothing more is asked.
      loadingRequest.finishLoading(with: PlayerCacheError.status(401))
      return true
    }
    let id = ObjectIdentifier(loadingRequest)
    let task = PlayerCacheTask(
      key: key, url: url, headers: headers, sink: PlayerCacheRequestSink(loadingRequest),
      group: group)
    task.onFinish = { [weak self] in self?.tasks.removeValue(forKey: id) }
    task.onRefused = { [weak self] in self?.postRefusal() }
    task.onFailed = { [weak self] in self?.readFailed = true }
    task.exact = exact
    task.kept = epoch == cache.epoch
    tasks[id] = task
    cache.start(task)
    return true
  }

  /// Tells the player, once, that its link is refused.
  private func postRefusal() {
    guard !refusalPosted, let asset else { return }
    refusalPosted = true
    DispatchQueue.main.async {
      NotificationCenter.default.post(name: PlayerCache.linkRefused, object: asset)
    }
  }

  func resourceLoader(
    _ resourceLoader: AVAssetResourceLoader,
    didCancel loadingRequest: AVAssetResourceLoadingRequest
  ) {
    if let task = tasks.removeValue(forKey: ObjectIdentifier(loadingRequest)) {
      cache.cancel(task)
    }
  }
}

/// Where a task puts what it learns and reads.
protocol PlayerCacheSink: AnyObject {
  /// Whether the type and the length of the content are asked.
  var wantsInfo: Bool { get }
  /// Whether bytes are asked at all; an ask for the type and the length alone has none.
  var hasRange: Bool { get }
  var start: Int64 { get }
  /// Nil: to the end of the content.
  var end: Int64? { get }
  /// Whether the bytes are to be handed over, or only to be in the cache.
  var wantsBytes: Bool { get }

  /// [type]: the type identifier to tell AVFoundation, nil when none is known.
  func info(length: Int64, type: String?)
  func bytes(_ data: Data)
  func finish(_ error: Error?)
}

/// A load AVFoundation asked for.
final class PlayerCacheRequestSink: PlayerCacheSink {
  private let request: AVAssetResourceLoadingRequest
  let wantsInfo: Bool
  let hasRange: Bool
  let start: Int64
  let end: Int64?
  let wantsBytes = true

  init(_ request: AVAssetResourceLoadingRequest) {
    self.request = request
    wantsInfo = request.contentInformationRequest != nil
    if let data = request.dataRequest {
      hasRange = true
      start = data.currentOffset
      end =
        data.requestsAllDataToEndOfResource
        ? nil : data.requestedOffset + Int64(data.requestedLength)
    } else {
      hasRange = false
      start = 0
      end = 0
    }
  }

  func info(length: Int64, type: String?) {
    guard let info = request.contentInformationRequest else { return }
    info.contentLength = length
    info.isByteRangeAccessSupported = true
    if let type { info.contentType = type }
  }

  func bytes(_ data: Data) {
    request.dataRequest?.respond(with: data)
  }

  func finish(_ error: Error?) {
    if let error {
      request.finishLoading(with: error)
    } else {
      request.finishLoading()
    }
  }
}

/// A fill asked by the app: the bytes go into the cache only.
final class PlayerCacheFillSink: PlayerCacheSink {
  let wantsInfo = false
  let hasRange = true
  let start: Int64
  let end: Int64?
  let wantsBytes = false
  private var done: ((Bool) -> Void)?

  init(start: Int64, end: Int64?, done: @escaping (Bool) -> Void) {
    self.start = start
    self.end = end
    self.done = done
  }

  func info(length: Int64, type: String?) {}
  func bytes(_ data: Data) {}

  func finish(_ error: Error?) {
    done?(error == nil)
    done = nil
  }
}

/// One load: served from the pieces held, and by downloads of what is missing, in order from
/// [offset] to the end of its range.
final class PlayerCacheTask {
  let key: String
  let url: URL
  let headers: [String: String]
  let sink: PlayerCacheSink
  /// What the cache knew of the key when the task started; while it is still the cache's entry of
  /// the key, what the task fetches is kept in it.
  var entry: PlayerCacheEntry?
  /// Whether what it reads is kept: false for a player made before a clear or another folder.
  var kept = true
  var offset: Int64
  var infoGiven = false
  var fetch: PlayerCacheFetch?
  var finished = false
  var pumpScheduled = false
  var onFinish: (() -> Void)?
  /// Called when the server refused the link for this task.
  var onRefused: (() -> Void)?
  /// Called when the task ends with an error.
  var onFailed: (() -> Void)?
  /// Asks the server only for its own range, in runs of at most [PlayerCache.exactRun], and leaves
  /// nothing running on when cancelled.
  var exact = false
  var fromCache: Int64 = 0
  var fromNetwork: Int64 = 0
  /// The loader the task came from; 0 for a fill.
  let group: Int

  init(
    key: String, url: URL, headers: [String: String], sink: PlayerCacheSink, group: Int = 0
  ) {
    self.key = key
    self.url = url
    self.headers = headers
    self.sink = sink
    self.group = group
    offset = sink.start
  }
}

/// One download of a range of the content into a new piece; its bytes go to the task that started
/// it as they come, and into the piece. Other tasks waiting at a byte it is about to reach read it
/// from the piece.
///
/// A player's read asks the server for more than the read wants: up to the next piece held, or the
/// end. When the read has what it asked, or AVFoundation cancels it - its buffer is full, it will
/// ask for the next bytes later - the download runs on without an owner for a while, bounded in
/// bytes and in time ([PlayerCache.runOnBytes], [PlayerCache.runOnTime]); the next read that starts
/// where it is takes it up, rather than opening a new request.
final class PlayerCacheFetch {
  /// Nil while it runs on after its task was cancelled.
  var owner: PlayerCacheTask?
  let key: String
  let group: Int
  let start: Int64
  /// Where the request ends. Nil: to the end of the content.
  var end: Int64?
  /// Where the range of the owner ends, when before [end]. Nil: at [end].
  var ownerEnd: Int64?
  /// The next byte to come.
  var position: Int64
  var skip: Int64 = 0
  var dataTask: PlayerCacheDataTask?
  /// While it runs on: where it is held, and since when it has had no owner.
  var holdAt: Int64?
  var ownerlessSince: DispatchTime?
  /// Held: no bytes are read off the connection until a read takes the download up.
  var held = false
  /// Counts the times it lost an owner, so a timer of an earlier time does not stop it.
  var generation = 0
  /// The entry of the task that started it: what the response tells is put there.
  let target: PlayerCacheEntry
  /// Where the bytes are written; nil when they are not (any more).
  var entry: PlayerCacheEntry?
  var pieceStart: Int64 = 0
  var fd: Int32 = -1
  /// The piece file it made, by path and by identity, so that it removes that file and no other.
  var path: String?
  var fileID: (device: dev_t, inode: ino_t)?
  var done = false
  /// Whether it stopped because the bytes ahead are already held.
  var reachedHeld = false

  var isCaching: Bool { fd >= 0 }

  init(owner: PlayerCacheTask, target: PlayerCacheEntry, start: Int64, end: Int64?) {
    self.owner = owner
    self.target = target
    key = owner.key
    group = owner.group
    self.start = start
    self.end = end
    position = start
  }
}

/// What the cache needs of a download: `URLSessionDataTask`, or a stand-in in a test.
protocol PlayerCacheDataTask: AnyObject {
  var taskIdentifier: Int { get }
  func resume()
  func suspend()
  func cancel()
}

extension URLSessionDataTask: PlayerCacheDataTask {}

enum PlayerCacheError: Error {
  case status(Int)
  case badResponse
  case noData
}

extension PlayerCache {
  /// A task waiting at a byte that a running download will reach within this many bytes waits for
  /// it, rather than asking the server for the same bytes again.
  static let waitWindow: Int64 = 256 * 1024
  /// How much one turn of a task reads from the pieces before it lets the others run.
  static let readTurn = 4 * 1024 * 1024
  static let readChunk = 512 * 1024
  /// Downloads running on after their task was cancelled, per key, at most: a seek that hops about
  /// leaves no more behind.
  static let runOnMax = 2
  /// The longest request of an exact read: about what an extractor reads of an index or a frame at
  /// a time, so a read cancelled early leaves little of a request behind.
  static let exactRun: Int64 = 512 * 1024

  func start(_ task: PlayerCacheTask) {
    dispatchPrecondition(condition: .onQueue(queue))
    tasks[task.key, default: []].append(task)
    guard task.kept else {
      // An entry of its own, never the cache's: it reads from the network and keeps nothing.
      task.entry = PlayerCacheEntry(key: task.key, stem: Self.stem(of: task.key))
      return pump(task)
    }
    let entry = entry(for: task.key)
    task.entry = entry
    validate(entry)
    touch(entry)
    pump(task)
  }

  /// Ends [task] for AVFoundation, which no longer wants it: nothing is answered.
  func cancel(_ task: PlayerCacheTask) {
    end(task, error: nil, answer: false)
  }

  func finish(_ task: PlayerCacheTask, _ error: Error?) {
    end(task, error: error, answer: true)
  }

  private func end(_ task: PlayerCacheTask, error: Error?, answer: Bool) {
    dispatchPrecondition(condition: .onQueue(queue))
    guard !task.finished else { return }
    task.finished = true
    if let fetch = task.fetch {
      task.fetch = nil
      if !answer && error == nil && fetch.isCaching && !fetch.done && !task.exact {
        runOn(fetch)
      } else {
        stop(fetch, cancel: true)
      }
    }
    tasks[task.key]?.removeAll { $0 === task }
    if tasks[task.key]?.isEmpty == true { tasks[task.key] = nil }
    // Counts only: the key and the URL are the app's to keep out of logs.
    let how = error != nil ? "failed" : answer ? "done" : "cancelled"
    Self.log.debug(
      "A read \(how, privacy: .public): \(task.fromCache, privacy: .public) bytes from the cache, \(task.fromNetwork, privacy: .public) from the network"
    )
    if answer { task.sink.finish(error.map(Self.withoutLink)) }
    if answer && error != nil { task.onFailed?() }
    task.onFailed = nil
    if case PlayerCacheError.status(let code)? = error, code == 401 || code == 403 {
      task.onRefused?()
    }
    task.onRefused = nil
    task.onFinish?()
    task.onFinish = nil
    wake(task.key)
    evictIfNeeded()
  }

  /// [error] without what it says beyond its domain and code: the user info of a URL error holds
  /// the URL, whose query is the access, and the error goes on to AVFoundation, which keeps it as
  /// the player item's error for anyone to log.
  static func withoutLink(_ error: Error) -> Error {
    if error is PlayerCacheError { return error }
    let ns = error as NSError
    return NSError(domain: ns.domain, code: ns.code)
  }

  private func schedule(_ task: PlayerCacheTask) {
    guard !task.pumpScheduled, !task.finished else { return }
    task.pumpScheduled = true
    queue.async {
      task.pumpScheduled = false
      self.pump(task)
    }
  }

  /// Lets the tasks of [key] that wait on a download look again.
  private func wake(_ key: String) {
    for task in tasks[key] ?? [] where task.fetch == nil { schedule(task) }
  }

  private func giveInfo(_ task: PlayerCacheTask, _ entry: PlayerCacheEntry) {
    guard task.sink.wantsInfo, !task.infoGiven, let length = entry.length,
      let type = typeToTell(entry)
    else { return }
    task.sink.info(length: length, type: type.isEmpty ? nil : type)
    task.infoGiven = true
  }

  /// How many of the first bytes of the content tell its type.
  static let headLength: Int64 = 16

  /// The type identifier to tell AVFoundation of [entry]: the server's, when it names a kind of
  /// sound or picture in motion; else what the first bytes of the content show, "" when they show
  /// none. Nil while those bytes are not known yet.
  ///
  /// AVFoundation wants a type identifier, and refuses content told to be of a generic type. A
  /// server that does not know what it sends says application/octet-stream, which maps to a
  /// generic identifier, never to nil; and AVFoundation refuses content read through a resource
  /// loader with no type told at all. Reading its own URL, AVFoundation would have looked at the
  /// bytes; here the cache does it for it.
  func typeToTell(_ entry: PlayerCacheEntry) -> String? {
    if let mimeType = entry.mimeType, let type = UTType(mimeType: mimeType),
      type.conforms(to: .audiovisualContent)
    {
      return type.identifier
    }
    if entry.typeOfHead == nil, let length = entry.length {
      let count = min(Self.headLength, length)
      if count == 0 {
        entry.typeOfHead = ""
      } else if entry.pieces.covers(0..<count),
        let piece = entry.pieces.piece(containing: 0),
        let head = read(entry, piece: piece.start, at: 0, count: Int(min(count, piece.end)))
      {
        entry.typeOfHead = Self.type(ofHead: head) ?? ""
      }
    }
    return entry.typeOfHead
  }

  /// The type identifier of the content whose first bytes are [head]: the kinds AVFoundation plays
  /// that a server may not name. Nil when they show none of them.
  static func type(ofHead head: Data) -> String? {
    let bytes = [UInt8](head.prefix(Int(headLength)))
    func text(_ range: Range<Int>) -> String? {
      range.upperBound <= bytes.count ? String(bytes: bytes[range], encoding: .ascii) : nil
    }
    switch text(4..<8) {
    case "ftyp":
      switch text(8..<12) {
      case "qt  ": return UTType.quickTimeMovie.identifier
      case "M4A ", "M4B ": return UTType.mpeg4Audio.identifier
      default: return UTType.mpeg4Movie.identifier
      }
    case "moov", "mdat", "wide", "free", "skip":
      // A QuickTime file older than the file type box.
      return UTType.quickTimeMovie.identifier
    default:
      break
    }
    if text(0..<3) == "ID3" || (bytes.count >= 2 && bytes[0] == 0xFF && bytes[1] & 0xE0 == 0xE0) {
      return UTType.mp3.identifier
    }
    return nil
  }

  /// Moves [task] on as far as it can now: answers the type and the length, serves the bytes held,
  /// waits for a download about to bring the next byte, or starts one.
  func pump(_ task: PlayerCacheTask) {
    dispatchPrecondition(condition: .onQueue(queue))
    guard !task.finished, task.fetch == nil else { return }
    let entry = task.entry ?? entry(for: task.key)
    giveInfo(task, entry)
    let needsInfo = task.sink.wantsInfo && !task.infoGiven
    if !needsInfo && !task.sink.hasRange { return finish(task, nil) }

    var end = task.sink.end
    if let length = entry.length { end = min(end ?? length, length) }
    if !needsInfo, let end, task.offset >= end { return finish(task, nil) }

    if !needsInfo {
      let limit = end ?? Int64.max
      let held = min(entry.pieces.contiguousEnd(from: task.offset), limit)
      if held > task.offset {
        serve(task, entry, upTo: held)
        schedule(task)
        return
      }
      if takeUp(task, entry, end: end) { return }
      let coming = fetches.values.contains { fetch in
        fetch.entry === entry && fetch.isCaching && !fetch.held && fetch.position <= task.offset
          && task.offset < min(fetch.end ?? Int64.max, fetch.holdAt ?? Int64.max)
          && task.offset - fetch.position <= Self.waitWindow
      }
      if coming { return }
    }

    var fetchEnd = task.sink.hasRange ? end : 2
    let next = entry.pieces.nextStart(after: task.offset)
    if let next { fetchEnd = min(fetchEnd ?? next, next) }
    // A player's read of a part asks for what follows too, which its next read will want: AVPlayer
    // reads in small ranges after a seek, and one request then serves many of them.
    var requestEnd = task.group != 0 && task.sink.hasRange ? (next ?? entry.length) : fetchEnd
    if task.exact {
      let run = task.offset + Self.exactRun
      requestEnd = min(fetchEnd ?? entry.length ?? run, run)
      fetchEnd = requestEnd
    }
    let from = task.sink.hasRange ? task.offset : 0
    // The first bytes may have to tell the type: an ask for the type and two bytes gets enough.
    if needsInfo, from == 0, let shortEnd = requestEnd, shortEnd < Self.headLength {
      requestEnd = Self.headLength
    }
    startFetch(task, entry, from: from, to: requestEnd, ownerEnd: fetchEnd)
  }

  private func serve(_ task: PlayerCacheTask, _ entry: PlayerCacheEntry, upTo held: Int64) {
    guard task.sink.wantsBytes else {
      task.fromCache += held - task.offset
      task.offset = held
      return
    }
    var budget = Self.readTurn
    while budget > 0 && task.offset < held {
      guard let piece = entry.pieces.piece(containing: task.offset) else { return }
      let count = Int(min(Int64(min(Self.readChunk, budget)), min(held, piece.end) - task.offset))
      guard
        let data = read(entry, piece: piece.start, at: task.offset - piece.start, count: count),
        !data.isEmpty
      else { return }
      task.sink.bytes(data)
      task.offset += Int64(data.count)
      task.fromCache += Int64(data.count)
      budget -= data.count
    }
  }

  private func startFetch(
    _ task: PlayerCacheTask, _ entry: PlayerCacheEntry, from start: Int64, to end: Int64?,
    ownerEnd: Int64?
  ) {
    let fetch = PlayerCacheFetch(owner: task, target: entry, start: start, end: end)
    if let ownerEnd, ownerEnd < (end ?? Int64.max) { fetch.ownerEnd = ownerEnd }
    // Content dropped while the task ran is fetched for it alone.
    if isCurrent(entry), entry.pieces.insert(at: start), let url = pieceURL(entry, start) {
      try? ensureDirectory()
      let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
      if fd >= 0 {
        fetch.fd = fd
        fetch.entry = entry
        fetch.pieceStart = start
        fetch.path = url.path
        var info = stat()
        if fstat(fd, &info) == 0 { fetch.fileID = (info.st_dev, info.st_ino) }
        if let index = indexURL(entry), !FileManager.default.fileExists(atPath: index.path) {
          writeIndex(entry)
        }
      } else {
        entry.pieces.remove(at: start)
        Self.log.error("A cache piece was not made: errno \(errno, privacy: .public)")
      }
    }

    // A request elsewhere in the content - a seek - is what the player waits for now: a download
    // running on would only share the link with it. Held, it is still there to be taken up.
    for other in fetches.values where other.key == task.key && other.owner == nil {
      hold(other)
    }

    var request = URLRequest(url: task.url)
    for (name, value) in task.headers { request.setValue(value, forHTTPHeaderField: name) }
    request.setValue(
      "bytes=\(start)-\(end.map { String($0 - 1) } ?? "")", forHTTPHeaderField: "Range")
    let dataTask = makeDataTask(request, task.group)
    fetch.dataTask = dataTask
    fetches[ObjectIdentifier(dataTask)] = fetch
    task.fetch = fetch
    dataTask.resume()
  }

  /// Ends [fetch]: its piece keeps what came, an empty one goes.
  private func stop(_ fetch: PlayerCacheFetch, cancel: Bool) {
    guard !fetch.done else { return }
    fetch.done = true
    if let dataTask = fetch.dataTask {
      fetches.removeValue(forKey: ObjectIdentifier(dataTask))
      if cancel { dataTask.cancel() }
    }
    stopCaching(fetch)
    wake(fetch.key)
  }

  private func stopCaching(_ fetch: PlayerCacheFetch) {
    guard fetch.fd >= 0 else { return }
    close(fetch.fd)
    fetch.fd = -1
    if let entry = fetch.entry, entry.pieces.piece(startingAt: fetch.pieceStart)?.length == 0 {
      entry.pieces.remove(at: fetch.pieceStart)
      removeOwnFile(fetch)
    }
    fetch.entry = nil
  }

  /// Removes the piece file [fetch] made, when the path still names that file: another download
  /// may have made a file of the same name since this one was removed from outside.
  private func removeOwnFile(_ fetch: PlayerCacheFetch) {
    guard let path = fetch.path, let id = fetch.fileID else { return }
    var info = stat()
    if stat(path, &info) == 0, info.st_dev == id.device, info.st_ino == id.inode {
      unlink(path)
    }
  }

  /// A download ended by the server or the network; [error] nil when it ended well.
  private func fetchEnded(_ fetch: PlayerCacheFetch, error: Error?) {
    guard !fetch.done else { return }
    let progressed = fetch.position > fetch.start
    stop(fetch, cancel: false)
    guard let owner = fetch.owner else {
      if let error {
        let ns = error as NSError
        Self.log.debug(
          "A download running on ended: \(ns.domain, privacy: .public) \(ns.code, privacy: .public)")
      }
      evictIfNeeded()
      return
    }
    owner.fetch = nil
    if let error {
      // The type and code alone: the text of a URL error names the URL, whose query is the access.
      let ns = error as NSError
      Self.log.error(
        "A download for the cache failed: \(ns.domain, privacy: .public) \(ns.code, privacy: .public)"
      )
      finish(owner, error)
    } else if !progressed && !fetch.reachedHeld && !(owner.sink.wantsInfo && owner.infoGiven) {
      finish(owner, PlayerCacheError.noData)
    } else {
      pump(owner)
    }
    evictIfNeeded()
  }

  /// Writes [data], which starts at the fetch's position, into its piece, up to where the next
  /// piece starts. False when it stopped short there: those bytes are held already.
  private func write(_ fetch: PlayerCacheFetch, _ data: Data) -> Bool {
    guard let entry = fetch.entry, entries[entry.key] === entry,
      let piece = entry.pieces.piece(startingAt: fetch.pieceStart),
      piece.end == fetch.position
    else {
      // Forgotten, or found gone and made again by another download.
      stopCaching(fetch)
      return true
    }
    let room = (entry.pieces.nextStart(after: fetch.pieceStart) ?? Int64.max) - fetch.position
    let count = Int(min(Int64(data.count), room))
    if count > 0 {
      var info = stat()
      let ok = writeAll(fetch.fd, data.prefix(count))
      if !ok || fstat(fetch.fd, &info) != 0 || info.st_nlink == 0 {
        // The file was removed under the download - the app cleared its cache - or the disk is
        // full: the bytes still go to the player. A file still there would hold bytes no
        // bookkeeping counts, which no forget, clear or bound would ever remove.
        removeOwnFile(fetch)
        entry.pieces.remove(at: fetch.pieceStart)
        fetch.entry = nil
        close(fetch.fd)
        fetch.fd = -1
        return true
      }
      entry.pieces.setLength(of: fetch.pieceStart, to: piece.length + Int64(count))
    }
    if count < data.count {
      stopCaching(fetch)
      return false
    }
    return true
  }

  func received(_ response: URLResponse, for fetch: PlayerCacheFetch) -> Bool {
    guard let http = response as? HTTPURLResponse,
      http.statusCode == 200 || http.statusCode == 206
    else {
      let code = (response as? HTTPURLResponse)?.statusCode ?? -1
      fetchEnded(fetch, error: PlayerCacheError.status(code))
      return false
    }
    var first: Int64 = 0
    var total: Int64?
    if http.statusCode == 206 {
      // "bytes <first>-<last>/<total>"
      guard let range = http.value(forHTTPHeaderField: "Content-Range"),
        let spec = range.split(separator: " ").last
      else {
        fetchEnded(fetch, error: PlayerCacheError.badResponse)
        return false
      }
      let halves = spec.split(separator: "/")
      first = Int64(halves.first?.split(separator: "-").first ?? "") ?? -1
      if halves.count == 2 { total = Int64(halves[1]) }
    } else if http.expectedContentLength >= 0 {
      total = http.expectedContentLength
    }
    // A server that ignores the range sends from 0: what comes before the position is passed by.
    guard first >= 0, first <= fetch.position else {
      fetchEnded(fetch, error: PlayerCacheError.badResponse)
      return false
    }
    fetch.skip = fetch.position - first

    let entry = fetch.target
    var changed = false
    if let total, entry.length != total {
      if entry.length != nil && isCurrent(entry) {
        // Not the content the pieces are of: only what this download brings is kept.
        for piece in entry.pieces.all where piece.start != fetch.pieceStart || fetch.entry == nil {
          if let url = pieceURL(entry, piece.start) { try? FileManager.default.removeItem(at: url) }
          entry.pieces.remove(at: piece.start)
        }
      }
      if entry.length != nil { entry.typeOfHead = nil }
      entry.length = total
      changed = true
    }
    if let type = http.mimeType, entry.mimeType != type {
      entry.mimeType = type
      changed = true
    }
    if changed { writeIndex(entry) }
    if let total, fetch.end.map({ $0 > total }) ?? true { fetch.end = total }

    guard let owner = fetch.owner else { return true }
    if owner.sink.wantsInfo && !owner.infoGiven {
      guard entry.length != nil else {
        fetchEnded(fetch, error: PlayerCacheError.badResponse)
        return false
      }
      // Bytes from elsewhere tell no type; the first bytes of this download will, given next.
      if fetch.start != 0 && typeToTell(entry) == nil { entry.typeOfHead = "" }
      giveInfo(owner, entry)
      if owner.infoGiven && !owner.sink.hasRange {
        // Only the type and the length were asked; the bytes asked with them are not needed.
        finish(owner, nil)
        return false
      }
    }
    return true
  }

  func received(_ data: Data, for fetch: PlayerCacheFetch) {
    guard !fetch.done else { return }
    var bytes = data
    if fetch.skip > 0 {
      let passed = Int(min(fetch.skip, Int64(bytes.count)))
      bytes = bytes.dropFirst(passed)
      fetch.skip -= Int64(passed)
    }
    if let end = fetch.end {
      let room = end - fetch.position
      if Int64(bytes.count) > room { bytes = bytes.prefix(Int(max(0, room))) }
    }
    guard !bytes.isEmpty else { return }
    if fetch.position == 0 && fetch.target.typeOfHead == nil {
      fetch.target.typeOfHead = Self.type(ofHead: bytes) ?? ""
    }

    var goOn = true
    if fetch.isCaching { goOn = write(fetch, bytes) }
    if let owner = fetch.owner, owner.sink.wantsInfo, !owner.infoGiven {
      giveInfo(owner, fetch.target)
      if owner.infoGiven && !owner.sink.hasRange {
        // The type is told: the bytes that told it are kept, the rest is not needed.
        finish(owner, nil)
        return
      }
    }
    guard let owner = fetch.owner else {
      // Running on: worth it only for what it keeps.
      fetch.position += Int64(bytes.count)
      wake(fetch.key)
      let atEnd = fetch.end.map { fetch.position >= $0 } ?? false
      if !goOn || atEnd || !fetch.isCaching {
        fetch.dataTask?.cancel()
        fetchEnded(fetch, error: nil)
      } else if let holdAt = fetch.holdAt, fetch.position >= holdAt {
        hold(fetch)
      }
      return
    }
    let room = fetch.ownerEnd.map { max(0, $0 - fetch.position) } ?? Int64(bytes.count)
    let given = bytes.prefix(Int(min(Int64(bytes.count), room)))
    if !given.isEmpty {
      if owner.sink.wantsBytes && owner.sink.hasRange { owner.sink.bytes(given) }
      owner.offset += Int64(given.count)
      owner.fromNetwork += Int64(given.count)
    }
    fetch.position += Int64(bytes.count)
    wake(owner.key)

    let atEnd = fetch.end.map { fetch.position >= $0 } ?? false
    if !goOn || atEnd {
      fetch.reachedHeld = !goOn
      // The rest is held, or was not asked: the owner goes on from the pieces.
      fetch.dataTask?.cancel()
      fetchEnded(fetch, error: nil)
    } else if let ownerEnd = fetch.ownerEnd, fetch.position >= ownerEnd {
      // The read has all it asked; the download runs on for the next one.
      owner.fetch = nil
      fetch.ownerEnd = nil
      if fetch.isCaching {
        runOn(fetch)
      } else {
        stop(fetch, cancel: true)
      }
      pump(owner)
    }
  }

  // MARK: - Running on after a cancel

  /// Lets [fetch], whose task AVFoundation cancelled, run on without an owner: up to
  /// [runOnBytes] past where it is, then held - its connection kept, nothing more read - until a
  /// read takes it up or [runOnTime] has passed since the cancel. AVPlayer cancels its read when its
  /// buffer is full and soon asks for the bytes that follow; that ask then finds them here, or this
  /// download to go on with, instead of opening a request of its own.
  func runOn(_ fetch: PlayerCacheFetch) {
    dispatchPrecondition(condition: .onQueue(queue))
    fetch.owner = nil
    fetch.generation += 1
    fetch.ownerlessSince = .now()
    fetch.holdAt = min(fetch.end ?? Int64.max, fetch.position + runOnBytes)
    Self.log.debug("A download runs on after its read was cancelled")
    if let holdAt = fetch.holdAt, fetch.position >= holdAt { hold(fetch) }

    let generation = fetch.generation
    queue.asyncAfter(deadline: .now() + runOnTime) { [weak self, weak fetch] in
      guard let self, let fetch, !fetch.done, fetch.owner == nil, fetch.generation == generation
      else { return }
      Self.log.debug("A download running on was not taken up in time")
      self.stop(fetch, cancel: true)
    }

    // The oldest go first when a key has more than a few.
    let ownerless = fetches.values
      .filter { $0.key == fetch.key && $0.owner == nil && !$0.done }
      .sorted { ($0.ownerlessSince ?? .now()) < ($1.ownerlessSince ?? .now()) }
    for old in ownerless.dropLast(Self.runOnMax) { stop(old, cancel: true) }
  }

  /// Stops reading [fetch] off its connection: the server waits, nothing more comes.
  private func hold(_ fetch: PlayerCacheFetch) {
    guard !fetch.held, !fetch.done else { return }
    fetch.held = true
    fetch.dataTask?.suspend()
    // A read waiting for bytes past here would wait for ever.
    wake(fetch.key)
  }

  /// Gives [task] the download running on from exactly where it needs to go on, when there is one;
  /// it ends where the task's range does. Whether it did.
  private func takeUp(_ task: PlayerCacheTask, _ entry: PlayerCacheEntry, end: Int64?) -> Bool {
    guard
      let fetch = fetches.values.first(where: {
        $0.owner == nil && !$0.done && $0.entry === entry && $0.isCaching
          && $0.position == task.offset
          && $0.position < ($0.end ?? Int64.max)
      })
    else { return false }
    fetch.owner = task
    fetch.generation += 1
    fetch.holdAt = nil
    fetch.ownerlessSince = nil
    if let end, end < (fetch.end ?? Int64.max) { fetch.ownerEnd = end }
    task.fetch = fetch
    Self.log.debug("A read went on with a download running on")
    if fetch.held {
      fetch.held = false
      fetch.dataTask?.resume()
    }
    return true
  }

  /// Stops the downloads running on of the loader [group]: its player is gone.
  func stopRunningOn(group: Int) {
    dispatchPrecondition(condition: .onQueue(queue))
    for fetch in fetches.values where fetch.owner == nil && fetch.group == group {
      stop(fetch, cancel: true)
    }
  }

  func completed(_ fetch: PlayerCacheFetch, error: Error?) {
    guard !fetch.done else { return }
    if let error = error as? URLError, error.code == .cancelled {
      fetchEnded(fetch, error: nil)
    } else {
      fetchEnded(fetch, error: error)
    }
  }
}

extension PlayerCache: URLSessionDataDelegate {
  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    guard let fetch = fetches[ObjectIdentifier(dataTask)], !fetch.done else {
      completionHandler(.cancel)
      return
    }
    completionHandler(received(response, for: fetch) ? .allow : .cancel)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    guard let fetch = fetches[ObjectIdentifier(dataTask)] else { return }
    received(data, for: fetch)
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    guard let fetch = fetches[ObjectIdentifier(task)] else { return }
    completed(fetch, error: error)
  }
}
