package com.v_chat_sdk.v_video_compressor

import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.Metadata
import androidx.media3.common.MimeTypes
import androidx.media3.common.util.UnstableApi
import androidx.media3.container.Mp4OrientationData
import androidx.media3.muxer.BufferInfo
import androidx.media3.muxer.Mp4Muxer
import androidx.media3.muxer.Muxer
import androidx.media3.muxer.MuxerException
import androidx.media3.muxer.MuxerUtil
import androidx.media3.transformer.InAppMp4Muxer
import com.google.common.collect.ImmutableList
import java.io.FileNotFoundException
import java.io.FileOutputStream
import java.nio.ByteBuffer

/**
 * Media3's in-app MP4 writer without fast start: the `moov` box is written after the media
 * data and no space is reserved for it.
 *
 * [InAppMp4Muxer] always attempts streamable output, which reserves 400000 bytes after `ftyp`
 * for `moov` and leaves what `moov` does not use as a `free` box. That suits files meant to
 * play while they download, but it is most of a small file such as an MMS attachment.
 * [InAppMp4Muxer] does not expose the switch, so this does what it does on top of [Mp4Muxer]
 * with streamable output turned off: the video orientation is written, and metadata entries
 * the muxer supports are kept until the file is closed.
 */
@UnstableApi
internal class VVideoMp4MuxerFactory : Muxer.Factory {
    override fun create(path: String): Muxer {
        val outputStream = try {
            FileOutputStream(path)
        } catch (e: FileNotFoundException) {
            throw MuxerException("Error creating file output stream", e)
        }
        val muxer = Mp4Muxer.Builder(outputStream)
            .setAttemptStreamableOutputEnabled(false)
            .build()
        return VVideoMp4Muxer(muxer)
    }

    override fun getSupportedSampleMimeTypes(trackType: Int): ImmutableList<String> =
        when (trackType) {
            C.TRACK_TYPE_VIDEO -> Mp4Muxer.SUPPORTED_VIDEO_SAMPLE_MIME_TYPES
            C.TRACK_TYPE_AUDIO -> Mp4Muxer.SUPPORTED_AUDIO_SAMPLE_MIME_TYPES
            else -> ImmutableList.of()
        }

    override fun supportsWritingNegativeTimestampsInEditList(): Boolean = true
}

@UnstableApi
private class VVideoMp4Muxer(private val muxer: Mp4Muxer) : Muxer {
    private val metadataEntries = LinkedHashSet<Metadata.Entry>()

    override fun addTrack(format: Format): Int {
        val trackId = muxer.addTrack(format)
        if (MimeTypes.isVideo(format.sampleMimeType)) {
            muxer.addMetadataEntry(Mp4OrientationData(format.rotationDegrees))
        }
        return trackId
    }

    override fun writeSampleData(trackId: Int, data: ByteBuffer, bufferInfo: BufferInfo) {
        muxer.writeSampleData(trackId, data, bufferInfo)
    }

    override fun addMetadataEntry(metadataEntry: Metadata.Entry) {
        if (MuxerUtil.isMetadataSupported(metadataEntry)) {
            metadataEntries.add(metadataEntry)
        }
    }

    override fun close() {
        metadataEntries.forEach(muxer::addMetadataEntry)
        muxer.close()
    }
}
