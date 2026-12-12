package com.openminis.app.usage

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261029-07] GH #504: Azure Responses (GPT-5.6+ / GPT-6) reports the cache
 * write inside input_tokens as input_tokens_details.cache_write_tokens. Kept out
 * of the shared vectors file, which is not in git yet.
 */
class ResponsesCacheWriteTest {

    private fun parse(json: String) = ProviderUsageParser.openAIResponses(JSONObject(json))

    @Test fun `an Azure write request takes the write out of the input`() {
        val c = parse("""{"input_tokens":2963,"output_tokens":5,"input_tokens_details":{"cached_tokens":0,"cache_write_tokens":2960}}""")
        assertEquals(3L, c.input)
        assertEquals(0L, c.cacheRead)
        assertEquals(2960L, c.cacheWrite)
        assertTrue(c.cacheKeyPresent)
        assertEquals(2963L, c.contextTokens)
    }

    @Test fun `an Azure hit request splits read and write`() {
        val c = parse("""{"input_tokens":2963,"output_tokens":5,"input_tokens_details":{"cached_tokens":2948,"cache_write_tokens":12}}""")
        assertEquals(3L, c.input)
        assertEquals(2948L, c.cacheRead)
        assertEquals(12L, c.cacheWrite)
    }

    @Test fun `without a write field the old rule stands`() {
        val c = parse("""{"input_tokens":1000,"output_tokens":5,"input_tokens_details":{"cached_tokens":600}}""")
        assertEquals(400L, c.input)
        assertEquals(600L, c.cacheRead)
        assertNull(c.cacheWrite)
    }

    @Test fun `a write alone marks the cache as reported`() {
        val c = parse("""{"input_tokens":100,"input_tokens_details":{"cache_write_tokens":100}}""")
        assertEquals(0L, c.input)
        assertEquals(100L, c.cacheWrite)
        assertTrue(c.cacheKeyPresent)
    }
}
