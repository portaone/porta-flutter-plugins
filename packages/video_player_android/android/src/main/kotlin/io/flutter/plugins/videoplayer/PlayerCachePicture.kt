// Copyright 2013 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.
package io.flutter.plugins.videoplayer

import android.graphics.Bitmap
import android.media.MediaDataSource
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Build
import android.os.SystemClock
import androidx.annotation.OptIn
import androidx.annotation.VisibleForTesting
import androidx.media3.common.C
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.cache.CacheDataSource
import androidx.media3.datasource.cache.SimpleCache
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * The content kept under a key, for the platform's `MediaMetadataRetriever`: every read goes
 * through the player's cache, so what the retriever needs and the cache holds is read from the
 * device, and what it lacks is read from [url] by its range and kept, the same bytes a player
 * will then read without asking again. Without [url] only what is kept is read.
 *
 * The retriever's reads are served from a run of bytes read whole into memory: [FIRST_RUN] at a
 * new place, twice the last run (up to [MAX_RUN]) where it goes on where the last one ended. A
 * read inside the run - the extractor steps back and forth a little over a box or a frame - is
 * answered from memory, a read outside it reads the next run. So each request of the network is
 * one run of bytes, all of it used and kept, never a request to the end broken off after a few
 * kilobytes. A failure to read - the network, the bound of time - is remembered in [failed], so
 * that a retriever's "no picture" can be told apart from content the network did not deliver.
 *
 * The bound of time, [deadline], holds inside a run too: a link that trickles a few bytes at a
 * time would otherwise keep one run going for minutes. [upstream] is asked with the time left, so
 * a link that sends nothing waits no longer than that either.
 */
@OptIn(UnstableApi::class)
internal class PlayerCacheContent(
    private val cache: SimpleCache,
    private val key: String,
    private val url: String?,
    private val length: Long,
    private val upstream: (timeoutMs: Int) -> DataSource,
    private val deadline: Long,
) : MediaDataSource() {
  private var run = ByteArray(0)
  private var runStart = -1L
  private var runLength = 0

  /** Whether a read failed, rather than the content ending. */
  @Volatile
  var failed = false
    private set

  override fun getSize(): Long = length

  override fun readAt(position: Long, buffer: ByteArray, offset: Int, size: Int): Int {
    if (size == 0) return 0
    if (position < 0 || position >= length) return -1
    try {
      if (position < runStart || position >= runStart + runLength) load(position)
      val at = (position - runStart).toInt()
      val count = minOf(size, runLength - at)
      System.arraycopy(run, at, buffer, offset, count)
      return count
    } catch (e: IOException) {
      failed = true
      throw e
    }
  }

  private fun timeLeft(): Long {
    val left = deadline - SystemClock.elapsedRealtime()
    if (left <= 0) throw IOException("past the bound of time")
    return left
  }

  private fun load(at: Long) {
    val left = timeLeft()
    val sequential = runStart >= 0 && at == runStart + runLength
    val wanted = if (sequential) minOf(runLength.toLong() * 2, MAX_RUN) else FIRST_RUN
    val count = minOf(wanted, length - at).toInt()
    val source =
        if (url == null) {
          // No upstream: a byte that is not kept fails the read instead of being fetched.
          CacheDataSource(cache, null)
        } else {
          CacheDataSource(
              cache, upstream(minOf(left, Int.MAX_VALUE.toLong()).toInt()), CacheDataSource.FLAG_IGNORE_CACHE_ON_ERROR)
        }
    val uri = if (url == null) Uri.EMPTY else Uri.parse(url)
    val bytes = if (run.size >= count) run else ByteArray(count)
    var done = 0
    runStart = -1L
    runLength = 0
    try {
      source.open(DataSpec.Builder().setUri(uri).setKey(key).setPosition(at).setLength(count.toLong()).build())
      while (done < count) {
        timeLeft()
        val read = source.read(bytes, done, count - done)
        if (read == C.RESULT_END_OF_INPUT) break
        done += read
      }
    } catch (e: IOException) {
      // What came before the failure serves; the read after it fails again and is told.
      if (done == 0) throw e
    } finally {
      try {
        source.close()
      } catch (e: IOException) {
        // What was read is committed or dropped by the cache; nothing to keep here.
      }
    }
    if (done == 0) throw IOException("the content ended early")
    run = bytes
    runStart = at
    runLength = done
  }

  override fun close() {
    run = ByteArray(0)
    runStart = -1L
    runLength = 0
  }

  private companion object {
    /** The first run at a place: about what an extractor reads of a box or a frame. */
    const val FIRST_RUN = 64L * 1024

    /** The longest run, for a retriever that reads on through the media. */
    const val MAX_RUN = 1024L * 1024
  }
}

/**
 * A still picture of content kept under a key that has one - the frame of a video at a time -
 * taken by the platform's retriever reading through the player's cache, and written as a JPEG.
 */
@OptIn(UnstableApi::class)
internal object PlayerCachePicture {
  /** How long the making of one picture may take, the reads of the network included. */
  @VisibleForTesting internal var timeoutMs = 15_000L

  /** What [take] answers: the picture's size and the content's length in time when it states it. */
  data class Taken(val width: Int, val height: Int, val durationMs: Long?)

  /**
   * Writes the picture at [timeMs] of the content of [key] (of [length] bytes) into [path], its
   * longest side at most [maxSide], turned upright. Null when the content has no picture there -
   * a sound alone, a broken file - which is not worth asking again; throws [IOException] when the
   * content could not be read, which may pass.
   */
  fun take(
      cache: SimpleCache,
      key: String,
      url: String?,
      length: Long,
      path: String,
      maxSide: Int,
      timeMs: Long,
      upstream: (timeoutMs: Int) -> DataSource,
  ): Taken? {
    val content =
        PlayerCacheContent(cache, key, url, length, upstream, SystemClock.elapsedRealtime() + timeoutMs)
    val retriever = MediaMetadataRetriever()
    var frame: Bitmap? = null
    var scaled: Bitmap? = null
    try {
      try {
        retriever.setDataSource(content)
      } catch (e: RuntimeException) {
        if (content.failed) throw IOException("the content was not read")
        return null
      }
      if (retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_HAS_VIDEO) != "yes") {
        if (content.failed) throw IOException("the content was not read")
        return null
      }
      // The retriever turns the frame upright by the rotation the file states.
      frame =
          try {
            frameAt(retriever, timeMs * 1000, maxSide)
          } catch (e: RuntimeException) {
            null
          }
      if (frame == null) {
        if (content.failed) throw IOException("the content was not read")
        return null
      }
      scaled = scale(frame, maxSide)
      val target = File(path)
      try {
        FileOutputStream(target).use { out ->
          if (!scaled.compress(Bitmap.CompressFormat.JPEG, JPEG_QUALITY, out)) throw IOException("not encoded")
          out.fd.sync()
        }
      } catch (e: IOException) {
        target.delete()
        throw e
      }
      val durationMs =
          retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull()
      return Taken(scaled.width, scaled.height, durationMs?.takeIf { it > 0 })
    } finally {
      if (scaled !== frame) scaled?.recycle()
      frame?.recycle()
      try {
        retriever.release()
      } catch (e: Exception) {
        // Released or not, nothing more is read through it.
      }
      content.close()
    }
  }

  /**
   * The frame at [timeUs], already scaled to fit [maxSide] where the platform can do it: a frame of
   * a large video at its full size is many megabytes, and only its thumbnail is wanted. Fitted into
   * a square, so the rotation the file states does not matter; the frame is scaled down only, as
   * the platform would also scale a smaller one up.
   */
  private fun frameAt(retriever: MediaMetadataRetriever, timeUs: Long, maxSide: Int): Bitmap? {
    val width = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.toIntOrNull() ?: 0
    val height = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.toIntOrNull() ?: 0
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1 && maxSide > 0 && max(width, height) > maxSide) {
      return retriever.getScaledFrameAtTime(timeUs, MediaMetadataRetriever.OPTION_CLOSEST_SYNC, maxSide, maxSide)
    }
    return retriever.getFrameAtTime(timeUs, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
  }

  /** As the frames made from a link before: JPEG at 90, which a thumbnail is then made from. */
  private const val JPEG_QUALITY = 90

  /** [frame] with its longest side at most [maxSide], its proportions kept; itself when smaller. */
  @VisibleForTesting
  internal fun scaledSize(width: Int, height: Int, maxSide: Int): Pair<Int, Int> {
    val longest = max(width, height)
    if (maxSide <= 0 || longest <= maxSide) return width to height
    val factor = maxSide.toDouble() / longest
    return max(1, (width * factor).roundToInt()) to max(1, (height * factor).roundToInt())
  }

  private fun scale(frame: Bitmap, maxSide: Int): Bitmap {
    val (width, height) = scaledSize(frame.width, frame.height, maxSide)
    if (width == frame.width && height == frame.height) return frame
    return Bitmap.createScaledBitmap(frame, width, height, true)
  }
}
