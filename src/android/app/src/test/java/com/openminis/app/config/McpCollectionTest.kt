package com.openminis.app.config

import android.app.Application
import android.net.Uri
import com.openminis.app.ProductionSources
import com.openminis.app.config.audit.ConfigAuditLog
import com.openminis.app.config.collections.McpCollection
import com.openminis.app.data.repository.MCPRepository
import com.openminis.app.data.repository.MCPRepository.MCPServerConfig
import com.openminis.app.deeplink.DeepLinkAction
import com.openminis.app.deeplink.DeepLinkHandler
import com.openminis.app.mcp.oauth.MCPOAuthConfig
import com.openminis.app.ui.navigation.Routes
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

/**
 * [FEAT-261129-01] (OpenMinis#629) The `mcp` topic of minis-config, driven
 * through the real ConfigBridge write path (confirmation skipped, as for a
 * user-approved write), a real MCPRepository on servers.json and the real
 * audit log: list / get / add / set / remove, secret redaction in every
 * read and audit row, and audit-revert restoring the unredacted values.
 * Plus the base system prompt and the settings deep link.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = Application::class)
class McpCollectionTest {

    private lateinit var repo: MCPRepository
    private lateinit var registry: ConfigRegistry

    @Before fun setUp() {
        resetAuditLog()
        val app = RuntimeEnvironment.getApplication()
        ConfigAuditLog.init(app)
        repo = MCPRepository(app)
        registry = ConfigRegistry().also { ConfigBuiltins.registerMcp(it, app, repo) }
        ConfigRegistry.setInstanceForTest(registry)
    }

    @After fun tearDown() {
        ConfigRegistry.setInstanceForTest(null)
        resetAuditLog()
    }

    private fun resetAuditLog() {
        ConfigAuditLog::class.java.getDeclaredField("INSTANCE").apply { isAccessible = true }.set(null, null)
    }

    // -- helpers --

    private fun write(path: String, valueJson: String): JSONObject = runBlocking {
        ConfigBridge.performWriteBatch(
            JSONArray().put(JSONObject().put("path", path).put("value_json", valueJson)),
            caption = null, actorRaw = "agent", sessionId = null, skipConfirmation = true,
        )
    }

    private fun ok(r: JSONObject): JSONObject {
        assertTrue("expected ok: $r", r.optBoolean("ok"))
        return r
    }

    private fun failed(r: JSONObject, error: String, contains: String? = null) {
        assertFalse("expected failure: $r", r.optBoolean("ok"))
        assertEquals(r.toString(), error, r.optString("error"))
        contains?.let { assertTrue(r.toString(), r.optString("reason").contains(it)) }
    }

    private fun get(path: String): String = ok(ConfigBridge.readField(path)).getString("value")

    private fun auditIdOf(r: JSONObject): String = ok(r).getJSONArray("audit_ids").getString(0)

    private fun revert(auditId: String): JSONObject =
        ConfigBridge.auditRevert(auditId, actorRaw = "user", sessionId = null, skipConfirmation = true)

    private fun server(id: String): MCPServerConfig? {
        repo.reloadFromDisk()
        return repo.servers.value.firstOrNull { it.id == id }
    }

    /** Everything the agent can read back from the audit log. */
    private fun auditText(): String = ConfigBridge.auditList(1000, null).toString()

    private val httpPayload =
        """{"id":"gh","url":"https://example.com/mcp","note":"GitHub tools",""" +
            """"headers":{"Authorization":"sk-123","X-Ref":"${'$'}${'$'}GH_TOKEN"}}"""
    private val stdioPayload =
        """{"name":"fs","command":"npx","args":["-y","server-fs","/var/minis/workspace"],""" +
            """"env":{"API_KEY":"sk-456","HOME_REF":"${'$'}${'$'}HOME_DIR"},"startupTimeoutSeconds":120,"enabled":false}"""

    private fun addHttp() = ok(write("mcp.append", httpPayload))
    private fun addStdio() = ok(write("mcp.append", stdioPayload))

    // -- discovery --

    @Test fun `mcp is a topic and topic-help documents it even with no servers`() {
        assertTrue(registry.topics().contains("mcp"))
        assertTrue(ConfigBridge.allTopics().toString().contains("\"mcp\""))
        val help = ConfigBridge.fieldsForTopic("mcp")
        assertTrue("topic-help mcp is empty", help.length() > 0)
        val text = help.toString()
        for (needle in listOf("minis-mcp-cli", "add mcp", "set mcp.", "mcp.remove", "headers", "env",
            "startupTimeoutSeconds", "\$\$ENV_VAR", "***", "tools <server>", "call <server>", "ping <server>")) {
            assertTrue("topic-help lacks '$needle'", text.contains(needle))
        }
    }

    @Test fun `topic-help lists the per-server writable fields once a server exists`() {
        addHttp()
        val paths = (0 until ConfigBridge.fieldsForTopic("mcp").length()).map {
            ConfigBridge.fieldsForTopic("mcp").getJSONObject(it).getString("path")
        }
        for (leaf in listOf("enabled", "note", "url", "command", "args", "headers", "env", "startupTimeoutSeconds")) {
            assertTrue("missing mcp.gh.$leaf in $paths", paths.contains("mcp.gh.$leaf"))
        }
    }

    @Test fun `get mcp is an empty array when nothing is configured`() {
        assertEquals("[]", get("mcp"))
    }

    // -- add + list --

    @Test fun `add http and stdio servers and list them as summaries without secret values`() {
        addHttp()
        addStdio()
        val list = JSONArray(get("mcp"))
        assertEquals(2, list.length())
        val fs = list.getJSONObject(0)
        val gh = list.getJSONObject(1)
        assertEquals("fs", fs.getString("id"))
        assertEquals("stdio", fs.getString("transport"))
        assertFalse(fs.getBoolean("enabled"))
        assertEquals("npx -y server-fs /var/minis/workspace", fs.getString("target"))
        assertEquals(120, fs.getInt("startupTimeoutSeconds"))
        assertEquals("""["API_KEY","HOME_REF"]""", fs.getJSONArray("envKeys").toString())
        assertEquals("[]", fs.getJSONArray("headerKeys").toString())
        assertFalse(fs.getBoolean("hasOAuth"))
        assertFalse("absent note is omitted", fs.has("note"))
        assertEquals("gh", gh.getString("id"))
        assertEquals("http", gh.getString("transport"))
        assertTrue(gh.getBoolean("enabled"))
        assertEquals("https://example.com/mcp", gh.getString("target"))
        assertEquals("GitHub tools", gh.getString("note"))
        assertEquals("""["Authorization","X-Ref"]""", gh.getJSONArray("headerKeys").toString())
        assertFalse(gh.has("startupTimeoutSeconds"))
        val all = list.toString()
        assertFalse(all.contains("sk-123"))
        assertFalse(all.contains("sk-456"))
        // Persisted verbatim for minis-mcp-cli.
        assertEquals("sk-123", server("gh")!!.headers["Authorization"])
        assertEquals("sk-456", server("fs")!!.env["API_KEY"])
    }

    @Test fun `get mcp supports filter and paging`() {
        addHttp()
        addStdio()
        val filtered = ok(ConfigBridge.readField("mcp", filter = "stdio"))
        assertEquals(1, JSONArray(filtered.getString("value")).length())
        val page = ok(ConfigBridge.readField("mcp", page = 2, pageSize = 1))
        assertEquals("gh", JSONArray(page.getString("value")).getJSONObject(0).getString("id"))
    }

    @Test fun `add rejects invalid payloads`() {
        addHttp()
        failed(write("mcp.append", """{"id":"gh","url":"https://other.example"}"""), "already_exists")
        failed(write("mcp.append", """{"id":"x"}"""), "invalid_value", "url")
        failed(write("mcp.append", """{"url":"https://a.example"}"""), "invalid_value", "id")
        failed(write("mcp.append", """{"id":"a.b","url":"https://a.example"}"""), "invalid_value", "dots")
        failed(write("mcp.append", """{"id":"a b","url":"https://a.example"}"""), "invalid_value")
        failed(write("mcp.append", """{"id":"a/b","url":"https://a.example"}"""), "invalid_value")
        failed(write("mcp.append", """{"id":"t0","command":"npx","startupTimeoutSeconds":0}"""), "invalid_value", "1-900")
        failed(write("mcp.append", """{"id":"t1","command":"npx","startupTimeoutSeconds":901}"""), "invalid_value", "1-900")
        failed(write("mcp.append", """{"id":"u","url":"ftp://a.example"}"""), "invalid_value", "http")
        failed(write("mcp.append", """{"id":"h","url":"https://a.example","headers":{"A":1}}"""), "invalid_value")
        assertEquals(1, JSONArray(get("mcp")).length())
    }

    @Test fun `add refuses the masked placeholder as a header or env value`() {
        // [FIX-261130-04] An agent copying a `get mcp.<id>` read as a template
        // sends "***"; a new server has no stored value to keep, so it used to
        // be saved as the literal secret.
        failed(
            write("mcp.append", """{"id":"gh2","url":"https://a.example","headers":{"Authorization":"***"}}"""),
            "invalid_value", "placeholder",
        )
        failed(
            write("mcp.append", """{"id":"fs2","command":"npx","env":{"API_KEY":"***"}}"""),
            "invalid_value", "env.API_KEY",
        )
        assertEquals(null, server("gh2"))
        assertEquals(null, server("fs2"))
        // A real value or a $$VAR reference is still accepted.
        ok(write("mcp.append", """{"id":"gh3","url":"https://a.example","headers":{"A":"${'$'}${'$'}TOKEN","B":"x***y"}}"""))
        assertEquals("x***y", server("gh3")!!.headers["B"])
    }

    // -- get one entry / field --

    @Test fun `get one server and its fields redacts every literal secret`() {
        addHttp()
        addStdio()
        val gh = JSONObject(get("mcp.gh"))
        assertEquals("gh", gh.getString("id"))
        assertEquals("http", gh.getString("transport"))
        assertEquals("https://example.com/mcp", gh.getString("url"))
        assertEquals("***", gh.getJSONObject("headers").getString("Authorization"))
        assertEquals("\$\$GH_TOKEN", gh.getJSONObject("headers").getString("X-Ref"))
        assertFalse(gh.getBoolean("hasOAuth"))
        for (k in listOf("enabled", "note", "command", "args", "env", "startupTimeoutSeconds")) assertTrue(k, gh.has(k))

        val headers = JSONObject(get("mcp.gh.headers"))
        assertEquals("***", headers.getString("Authorization"))
        assertEquals("\$\$GH_TOKEN", headers.getString("X-Ref"))
        val env = JSONObject(get("mcp.fs.env"))
        assertEquals("***", env.getString("API_KEY"))
        assertEquals("\$\$HOME_DIR", env.getString("HOME_REF"))
        assertEquals("false", get("mcp.fs.enabled"))
        assertEquals("120", get("mcp.fs.startupTimeoutSeconds"))
        val args = JSONArray(get("mcp.fs.args"))
        assertEquals(listOf("-y", "server-fs", "/var/minis/workspace"), (0 until args.length()).map { args.getString(it) })
        assertEquals("\"npx\"", get("mcp.fs.command"))
        assertEquals("\"GitHub tools\"", get("mcp.gh.note"))
        assertFalse(JSONObject(get("mcp.fs")).toString().contains("sk-456"))
    }

    @Test fun `an unknown server is not_found`() {
        failed(ConfigBridge.readField("mcp.nope"), "not_found", "nope")
        failed(ConfigBridge.readField("mcp.nope.headers"), "not_found", "nope")
    }

    @Test fun `redaction keeps only pure env references`() {
        assertEquals("\$\$TOKEN", McpCollection.redactSecret("\$\$TOKEN"))
        assertEquals("\$\$_A1", McpCollection.redactSecret("\$\$_A1"))
        assertEquals("***", McpCollection.redactSecret("sk-123"))
        assertEquals("***", McpCollection.redactSecret("Bearer \$\$TOKEN"))
        assertEquals("***", McpCollection.redactSecret("\$\$1BAD"))
        assertEquals("***", McpCollection.redactSecret(""))
    }

    // -- set --

    @Test fun `set every writable field`() {
        addHttp()
        addStdio()
        ok(write("mcp.gh.enabled", "false"))
        assertFalse(server("gh")!!.enabled)
        ok(write("mcp.gh.note", "\"Issues and PRs\""))
        assertEquals("Issues and PRs", server("gh")!!.note)
        ok(write("mcp.gh.note", "null"))
        assertNull(server("gh")!!.note)
        ok(write("mcp.gh.url", "\"https://new.example/mcp\""))
        assertEquals("https://new.example/mcp", server("gh")!!.url)
        ok(write("mcp.fs.command", "\"uvx\""))
        assertEquals("uvx", server("fs")!!.command)
        ok(write("mcp.fs.args", """["mcp-server-time"]"""))
        assertEquals(listOf("mcp-server-time"), server("fs")!!.args)
        ok(write("mcp.gh.headers", """{"Authorization":"sk-new"}"""))
        assertEquals(mapOf("Authorization" to "sk-new"), server("gh")!!.headers)
        ok(write("mcp.fs.env", """{"TOKEN":"${'$'}${'$'}MY_TOKEN"}"""))
        assertEquals(mapOf("TOKEN" to "\$\$MY_TOKEN"), server("fs")!!.env)
        ok(write("mcp.fs.startupTimeoutSeconds", "300"))
        assertEquals(300, server("fs")!!.startupTimeoutSeconds)
        ok(write("mcp.fs.startupTimeoutSeconds", "null"))
        assertNull(server("fs")!!.startupTimeoutSeconds)
        assertFalse(auditText().contains("sk-new"))
    }

    @Test fun `set rejects bad values and a server with neither url nor command`() {
        addHttp()
        failed(write("mcp.gh.startupTimeoutSeconds", "0"), "validation_failed")
        failed(write("mcp.gh.startupTimeoutSeconds", "901"), "validation_failed")
        failed(write("mcp.gh.url", "\"ftp://x\""), "validation_failed")
        failed(write("mcp.gh.url", "null"), "invalid_value", "url or a command")
        assertEquals("https://example.com/mcp", server("gh")!!.url)
        // Switching transport works when the other one is set first.
        ok(write("mcp.gh.command", "\"npx\""))
        ok(write("mcp.gh.url", "null"))
        assertEquals("stdio", JSONObject(get("mcp.gh")).getString("transport"))
    }

    @Test fun `masked values in a header write keep the stored secret`() {
        addHttp()
        ok(write("mcp.gh.headers", """{"Authorization":"***","X-New":"v2"}"""))
        assertEquals(mapOf("Authorization" to "sk-123", "X-New" to "v2"), server("gh")!!.headers)
        failed(write("mcp.gh.headers", """{"Missing":"***"}"""), "validation_failed", "no stored value")
    }

    @Test fun `an edit keeps oauth and createdAt`() {
        val oauth = MCPOAuthConfig(clientId = "cid", authorizationEndpoint = "https://a/auth", tokenEndpoint = "https://a/token")
        repo.add(MCPServerConfig(id = "o", url = "https://o.example", oauth = oauth, createdAt = 1234L))
        assertTrue(JSONObject(get("mcp.o")).getBoolean("hasOAuth"))
        ok(write("mcp.o.note", "\"n\""))
        ok(write("mcp.o.headers", """{"A":"b"}"""))
        val s = server("o")!!
        assertEquals(oauth, s.oauth)
        assertEquals(1234L, s.createdAt)
    }

    // -- remove --

    @Test fun `remove deletes the server`() {
        addHttp()
        ok(write("mcp.remove", "\"gh\""))
        assertNull(server("gh"))
        assertEquals("[]", get("mcp"))
        failed(write("mcp.remove", "\"gh\""), "invalid_value")
    }

    // -- audit: redaction + revert --

    @Test fun `audit rows never carry a literal secret`() {
        addHttp()
        ok(write("mcp.gh.headers", """{"Authorization":"sk-999"}"""))
        ok(write("mcp.remove", "\"gh\""))
        val text = auditText()
        assertTrue("audit rows were written: $text", text.contains("mcp.append") && text.contains("mcp.remove"))
        for (secret in listOf("sk-123", "sk-999")) assertFalse("audit leaks $secret: $text", text.contains(secret))
        assertTrue("env references stay readable", text.contains("GH_TOKEN"))
    }

    @Test fun `revert of add removes the server`() {
        val id = auditIdOf(addHttp())
        ok(revert(id))
        assertNull(server("gh"))
    }

    @Test fun `revert of a header set restores the unredacted secret`() {
        addHttp()
        val id = auditIdOf(write("mcp.gh.headers", """{"Authorization":"sk-999"}"""))
        assertEquals("sk-999", server("gh")!!.headers["Authorization"])
        ok(revert(id))
        assertEquals(mapOf("Authorization" to "sk-123", "X-Ref" to "\$\$GH_TOKEN"), server("gh")!!.headers)
        assertFalse(auditText().contains("sk-123"))
    }

    @Test fun `revert of an env set and a scalar set`() {
        addStdio()
        val envId = auditIdOf(write("mcp.fs.env", "{}"))
        val tId = auditIdOf(write("mcp.fs.startupTimeoutSeconds", "5"))
        ok(revert(tId))
        assertEquals(120, server("fs")!!.startupTimeoutSeconds)
        ok(revert(envId))
        assertEquals(mapOf("API_KEY" to "sk-456", "HOME_REF" to "\$\$HOME_DIR"), server("fs")!!.env)
    }

    @Test fun `revert of remove brings the whole server back`() {
        val oauth = MCPOAuthConfig(clientId = "cid", authorizationEndpoint = "https://a/auth", tokenEndpoint = "https://a/token")
        repo.add(
            MCPServerConfig(
                id = "full", note = "n", enabled = false, url = "https://f.example",
                headers = mapOf("Authorization" to "sk-777"), oauth = oauth, createdAt = 42L,
            ),
        )
        val id = auditIdOf(write("mcp.remove", "\"full\""))
        assertNull(server("full"))
        assertFalse(auditText().contains("sk-777"))
        ok(revert(id))
        val s = server("full")!!
        assertEquals(mapOf("Authorization" to "sk-777"), s.headers)
        assertEquals(oauth, s.oauth)
        assertEquals(42L, s.createdAt)
        assertEquals("n", s.note)
        assertFalse(s.enabled)
    }

    @Test fun `a restore reference from another server is refused`() {
        addHttp()
        addStdio()
        val id = auditIdOf(write("mcp.gh.headers", "{}"))
        val token = JSONObject(ConfigBridge.auditGet(id).getJSONObject("entry").getString("old"))
            .getString(McpCollection.RESTORE_KEY)
        failed(write("mcp.fs.headers", JSONObject().put(McpCollection.RESTORE_KEY, token).toString()), "validation_failed")
        assertNotNull(server("fs"))
    }

    // -- production wiring --

    @Test fun `the app registers the mcp topic at launch`() {
        // This test registers through registerMcp directly; pin the real path.
        val builtins = ProductionSources.read("config/ConfigBuiltins.kt")
        assertTrue(builtins.contains("mcpRepo?.let { registerMcp(r, context, it) }"))
        val app = ProductionSources.read("MinisApp.kt")
        val init = app.substring(app.indexOf("ConfigRegistry.init("), app.indexOf("ConfigRegistry.init(") + 200)
        assertTrue(init.contains("mcpRepository = mcpRepository"))
        assertTrue(app.indexOf("mcpRepository = MCPRepository(this)") < app.indexOf("ConfigRegistry.init("))
    }

    // -- prompt + deep link --

    @Test fun `base system prompt names minis-mcp-cli and the mcp-servers deep link with no servers`() {
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        // The static base, not the per-session MCP fragment (null with 0 servers).
        val baseStart = vm.indexOf("val base = identitySection + \"\"\"")
        assertTrue(baseStart > 0)
        val base = vm.substring(baseStart, vm.indexOf("\"\"\"", baseStart + 40))
        assertTrue(base.contains("- minis-mcp-cli: Discover, inspect, and call MCP (Model Context Protocol) servers"))
        assertTrue(base.contains("Minis supports MCP natively"))
        assertTrue(base.contains("`minis-config` (topic `mcp`: get/add/set/remove)"))
        assertTrue(base.contains("skills, mcp-servers (MCP Integrations: the MCP servers; mcp-servers/<name> for one server)"))
        assertTrue(base.indexOf("- minis-mcp-cli:") > base.indexOf("- minis-config:"))
    }

    @Test fun `the mcp-servers settings deep link opens MCP Integrations`() {
        fun route(link: String) = (DeepLinkHandler.parse(Uri.parse(link)) as DeepLinkAction.OpenSettingsScreen).route
        assertEquals(Routes.MCP, route("minis://settings/mcp-servers"))
        assertEquals(Routes.MCP, route("minis://settings/mcp-servers/github"))
        assertEquals(Routes.MCP, route("minis://settings/mcp"))
    }
}
