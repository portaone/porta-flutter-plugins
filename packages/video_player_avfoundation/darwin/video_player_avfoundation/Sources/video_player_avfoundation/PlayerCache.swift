// Copyright 2013 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import AVFoundation
import CryptoKit
import Foundation
import os

#if os(iOS)
  import Flutter
#elseif os(macOS)
  import FlutterMacOS
#endif

/// The player's own cache, an addition of this fork: what a player reads by a remote URL is kept
/// on the device under a key the app gives, so the same content is read from the device the next
/// time, whatever URL it then comes by, and can be written out whole into a file of the app's own
/// once every byte of it is here.
///
/// Nothing here knows what the content is: a video, a sound, any file the player reads by range.
/// The one exception asks for it by name: a still picture of content that has one
/// ([PlayerCachePicture]), taken by AVFoundation reading through the same cache, so the bytes it
/// needs are the bytes a player then starts from.
///
/// The app turns it on for a player by the request header [keyHeader], whose value is the key; the
/// header is never sent. The player then reads a private URL whose every load AVFoundation hands to
/// a resource loader of this cache ([PlayerCacheLoader]), which answers from the files it keeps and
/// fetches only the missing ranges from the real URL. A player without the header reads as the
/// upstream package does. The cache itself is opened, filled, written out and emptied through the
/// method channel [channelName], so the Dart API of `video_player` stays as it is; the Android side
/// of the fork offers the same channel.
///
/// On disk, in the folder the app gives: per key one small `<stem>.index` (the key, the length and
/// the type of the content) and one `<stem>.<start>.data` per run of bytes held, where the stem is
/// a hash of the key. The app may remove any of these files, or the whole folder, while the cache
/// is open: a piece found gone is dropped from the bookkeeping and its bytes come from the network
/// again.
///
/// All state is confined to [queue], which is also the queue of the resource loaders and of the
/// downloads.
///
/// A read keeps the entry of its key it started with. A forget, a clear or another folder opened
/// takes entries out of [entries]; a read whose entry is no longer there goes on from the network
/// alone and writes nothing - no piece, no index - so work already running never writes back what
/// was dropped, nor into a folder it did not start in. A clear and another folder also raise
/// [epoch]: a player made before reads from the network alone from then on, as on Android.
final class PlayerCache: NSObject {
  static let shared = PlayerCache()

  /// The request header that names the key; never sent.
  static let keyHeader = "x-player-cache-key"

  static let channelName = "io.flutter.plugins.videoplayer/player_cache"

  /// The scheme of the private URL a cached player reads: AVFoundation cannot load it, so it asks
  /// the resource loader. It carries no part of the real URL, so a log of AVFoundation's that names
  /// the URL names no token.
  static let scheme = "x-player-cache"

  /// The option of AVURLAsset that upstream passes the request headers in.
  static let headersOption = "AVURLAssetHTTPHeaderFieldsKey"

  /// Posted on the main queue, with the asset as its object, when the server refuses a read of a
  /// cached asset's link (401 or 403): the link ran out, or the access changed. AVPlayer only retries
  /// such a read and then waits, so the player reports it as an error instead.
  static let linkRefused = Notification.Name("io.flutter.plugins.videoplayer.PlayerCacheLinkRefused")

  static let indexSuffix = ".index"
  static let pieceSuffix = ".data"

  static let log = Logger(subsystem: "io.flutter.plugins.videoplayer", category: "PlayerCache")

  let queue = DispatchQueue(label: "io.flutter.plugins.videoplayer.player_cache")

  // Read by the asset hook on the main thread, which must not wait for the queue.
  private let openLock = NSLock()
  private var openFlag = false
  private var epochValue = 0
  var isOpen: Bool {
    openLock.lock()
    defer { openLock.unlock() }
    return openFlag
  }

  /// Raised by every clear and every other folder opened.
  var epoch: Int {
    openLock.lock()
    defer { openLock.unlock() }
    return epochValue
  }

  private func raiseEpoch() {
    openLock.lock()
    epochValue += 1
    openLock.unlock()
  }

  // State of [queue].
  private(set) var directory: URL?
  private(set) var maxBytes: Int64 = 0
  var entries: [String: PlayerCacheEntry] = [:]
  /// The tasks reading or filling each key now; a key with one is never evicted.
  var tasks: [String: [PlayerCacheTask]] = [:]
  /// The downloads now running, by their task: identifiers are unique only within one session.
  var fetches: [ObjectIdentifier: PlayerCacheFetch] = [:]

  /// How far a download runs on past the read AVFoundation cancelled, and how long it then waits
  /// for the next read to take it up before it is stopped (see `runOn`). The bytes bound what a seek
  /// far away leaves downloading; the time bounds how long a connection is kept for nothing.
  var runOnBytes: Int64 = 4 * 1024 * 1024
  var runOnTime: DispatchTimeInterval = .seconds(10)

  /// Makes the download of [request] for the loader [group] (0: the app's own fills): a task of
  /// [session] or [fillSession], or a stand-in in a test.
  lazy var makeDataTask: (URLRequest, Int) -> PlayerCacheDataTask = {
    [unowned self] request, group in
    (group == 0 ? self.fillSession : self.session).dataTask(with: request)
  }

  /// The players' downloads. A session keeps a few connections per host, and a download held for
  /// the player's next read keeps its own: the app's fills, which may run long beside a player, go
  /// through [fillSession], so that a player's seek never waits for a connection they hold.
  private(set) lazy var session: URLSession = makeSession()
  private(set) lazy var fillSession: URLSession = makeSession()

  private func makeSession() -> URLSession {
    let configuration = URLSessionConfiguration.default
    // The bytes are kept here; a second copy in URLCache would only cost space.
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    let delegateQueue = OperationQueue()
    delegateQueue.underlyingQueue = queue
    delegateQueue.maxConcurrentOperationCount = 1
    return URLSession(configuration: configuration, delegate: self, delegateQueue: delegateQueue)
  }

  // MARK: - The player's side

  /// The asset for [url] as upstream makes it, unless the headers in [options] name a key: then an
  /// asset that reads [url] through this cache under that key. The key header is taken off either
  /// way.
  func urlAsset(url: URL, options: [String: Any]?) -> AVURLAsset {
    guard var headers = options?[Self.headersOption] as? [String: String],
      let name = headers.keys.first(where: {
        $0.caseInsensitiveCompare(Self.keyHeader) == .orderedSame
      }),
      let key = headers.removeValue(forKey: name)
    else {
      return AVURLAsset(url: url, options: options)
    }
    var rest = options ?? [:]
    if headers.isEmpty {
      rest.removeValue(forKey: Self.headersOption)
    } else {
      rest[Self.headersOption] = headers
    }
    let scheme = url.scheme?.lowercased()
    guard isOpen, !key.isEmpty, scheme == "http" || scheme == "https" else {
      return AVURLAsset(url: url, options: rest)
    }

    var components = URLComponents()
    components.scheme = Self.scheme
    components.host = "content"
    components.path = "/" + UUID().uuidString
    // The headers go with the loader's own requests; AVFoundation sends none for this URL.
    rest.removeValue(forKey: Self.headersOption)
    let asset = AVURLAsset(url: components.url!, options: rest)
    let loader = PlayerCacheLoader(cache: self, key: key, url: url, headers: headers)
    loader.asset = asset
    asset.resourceLoader.setDelegate(loader, queue: queue)
    // The resource loader holds its delegate weakly: the asset keeps it for as long as it lives.
    objc_setAssociatedObject(asset, Self.loaderKey, loader, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    return asset
  }

  static let loaderKey = UnsafeRawPointer(
    UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1))

  // MARK: - The channel

  func attach(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: Self.channelName, binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(FlutterMethodNotImplemented)
        return
      }
      let arguments = call.arguments as? [String: Any] ?? [:]
      let method = call.method
      self.queue.async {
        self.handle(method, arguments) { answer in
          DispatchQueue.main.async { result(answer) }
        }
      }
    }
  }

  func detach(messenger: FlutterBinaryMessenger) {
    FlutterMethodChannel(name: Self.channelName, binaryMessenger: messenger)
      .setMethodCallHandler(nil)
  }

  /// Runs a method of the channel on [queue]; [reply] gets the answer, a `FlutterError` or
  /// `FlutterMethodNotImplemented`.
  func handle(_ method: String, _ arguments: [String: Any], reply: @escaping (Any?) -> Void) {
    dispatchPrecondition(condition: .onQueue(queue))
    func string(_ name: String) -> String? { arguments[name] as? String }
    func number(_ name: String) -> Int64? { (arguments[name] as? NSNumber)?.int64Value }
    func bad() {
      reply(FlutterError(code: "player_cache", message: "BadArguments", details: nil))
    }

    switch method {
    case "open":
      guard let directory = string("directory"), let maxBytes = number("maxBytes") else {
        return bad()
      }
      reply(open(directory: URL(fileURLWithPath: directory, isDirectory: true), maxBytes: maxBytes))
    case "state":
      guard let key = string("key") else { return bad() }
      let state = self.state(key)
      reply(["length": NSNumber(value: state.length ?? -1), "cached": NSNumber(value: state.cached)])
    case "fill":
      guard let key = string("key"), let link = string("url") else { return bad() }
      guard let url = URL(string: link) else { return reply(false) }
      fill(key: key, url: url, position: number("position") ?? 0, length: number("length")) {
        reply($0)
      }
    case "save":
      guard let key = string("key"), let path = string("path") else { return bad() }
      let target = URL(fileURLWithPath: path)
      guard let link = string("url") else { return reply(save(key: key, to: target)) }
      guard let url = URL(string: link) else { return reply(false) }
      // What is missing is fetched into the cache first, by its ranges, then all is written out.
      // A player reading the same key meanwhile does not hold this up: a download that reaches
      // bytes another one has written stops there.
      fill(key: key, url: url, position: 0, length: nil) { [weak self] filled in
        guard let self else { return reply(false) }
        reply(filled && self.save(key: key, to: target))
      }
    case "read":
      // Checked before anything is allocated for it.
      guard let key = string("key"), let count = number("length"), count >= 0,
        count <= Self.maxRead, number("position") ?? 0 >= 0
      else { return bad() }
      let url = string("url").flatMap { URL(string: $0) }
      if string("url") != nil && url == nil { return reply(nil) }
      read(key: key, url: url, position: number("position") ?? 0, count: count, reply: reply)
    case "picture":
      guard let key = string("key"), let path = string("path"), let link = string("url") else {
        return bad()
      }
      guard let url = URL(string: link) else { return reply(nil) }
      picture(
        key: key, url: url, path: path, maxSide: Int(number("maxSide") ?? 0),
        timeMs: number("timeMs") ?? 0, reply: reply)
    case "complete":
      reply(complete())
    case "forget":
      guard let keys = arguments["keys"] as? [String] else { return bad() }
      forget(keys)
      reply(nil)
    case "clear":
      clear()
      reply(nil)
    default:
      reply(FlutterMethodNotImplemented)
    }
  }

  // MARK: - The cache

  /// The longest `read` answered: what is asked is allocated whole before it is read.
  static let maxRead: Int64 = 16 * 1024 * 1024

  /// Opens the cache in [folder], bounded by [maxBytes]: past it the content used longest ago goes.
  /// The same folder again is a no-op; another one - another account - leaves the first: its reads
  /// go on from the network and write nothing more. A folder that cannot be made leaves the cache
  /// closed, so players read their URLs as upstream does.
  func open(directory folder: URL, maxBytes: Int64) -> Bool {
    dispatchPrecondition(condition: .onQueue(queue))
    let folder = folder.standardizedFileURL
    self.maxBytes = maxBytes
    if directory == folder {
      evictIfNeeded()
      return true
    }
    // Nothing of the old folder is kept in memory: a read of it still running finds its entry gone,
    // and its pieces are not looked for in the new folder.
    raiseEpoch()
    for entry in entries.values { entry.pieces = PlayerCachePieces() }
    entries = [:]
    directory = folder
    do {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    } catch {
      Self.log.error("The cache folder was not made: \((error as NSError).code, privacy: .public)")
      directory = nil
      setOpen(false)
      return false
    }
    load(folder)
    setOpen(true)
    evictIfNeeded()
    return true
  }

  private func setOpen(_ open: Bool) {
    openLock.lock()
    openFlag = open
    openLock.unlock()
  }

  /// How long the content of [key] is - nil while no response has told it - and how many of its
  /// bytes are here.
  func state(_ key: String) -> (length: Int64?, cached: Int64) {
    dispatchPrecondition(condition: .onQueue(queue))
    guard let entry = entries[key] else { return (nil, 0) }
    validate(entry)
    guard let length = entry.length else { return (nil, 0) }
    return (length, entry.pieces.cachedBytes(below: length))
  }

  /// Reads into the cache under [key] the parts of [length] bytes of [url] from [position] (nil:
  /// to the end) that it does not hold, each by a request of its own range; [done] gets whether
  /// the cache then holds all of the range: bytes that came but were not kept - the disk refused
  /// them, the key was dropped meanwhile - do not count. The same way a player fills it, so the
  /// content can be kept whole even when the player skipped some bytes of it, or loaded ahead of
  /// playing.
  func fill(
    key: String, url: URL, position: Int64, length: Int64?, done: @escaping (Bool) -> Void
  ) {
    dispatchPrecondition(condition: .onQueue(queue))
    guard directory != nil, position >= 0 else { return done(false) }
    let sink = PlayerCacheFillSink(start: position, end: length.map { position + $0 }) {
      [weak self] came in
      done(came && self?.holds(key, from: position, length: length) == true)
    }
    start(PlayerCacheTask(key: key, url: url, headers: [:], sink: sink))
  }

  /// Whether every byte of [key] from [position], [length] of them (nil: to the end), is here.
  func holds(_ key: String, from position: Int64, length: Int64?) -> Bool {
    guard let entry = entries[key] else { return false }
    validate(entry)
    guard let total = entry.length else { return false }
    let end = min(total, length.map { position + $0 } ?? total)
    return position >= end || entry.pieces.covers(position..<end)
  }

  /// Writes the content of [key] into [target] when every byte of it is here, and answers whether
  /// it did. Nothing is read from the network: a piece missing on the way - removed from outside
  /// since it was counted - fails the write, and [target] is removed.
  func save(key: String, to target: URL) -> Bool {
    dispatchPrecondition(condition: .onQueue(queue))
    guard let entry = entries[key] else { return false }
    validate(entry)
    guard let length = entry.length, entry.pieces.covers(0..<length) else { return false }

    let out = Darwin.open(target.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
    guard out >= 0 else {
      Self.log.error("The cached content was not written out: errno \(errno, privacy: .public)")
      return false
    }
    var written: Int64 = 0
    var failed = false
    var position: Int64 = 0
    while position < length && !failed {
      guard let piece = entry.pieces.piece(containing: position),
        let data = read(entry, piece: piece.start, at: position - piece.start,
          count: Int(min(Int64(Self.readChunk), min(piece.end, length) - position))),
        !data.isEmpty
      else {
        failed = true
        break
      }
      if !writeAll(out, data) {
        failed = true
        break
      }
      written += Int64(data.count)
      position += Int64(data.count)
    }
    if !failed && fsync(out) != 0 { failed = true }
    close(out)
    if failed || written != length {
      try? FileManager.default.removeItem(at: target)
      validate(entry)
      return false
    }
    return true
  }

  /// The keys whose content is here whole: each can be written out with no request.
  func complete() -> [String] {
    dispatchPrecondition(condition: .onQueue(queue))
    return entries.values.compactMap { entry in
      validate(entry)
      guard let length = entry.length, entry.pieces.covers(0..<length) else { return nil }
      return entry.key
    }
  }

  func forget(_ keys: [String]) {
    dispatchPrecondition(condition: .onQueue(queue))
    for key in keys {
      if let entry = entries.removeValue(forKey: key) { removeFiles(of: entry) }
    }
  }

  func clear() {
    dispatchPrecondition(condition: .onQueue(queue))
    raiseEpoch()
    forget(Array(entries.keys))
  }

  // MARK: - Entries and files

  func entry(for key: String) -> PlayerCacheEntry {
    if let entry = entries[key] { return entry }
    let entry = PlayerCacheEntry(key: key, stem: Self.stem(of: key))
    entries[key] = entry
    return entry
  }

  /// Whether [entry] is the one the cache keeps for its key now: one dropped since - forgotten,
  /// cleared, evicted, of a folder left - has no files to write.
  func isCurrent(_ entry: PlayerCacheEntry) -> Bool {
    directory != nil && entries[entry.key] === entry
  }

  /// The file name stem of [key]: the key may hold any character, and a hash keeps it out of names.
  static func stem(of key: String) -> String {
    SHA256.hash(data: Data(key.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
  }

  func indexURL(_ entry: PlayerCacheEntry) -> URL? {
    directory?.appendingPathComponent(entry.stem + Self.indexSuffix)
  }

  func pieceURL(_ entry: PlayerCacheEntry, _ start: Int64) -> URL? {
    directory?.appendingPathComponent("\(entry.stem).\(start)\(Self.pieceSuffix)")
  }

  /// Writes what is known of [entry] - key, length, type - so that its pieces are found after a
  /// restart.
  func writeIndex(_ entry: PlayerCacheEntry) {
    guard isCurrent(entry), let url = indexURL(entry) else { return }
    var index: [String: Any] = ["key": entry.key]
    if let length = entry.length { index["length"] = length }
    if let type = entry.mimeType { index["type"] = type }
    do {
      try ensureDirectory()
      let data = try JSONSerialization.data(withJSONObject: index)
      try data.write(to: url, options: .atomic)
    } catch {
      Self.log.error("The cache index was not written: \((error as NSError).code, privacy: .public)")
    }
  }

  func ensureDirectory() throws {
    guard let directory else { return }
    // The app may have removed the folder as a whole.
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  }

  /// Drops from [entry] the pieces whose files are gone, and shortens those whose files are
  /// shorter than counted.
  func validate(_ entry: PlayerCacheEntry) {
    for piece in entry.pieces.all {
      guard let url = pieceURL(entry, piece.start) else { return }
      var info = stat()
      // A download writing a piece whose file is gone notices it at its next write.
      if stat(url.path, &info) != 0 {
        entry.pieces.remove(at: piece.start)
      } else if Int64(info.st_size) < piece.length {
        entry.pieces.setLength(of: piece.start, to: Int64(info.st_size))
      }
    }
  }

  /// Reads [count] bytes of the piece of [entry] at [piece] from [offset] into it. Nil when the
  /// file is gone; the piece is then dropped. Fewer bytes than asked shorten the piece.
  func read(_ entry: PlayerCacheEntry, piece: Int64, at offset: Int64, count: Int) -> Data? {
    guard let url = pieceURL(entry, piece) else { return nil }
    let fd = Darwin.open(url.path, O_RDONLY)
    guard fd >= 0 else {
      entry.pieces.remove(at: piece)
      return nil
    }
    defer { close(fd) }
    var data = Data(count: count)
    let got = data.withUnsafeMutableBytes { buffer -> Int in
      var total = 0
      while total < count {
        let n = pread(fd, buffer.baseAddress! + total, count - total, off_t(offset) + off_t(total))
        if n <= 0 { break }
        total += n
      }
      return total
    }
    if got < count {
      entry.pieces.setLength(of: piece, to: offset + Int64(got))
      data.count = got
    }
    return data
  }

  func writeAll(_ fd: Int32, _ data: Data) -> Bool {
    data.withUnsafeBytes { buffer -> Bool in
      var done = 0
      while done < buffer.count {
        let n = write(fd, buffer.baseAddress! + done, buffer.count - done)
        if n <= 0 { return false }
        done += n
      }
      return true
    }
  }

  func removeFiles(of entry: PlayerCacheEntry) {
    for piece in entry.pieces.all {
      if let url = pieceURL(entry, piece.start) { try? FileManager.default.removeItem(at: url) }
    }
    entry.pieces = PlayerCachePieces()
    if let url = indexURL(entry) { try? FileManager.default.removeItem(at: url) }
  }

  /// Marks [entry] as used now, in memory and on its files: the app trims the folder by the time
  /// its files were last changed, and content read from here is in use though nothing is written.
  func touch(_ entry: PlayerCacheEntry) {
    let now = Date()
    if now.timeIntervalSince(entry.used) < 60 { return }
    entry.used = now
    var urls = entry.pieces.all.compactMap { pieceURL(entry, $0.start) }
    if let index = indexURL(entry) { urls.append(index) }
    for url in urls { utimes(url.path, nil) }
  }

  /// Removes the content used longest ago while the cache holds more than [maxBytes]; content being
  /// read now stays.
  func evictIfNeeded() {
    var total = entries.values.reduce(Int64(0)) { $0 + $1.pieces.totalBytes }
    guard total > maxBytes else { return }
    for entry in entries.values.sorted(by: { $0.used < $1.used }) {
      if total <= maxBytes { break }
      if !(tasks[entry.key]?.isEmpty ?? true) { continue }
      total -= entry.pieces.totalBytes
      entries.removeValue(forKey: entry.key)
      removeFiles(of: entry)
    }
  }

  /// Reads what [folder] holds from an earlier run. A piece without an index, which would have no
  /// key, and an empty piece are removed.
  private func load(_ folder: URL) {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
    var byStem: [String: PlayerCacheEntry] = [:]
    for name in names where name.hasSuffix(Self.indexSuffix) {
      let url = folder.appendingPathComponent(name)
      guard let data = try? Data(contentsOf: url),
        let index = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
        let key = index["key"] as? String
      else {
        try? FileManager.default.removeItem(at: url)
        continue
      }
      let entry = PlayerCacheEntry(key: key, stem: Self.stem(of: key))
      entry.length = (index["length"] as? NSNumber)?.int64Value
      entry.mimeType = index["type"] as? String
      if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
        let modified = attributes[.modificationDate] as? Date
      {
        entry.used = modified
      }
      entries[key] = entry
      byStem[entry.stem] = entry
    }
    for name in names where name.hasSuffix(Self.pieceSuffix) {
      let url = folder.appendingPathComponent(name)
      let parts = name.dropLast(Self.pieceSuffix.count).split(separator: ".")
      var info = stat()
      guard parts.count == 2, let entry = byStem[String(parts[0])], let start = Int64(parts[1]),
        stat(url.path, &info) == 0, info.st_size > 0,
        entry.pieces.insert(at: start),
        entry.pieces.setLength(of: start, to: Int64(info.st_size))
      else {
        if parts.count == 2, let entry = byStem[String(parts[0])], let start = Int64(parts[1]),
          entry.pieces.piece(startingAt: start)?.length == 0
        {
          entry.pieces.remove(at: start)
        }
        try? FileManager.default.removeItem(at: url)
        continue
      }
    }
  }
}

/// What the cache knows of one key.
final class PlayerCacheEntry {
  let key: String
  let stem: String
  var length: Int64?
  /// The type the server gave, as it gave it.
  var mimeType: String?
  /// The type identifier the first bytes of the content show, "" when none; nil while not known.
  var typeOfHead: String?
  var pieces = PlayerCachePieces()
  var used = Date.distantPast

  init(key: String, stem: String) {
    self.key = key
    self.stem = stem
  }
}
