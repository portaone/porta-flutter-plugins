package com.v_chat_sdk.v_video_compressor

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull

internal class VVideoAudioSettingsTest {
    @Test
    fun channelMixingMatrix_mixesAnyLayoutToMonoAtEqualGain() {
        val stereo = assertNotNull(VVideoAudioSettings.channelMixingMatrix(2, 1))
        assertEquals(2, stereo.inputChannelCount)
        assertEquals(1, stereo.outputChannelCount)
        assertEquals(0.5f, stereo.getMixingCoefficient(0, 0))
        assertEquals(0.5f, stereo.getMixingCoefficient(1, 0))

        val surround = assertNotNull(VVideoAudioSettings.channelMixingMatrix(6, 1))
        (0 until 6).forEach { assertEquals(1f / 6, surround.getMixingCoefficient(it, 0)) }
    }

    @Test
    fun channelMixingMatrix_upmixesMonoToStereo() {
        val matrix = assertNotNull(VVideoAudioSettings.channelMixingMatrix(1, 2))
        assertEquals(1f, matrix.getMixingCoefficient(0, 0))
        assertEquals(1f, matrix.getMixingCoefficient(0, 1))
    }

    @Test
    fun channelMixingMatrix_isAbsentWhenNoMixIsNeededOrKnown() {
        assertNull(VVideoAudioSettings.channelMixingMatrix(2, 2))
        assertNull(VVideoAudioSettings.channelMixingMatrix(6, 2))
        assertNull(VVideoAudioSettings.channelMixingMatrix(2, 6))
        assertNull(VVideoAudioSettings.channelMixingMatrix(0, 1))
        assertNull(VVideoAudioSettings.channelMixingMatrix(2, 0))
    }
}
