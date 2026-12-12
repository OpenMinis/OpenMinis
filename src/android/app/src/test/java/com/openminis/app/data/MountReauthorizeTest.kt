package com.openminis.app.data

import android.content.Context
import android.os.Environment
import android.provider.DocumentsContract
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import java.io.File

/**
 * [PAR-261028-06] A mount whose folder no longer resolves (a backup restored
 * on a new phone, a moved folder) is reported as needing re-authorization, and
 * re-selecting a folder keeps the mount's id, name and write choice.
 */
@RunWith(RobolectricTestRunner::class)
class MountReauthorizeTest {

    private val context: Context = org.robolectric.RuntimeEnvironment.getApplication()
    private val root: File = Environment.getExternalStorageDirectory()

    private fun tree(rel: String) =
        DocumentsContract.buildTreeDocumentUri("com.android.externalstorage.documents", "primary:$rel")

    @Test
    fun `a missing folder needs re-authorization and a re-selected one keeps the mount`() = runBlocking {
        File(context.filesDir, "minis-config/mounted-folders.json").delete()
        File(root, "Old").mkdirs()
        val store = MountedFoldersStore(context)
        val entry = assertNotNull(store.add(tree("Old"), "vault", userAllowWrite = false)).let { store.entries.value.single() }

        store.refreshWritability()
        assertTrue("an existing folder is fine", store.needsReauthIds.value.isEmpty())

        File(root, "Old").deleteRecursively()
        store.refreshWritability()
        assertEquals(setOf(entry.id), store.needsReauthIds.value)

        assertNull("a pick that does not resolve changes nothing", store.reauthorize(entry.id, tree("Nowhere")))
        assertEquals(setOf(entry.id), store.needsReauthIds.value)

        File(root, "New").mkdirs()
        val updated = assertNotNull(store.reauthorize(entry.id, tree("New"))).let { store.entries.value.single() }
        assertEquals(entry.id, updated.id)
        assertEquals("vault", updated.name)
        assertFalse(updated.userAllowWrite)
        assertEquals(File(root, "New").absolutePath, updated.resolvedHostPath)
        assertTrue(store.needsReauthIds.value.isEmpty())
    }
}
