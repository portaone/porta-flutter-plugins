// Copyright 2013 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.
package io.flutter.plugins.videoplayer

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import androidx.annotation.OptIn
import androidx.annotation.VisibleForTesting
import androidx.media3.common.C
import androidx.media3.common.util.UnstableApi
import androidx.media3.database.StandaloneDatabaseProvider
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.datasource.TransferListener
import androidx.media3.datasource.cache.Cache
import androidx.media3.datasource.cache.CacheDataSource
import androidx.media3.datasource.cache.CacheSpan
import androidx.media3.datasource.cache.CacheWriter
import androidx.media3.datasource.cache.ContentMetadata
import androidx.media3.datasource.cache.ContentMetadataMutations
import androidx.media3.datasource.cache.LeastRecentlyUsedCacheEvictor
import androidx.media3.datasource.cache.SimpleCache
import io.flutter.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.io.InterruptedIOException
import java.util.concurrent.Executors

/**
 * The player's own cache, an addition of this fork: what a player reads by a remote URL is kept
 * in a Media3 [SimpleCache] under a key the app gives, so the same content is read from the device
 * the next time, whatever URL it then comes by, and can be written out whole into a file of the
 * app's own once every byte of it is here.
 *
 * Nothing here knows what the content is: a video, a sound, any file the player reads by range.
 * The one exception asks for it by name: a still picture of content that has one
 * ([PlayerCachePicture]), taken by the platform's retriever reading through the same cache, so the
 * bytes it needs are the bytes a player then starts from.
 *
 * The app turns it on for a player by the request header [KEY_HEADER], whose value is the key; the
 * header is taken off the requests before they are sent. A player without it reads as the
 * upstream package does. The cache itself is opened, filled, written out and emptied through the
 * method channel [CHANNEL], so the Dart API of `video_player` stays as it is.
 *
 * The app empties the cache through [clear], which leaves the folder and Media3's own bookkeeping
 * in it. Should the folder still be emptied from outside while the cache is open, Media3 finds a
 * piece whose file is gone when it next reaches it, drops it and reads from upstream instead; and
 * the cache's marker file, which ties the folder to its index, is put back at the next [open] or
 * player, so what is kept after that is still found at the next start.
 */
@OptIn(UnstableApi::class)
internal object PlayerCache {
  /** The request header that names the key; never sent. */
  const val KEY_HEADER = "x-player-cache-key"

  const val CHANNEL = "io.flutter.plugins.videoplayer/player_cache"

  private const val TAG = "PlayerCache"

  /** What Media3 names the marker file that ties a cache folder to its index. */
  private const val UID_SUFFIX = ".uid"

  /** The longest `read` answered: what is asked is allocated whole before it is read. */
  private const val MAX_READ = 16 * 1024 * 1024

  /** How long a request of the network may wait to connect or for its next bytes. */
  private const val TIMEOUT_MS = DefaultHttpDataSource.DEFAULT_READ_TIMEOUT_MILLIS

  /**
   * One opened cache: Media3's cache over a folder, and the reads that run on it now. Another
   * folder opened retires it; it is released when the last of its reads ends, so that no read is
   * left with a released cache under it.
   */
  private class Store(val cache: SimpleCache, val folder: File) {
    val work = ArrayList<Work>()

    /**
     * The keys forgotten or cleared, each with the listener that drops what still comes for it: a
     * read that ran when its content was dropped - a player closing, a fill - writes the pieces it
     * was loading afterwards, and they would otherwise stay with nothing to read them. A new reader
     * of the key takes the mark off.
     */
    val dropped = HashMap<String, Cache.Listener>()

    /** Keys a new reader asked to keep while a read of the dropped content still runs. */
    val keepWanted = HashSet<String>()

    var retired = false
    var released = false
  }

  /**
   * A read of [key] through [store] - a method of the channel, or a player's request - from when it
   * starts until it ends. [stale] once its content was dropped while it ran: what it writes is
   * dropped too. [cancelled] once the cache was cleared or left: a method stops at its next bytes.
   */
  private class Work(val store: Store, val key: String, val method: Boolean) {
    @Volatile var stale = false
    @Volatile var cancelled = false
  }

  /** The cache now open; null while none is. */
  private var current: Store? = null

  /** Caches of folders left, kept until their reads end. */
  private val retiring = ArrayList<Store>()

  /**
   * Raised by every clear and every other folder opened: a player made before reads from upstream
   * alone, rather than writing back what was dropped.
   */
  private var epoch = 0L

  @VisibleForTesting
  internal val cache: SimpleCache?
    get() = synchronized(this) { current?.cache }

  // Opening, removing and the methods that read only the device touch files: off the main thread,
  // one at a time, so none of these runs in the middle of another.
  private val io = Executors.newSingleThreadExecutor()

  // What reads the network - a fill, a write-out or a read that fetches what is missing, a picture
  // - runs apart, so the other methods, `state` above all, answer meanwhile; it can meet a removal
  // of its key, a clear or another folder opened, which is what [Work] is for. Media3 locks the
  // ranges being written, so two of these on one key never write the same bytes.
  private val net = Executors.newCachedThreadPool()
  private val main = Handler(Looper.getMainLooper())

  /** Takes the key off [headers]; null when it has none. */
  fun keyOf(headers: Map<String, String>): String? =
      headers.entries.firstOrNull { it.key.equals(KEY_HEADER, ignoreCase = true) }?.value

  /** [headers] without the key, as they are to be sent. */
  fun withoutKey(headers: Map<String, String>): Map<String, String> =
      headers.filterKeys { !it.equals(KEY_HEADER, ignoreCase = true) }

  /**
   * [upstream] read through the cache under [key]; null when the cache is not open, and the player
   * then reads [upstream] alone.
   */
  fun dataSourceFactory(upstream: DataSource.Factory, key: String): DataSource.Factory? {
    val (store, made) =
        synchronized(this) {
          val store = current ?: return null
          heal(store)
          keep(store, key)
          store to epoch
        }
    val cached =
        CacheDataSource.Factory()
            .setCache(store.cache)
            .setUpstreamDataSourceFactory(upstream)
            .setCacheKeyFactory { key }
            // A piece that cannot be read or written - the folder was emptied under the player - is
            // no reason to stop playing: the rest of that request comes from upstream.
            .setFlags(CacheDataSource.FLAG_IGNORE_CACHE_ON_ERROR)
            .setEventListener(
                object : CacheDataSource.EventListener {
                  override fun onCachedBytesRead(cacheSizeBytes: Long, cachedBytesRead: Long) {
                    // Counts only: the key and the URL are the app's to keep out of logs.
                    Log.d(TAG, "Read $cachedBytesRead bytes from the cache, which holds $cacheSizeBytes")
                  }

                  override fun onCacheIgnored(reason: Int) {
                    Log.d(TAG, "The cache was passed by for a request, reason $reason")
                  }
                })
    return DataSource.Factory {
      PlayerSource(store, key, made, cached.createDataSource(), upstream.createDataSource())
    }
  }

  /**
   * A player's request: through the cache, counted as a read of it until it is closed, while the
   * cache is the one the player was made with and nothing was cleared since; from [plain] alone
   * after that, so a player open across a clear or another folder neither writes back what was
   * dropped nor touches a released cache.
   */
  private class PlayerSource(
      private val store: Store,
      private val key: String,
      private val made: Long,
      private val cached: CacheDataSource,
      private val plain: DataSource,
  ) : DataSource {
    private var work: Work? = null
    private var opened: DataSource? = null

    override fun addTransferListener(transferListener: TransferListener) {
      cached.addTransferListener(transferListener)
      plain.addTransferListener(transferListener)
    }

    override fun open(dataSpec: DataSpec): Long {
      work = PlayerCache.beginPlayer(store, key, made)
      val source = if (work != null) cached else plain
      opened = source
      return source.open(dataSpec)
    }

    override fun read(buffer: ByteArray, offset: Int, length: Int): Int =
        opened!!.read(buffer, offset, length)

    override fun getUri(): Uri? = opened?.uri

    override fun getResponseHeaders(): Map<String, List<String>> = opened?.responseHeaders ?: emptyMap()

    override fun close() {
      try {
        opened?.close()
      } finally {
        opened = null
        work?.let { PlayerCache.end(it) }
        work = null
      }
    }
  }

  /** Counts a player's request as a read of [store]; null when it is to read from upstream alone. */
  @Synchronized
  private fun beginPlayer(store: Store, key: String, made: Long): Work? {
    if (store !== current || made != epoch) return null
    return Work(store, key, method = false).also { store.work += it }
  }

  /** Counts a method of the channel as a read of [key] of the cache open now; null when none is. */
  @Synchronized
  private fun begin(key: String): Work? {
    val store = current ?: return null
    return Work(store, key, method = true).also { store.work += it }
  }

  /** Ends [work]: a mark a reader asked off meanwhile goes, a cache left goes with its last read. */
  @Synchronized
  private fun end(work: Work) {
    val store = work.store
    store.work.remove(work)
    if (work.stale && work.key in store.keepWanted && store.work.none { it.key == work.key && it.stale }) {
      lift(store, work.key)
    }
    if (store.retired && store.work.isEmpty()) release(store)
  }

  @Synchronized
  private fun release(store: Store) {
    if (store.released) return
    store.released = true
    retiring.remove(store)
    try {
      store.cache.release()
    } catch (e: Exception) {
      Log.w(TAG, "A cache left was not released: ${e.javaClass.simpleName}")
    }
  }

  /** [upstream] for [work]: stops at its next bytes once [work] is cancelled. */
  private fun upstreamOf(work: Work, timeoutMs: Int = TIMEOUT_MS): DataSource = Guarded(upstream(timeoutMs), work)

  private class Guarded(private val inner: DataSource, private val work: Work) : DataSource by inner {
    override fun open(dataSpec: DataSpec): Long {
      check()
      return inner.open(dataSpec)
    }

    override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
      check()
      return inner.read(buffer, offset, length)
    }

    // Not left to the delegation: Kotlin does not pass a default method of a Java interface on.
    override fun getResponseHeaders(): Map<String, List<String>> = inner.responseHeaders

    private fun check() {
      if (work.cancelled) throw InterruptedIOException("the cache was cleared or left")
    }
  }

  fun attach(context: Context, messenger: BinaryMessenger) {
    MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
      val reads =
          call.method == "fill" ||
              call.method == "picture" ||
              (call.method in setOf("save", "read") && call.argument<String>("url") != null)
      (if (reads) net else io).execute {
        val answer =
            try {
              Result.success(handle(context, call))
            } catch (e: Throwable) {
              // Not an exception alone: an error left to the thread would end the app, and a
              // method that runs out of memory - a large frame, a long read - is worth an answer.
              Log.w(TAG, "A method of the cache failed: ${e.javaClass.simpleName}")
              Result.failure(e)
            }
        main.post {
          answer.fold(
              { result.success(it) },
              { result.error("player_cache", it.javaClass.simpleName, null) })
        }
      }
    }
  }

  fun detach(messenger: BinaryMessenger) {
    MethodChannel(messenger, CHANNEL).setMethodCallHandler(null)
  }

  @VisibleForTesting
  internal fun handle(context: Context, call: MethodCall): Any? =
      when (call.method) {
        "open" ->
            open(
                context,
                call.argument<String>("directory")!!,
                (call.argument<Number>("maxBytes")!!).toLong())
        "state" -> state(call.argument<String>("key")!!)
        "fill" ->
            fill(
                call.argument<String>("key")!!,
                call.argument<String>("url")!!,
                (call.argument<Number>("position") ?: 0).toLong(),
                call.argument<Number>("length")?.toLong() ?: C.LENGTH_UNSET.toLong())
        "save" ->
            save(call.argument<String>("key")!!, call.argument<String>("path")!!, call.argument("url"))
        "read" ->
            read(
                call.argument<String>("key")!!,
                call.argument("url"),
                (call.argument<Number>("position") ?: 0).toLong(),
                (call.argument<Number>("length")!!).toLong())
        "picture" ->
            picture(
                call.argument<String>("key")!!,
                call.argument("url"),
                call.argument<String>("path")!!,
                (call.argument<Number>("maxSide") ?: 0).toInt(),
                (call.argument<Number>("timeMs") ?: 0).toLong())
        "complete" -> complete()
        "forget" -> forget(call.argument<List<String>>("keys")!!)
        "clear" -> clear()
        else -> throw UnsupportedOperationException()
      }

  /**
   * Opens the cache in [path], bounded by [maxBytes]: past it the pieces used longest ago go. The
   * same folder again keeps the cache open; another one - another account - leaves the first, which
   * is released once the reads still running on it end: a player of it goes on from upstream, and a
   * method of the channel stops.
   */
  @Synchronized
  private fun open(context: Context, path: String, maxBytes: Long): Boolean {
    val wanted = File(path)
    current?.let { open ->
      if (open.folder == wanted) {
        heal(open)
        return true
      }
      retire(open)
    }
    current = null
    // Back to a folder whose cache still waits for its reads: Media3 lets one cache use a folder.
    val left = retiring.firstOrNull { it.folder == wanted }
    if (left != null) {
      retiring.remove(left)
      left.retired = false
      current = left
      heal(left)
      return true
    }
    current =
        Store(
            SimpleCache(
                wanted,
                LeastRecentlyUsedCacheEvictor(maxBytes),
                StandaloneDatabaseProvider(context.applicationContext)),
            wanted)
    return true
  }

  @Synchronized
  private fun retire(store: Store) {
    epoch++
    store.retired = true
    for (work in store.work) {
      work.stale = true
      if (work.method) work.cancelled = true
    }
    if (store.work.isEmpty()) release(store) else retiring += store
  }

  /**
   * Puts the open [store] right after its folder was emptied from outside: the pieces it counted
   * are gone, and so is its marker file, without which the next start would take the folder for a
   * new cache and delete every piece kept after this. The marker is made again with the same id, so
   * the index Media3 keeps of the folder still applies to it.
   */
  @Synchronized
  private fun heal(store: Store) {
    val folder = store.folder
    val cache = store.cache
    val marker = File(folder, java.lang.Long.toString(cache.uid, 16) + UID_SUFFIX)
    if (marker.exists()) return
    try {
      for (key in cache.keys.toList()) cache.removeResource(key)
      folder.mkdirs()
      marker.createNewFile()
      Log.w(TAG, "The cache folder was emptied from outside; its marker was made again")
    } catch (e: Exception) {
      Log.w(TAG, "The cache folder was not put right: ${e.javaClass.simpleName}")
    }
  }

  /**
   * How long the content of [key] is and how many of its bytes are cached; the length is -1 while
   * no response has told it.
   */
  private fun state(key: String): Map<String, Long> {
    val cache = cache ?: return mapOf("length" to -1L, "cached" to 0L)
    val length = ContentMetadata.getContentLength(cache.getContentMetadata(key))
    val cached = if (length == C.LENGTH_UNSET.toLong()) 0L else cache.getCachedBytes(key, 0, length)
    return mapOf("length" to length, "cached" to cached)
  }

  /**
   * Reads into the cache under [key] the parts of the range [position], [length] of [url] that it
   * does not hold yet, each by a request of its own range; what is cached is not asked again. The
   * same way a player fills it, so the content can be kept whole even when the player skipped some
   * bytes of it - a gap between two boxes of the file it had no use for - or loaded ahead of
   * playing. Answers whether the cache holds the whole range afterwards: a range a player is
   * loading now is locked by Media3, and its bytes pass by the cache; a range dropped while it was
   * read is not held either.
   */
  private fun fill(key: String, url: String, position: Long, length: Long): Boolean {
    val work = begin(key) ?: return false
    try {
      val cache = work.store.cache
      keep(work.store, key)
      val spec =
          DataSpec.Builder()
              .setUri(Uri.parse(url))
              .setKey(key)
              .setPosition(position)
              .setLength(length)
              .build()
      try {
        CacheWriter(CacheDataSource(cache, upstreamOf(work)), spec, null, null).cache()
      } catch (e: Exception) {
        // The type alone: the message of an HTTP failure names the URL, whose query is the access.
        Log.w(TAG, "The cache was not filled: ${e.javaClass.simpleName}")
        return false
      }
      return holds(work, position, length)
    } finally {
      end(work)
    }
  }

  /** Whether the cache holds every byte of the range [position], [length] that [work] filled. */
  @Synchronized
  private fun holds(work: Work, position: Long, length: Long): Boolean {
    if (work.stale) return false
    val cache = work.store.cache
    val total = ContentMetadata.getContentLength(cache.getContentMetadata(work.key))
    val end =
        when {
          length == C.LENGTH_UNSET.toLong() && total == C.LENGTH_UNSET.toLong() -> return false
          length == C.LENGTH_UNSET.toLong() -> total
          total == C.LENGTH_UNSET.toLong() -> position + length
          else -> minOf(position + length, total)
        }
    return end <= position || cache.isCached(work.key, position, end - position)
  }

  /**
   * Writes the content of [key] into [path], and answers whether all of it was written.
   *
   * Without [url] nothing is read from the network: only content the cache holds whole is written,
   * and a piece missing on the way - removed from outside since it was counted - fails the write.
   * With [url], what the cache lacks is read from it on the way, by the ranges that are missing,
   * and kept in the cache as a player's reads are. A range a player is loading now is locked by
   * Media3; it is read from [url] for the file without being kept a second time, rather than
   * waiting for the player, which holds it for as long as it is paused. The length has to be known
   * from an earlier response. A clear, or another folder opened, while it runs fails it. On any
   * failure [path] is removed.
   */
  private fun save(key: String, path: String, url: String?): Boolean {
    val work = if (url == null) null else begin(key) ?: return false
    try {
      val store = work?.store ?: synchronized(this) { current } ?: return false
      val cache = store.cache
      val length = ContentMetadata.getContentLength(cache.getContentMetadata(key))
      if (length == C.LENGTH_UNSET.toLong()) return false
      if (url == null && !cache.isCached(key, 0, length)) return false
      if (work != null) keep(store, key)

      val target = File(path)
      val source =
          if (work == null) {
            // No upstream: a read that would need the network fails instead.
            CacheDataSource(cache, null)
          } else {
            CacheDataSource(cache, upstreamOf(work), CacheDataSource.FLAG_IGNORE_CACHE_ON_ERROR)
          }
      val uri = if (url == null) Uri.EMPTY else Uri.parse(url)
      try {
        source.open(DataSpec.Builder().setUri(uri).setKey(key).setPosition(0).setLength(length).build())
        var written = 0L
        FileOutputStream(target).use { out ->
          val buffer = ByteArray(64 * 1024)
          while (true) {
            if (work?.cancelled == true) throw InterruptedIOException("the cache was cleared or left")
            val read = source.read(buffer, 0, buffer.size)
            if (read == C.RESULT_END_OF_INPUT) break
            out.write(buffer, 0, read)
            written += read
          }
          out.fd.sync()
        }
        if (written != length || work?.cancelled == true) {
          target.delete()
          return false
        }
        return true
      } catch (e: Exception) {
        // The type alone: the message of an HTTP failure names the URL, whose query is the access.
        Log.w(TAG, "The cached content was not written out: ${e.javaClass.simpleName}")
        target.delete()
        return false
      } finally {
        try {
          source.close()
        } catch (e: Exception) {
          Log.w(TAG, "A read of the cache did not close: ${e.javaClass.simpleName}")
        }
      }
    } finally {
      work?.let { end(it) }
    }
  }

  /**
   * The bytes of the content of [key] from [position], [length] of them, or fewer where the content
   * ends; at most [MAX_READ]. With [url], what the cache lacks is read from it by its range and
   * kept, as a player's reads are; while no response has told the length of the content, it is
   * taken from the answer's `Content-Range` and kept. Without [url] only what is kept is read, and
   * null answers bytes that are not all kept. A failure of the network throws.
   */
  private fun read(key: String, url: String?, position: Long, length: Long): ByteArray? {
    // Checked before anything is allocated for it.
    require(position >= 0 && length >= 0 && length <= MAX_READ) { "position or length out of range" }
    val work = if (url == null) null else begin(key) ?: return null
    try {
      val store = work?.store ?: synchronized(this) { current } ?: return null
      return readBytes(store.cache, work, key, url, position, length.toInt())
    } finally {
      work?.let { end(it) }
    }
  }

  private fun readBytes(
      cache: SimpleCache,
      work: Work?,
      key: String,
      url: String?,
      position: Long,
      length: Int
  ): ByteArray? {
    if (work != null) keep(work.store, key)
    val total = ContentMetadata.getContentLength(cache.getContentMetadata(key))
    val known = total != C.LENGTH_UNSET.toLong()
    if (known && position >= total) return ByteArray(0)
    if (!known && work == null) return null
    val wanted = if (known) minOf(length.toLong(), total - position).toInt() else length
    val bytes = ByteArray(wanted)
    var done = 0
    val source =
        if (work == null) {
          CacheDataSource(cache, null)
        } else {
          CacheDataSource(cache, upstreamOf(work), CacheDataSource.FLAG_IGNORE_CACHE_ON_ERROR)
        }
    val uri = if (url == null) Uri.EMPTY else Uri.parse(url)
    try {
      // A range even while the length is not known: a request to the end would have the server
      // send far more than is read before it is broken off.
      source.open(
          DataSpec.Builder().setUri(uri).setKey(key).setPosition(position).setLength(wanted.toLong()).build())
      if (!known) learnLength(cache, key, source.responseHeaders)
      while (done < wanted) {
        val read = source.read(bytes, done, wanted - done)
        if (read == C.RESULT_END_OF_INPUT) break
        done += read
      }
    } catch (e: java.io.IOException) {
      if (work == null) return null
      // The type alone: the message of an HTTP failure names the URL, whose query is the access.
      Log.w(TAG, "The content was not read: ${e.javaClass.simpleName}")
      throw e
    } finally {
      try {
        source.close()
      } catch (e: Exception) {
        Log.w(TAG, "A read of the cache did not close: ${e.javaClass.simpleName}")
      }
    }
    return if (done == wanted) bytes else bytes.copyOf(done)
  }

  /**
   * Keeps the length of the content of [key] stated by the headers of an answer to a range
   * request, `Content-Range: bytes <first>-<last>/<length>`: Media3 keeps it only from a request
   * made to the end.
   */
  private fun learnLength(cache: SimpleCache, key: String, headers: Map<String, List<String>>) {
    val range =
        headers.entries.firstOrNull { it.key.equals("Content-Range", ignoreCase = true) }?.value?.firstOrNull()
    val length = range?.let { contentRangeLength(it) } ?: return
    val mutations = ContentMetadataMutations()
    ContentMetadataMutations.setContentLength(mutations, length)
    cache.applyContentMetadataMutations(key, mutations)
  }

  /** The length a `Content-Range` header states; null when it states none. */
  @VisibleForTesting
  internal fun contentRangeLength(header: String): Long? =
      Regex("""^\s*bytes\s+\d+-\d+/(\d+)\s*$""", RegexOption.IGNORE_CASE)
          .find(header)
          ?.groupValues
          ?.get(1)
          ?.toLongOrNull()

  /**
   * Writes a still picture of the content of [key] - the frame of a video at [timeMs] - as a JPEG
   * into [path], its longest side at most [maxSide] (0: as it is), and answers its size and the
   * content's length in time. The platform's retriever reads through the cache: what is kept is
   * read from the device, and with [url] what is not is read from it and kept, so the bytes the
   * picture needed are not fetched again by a player. Null when the content has no picture there;
   * a failure to read it throws, as it may pass.
   */
  private fun picture(key: String, url: String?, path: String, maxSide: Int, timeMs: Long): Map<String, Any?>? {
    val work = begin(key) ?: throw IllegalStateException("the cache is not open")
    try {
      val cache = work.store.cache
      val reads = if (url == null) null else work
      if (reads != null) keep(work.store, key)
      var length = ContentMetadata.getContentLength(cache.getContentMetadata(key))
      if (length == C.LENGTH_UNSET.toLong()) {
        if (reads == null) throw java.io.IOException("the length of the content is not known")
        // One byte from the start: its answer tells the length.
        readBytes(cache, reads, key, url, 0, 1)
        length = ContentMetadata.getContentLength(cache.getContentMetadata(key))
        if (length == C.LENGTH_UNSET.toLong()) throw java.io.IOException("the length of the content is not known")
      }
      val taken =
          try {
            PlayerCachePicture.take(cache, key, url, length, path, maxSide, timeMs) { timeoutMs ->
              upstreamOf(work, timeoutMs)
            }
          } catch (e: java.io.IOException) {
            Log.w(TAG, "No picture was taken: ${e.javaClass.simpleName}")
            throw e
          } ?: return null
      return mapOf("width" to taken.width, "height" to taken.height, "durationMs" to taken.durationMs)
    } finally {
      end(work)
    }
  }

  /** The keys whose content the cache holds whole: each can be written out with no request. */
  private fun complete(): List<String> {
    val cache = cache ?: return emptyList()
    return cache.keys.filter { key ->
      val length = ContentMetadata.getContentLength(cache.getContentMetadata(key))
      length != C.LENGTH_UNSET.toLong() && cache.isCached(key, 0, length)
    }
  }

  /**
   * Where what the cache lacks is read from, waiting at most the given milliseconds to connect and
   * for each next bytes: the network, or a stand-in in a test.
   */
  @VisibleForTesting
  internal var upstream: (Int) -> DataSource = { timeoutMs ->
    DefaultHttpDataSource.Factory()
        .setAllowCrossProtocolRedirects(true)
        .setConnectTimeoutMs(timeoutMs)
        .setReadTimeoutMs(timeoutMs)
        .setTransferListener(requests)
        .createDataSource()
  }

  /** Tells each request this cache makes of the network by its range: offsets only, no link. */
  private val requests =
      object : TransferListener {
        override fun onTransferInitializing(source: DataSource, dataSpec: DataSpec, isNetwork: Boolean) {}

        override fun onTransferStart(source: DataSource, dataSpec: DataSpec, isNetwork: Boolean) {
          if (isNetwork) Log.d(TAG, "A request from byte ${dataSpec.position}, ${dataSpec.length} bytes long")
        }

        override fun onBytesTransferred(
            source: DataSource,
            dataSpec: DataSpec,
            isNetwork: Boolean,
            bytesTransferred: Int
        ) {}

        override fun onTransferEnd(source: DataSource, dataSpec: DataSpec, isNetwork: Boolean) {}
      }

  /**
   * Drops what is kept under [keys], and what a read running now - a player closing, a fill - still
   * writes for them; a new reader of a key keeps it again.
   */
  private fun forget(keys: List<String>): Any? {
    val store =
        synchronized(this) {
          val store = current ?: return null
          for (key in keys) {
            for (work in store.work) if (work.key == key) work.stale = true
            store.keepWanted.remove(key)
            drop(store, key)
          }
          store
        }
    // Marked first, so a piece committed between the two goes too; removed outside the lock, which
    // a player being made on the main thread takes.
    for (key in keys) store.cache.removeResource(key)
    return null
  }

  /** Marks [key] dropped in [store]: whatever is written for it from now on goes. */
  @Synchronized
  private fun drop(store: Store, key: String) {
    if (store.dropped.containsKey(key)) return
    val listener =
        object : Cache.Listener {
          override fun onSpanAdded(cache: Cache, span: CacheSpan) {
            // Not here, inside the cache's own call: Media3 tells the evictor of the piece only
            // after its listeners, so a piece removed now would be counted by the evictor though
            // it is gone, and the next eviction would try to remove it for ever.
            val listener = this
            io.execute {
              synchronized(this@PlayerCache) {
                if (store.dropped[key] === listener && !store.released) store.cache.removeResource(key)
              }
            }
          }

          override fun onSpanRemoved(cache: Cache, span: CacheSpan) {}

          override fun onSpanTouched(cache: Cache, oldSpan: CacheSpan, newSpan: CacheSpan) {}
        }
    store.cache.addListener(key, listener)
    store.dropped[key] = listener
  }

  /**
   * Takes the mark of a dropped [key] off: it is read again, and what is read is kept. While a read
   * that ran when it was dropped still runs, the mark stays until that read ends, so what it writes
   * still goes.
   */
  @Synchronized
  private fun keep(store: Store, key: String) {
    if (store.work.any { it.key == key && it.stale }) {
      if (store.dropped.containsKey(key)) store.keepWanted += key
      return
    }
    lift(store, key)
  }

  @Synchronized
  private fun lift(store: Store, key: String) {
    store.keepWanted.remove(key)
    val listener = store.dropped.remove(key) ?: return
    // What came while it was marked was to go; a removal scheduled for it may not have run yet.
    store.cache.removeResource(key)
    store.cache.removeListener(key, listener)
  }

  /**
   * Drops every key through the cache itself, so its index and its folder agree; the folder and the
   * marker file stay, and the cache stays open. A method of the channel running meanwhile stops and
   * answers that it failed; a player reading meanwhile goes on from upstream, and nothing either
   * writes afterwards is kept.
   */
  private fun clear(): Any? {
    val store =
        synchronized(this) {
          val store = current ?: return null
          epoch++
          for (work in store.work) {
            work.stale = true
            if (work.method) work.cancelled = true
            drop(store, work.key)
          }
          store
        }
    for (key in store.cache.keys.toList()) store.cache.removeResource(key)
    return null
  }
}
