package com.openminis.app.agent

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * [FEAT-261107-02] (OpenMinis#499) SOUL body limit: one token rule on all three
 * platforms (iOS SoulStore.tokenCount, Windows chat::soul::token_count) and a
 * TEMPORARY 3000 cap. Replaces the earlier 1600 Chinese characters / 1000
 * English words rule. An over-limit body is not loaded at all.
 */
class SoulBodyLimitTest {

    /** src/shared/test-vectors/soul_token_count.json - the unit tests run in app/. */
    private fun vectors(): JSONObject {
        val candidates = listOf("../../shared", "../../../shared", "../shared")
            .map { File(it, "test-vectors/soul_token_count.json") }
        val file = candidates.firstOrNull { it.exists() }
            ?: error("shared vectors not found from ${File(".").absolutePath}")
        return JSONObject(file.readText())
    }

    @Test
    fun capIsTheTemporary3000() {
        assertEquals(3000, SoulStore.BODY_TOKEN_LIMIT)
    }

    @Test
    fun tokenCountMatchesTheSharedVectors() {
        val v = vectors()
        assertEquals(SoulStore.BODY_TOKEN_LIMIT, v.getInt("limit"))
        val cases = v.getJSONArray("cases")
        assertTrue(cases.length() >= 10)
        for (i in 0 until cases.length()) {
            val c = cases.getJSONObject(i)
            assertEquals(c.getString("name"), c.getInt("tokens"), SoulStore.tokenCount(c.getString("text")))
        }
    }

    @Test
    fun boundaryAt3000() {
        assertFalse(SoulStore.isOverLimit("汉".repeat(3000)).isOverLimit)
        assertEquals(SoulBodyLimitCheck.OverLimit(3001, 3000), SoulStore.isOverLimit("汉".repeat(3001)))
        assertFalse(SoulStore.isOverLimit(List(3000) { "word" }.joinToString(" ")).isOverLimit)
        assertEquals(
            SoulBodyLimitCheck.OverLimit(3001, 3000),
            SoulStore.isOverLimit(List(3001) { "word" }.joinToString(" ")),
        )
        // Surrounding whitespace is trimmed before counting.
        assertFalse(SoulStore.isOverLimit("\n  " + "汉".repeat(3000) + " \t\n").isOverLimit)
    }

    @Test
    fun mixedTextAddsBothKinds() {
        // CJK glyphs and words add up: 2000 + 1001 = 3001 tokens.
        val body = "汉".repeat(2000) + " " + List(1001) { "w" }.joinToString(" ")
        assertEquals(3001, SoulStore.tokenCount(body))
        assertTrue(SoulStore.isOverLimit(body).isOverLimit)
    }

    @Test
    fun smallAndEmptyBodiesUnchanged() {
        assertEquals(SoulBodyLimitCheck.Ok, SoulStore.isOverLimit(""))
        assertEquals(SoulBodyLimitCheck.Ok, SoulStore.isOverLimit("   \n"))
        assertEquals(SoulBodyLimitCheck.Ok, SoulStore.isOverLimit("Be concise and kind."))
    }
}
