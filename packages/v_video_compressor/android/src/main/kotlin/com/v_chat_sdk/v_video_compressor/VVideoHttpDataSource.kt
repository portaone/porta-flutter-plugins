package com.v_chat_sdk.v_video_compressor

import android.media.MediaDataSource
import android.os.Build
import android.util.Log
import androidx.annotation.RequiresApi
import java.io.IOException
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.URL

/** Pure arithmetic of the block cache and the parsing of range answers. */
internal object VVideoByteRanges {
    /** A span of whole blocks: [firstBlock, lastBlock], both included. */
    data class Blocks(val firstBlock: Long, val lastBlock: Long)

    /**
     * The whole blocks that hold [size] bytes from [position], at least [minBlocks] of them
     * and at most [maxBlocks] (a longer read gets the rest by a later request), none past
     * [totalSize] when it is known.
     */
    fun blocksFor(
        position: Long,
        size: Int,
        blockSize: Int,
        totalSize: Long,
        maxBlocks: Int,
        minBlocks: Int = 1
    ): Blocks {
        require(position >= 0 && size > 0 && blockSize > 0 && maxBlocks > 0 && minBlocks > 0)
        val first = position / blockSize
        var last = maxOf((position + size - 1) / blockSize, first + minBlocks - 1)
        last = minOf(last, first + maxBlocks - 1)
        if (totalSize > 0) last = minOf(last, (totalSize - 1) / blockSize)
        return Blocks(first, maxOf(first, last))
    }

    /**
     * How many blocks the next request takes: twice the last one, up to [maxBlocks], when it
     * goes on where the last one ended (the extractor reads on through a frame); else one.
     */
    fun nextRun(sequential: Boolean, lastRun: Int, maxBlocks: Int): Int =
        if (sequential) minOf(lastRun * 2, maxBlocks) else 1

    /** The byte range of a span of blocks, as "first-last" of a Range header, both included. */
    fun byteRange(blocks: Blocks, blockSize: Int, totalSize: Long): LongRange {
        val start = blocks.firstBlock * blockSize
        var end = (blocks.lastBlock + 1) * blockSize - 1
        if (totalSize > 0) end = minOf(end, totalSize - 1)
        return start..end
    }

    /** What a Content-Range answer states. [total] is -1 when the server gives "*". */
    data class ContentRange(val start: Long, val end: Long, val total: Long)

    /** Parses "bytes 0-65535/22532209", or a total of "*"; null when it is not that shape. */
    fun parseContentRange(header: String?): ContentRange? {
        val match = Regex("""^\s*bytes\s+(\d+)-(\d+)/(\d+|\*)\s*$""", RegexOption.IGNORE_CASE)
            .find(header ?: return null) ?: return null
        val start = match.groupValues[1].toLongOrNull() ?: return null
        val end = match.groupValues[2].toLongOrNull() ?: return null
        val total = match.groupValues[3].let { if (it == "*") -1L else it.toLongOrNull() ?: return null }
        if (end < start || (total >= 0 && end >= total)) return null
        return ContentRange(start, end, total)
    }
}

/**
 * The bytes of a video at an http or https link for `MediaMetadataRetriever`, read by range
 * requests of whole blocks, so the retriever reads what the extractor asks for and nothing
 * ahead, and the system never sees the link (its media service logs a link it cannot open).
 *
 * - A read the cache cannot answer becomes one GET of whole blocks: one block, or twice as
 *   many as the last request (up to [MAX_BLOCKS_PER_REQUEST]) when it goes on where that one
 *   ended; the last [MAX_CACHED_BLOCKS] blocks are kept.
 * - A server that does not honour `Range` (200 with a body longer than the block asked) is a
 *   failure: the answer is dropped after its headers, never read whole.
 * - Redirects are followed as `HttpURLConnection` follows them by default: within the same
 *   protocol only; an http to https one (or back) is a 3xx answer, so a failure. Later
 *   requests go straight to where the first one was redirected.
 * - [abort] (also [close]) disconnects the request in flight: a read stuck on a silent
 *   server ends at once, and every later read answers end of stream.
 * - Never logs the link, nor an exception's message, which may quote it.
 */
@RequiresApi(Build.VERSION_CODES.M)
internal class VVideoHttpDataSource(private val url: String) : MediaDataSource() {
    companion object {
        private const val LOG_TAG = "VVideoCompressor"

        /**
         * 64 KiB: the system reads a source in pieces of 2 KiB (through a small cache of its own)
         * and at most 64 KiB, mostly in order: `moov` (15 to 250 KB in the samples) and then the
         * key frame (up to about 1 MB at 10 Mbit/s 1080p). One block holds a box walk; a run
         * through a frame doubles the request up to [MAX_BLOCKS_PER_REQUEST] blocks (256 KiB),
         * so a 1 MB frame takes 6 requests, and at most 256 KiB past the end is fetched.
         */
        const val BLOCK_SIZE = 64 * 1024
        const val MAX_BLOCKS_PER_REQUEST = 4
        const val MAX_CACHED_BLOCKS = 48
        const val CONNECT_TIMEOUT_MS = 8_000
        const val READ_TIMEOUT_MS = 8_000
    }

    private val cache = object : LinkedHashMap<Long, ByteArray>(16, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<Long, ByteArray>?) =
            size > MAX_CACHED_BLOCKS
    }
    private val lock = Any()
    @Volatile private var aborted = false
    @Volatile private var current: HttpURLConnection? = null
    private var totalSize = -1L
    // Where the first request was redirected to, if it was: later requests go there.
    @Volatile private var target: URL? = null
    private var nextSequentialBlock = -1L
    private var lastRun = 1

    /** Requests made and bytes received: for the caller's measurements. */
    @Volatile var requests = 0
        private set
    @Volatile var bytesReceived = 0L
        private set

    /**
     * Fetches the first block and learns the file's size. Throws [IOException] when the link
     * answers an error or does not honour `Range`; done before the retriever sees the source.
     */
    fun open() {
        synchronized(lock) {
            fetch(VVideoByteRanges.Blocks(0, 0))
        }
    }

    override fun getSize(): Long = totalSize

    override fun readAt(position: Long, buffer: ByteArray, offset: Int, size: Int): Int {
        if (size <= 0) return 0
        synchronized(lock) {
            if (aborted) return -1
            if (totalSize >= 0 && position >= totalSize) return -1
            var copied = 0
            try {
                while (copied < size) {
                    val at = position + copied
                    if (totalSize >= 0 && at >= totalSize) break
                    val index = at / BLOCK_SIZE
                    val block = cache[index] ?: run {
                        lastRun = VVideoByteRanges.nextRun(index == nextSequentialBlock, lastRun, MAX_BLOCKS_PER_REQUEST)
                        fetch(
                            VVideoByteRanges.blocksFor(
                                at, size - copied, BLOCK_SIZE, totalSize, MAX_BLOCKS_PER_REQUEST, lastRun
                            )
                        )
                        cache[index]
                    } ?: break
                    val inBlock = (at - index * BLOCK_SIZE).toInt()
                    if (inBlock >= block.size) break
                    val count = minOf(block.size - inBlock, size - copied)
                    System.arraycopy(block, inBlock, buffer, offset + copied, count)
                    copied += count
                }
            } catch (e: IOException) {
                if (!aborted) Log.w(LOG_TAG, "A range request of a link failed: ${e.javaClass.simpleName}")
                if (copied == 0) return -1
            }
            return if (copied == 0) -1 else copied
        }
    }

    /** Disconnects the request in flight; every later read answers end of stream. */
    fun abort() {
        aborted = true
        current?.disconnect()
    }

    override fun close() {
        abort()
        synchronized(lock) { cache.clear() }
    }

    /** One GET of [blocks], stored in the cache block by block. Called under [lock]. */
    private fun fetch(blocks: VVideoByteRanges.Blocks) {
        if (aborted) throw IOException("aborted")
        val range = VVideoByteRanges.byteRange(blocks, BLOCK_SIZE, totalSize)
        nextSequentialBlock = blocks.lastBlock + 1
        val connection = (target ?: URL(url)).openConnection() as HttpURLConnection
        current = connection
        if (aborted) {
            connection.disconnect()
            throw IOException("aborted")
        }
        var completed = false
        try {
            connection.connectTimeout = CONNECT_TIMEOUT_MS
            connection.readTimeout = READ_TIMEOUT_MS
            connection.setRequestProperty("Range", "bytes=${range.first}-${range.last}")
            // A compressed answer would not match the byte range.
            connection.setRequestProperty("Accept-Encoding", "identity")
            requests++
            val asked = range.last - range.first + 1
            val start: Long
            val length: Long
            when (val code = connection.responseCode) {
                HttpURLConnection.HTTP_PARTIAL -> {
                    val answer = VVideoByteRanges.parseContentRange(connection.getHeaderField("Content-Range"))
                        ?: throw IOException("no usable Content-Range")
                    if (answer.start != range.first) throw IOException("range not as asked")
                    if (answer.total >= 0) totalSize = answer.total
                    start = answer.start
                    length = answer.end - answer.start + 1
                }
                HttpURLConnection.HTTP_OK -> {
                    // Range ignored: usable only when the whole file is no longer than asked.
                    val whole = connection.getHeaderField("Content-Length")?.toLongOrNull() ?: -1L
                    if (range.first != 0L || whole < 0 || whole > asked) {
                        throw IOException("range not honoured")
                    }
                    totalSize = whole
                    start = 0
                    length = whole
                }
                else -> throw IOException("HTTP $code")
            }
            target = connection.url
            readBlocks(connection.inputStream, start, length)
            completed = true
        } finally {
            current = null
            // A request read to its end goes back to the connection pool; any other is cut.
            if (!completed) connection.disconnect()
        }
    }

    private fun readBlocks(input: InputStream, start: Long, length: Long) {
        input.use { stream ->
            var at = start
            val end = start + length
            while (at < end) {
                val index = at / BLOCK_SIZE
                val blockEnd = minOf((index + 1) * BLOCK_SIZE, end)
                val block = ByteArray((blockEnd - index * BLOCK_SIZE).toInt())
                var filled = (at - index * BLOCK_SIZE).toInt()
                while (filled < block.size) {
                    val read = stream.read(block, filled, block.size - filled)
                    if (read < 0) throw IOException("answer shorter than stated")
                    filled += read
                    bytesReceived += read
                }
                cache[index] = block
                at = blockEnd
            }
        }
    }
}
