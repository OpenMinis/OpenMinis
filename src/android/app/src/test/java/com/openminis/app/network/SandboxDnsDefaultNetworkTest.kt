package com.openminis.app.network

import com.openminis.app.ProductionSources
import com.openminis.app.sandbox.RootfsManager
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261029-05] GH #497: the sandbox's resolv.conf follows the default
 * network. After Wi-Fi -> cellular it kept the Wi-Fi router's servers for
 * hours, because the refresh hung off a callback for "any network with
 * internet" that does not fire when the default moves to a cellular network
 * that was already up.
 */
class SandboxDnsDefaultNetworkTest {

    private val monitor = ProductionSources.read("network/NetworkMonitor.kt")
    private val rootfs = ProductionSources.read("sandbox/RootfsManager.kt")

    // ── what Auto writes ───────────────────────────────────────────────────

    @Test
    fun `the network's servers in order, with its search domains`() {
        assertEquals(
            "search lan home.arpa\nnameserver 192.168.1.1\nnameserver fd00::1\n",
            RootfsManager.autoResolvConf("lan home.arpa", listOf("192.168.1.1", "fd00::1")),
        )
    }

    @Test
    fun `no servers - the public fallback, search domains kept`() {
        assertEquals("nameserver 8.8.8.8\nnameserver 8.8.4.4\n", RootfsManager.autoResolvConf(null, emptyList()))
        assertEquals("search lan\nnameserver 8.8.8.8\nnameserver 8.8.4.4\n", RootfsManager.autoResolvConf("lan", emptyList()))
        assertEquals("nameserver 10.0.0.1\n", RootfsManager.autoResolvConf("  ", listOf("10.0.0.1")))
    }

    // ── when it is written ─────────────────────────────────────────────────

    private val defaultCallback get() =
        monitor.substringAfter("val defaultCallback = object : ConnectivityManager.NetworkCallback() {")
            .substringBefore("defaultNetworkCallback = defaultCallback")

    private val generalCallback get() =
        monitor.substringAfter("val callback = object : ConnectivityManager.NetworkCallback() {")
            .substringBefore("networkCallback = callback")

    @Test
    fun `the refresh follows the default network`() {
        assertTrue(monitor.contains("cm.registerDefaultNetworkCallback(defaultCallback)"))
        val cb = defaultCallback
        assertTrue("a new default network", cb.contains("refreshSandboxDns(\"default onAvailable\", cm.getLinkProperties(network))"))
        assertTrue(
            "a DNS change on the same network, with the delivered properties",
            cb.contains("override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties)") &&
                cb.contains("refreshSandboxDns(\"default onLinkPropertiesChanged\", linkProperties)"),
        )
        assertTrue("no default network left", cb.contains("refreshSandboxDns(\"default onLost\", noNetwork = true)"))
    }

    @Test
    fun `the any-network callback no longer writes resolv conf`() {
        assertFalse(
            "it fires for networks that are not the default and reads activeNetwork mid-switch",
            generalCallback.contains("refreshSandboxDns("),
        )
        assertTrue("the first write at start stays", monitor.contains("refreshSandboxDns(\"initial\")"))
    }

    @Test
    fun `refreshes run one at a time and both callbacks are unregistered`() {
        assertTrue(monitor.contains("Dispatchers.IO.limitedParallelism(1)"))
        assertTrue(monitor.contains("listOfNotNull(networkCallback, defaultNetworkCallback)"))
        assertTrue(rootfs.contains("@Synchronized\n    fun refreshDns(linkProperties: LinkProperties? = null, noNetwork: Boolean = false)"))
    }

    @Test
    fun `refreshDns uses the delivered properties before reading activeNetwork`() {
        val body = rootfs.substringAfter("fun refreshDns(").substringBefore("private fun writeResolvConf(")
        assertTrue(body.contains("val linkProps: LinkProperties? = linkProperties ?: run {"))
        assertTrue(body.contains("if (!noNetwork) {"))
        assertTrue(body.contains("writeResolvConf(autoResolvConf(domains, servers))"))
    }

    @Test
    fun `a changed file is handed on to the shell's transparent forwarding`() {
        val write = rootfs.substringAfter("private fun writeResolvConf(content: String) {").substringBefore("\n    }\n")
        val unchanged = write.indexOf("== content) return")
        val sync = write.indexOf("ShellTransparentNet.sync(\"resolv.conf changed\")")
        assertTrue(unchanged >= 0 && sync > unchanged)
        assertTrue("after the file is written", sync > write.indexOf("file.writeText(content)"))
    }
}
