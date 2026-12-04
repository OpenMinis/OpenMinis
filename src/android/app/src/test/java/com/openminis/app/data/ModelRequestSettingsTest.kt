package com.openminis.app.data

import org.junit.Assert.assertEquals
import org.junit.Test

class ModelRequestSettingsTest {

    @Test
    fun `missing and malformed values use default`() {
        assertEquals(3, ModelRequestSettings.resolve(null))
        assertEquals(3, ModelRequestSettings.resolve(""))
        assertEquals(3, ModelRequestSettings.resolve("many"))
        assertEquals(3, ModelRequestSettings.resolve("999999999999999999999999"))
    }

    @Test
    fun `valid boundary values are preserved`() {
        assertEquals(2, ModelRequestSettings.resolve("2"))
        assertEquals(999, ModelRequestSettings.resolve("999"))
        assertEquals(17, ModelRequestSettings.resolve(" 17 "))
    }

    @Test
    fun `out of range values use default without clamping to a different valid value`() {
        assertEquals(3, ModelRequestSettings.resolve("1"))
        assertEquals(3, ModelRequestSettings.resolve("1000"))
        assertEquals(2, ModelRequestSettings.MIN_CONCURRENCY)
        assertEquals(999, ModelRequestSettings.MAX_CONCURRENCY)
        assertEquals(3, ModelRequestSettings.DEFAULT_CONCURRENCY)
    }
}
