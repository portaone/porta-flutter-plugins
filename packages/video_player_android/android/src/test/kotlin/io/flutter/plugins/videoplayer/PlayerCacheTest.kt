// Copyright 2013 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.
package io.flutter.plugins.videoplayer

import android.content.Context
import android.net.Uri
import android.os.Looper
import androidx.media3.common.C
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.cache.ContentMetadataMutations
import androidx.media3.test.utils.FakeDataSet
import androidx.media3.test.utils.FakeDataSource
import androidx.test.core.app.ApplicationProvider
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.FlutterException
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.StandardMethodCodec
import java.io.File
import java.nio.ByteBuffer
import java.nio.file.Files
import java.util.concurrent.CountDownLatch
import java.util.concurrent.FutureTask
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf

/**
 * The player's cache this fork adds, over a real Media3 cache in a temporary folder: what it keeps
 * through a clear and a folder emptied from outside, what it lists as whole, the write-out that
 * reads only what is missing, and the pieces a closing player commits after its key was forgotten.
 */
@UnstableApi
@RunWith(RobolectricTestRunner::class)
class PlayerCacheTest {
  private val context: Context = ApplicationProvider.getApplicationContext()
  private lateinit var root: File
  private lateinit var folder: File
  private val content = ByteArray(3000) { (it % 251).toByte() }
  private val url = "https://example.com/v.mp4?token=t"

  @Before
  fun setUp() {
    root = Files.createTempDirectory("player_cache_test").toFile()
    folder = File(root, ".stream")
  }

  /** Set when a call of the test did not return: the cache it hangs in is not to be touched. */
  private var stuck = false

  @After
  fun tearDown() {
    if (stuck) dropStuckCache()
    // Another folder closes the one of the test, so the next test opens anew.
    call("open", mapOf("directory" to File(root, "other").path, "maxBytes" to (1L shl 30)))
    root.deleteRecursively()
    PlayerCache.upstream = {
      androidx.media3.datasource.DefaultHttpDataSource.Factory().createDataSource()
    }
  }

  private fun call(method: String, arguments: Map<String, Any?> = emptyMap()): Any? =
      PlayerCache.handle(context, MethodCall(method, arguments))

  private fun open(maxBytes: Long = 1L shl 30): Boolean =
      call("open", mapOf("directory" to folder.path, "maxBytes" to maxBytes)) as Boolean

  /** Closes the cache and opens it again in the same folder, as a new start of the app does. */
  private fun restart() {
    call("open", mapOf("directory" to File(root, "other").path, "maxBytes" to (1L shl 30)))
    assertTrue(open())
  }

  /** Puts bytes [from] until [to] of the content under [key], as a player's read would. */
  private fun put(key: String, from: Int, to: Int) {
    val cache = PlayerCache.cache!!
    val mutations = ContentMetadataMutations()
    ContentMetadataMutations.setContentLength(mutations, content.size.toLong())
    cache.applyContentMetadataMutations(key, mutations)
    val span = cache.startReadWrite(key, from.toLong(), (to - from).toLong())
    val file = cache.startFile(key, from.toLong(), (to - from).toLong())
    file.writeBytes(content.copyOfRange(from, to))
    // In the order a reading data source does it: the piece first, then the lock.
    cache.commitFile(file, (to - from).toLong())
    cache.releaseHoleSpan(span)
  }

  @Suppress("UNCHECKED_CAST")
  private fun state(key: String): Map<String, Long> = call("state", mapOf("key" to key)) as Map<String, Long>

  @Test
  fun aClearLeavesTheCacheOpenAndWhatComesAfterItIsFoundAtTheNextStart() {
    assertTrue(open())
    put("a", 0, 3000)
    call("clear")
    assertEquals(0L, state("a")["cached"])
    assertTrue(folder.listFiles()!!.any { it.name.endsWith(".uid") })

    put("b", 0, 1000)
    restart()
    assertEquals(1000L, state("b")["cached"])
  }

  @Test
  fun aFolderEmptiedFromOutsideIsPutRightAtTheNextOpen() {
    assertTrue(open())
    put("a", 0, 3000)
    folder.deleteRecursively()

    // The app opens the cache again, for a new session or a new player.
    assertTrue(open())
    assertTrue(folder.listFiles()!!.any { it.name.endsWith(".uid") })
    assertEquals(0L, state("a")["cached"])
    put("b", 0, 1000)
    restart()
    assertEquals(1000L, state("b")["cached"])
  }

  @Test
  fun onlyWholeContentIsListedAsComplete() {
    assertTrue(open())
    put("whole", 0, 3000)
    put("part", 0, 1000)
    assertEquals(listOf("whole"), call("complete"))
  }

  @Test
  fun aWriteOutWithALinkReadsOnlyTheMissingRanges() {
    assertTrue(open())
    put("a", 0, 1000)
    put("a", 2000, 3000)
    val fake = FakeDataSource(FakeDataSet().newDefaultData().appendReadData(content).endData())
    PlayerCache.upstream = { fake }
    val target = File(root, "a.out")

    assertFalse(call("save", mapOf("key" to "a", "path" to target.path)) as Boolean)
    assertTrue(call("save", mapOf("key" to "a", "path" to target.path, "url" to url)) as Boolean)

    assertArrayEquals(content, target.readBytes())
    val asked = fake.getAndClearOpenedDataSpecs().map { it.position to it.length }
    assertEquals(listOf(1000L to 1000L), asked)
    // What was missing is kept too.
    assertEquals(3000L, state("a")["cached"])
  }

  @Test
  fun aPieceAPlayerCommitsAfterItsKeyWasForgottenGoes() {
    assertTrue(open())
    put("a", 0, 1000)
    val cache = PlayerCache.cache!!
    // A player is writing the next piece as the app forgets the key.
    val span = cache.startReadWrite("a", 1000, 1000)
    val file = cache.startFile("a", 1000, 1000)
    call("forget", mapOf("keys" to listOf("a")))
    file.writeBytes(content.copyOfRange(1000, 2000))
    cache.commitFile(file, 1000)
    cache.releaseHoleSpan(span)
    settle()

    assertEquals(0L, cache.getCachedBytes("a", 0, 3000))
    assertFalse(file.exists())

    // Read again, it is kept again.
    PlayerCache.dataSourceFactory(FakeDataSource.Factory(), "a")
    put("a", 0, 1000)
    assertEquals(1000L, cache.getCachedBytes("a", 0, 3000))
  }

  @Test
  fun aKeyNoResponseHasToldTheLengthOfHasNone() {
    assertTrue(open())
    assertEquals(-1L, state("x")["length"])
    put("a", 0, 10)
    assertEquals(3000L, state("a")["length"])
    assertEquals(10L, state("a")["cached"])
  }

  private fun fakeUpstream(): FakeDataSource {
    val fake = FakeDataSource(FakeDataSet().newDefaultData().appendReadData(content).endData())
    PlayerCache.upstream = { fake }
    return fake
  }

  private fun read(key: String, position: Int, length: Int, link: String? = url): ByteArray? =
      call("read", mapOf("key" to key, "url" to link, "position" to position, "length" to length))
          as ByteArray?

  /** [inner] answering with the headers of a range request's answer, as a server does. */
  private class RangeAnswer(private val inner: FakeDataSource, private val headers: Map<String, List<String>>) :
      androidx.media3.datasource.DataSource by inner {
    override fun getResponseHeaders(): Map<String, List<String>> = headers
  }

  @Test
  fun aFirstReadAsksARangeAndKeepsTheLengthItsAnswerStates() {
    assertTrue(open())
    val fake = FakeDataSource(FakeDataSet().newDefaultData().appendReadData(content).endData())
    PlayerCache.upstream = { RangeAnswer(fake, mapOf("content-range" to listOf("bytes 0-499/3000"))) }

    assertArrayEquals(content.copyOfRange(0, 500), read("a", 0, 500))

    assertEquals(listOf(0L to 500L), fake.getAndClearOpenedDataSpecs().map { it.position to it.length })
    assertEquals(3000L, state("a")["length"])
    assertEquals(500L, state("a")["cached"])
  }

  @Test
  fun theLengthIsReadFromAContentRange() {
    assertEquals(1631217L, PlayerCache.contentRangeLength("bytes 0-65535/1631217"))
    assertEquals(null, PlayerCache.contentRangeLength("bytes 0-65535/*"))
    assertEquals(null, PlayerCache.contentRangeLength("garbage"))
  }

  @Test
  fun aReadAsksOnlyWhatIsNotKeptAndKeepsIt() {
    assertTrue(open())
    put("a", 0, 1000)
    val fake = fakeUpstream()

    assertArrayEquals(content.copyOfRange(800, 1500), read("a", 800, 700))
    assertEquals(listOf(1000L to 500L), fake.getAndClearOpenedDataSpecs().map { it.position to it.length })
    assertEquals(1500L, state("a")["cached"])
    // Past the end it answers what there is.
    assertArrayEquals(content.copyOfRange(2900, 3000), read("a", 2900, 500))
  }

  @Test
  fun aReadWithoutALinkAnswersOnlyWhatIsKept() {
    assertTrue(open())
    put("a", 0, 1000)
    val fake = fakeUpstream()

    assertArrayEquals(content.copyOfRange(10, 20), read("a", 10, 10, link = null))
    assertEquals(null, read("a", 900, 200, link = null))
    assertEquals(null, read("b", 0, 10, link = null))
    assertTrue(fake.getAndClearOpenedDataSpecs().isEmpty())
  }

  @Test
  fun theRetrieversReadsAreServedByRunsReadWholeAndKept() {
    assertTrue(open())
    val big = ByteArray(300_000) { (it % 251).toByte() }
    val fake = FakeDataSource(FakeDataSet().newDefaultData().appendReadData(big).endData())
    PlayerCache.upstream = { fake }
    val source =
        PlayerCacheContent(
            PlayerCache.cache!!, "a", url, big.size.toLong(), { fake }, android.os.SystemClock.elapsedRealtime() + 60_000)
    val buffer = ByteArray(4000)

    assertEquals(300_000L, source.size)
    // Small reads back and forth inside the first run ask once.
    assertEquals(4000, source.readAt(0, buffer, 0, 4000))
    assertEquals(100, source.readAt(500, buffer, 0, 100))
    assertArrayEquals(big.copyOfRange(500, 600), buffer.copyOf(100))
    // A read where the run ends reads the next one, twice as long; the last one ends with the content.
    assertEquals(4000, source.readAt(65_536, buffer, 0, 4000))
    assertEquals(4000, source.readAt(196_608, buffer, 0, 4000))
    assertArrayEquals(big.copyOfRange(196_608, 200_608), buffer)
    // Back to what is kept: read from the device. The end answers -1.
    assertEquals(100, source.readAt(1000, buffer, 0, 100))
    assertArrayEquals(big.copyOfRange(1000, 1100), buffer.copyOf(100))
    assertEquals(-1, source.readAt(300_000, buffer, 0, 10))
    source.close()

    assertEquals(
        listOf(0L to 65_536L, 65_536L to 131_072L, 196_608L to 103_392L),
        fake.getAndClearOpenedDataSpecs().map { it.position to it.length })
    assertFalse(source.failed)
    assertEquals(300_000L, PlayerCache.cache!!.getCachedBytes("a", 0, 300_000))
  }

  @Test
  fun aReadThatFailsIsToldApartFromTheEnd() {
    assertTrue(open())
    put("a", 0, 1000)
    val source =
        PlayerCacheContent(
            PlayerCache.cache!!, "a", null, 3000L, { FakeDataSource() }, android.os.SystemClock.elapsedRealtime() + 60_000)
    val buffer = ByteArray(100)
    assertEquals(100, source.readAt(0, buffer, 0, 100))
    assertFalse(source.failed)
    try {
      source.readAt(1500, buffer, 0, 100)
    } catch (e: java.io.IOException) {
      // Expected: not kept, and no link to read it from.
    }
    assertTrue(source.failed)
    source.close()
  }

  @Test
  fun aPictureIsScaledToItsLongestSide() {
    assertEquals(640 to 360, PlayerCachePicture.scaledSize(1920, 1080, 640))
    assertEquals(360 to 640, PlayerCachePicture.scaledSize(1080, 1920, 640))
    assertEquals(320 to 240, PlayerCachePicture.scaledSize(320, 240, 640))
    assertEquals(1920 to 1080, PlayerCachePicture.scaledSize(1920, 1080, 0))
  }

  // What follows runs work on threads of its own, as the channel does: a call that never returns
  // fails the test instead of hanging the run.

  private fun <T> async(body: () -> T): FutureTask<T> =
      FutureTask(body).also { Thread(it).apply { isDaemon = true }.start() }

  private fun <T> within(seconds: Long, body: () -> T): T {
    val task = async(body)
    try {
      return task.get(seconds, TimeUnit.SECONDS)
    } catch (e: TimeoutException) {
      stuck = true
      throw AssertionError("did not return within $seconds s")
    }
  }

  /** Lets what the cache scheduled on its own thread run. */
  private fun settle() {
    val io = PlayerCache::class.java.getDeclaredField("io").apply { isAccessible = true }
    (io.get(PlayerCache) as java.util.concurrent.ExecutorService).submit {}.get(5, TimeUnit.SECONDS)
  }

  /** Leaves the cache a call hangs in without touching it: a release would wait for that call. */
  private fun dropStuckCache() {
    val field = PlayerCache::class.java.getDeclaredField("current").apply { isAccessible = true }
    field.set(PlayerCache, null)
  }

  private fun source(): FakeDataSource =
      FakeDataSource(FakeDataSet().newDefaultData().appendReadData(content).endData())

  /**
   * [inner] that stops once [gateAt] bytes of a request were read, until [go]: the point at which
   * the test does something while a read is in the middle of the content.
   */
  private class Gated(private val inner: DataSource, private val gateAt: Long) : DataSource by inner {
    val reached = CountDownLatch(1)
    val go = CountDownLatch(1)
    private var position = 0L

    override fun open(dataSpec: DataSpec): Long {
      position = dataSpec.position
      return inner.open(dataSpec)
    }

    override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
      if (position >= gateAt && go.count > 0) {
        reached.countDown()
        go.await(10, TimeUnit.SECONDS)
      }
      val wanted = if (position < gateAt) minOf(length.toLong(), gateAt - position).toInt() else length
      val read = inner.read(buffer, offset, wanted)
      if (read > 0) position += read
      return read
    }
  }

  /** Reads all a source gives for [spec] and closes it; the count of bytes. */
  private fun readAll(source: DataSource, spec: DataSpec = DataSpec(Uri.parse(url))): Int {
    val buffer = ByteArray(1000)
    var total = 0
    try {
      source.open(spec)
      while (true) {
        val read = source.read(buffer, 0, buffer.size)
        if (read == C.RESULT_END_OF_INPUT) break
        total += read
      }
    } finally {
      source.close()
    }
    return total
  }

  private fun cached(key: String): Long = PlayerCache.cache!!.getCachedBytes(key, 0, content.size.toLong())

  @Test
  fun aPieceCommittedAfterItsKeyWasForgottenLeavesTheBoundWorking() {
    // A bound smaller than what comes next, so that it must make room.
    assertTrue(open(maxBytes = 2500))
    put("a", 0, 1000)
    val cache = PlayerCache.cache!!
    // A player is writing the next piece as the app forgets the key.
    val span = cache.startReadWrite("a", 1000, 1000)
    val file = cache.startFile("a", 1000, 1000)
    call("forget", mapOf("keys" to listOf("a")))
    file.writeBytes(content.copyOfRange(1000, 2000))
    cache.commitFile(file, 1000)
    cache.releaseHoleSpan(span)

    // Other content, then more of it than the bound leaves room for: the oldest has to go, and
    // the call has to return.
    put("b", 0, 2000)
    within(10) { put("c", 0, 1000) }
    settle()
    assertEquals(0L, cached("a"))
    assertEquals(1000L, cached("c"))
  }

  @Test
  fun aFillRunningWhenTheCacheIsClearedKeepsNothingAndAnswersFalse() {
    assertTrue(open())
    val gated = Gated(source(), 1000)
    PlayerCache.upstream = { gated }
    val fill = async { call("fill", mapOf("key" to "a", "url" to url, "position" to 0, "length" to 3000)) }
    assertTrue(gated.reached.await(5, TimeUnit.SECONDS))
    call("clear")
    gated.go.countDown()

    assertEquals(false, fill.get(5, TimeUnit.SECONDS))
    settle()
    assertEquals(0L, cached("a"))
  }

  @Test
  fun aPlayerReadingWhenTheCacheIsClearedKeepsNothingAndANewPlayerKeepsAgain() {
    assertTrue(open())
    val gated = Gated(source(), 1000)
    val player = PlayerCache.dataSourceFactory({ gated }, "a")!!.createDataSource()
    val reading = async { readAll(player) }
    assertTrue(gated.reached.await(5, TimeUnit.SECONDS))
    call("clear")
    gated.go.countDown()

    assertEquals(3000, reading.get(5, TimeUnit.SECONDS))
    settle()
    assertEquals(0L, cached("a"))
    // The same player reading again after the clear reads, and keeps nothing.
    assertEquals(3000, within(5) { readAll(player) })
    settle()
    assertEquals(0L, cached("a"))

    // A player opened after the clear keeps what it reads.
    val next = PlayerCache.dataSourceFactory({ source() }, "a")!!.createDataSource()
    assertEquals(3000, within(5) { readAll(next) })
    settle()
    assertEquals(3000L, cached("a"))
  }

  @Test
  fun aWriteOutRunningWhenTheCacheIsClearedFailsAndLeavesNoFile() {
    assertTrue(open())
    put("a", 0, 500)
    val gated = Gated(source(), 1000)
    PlayerCache.upstream = { gated }
    val target = File(root, "a.out")
    val save = async { call("save", mapOf("key" to "a", "path" to target.path, "url" to url)) }
    assertTrue(gated.reached.await(5, TimeUnit.SECONDS))
    call("clear")
    gated.go.countDown()

    assertEquals(false, save.get(5, TimeUnit.SECONDS))
    assertFalse(target.exists())
    settle()
    assertEquals(0L, cached("a"))
  }

  @Test
  fun anotherFolderOpenedWhileAPlayerReadsTheFirstFailsNothing() {
    assertTrue(open())
    val gated = Gated(source(), 1000)
    val player = PlayerCache.dataSourceFactory({ gated }, "a")!!.createDataSource()
    val reading = async { readAll(player) }
    assertTrue(gated.reached.await(5, TimeUnit.SECONDS))
    call("open", mapOf("directory" to File(root, "second").path, "maxBytes" to (1L shl 30)))
    gated.go.countDown()

    // The read under way ends well, and so does the next read of the same player.
    assertEquals(3000, reading.get(5, TimeUnit.SECONDS))
    assertEquals(3000, within(5) { readAll(player) })
    // The first folder can be opened again, and what was read before the switch is there.
    assertTrue(open())
    assertEquals(3000L, state("a")["cached"])
  }

  @Test
  fun aFillOfTheFirstFolderWhenAnotherIsOpenedEndsQuietly() {
    assertTrue(open())
    val gated = Gated(source(), 1000)
    PlayerCache.upstream = { gated }
    val fill = async { call("fill", mapOf("key" to "a", "url" to url, "position" to 0, "length" to 3000)) }
    assertTrue(gated.reached.await(5, TimeUnit.SECONDS))
    call("open", mapOf("directory" to File(root, "second").path, "maxBytes" to (1L shl 30)))
    gated.go.countDown()

    assertEquals(false, fill.get(5, TimeUnit.SECONDS))
    assertEquals(0L, state("a")["cached"])
  }

  @Test
  fun aFillOfARangeAPlayerHoldsAnswersFalse() {
    assertTrue(open())
    PlayerCache.upstream = { source() }
    val cache = PlayerCache.cache!!
    // A player loading from 0 holds the range until it is done.
    val span = cache.startReadWrite("a", 0, C.LENGTH_UNSET.toLong())
    try {
      assertEquals(false, call("fill", mapOf("key" to "a", "url" to url, "position" to 0, "length" to 1000)))
    } finally {
      cache.releaseHoleSpan(span)
    }
    assertEquals(true, call("fill", mapOf("key" to "a", "url" to url, "position" to 0, "length" to 1000)))
    assertEquals(1000L, cached("a"))
  }

  @Test
  fun aReadLongerThanTheBoundIsRefusedBeforeAnythingIsMade() {
    assertTrue(open())
    PlayerCache.upstream = { source() }
    try {
      read("a", 0, Int.MAX_VALUE)
      fail("a read of any length was taken")
    } catch (e: IllegalArgumentException) {
      // Expected: refused by its length.
    }
  }

  /** The channel as the engine drives it: what [PlayerCache.attach] answers to [method]. */
  private fun answerOf(method: String, arguments: Map<String, Any?>): Any? {
    var handler: io.flutter.plugin.common.BinaryMessenger.BinaryMessageHandler? = null
    val messenger =
        object : BinaryMessenger {
          override fun send(channel: String, message: ByteBuffer?) {}

          override fun send(channel: String, message: ByteBuffer?, callback: BinaryMessenger.BinaryReply?) {}

          override fun setMessageHandler(channel: String, h: BinaryMessenger.BinaryMessageHandler?) {
            handler = h
          }
        }
    PlayerCache.attach(context, messenger)
    var reply: ByteBuffer? = null
    var replied = false
    val message = StandardMethodCodec.INSTANCE.encodeMethodCall(MethodCall(method, arguments)).apply { rewind() }
    handler!!.onMessage(message) {
      reply = it
      replied = true
    }
    val until = System.currentTimeMillis() + 5000
    while (!replied && System.currentTimeMillis() < until) {
      shadowOf(Looper.getMainLooper()).idle()
      Thread.sleep(10)
    }
    assertTrue("no answer came", replied)
    return StandardMethodCodec.INSTANCE.decodeEnvelope(reply!!.apply { rewind() })
  }

  @Test
  fun anErrorThatIsNotAnExceptionIsAnsweredAsAFailure() {
    assertTrue(open())
    PlayerCache.upstream = { throw OutOfMemoryError("as a full-size frame of a large video may") }
    try {
      answerOf("fill", mapOf("key" to "a", "url" to url, "position" to 0, "length" to 1000))
      fail("an answer of success")
    } catch (e: FlutterException) {
      assertEquals("player_cache", e.code)
    }
  }

  /** Gives one byte at a time, each after [pauseMs]: a link that trickles. */
  private class Trickle(private val pauseMs: Long) : DataSource {
    override fun addTransferListener(transferListener: androidx.media3.datasource.TransferListener) {}

    override fun open(dataSpec: DataSpec): Long =
        if (dataSpec.length != C.LENGTH_UNSET.toLong()) dataSpec.length else 1_000_000

    override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
      Thread.sleep(pauseMs)
      buffer[offset] = 0
      return 1
    }

    override fun getUri(): Uri? = Uri.EMPTY

    override fun close() {}
  }

  @Test
  fun thePicturesBoundOfTimeHoldsOnALinkThatTrickles() {
    assertTrue(open())
    val source =
        PlayerCacheContent(
            PlayerCache.cache!!, "a", url, 1_000_000, { Trickle(5) }, android.os.SystemClock.elapsedRealtime() + 300)
    val buffer = ByteArray(100)
    val reading = async { source.readAt(0, buffer, 0, 100) }
    Thread.sleep(200)
    // The clock of the test moves only when told to: past the bound, while the run is being read.
    shadowOf(Looper.getMainLooper()).idleFor(java.time.Duration.ofSeconds(1))
    val count =
        try {
          reading.get(5, TimeUnit.SECONDS)
        } catch (e: TimeoutException) {
          stuck = true
          throw AssertionError("the read went on past its bound of time")
        }
    // What came before the bound serves; a read past it fails, and is told as a failure.
    assertTrue(count in 1..100)
    try {
      source.readAt(60_000, buffer, 0, 100)
      fail("a read past the bound of time")
    } catch (e: java.io.IOException) {
      // Expected.
    }
    assertTrue(source.failed)
    source.close()
  }
}
