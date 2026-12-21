package com.v_chat_sdk.v_video_compressor

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

internal class VVideoByteRangesTest {
  private val block = 65536

  @Test
  fun blocksFor_coversTheReadWithWholeBlocks() {
    assertEquals(VVideoByteRanges.Blocks(0, 0), VVideoByteRanges.blocksFor(0, 8, block, -1, 32))
    assertEquals(VVideoByteRanges.Blocks(1, 1), VVideoByteRanges.blocksFor(65536, 65536, block, -1, 32))
    // a read over a block border takes both blocks
    assertEquals(VVideoByteRanges.Blocks(0, 1), VVideoByteRanges.blocksFor(65530, 10, block, -1, 32))
  }

  @Test
  fun blocksFor_stopsAtTheFileEndAndAtTheRequestLimit() {
    // file of 100000 bytes: block 1 is the last
    assertEquals(VVideoByteRanges.Blocks(1, 1), VVideoByteRanges.blocksFor(70000, 1_000_000, block, 100_000, 32))
    // a 1 MB read from 0 is cut to 4 blocks
    assertEquals(VVideoByteRanges.Blocks(0, 3), VVideoByteRanges.blocksFor(0, 1_000_000, block, -1, 4))
  }

  @Test
  fun blocksFor_takesAtLeastTheRunAskedButNotPastTheFile() {
    assertEquals(VVideoByteRanges.Blocks(5, 8), VVideoByteRanges.blocksFor(5 * 65536L, 2048, block, -1, 4, 4))
    assertEquals(VVideoByteRanges.Blocks(5, 6), VVideoByteRanges.blocksFor(5 * 65536L, 2048, block, 7 * 65536L, 4, 4))
  }

  @Test
  fun nextRun_doublesOnlyWhileTheReadsGoOnInOrder() {
    assertEquals(2, VVideoByteRanges.nextRun(sequential = true, lastRun = 1, maxBlocks = 4))
    assertEquals(4, VVideoByteRanges.nextRun(sequential = true, lastRun = 2, maxBlocks = 4))
    assertEquals(4, VVideoByteRanges.nextRun(sequential = true, lastRun = 4, maxBlocks = 4))
    assertEquals(1, VVideoByteRanges.nextRun(sequential = false, lastRun = 4, maxBlocks = 4))
  }

  @Test
  fun byteRange_isInclusiveAndClippedToTheFile() {
    assertEquals(0L..65535L, VVideoByteRanges.byteRange(VVideoByteRanges.Blocks(0, 0), block, -1))
    assertEquals(65536L..99999L, VVideoByteRanges.byteRange(VVideoByteRanges.Blocks(1, 1), block, 100_000))
    assertEquals(131072L..327679L, VVideoByteRanges.byteRange(VVideoByteRanges.Blocks(2, 4), block, -1))
  }

  @Test
  fun parseContentRange_readsStartEndAndTotal() {
    assertEquals(
      VVideoByteRanges.ContentRange(0, 65535, 22_532_209),
      VVideoByteRanges.parseContentRange("bytes 0-65535/22532209")
    )
    assertEquals(
      VVideoByteRanges.ContentRange(131072, 196607, -1),
      VVideoByteRanges.parseContentRange("Bytes 131072-196607/*")
    )
  }

  @Test
  fun parseContentRange_refusesOtherShapes() {
    assertNull(VVideoByteRanges.parseContentRange(null))
    assertNull(VVideoByteRanges.parseContentRange("bytes */22532209"))
    assertNull(VVideoByteRanges.parseContentRange("bytes 10-5/100"))
    assertNull(VVideoByteRanges.parseContentRange("bytes 0-100/100"))
    assertNull(VVideoByteRanges.parseContentRange("items 0-1/2"))
  }
}
