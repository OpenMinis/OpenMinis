package com.openminis.app.config

import com.openminis.app.config.collections.ProviderModelRefresh
import com.openminis.app.config.readable.ConfigReadable
import com.openminis.app.config.readable.ConfigValueFormatter
import com.openminis.app.data.model.ProviderCredential
import com.openminis.app.data.model.ProviderInstance
import com.openminis.app.data.model.ProviderType
import com.openminis.app.data.repository.CodexDiscoveryAuthException
import com.openminis.app.data.repository.ProviderRepository.ModelRefreshOutcome
import com.openminis.app.data.repository.ProviderRepository.ModelRefreshSource
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FEAT-261125-39] `minis-config set providers.<id>.refreshModels true`: the
 * action really runs the refresh it is given and waits for it; its outcome
 * is told as data, a stand-in list is a failure with a reason, and no
 * message carries the credential. The wiring to the repository's refresh
 * and into the bridge is pinned in ConfigCoverageBindingTest (both need a
 * live registry and Context to run).
 */
class ProviderRefreshModelsActionTest {

    private val instance = ProviderInstance(
        id = "11111111-2222-3333-4444-555555555555",
        label = "Relay",
        providerType = ProviderType.openAI,
        credentialType = ProviderCredential.apiKey,
    )

    private fun outcome(
        source: ModelRefreshSource = ModelRefreshSource.VENDOR,
        total: Int = 12,
        added: Int = 3,
        removed: Int = 1,
        vendorError: String? = null,
        incomplete: Boolean = false,
    ) = ModelRefreshOutcome(source, total, added, removed, vendorError, incomplete)

    @Test
    fun `the action calls the refresh once, for this provider, and waits for its outcome`() {
        val asked = ArrayList<String>()
        val result = ProviderModelRefresh.run(instance, secret = null) { inst ->
            kotlinx.coroutines.delay(30) // a real fetch takes time: the result is still this one
            asked.add(inst.id)
            outcome()
        }
        assertEquals("exactly one refresh, of this provider", listOf(instance.id), asked)
        assertTrue(result.ok)
        assertNull(result.error)
        val json = result.toJson()
        assertEquals(true, json.getBoolean("ok"))
        assertEquals("vendor", json.getString("source"))
        assertEquals(12, json.getInt("total"))
        assertEquals(3, json.getInt("added"))
        assertEquals(1, json.getInt("removed"))
        assertEquals(false, json.getBoolean("listIncomplete"))
        assertFalse(json.has("error"))
        assertFalse(json.has("warning"))
    }

    @Test
    fun `a disabled provider is refreshed like on the page, with a warning`() {
        var asked = 0
        val result = ProviderModelRefresh.run(instance.copy(isEnabled = false), secret = null) { asked++; outcome() }
        assertEquals(1, asked)
        assertTrue(result.ok)
        assertEquals(ProviderModelRefresh.DISABLED_WARNING, result.toJson().getString("warning"))
    }

    @Test
    fun `a partial list is a success that says nothing was removed`() {
        val json = ProviderModelRefresh.result(outcome(removed = 0, incomplete = true)).toJson()
        assertTrue(json.getBoolean("ok"))
        assertTrue(json.getBoolean("listIncomplete"))
    }

    @Test
    fun `a stand-in list is a failure with the provider's reason, never a success`() {
        val noKey = ProviderModelRefresh.result(
            outcome(ModelRefreshSource.KEPT, total = 5, added = 0, removed = 0, vendorError = "no API key for this provider"),
        )
        assertFalse(noKey.ok)
        assertEquals("refresh_failed", noKey.error)
        assertEquals(
            "The provider's own model list was not used: no API key for this provider. The list was left as it was (5 models).",
            noKey.reason,
        )
        assertEquals("kept", noKey.toJson().getString("source"))
        assertEquals(5, noKey.toJson().getInt("total"))

        val builtIn = ProviderModelRefresh.result(
            outcome(ModelRefreshSource.BUILT_IN, total = 9, added = 2, removed = 0, vendorError = "this provider has no model list to ask"),
        )
        assertFalse(builtIn.ok)
        assertTrue(builtIn.reason!!.endsWith("2 built-in model(s) were added instead; 9 in the list now."))
        assertEquals("built-in", builtIn.toJson().getString("source"))

        val catalogue = ProviderModelRefresh.result(
            outcome(ModelRefreshSource.MODELS_DEV, total = 40, added = 40, removed = 0, vendorError = "HTTP 500"),
        )
        assertFalse(catalogue.ok)
        assertTrue(catalogue.reason!!.contains("HTTP 500") && catalogue.reason!!.contains("models.dev"))
    }

    @Test
    fun `no message carries the credential`() {
        val key = "sk-live-0123456789abcdef"
        val echoed = ProviderModelRefresh.result(
            outcome(ModelRefreshSource.KEPT, vendorError = "HTTP 401: Incorrect API key provided: $key."),
            secret = key,
        )
        assertFalse(echoed.reason!!.contains(key))
        assertFalse(echoed.toJson().toString().contains(key))
        assertTrue(echoed.reason!!.contains("Incorrect API key provided: •••."))

        val thrown = ProviderModelRefresh.run(instance, secret = key) { throw IllegalStateException("bad key $key") }
        assertFalse(thrown.ok)
        assertEquals("refresh_failed", thrown.error)
        assertFalse(thrown.toJson().toString().contains(key))
    }

    @Test
    fun `a rejected sign-in, a provider that never answers and a deleted provider are failures`() {
        val auth = ProviderModelRefresh.run(instance, secret = null) { throw CodexDiscoveryAuthException(401) }
        assertEquals("auth_failed", auth.error)
        assertTrue(auth.reason!!.contains("HTTP 401") && auth.reason!!.contains("sign in again"))

        val slow = ProviderModelRefresh.run(instance, secret = null, timeoutMs = 50) {
            kotlinx.coroutines.delay(5_000)
            outcome()
        }
        assertFalse(slow.ok)
        assertEquals("timeout", slow.error)

        var asked = false
        val gone = ProviderModelRefresh.run(null, secret = null) { asked = true; outcome() }
        assertEquals("unknown_provider", gone.error)
        assertFalse("nothing to refresh", asked)
    }

    // -- the action field and the batch response --

    private fun field(result: ConfigActionResult, ran: MutableList<ConfigValue>) = ActionField(
        path = "providers.p.refreshModels",
        displayName = "Refresh model list",
        description = "",
        valueSchema = ConfigSchema.Bool,
        readable = ConfigReadable(ConfigValueFormatter.Bool()),
        reader = { ConfigValue.Null },
        validator = { v ->
            if ((v as? ConfigValue.Bool)?.value != true) throw ConfigError.InvalidValue("set it to true")
        },
        action = { v -> ran.add(v); result },
    )

    @Test
    fun `an action field is writable, never revertable, reads null and runs only for true`() {
        val ran = ArrayList<ConfigValue>()
        val f = field(ProviderModelRefresh.result(outcome()), ran)
        assertEquals(ConfigAccess.READWRITE, f.access)
        assertFalse(f.revertable)
        assertEquals(ConfigValue.Null, f.read())
        assertTrue(f.perform(ConfigValue.Bool(true)).ok)
        assertEquals(1, ran.size)
        // false is refused before the dialog (validate) and by perform itself.
        assertTrue(runCatching { f.validate(ConfigValue.Bool(false)) }.exceptionOrNull() is ConfigError.InvalidValue)
        assertTrue(runCatching { f.perform(ConfigValue.Bool(false)) }.exceptionOrNull() is ConfigError.InvalidValue)
        assertTrue(runCatching { f.perform(ConfigValue.Str("yes")) }.exceptionOrNull() is ConfigError)
        assertEquals("nothing ran for a refused value", 1, ran.size)
        // Through the plain ConfigField door a failed action is an error.
        val failing = field(ConfigActionResult.failure("refresh_failed", "no API key"), ran)
        assertTrue(runCatching { failing.write(ConfigValue.Bool(true)) }.exceptionOrNull() is ConfigError.InvalidValue)
    }

    @Test
    fun `a failed action makes the batch's response a failure that keeps what applied`() {
        val ok = JSONObject().put("ok", true).put("applied", org.json.JSONArray().put(JSONObject().put("path", "a.b")))
            .put("user_message", "Settings updated.")
        assertTrue("no failed action: untouched", ConfigActionResult.finish(ok, emptyList()).getBoolean("ok"))

        val result = ConfigActionResult.failure("refresh_failed", "no API key for this provider", mapOf("total" to 5)).toJson()
        val failed = listOf(JSONObject().put("path", "providers.p.refreshModels").put("result", result))
        val out = ConfigActionResult.finish(ok, failed)
        assertFalse(out.getBoolean("ok"))
        assertEquals("refresh_failed", out.getString("error"))
        assertEquals("no API key for this provider", out.getString("reason"))
        assertEquals("no API key for this provider", out.getString("user_message"))
        assertEquals(1, out.getJSONArray("applied").length())
        val listed = out.getJSONArray("failed_actions").getJSONObject(0)
        assertEquals("providers.p.refreshModels", listed.getString("path"))
        assertEquals(5, listed.getJSONObject("result").getInt("total"))
    }
}
