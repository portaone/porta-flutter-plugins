// Copyright 2013 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import Foundation

/// The runs of bytes of one content that the player's cache holds, an addition of this fork.
///
/// Each run is kept in a file of its own (a piece), written from its start onwards by one
/// download. Pieces never overlap; two may touch, and a read goes on from one into the next. This
/// is only the arithmetic of the runs: where a read can go without the network, where the next
/// download has to stop so that no byte is fetched twice, how much of the content is here.
struct PlayerCachePieces: Equatable {
  struct Piece: Equatable {
    let start: Int64
    var length: Int64
    var end: Int64 { start + length }
  }

  /// Sorted by start.
  private(set) var all: [Piece] = []

  var totalBytes: Int64 { all.reduce(0) { $0 + $1.length } }

  func piece(startingAt start: Int64) -> Piece? {
    all.first { $0.start == start }
  }

  /// The piece that holds the byte at [offset].
  func piece(containing offset: Int64) -> Piece? {
    all.first { $0.start <= offset && offset < $0.end }
  }

  /// Adds an empty piece at [start], to grow as its download goes. False when [start] is the start
  /// of another piece or inside one: that byte is here already.
  @discardableResult
  mutating func insert(at start: Int64) -> Bool {
    guard start >= 0, !all.contains(where: { $0.start == start || ($0.start < start && start < $0.end) })
    else { return false }
    let index = all.firstIndex { $0.start > start } ?? all.count
    all.insert(Piece(start: start, length: 0), at: index)
    return true
  }

  /// Sets the length of the piece at [start], as its file says. False when there is no such piece,
  /// or the length would run into the next one.
  @discardableResult
  mutating func setLength(of start: Int64, to length: Int64) -> Bool {
    guard length >= 0, let index = all.firstIndex(where: { $0.start == start }) else { return false }
    if index + 1 < all.count, start + length > all[index + 1].start { return false }
    all[index].length = length
    return true
  }

  mutating func remove(at start: Int64) {
    all.removeAll { $0.start == start }
  }

  /// Where the bytes held from [offset] on without a break end: [offset] itself when that byte is
  /// not here.
  func contiguousEnd(from offset: Int64) -> Int64 {
    var end = offset
    for piece in all where piece.length > 0 {
      if piece.start <= end && end < piece.end { end = piece.end }
    }
    return end
  }

  /// The first start of a piece after [offset]: where a download from [offset] has to stop.
  func nextStart(after offset: Int64) -> Int64? {
    all.first { $0.start > offset }?.start
  }

  /// How many of the bytes before [length] are here.
  func cachedBytes(below length: Int64) -> Int64 {
    all.reduce(0) { sum, piece in sum + max(0, min(piece.end, length) - piece.start) }
  }

  /// Whether every byte of [range] is here.
  func covers(_ range: Range<Int64>) -> Bool {
    range.isEmpty || contiguousEnd(from: range.lowerBound) >= range.upperBound
  }

  /// The parts of [range] that are not here, in order.
  func gaps(in range: Range<Int64>) -> [Range<Int64>] {
    var gaps: [Range<Int64>] = []
    var position = range.lowerBound
    while position < range.upperBound {
      let held = contiguousEnd(from: position)
      if held > position {
        position = held
        continue
      }
      let next = min(nextStart(after: position) ?? range.upperBound, range.upperBound)
      gaps.append(position..<next)
      position = next
    }
    return gaps
  }
}
