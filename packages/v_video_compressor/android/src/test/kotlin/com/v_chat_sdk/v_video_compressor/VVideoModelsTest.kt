package com.v_chat_sdk.v_video_compressor

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/*
 * Unit tests for Kotlin-side channel model compatibility.
 *
 * Once you have built the plugin's example app, you can run these tests from the command
 * line by running `./gradlew testDebugUnitTest` in the `example/android/` directory, or
 * you can run them directly from IDEs that support JUnit such as Android Studio.
 */

internal class VVideoModelsTest {
  @Test
  fun compressionConfig_preservesFallbackDefaultAndExplicitOptOut() {
    val legacyConfig = VVideoCompressionConfig.fromMap(mapOf("quality" to "MEDIUM"))
    val codecConversionConfig = VVideoCompressionConfig.fromMap(
      mapOf(
        "quality" to "MEDIUM",
        "fallbackToOriginalIfNotSmaller" to false
      )
    )

    assertTrue(legacyConfig.fallbackToOriginalIfNotSmaller)
    assertFalse(codecConversionConfig.fallbackToOriginalIfNotSmaller)
  }

  @Test
  fun compressionConfig_keepsFastStartByDefaultAndReadsOptOut() {
    val defaultConfig = VVideoCompressionConfig.fromMap(mapOf("quality" to "MEDIUM"))
    val smallFileConfig = VVideoCompressionConfig.fromMap(
      mapOf(
        "quality" to "MEDIUM",
        "useFastStart" to false
      )
    )

    assertTrue(defaultConfig.useFastStart)
    assertFalse(smallFileConfig.useFastStart)
  }

  @Test
  fun thumbnailResult_sendsVideoFieldsOnlyWhenRead() {
    val local = VVideoThumbnailResult("/t.jpg", 200, 112, 1000, VThumbnailFormat.JPEG, 0)
    val remote = local.copy(videoDurationMs = 61_000, videoWidth = 1080, videoHeight = 1920)

    assertEquals(
      setOf("thumbnailPath", "width", "height", "fileSizeBytes", "format", "timeMs"),
      local.toMap().keys
    )
    assertEquals(61_000L, remote.toMap()["videoDurationMs"])
    assertEquals(1080, remote.toMap()["videoWidth"])
    assertEquals(1920, remote.toMap()["videoHeight"])
  }

  @Test
  fun displaySize_swapsSidesForQuarterTurns() {
    assertEquals(Pair(1080, 1920), VVideoCompressionEngine.displaySize(1920, 1080, 90))
    assertEquals(Pair(1080, 1920), VVideoCompressionEngine.displaySize(1920, 1080, 270))
    assertEquals(Pair(1920, 1080), VVideoCompressionEngine.displaySize(1920, 1080, 180))
    assertEquals(Pair(1920, 1080), VVideoCompressionEngine.displaySize(1920, 1080, 0))
  }
}
