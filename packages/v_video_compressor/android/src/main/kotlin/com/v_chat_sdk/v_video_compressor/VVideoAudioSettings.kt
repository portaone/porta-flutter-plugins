package com.v_chat_sdk.v_video_compressor

import androidx.media3.common.audio.ChannelMixingMatrix
import androidx.media3.common.util.UnstableApi

/**
 * Pure helpers for the audio track of an Android export.
 *
 * Media3 copies the source audio as it is unless something asks for a new encoding, so the
 * requested bitrate, channel count and sample rate take effect only when they are applied
 * explicitly. With none of them set the audio is passed through, as before.
 */
@UnstableApi
internal object VVideoAudioSettings {
    /**
     * Returns the matrix that mixes [inputChannels] into [outputChannels], or null when no mix
     * is needed or none is known: any layout down to mono (each channel at equal gain) and mono
     * up to stereo.
     */
    fun channelMixingMatrix(inputChannels: Int, outputChannels: Int): ChannelMixingMatrix? =
        when {
            inputChannels <= 0 || outputChannels <= 0 || inputChannels == outputChannels -> null
            outputChannels == 1 ->
                ChannelMixingMatrix(inputChannels, 1, FloatArray(inputChannels) { 1f / inputChannels })
            inputChannels == 1 && outputChannels == 2 ->
                ChannelMixingMatrix.createForConstantGain(1, 2)
            else -> null
        }
}
