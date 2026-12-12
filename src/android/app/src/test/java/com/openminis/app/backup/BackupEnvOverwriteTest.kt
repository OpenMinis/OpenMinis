package com.openminis.app.backup

import com.openminis.app.ProductionSources
import com.openminis.app.backup.BackupImporter.Companion.EnvAction
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * [FIX-261105-11] (INV-261105-03 F4) A restore replaces an existing env var
 * value only when the caller names it in `overwrite`; the default is
 * unchanged. Driven by `env_overwrite` / `env_no_overwrite_default` in
 * src/shared/backup-restore/keep_both_vectors.json. The importer needs the
 * app's EncryptedSharedPreferences, so the decision is a pure function, pinned
 * to the importer source as RestoreEnvVarValueTest does.
 */
class BackupEnvOverwriteTest {

    private val cases: JSONObject by lazy {
        var dir: File? = File("").absoluteFile
        while (dir != null && !File(dir, "src/shared/backup-restore").isDirectory) dir = dir.parentFile
        JSONObject(File(dir!!, "src/shared/backup-restore/keep_both_vectors.json").readText()).getJSONObject("cases")
    }

    /** The vector run through the decision, as the importer applies it. */
    private fun apply(name: String): Pair<Map<String, String>, Int> {
        val c = cases.getJSONObject(name)
        val local = c.getJSONObject("local").getJSONArray("envVars")
        val values = (0 until local.length()).associate { local.getJSONObject(it).let { e -> e.getString("key") to e.getString("value") } }
            .toMutableMap()
        val pkg = c.getJSONObject("package").getJSONArray("envVars")
        val ow = c.getJSONObject("options").optJSONArray("overwrite")
        val overwrite = (0 until (ow?.length() ?: 0)).map { ow!!.getString(it) }.toSet()
        var updated = 0
        for (i in 0 until pkg.length()) {
            val e = pkg.getJSONObject(i)
            val existing = values.keys.firstOrNull { it.equals(e.getString("key"), ignoreCase = true) }
            if (existing == null) { values[e.getString("key")] = e.getString("value"); continue }
            when (BackupImporter.envAction(values[existing], e.getString("value"), BackupImporter.overwritesEnv(overwrite, existing))) {
                EnvAction.OVERWRITE -> { values[existing] = e.getString("value"); updated += 1 }
                EnvAction.FILL -> values[existing] = e.getString("value")
                EnvAction.SKIP -> Unit
            }
        }
        return values to updated
    }

    @Test
    fun `a named variable is replaced, others keep their value`() {
        val (values, updated) = apply("env_overwrite")
        assertEquals("new", values["API_TOKEN"])
        assertEquals("keep", values["OTHER"])
        assertEquals("f", values["FRESH"])
        assertEquals(1, updated)
    }

    @Test
    fun `without overwrite nothing existing is replaced`() {
        val (values, updated) = apply("env_no_overwrite_default")
        assertEquals("old", values["API_TOKEN"])
        assertEquals(0, updated)
    }

    @Test
    fun `the decision table`() {
        assertEquals(EnvAction.SKIP, BackupImporter.envAction("old", "", overwrite = true))
        assertEquals(EnvAction.SKIP, BackupImporter.envAction("old", null, overwrite = true))
        assertEquals(EnvAction.FILL, BackupImporter.envAction("", "new", overwrite = false))
        assertEquals(EnvAction.SKIP, BackupImporter.envAction("same", "same", overwrite = true))
        assertEquals(EnvAction.OVERWRITE, BackupImporter.envAction("old", "new", overwrite = true))
        assertTrue(BackupImporter.overwritesEnv(setOf("env:api_token"), "API_TOKEN"))
        assertFalse(BackupImporter.overwritesEnv(setOf("mcp:API_TOKEN", "API_TOKEN", "provider:x"), "API_TOKEN"))
    }

    @Test
    fun `the importer uses the decision and keeps note and enabled`() {
        val src = ProductionSources.read("backup/BackupImporter.kt")
        val env = src.substringAfter("private fun importEnvironmentVariables(").substringBefore("\n    }\n")
        assertTrue(env.contains("envAction(current, restored, overwritesEnv(overwrite, existing.key))"))
        assertTrue("value only, note kept", env.contains("EnvAction.OVERWRITE ->\n                        if (repo.update(existing.id, existing.key, restored!!, existing.note)) report.updated += 1"))
        assertTrue(src.contains("importEnvironmentVariables(work, options.overwrite)"))
    }
}
