package com.openminis.app.network

import com.openminis.app.ProductionSources
import com.openminis.app.network.TailscaleControlServer.Problem
import com.openminis.app.network.TailscaleControlServer.Result
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FEAT-261108-01] OpenMinis/OpenMinis#508: an optional self-hosted Tailscale
 * coordination server (Headscale). Empty = Tailscale's own server, as before.
 * The cases match Go's tsnet/controlurl_test.go and iOS
 * TailscaleControlServerTests.swift.
 */
class TailscaleControlServerTest {

    @Test
    fun `accepts and normalizes what Go accepts`() {
        val ok = mapOf(
            "" to "", "   " to "",
            "https://headscale.example.com" to "https://headscale.example.com",
            " https://Headscale.Example.com/ " to "https://headscale.example.com",
            "HTTPS://hs.example.com:8443" to "https://hs.example.com:8443",
            "https://example.com/headscale/" to "https://example.com/headscale",
            "https://controlplane.tailscale.com" to "",
            "https://login.tailscale.com/" to "",
            "https://LOGIN.tailscale.com" to "",
        )
        for ((input, want) in ok) {
            assertEquals("accepts ${input.debugQuote()}", Result.Ok(want), TailscaleControlServer.normalize(input))
        }
    }

    @Test
    fun `refuses what Go refuses, for the same reason as iOS`() {
        val bad = listOf(
            "http://headscale.example.com" to Problem.NOT_HTTPS,
            "headscale.example.com" to Problem.INVALID,
            "ftp://x.example.com" to Problem.NOT_HTTPS,
            "https://" to Problem.INVALID,
            "https://user:pw@hs.example.com" to Problem.EXTRA_PARTS,
            "https://hs.example.com/?a=1" to Problem.EXTRA_PARTS,
            "https://hs.example.com/#x" to Problem.EXTRA_PARTS,
            "not a url" to Problem.INVALID,
        )
        for ((input, why) in bad) {
            assertEquals("refuses ${input.debugQuote()}", Result.Refused(why), TailscaleControlServer.normalize(input))
        }
    }

    @Test
    fun `older saved settings decode as the official server, and it is the default`() {
        assertEquals("", NetworkSettings().controlURL)
        assertEquals("", NetworkSettingsStore.decode("""{"tailscaleEnabled":true,"hostname":"x"}""").controlURL)
        val custom = NetworkSettings(controlURL = "https://hs.example.com")
        assertEquals(custom, NetworkSettingsStore.decode(NetworkSettingsStore.encode(custom)))
        assertTrue("a fresh install is still unconfigured", NetworkSettings().isUnconfigured)
    }

    @Test
    fun `the row shows the host, or nothing for Tailscale's server`() {
        assertEquals(null, TailscaleControlServer.displayHost(""))
        assertEquals("hs.example.com", TailscaleControlServer.displayHost("https://hs.example.com:8443/headscale"))
    }

    @Test
    fun `a self-hosted login link is redacted like Tailscale's`() {
        val line = "To authenticate, visit: https://hs.example.com/register/AbC123-xyz"
        assertEquals("To authenticate, visit: https://hs.example.com/register/<redacted>", TailscaleNode.redact(line))
        assertEquals("https://login.tailscale.com/a/<redacted>", TailscaleNode.redact("https://login.tailscale.com/a/abc123"))
        assertEquals("no link here", TailscaleNode.redact("no link here"))
    }

    // --- wiring (drift guards) ---

    private fun between(s: String, begin: String, end: String): String? {
        val b = s.indexOf(begin).takeIf { it >= 0 } ?: return null
        val e = s.indexOf(end, b + begin.length).takeIf { it >= 0 } ?: return null
        return s.substring(b + begin.length, e)
    }

    @Test
    fun `the control server is set before every start, passed through as is`() {
        val node = ProductionSources.read("network/TailscaleNode.kt")
        val start = requireNotNull(between(node, "fun start(", "\n    }\n")) { "TailscaleNode.start not found" }
        val set = start.indexOf("Gomobile.tsSetControlURL(controlURL)")
        val go = start.indexOf("Gomobile.tsStart(")
        assertTrue("tsSetControlURL before tsStart", set in 0 until go)
        assertTrue("default is the stored setting", start.contains("controlURL: String = NetworkSettingsStore.load(context).controlURL"))
        assertTrue(ProductionSources.read("network/NetworkHub.kt").contains("TailscaleNode.start(appContext, authKey, hostname(s), s.controlURL)"))
    }

    @Test
    fun `a change signs out, stops and deletes the state before it saves and restarts`() {
        val hub = ProductionSources.read("network/NetworkHub.kt")
        val sw = requireNotNull(between(hub, "fun setControlServer(raw: String): Boolean {", "\n    // Proxies")) { "setControlServer not found" }
        assertTrue("an unchanged value changes nothing", sw.contains("if (normalized == _settings.value.controlURL) return false"))
        val steps = listOf(
            "TailscaleNode.logout()", "TailscaleNode.stop()", "TailscaleNode.stateDirectory(appContext).deleteRecursively()",
            "copy(controlURL = normalized, exitNodeIP = null)", "NetworkSettingsStore.save(appContext, next)", "apply(restartNode = true)",
        )
        val idx = steps.map { sw.indexOf(it) }
        assertFalse("every step present: $idx", idx.contains(-1))
        assertEquals("in that order", idx.sorted(), idx)
        assertTrue("all in one serial job", sw.contains("scope.launch(serial)"))
    }

    @Test
    fun `minis-config exposes network tailscale controlURL through the same path`() {
        val fields = ProductionSources.read("config/fields/NetworkConfigFields.kt")
        val field = requireNotNull(between(fields, "path = \"network.tailscale.controlURL\"", "ClosureField(")) { "field missing" }
        assertTrue(field.contains("risk = ConfigRisk.DESTRUCTIVE"))
        assertTrue(field.contains("NetworkHub.setControlServer("))
        assertTrue("tskey- is only required for Tailscale's own server",
            fields.contains("if (NetworkHub.settings.value.controlURL.isEmpty() && !key.startsWith(\"tskey-\"))"))
    }

    private fun String.debugQuote() = "\"" + this + "\""
}
