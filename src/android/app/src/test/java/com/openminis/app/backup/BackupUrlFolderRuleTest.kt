package com.openminis.app.backup

import android.content.Context
import android.content.SharedPreferences
import com.openminis.app.ProductionSources
import com.openminis.app.backup.remote.BackupUrlFolderRule
import com.openminis.app.backup.remote.RcloneRemoteStore
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment

/**
 * [PAR-261112-01] Port of iOS 5d757f77b (FIX-261112-04). Two reports on WebDAV
 * backup destinations: the folder was already in the address, yet the app
 * asked for a folder again, starting from "/"; and after editing the link the
 * destination could not be saved unless the backup folder was "/".
 *
 * A WebDAV URL ends in a path and rclone treats it as the root, so the folder
 * browser showed it as "/"; and the edit was tested by listing the separately
 * stored folder under the NEW address, where it does not exist. For WebDAV
 * the folder now lives in the URL only.
 */
@RunWith(RobolectricTestRunner::class)
class BackupUrlFolderRuleTest {

    // -- the rule -----------------------------------------------------------

    @Test fun `only WebDAV keeps its folder in the URL`() {
        assertTrue(BackupUrlFolderRule.applies("webdav"))
        for (other in listOf("smb", "sftp", "s3", "ftp", RcloneRemoteStore.BACKEND_LOCAL, "")) {
            assertFalse(other, BackupUrlFolderRule.applies(other))
        }
        assertEquals("", BackupUrlFolderRule.folderAfterConnectionEdit("webdav"))
        assertNull(BackupUrlFolderRule.folderAfterConnectionEdit("smb"))
    }

    @Test fun `a separately stored folder is joined to the URL`() {
        assertEquals("https://nas.local/dav/backups", BackupUrlFolderRule.url("https://nas.local/dav", "backups"))
        assertEquals("https://nas.local/dav/a/b", BackupUrlFolderRule.url(" https://nas.local/dav// ", "/a//b/"))
        assertEquals("https://nas.local/dav", BackupUrlFolderRule.url("https://nas.local/dav", ""))
        assertEquals("https://nas.local/dav/", BackupUrlFolderRule.url("https://nas.local/dav/", "/"))
    }

    @Test fun `each folder component is percent-encoded`() {
        assertEquals(
            "https://nas.local/dav/My%20Backups/50%25%3Fx/%E5%A4%87%E4%BB%BD",
            BackupUrlFolderRule.url("https://nas.local/dav", "My Backups/50%?x/备份"),
        )
        assertEquals("https://h/d/a-b_c.d~e", BackupUrlFolderRule.url("https://h/d", "a-b_c.d~e"))
    }

    @Test fun `a missing folder is told apart from a wrong address or password`() {
        assertTrue(BackupUrlFolderRule.isMissingFolder("error listing: directory not found"))
        assertTrue(BackupUrlFolderRule.isMissingFolder("couldn't list files: Not Found: 404 Not Found"))
        assertFalse(BackupUrlFolderRule.isMissingFolder("401 Unauthorized"))
        assertFalse(BackupUrlFolderRule.isMissingFolder("dial tcp: lookup nas.local: no such host"))
        assertFalse(BackupUrlFolderRule.isMissingFolder("object not found"))
    }

    @Test fun `the URL's folder is made from an address above it`() {
        // Found on the Pixel 4a against a real WebDAV server: rclone cannot
        // create the folder its own URL points at (mkdir of "" is a no-op),
        // so "a folder that doesn't exist yet is created" did nothing. It is
        // created as a child of an address above it; nearest first, so the
        // usual case costs one request, and a deeper one covers a URL with
        // several missing levels.
        assertEquals(
            listOf("https://nas.local/dav/a" to "b", "https://nas.local/dav" to "a/b", "https://nas.local" to "dav/a/b"),
            BackupUrlFolderRule.creationPlans("https://nas.local/dav/a/b/"),
        )
        assertEquals(
            "the folder name is given to rclone decoded",
            "http://h:8080/x" to "My Backups/备份",
            BackupUrlFolderRule.creationPlans("http://h:8080/x/My%20Backups/%E5%A4%87%E4%BB%BD")[1],
        )
        assertEquals("a literal plus stays a plus", "https://h" to "a+b", BackupUrlFolderRule.creationPlans("https://h/a+b").single())
        assertEquals("nothing above the server itself", emptyList<Pair<String, String>>(), BackupUrlFolderRule.creationPlans("https://nas.local/"))
        assertEquals(emptyList<Pair<String, String>>(), BackupUrlFolderRule.creationPlans("not a url"))
    }

    // -- editing a destination saved with a separate folder -------------------

    private val ctx: Context get() = RuntimeEnvironment.getApplication()
    private lateinit var prefs: SharedPreferences
    private lateinit var secrets: SharedPreferences
    private lateinit var store: RcloneRemoteStore

    @Before fun setUp() {
        prefs = ctx.getSharedPreferences("urlfolder-test-remotes", Context.MODE_PRIVATE).also { it.edit().clear().commit() }
        secrets = ctx.getSharedPreferences("urlfolder-test-secrets", Context.MODE_PRIVATE).also { it.edit().clear().commit() }
        store = RcloneRemoteStore(ctx, prefs, secrets)
        store.add(
            name = "nas", backend = "webdav",
            params = mapOf("url" to "https://nas.local/dav", "user" to "me"),
            secret = "pw", path = "backups",
        )
    }

    @Test fun `an edited link is tested at its own root and saved with no separate folder`() {
        val old = store.remote("nas")!!
        val opened = BackupUrlFolderRule.url(old.params.getValue("url"), old.path)
        assertEquals("the editor opens on the full address", "https://nas.local/dav/backups", opened)

        var listed: String? = null
        val saved = store.update(
            name = "nas",
            newParams = mapOf("url" to "https://nas.local/dav/phone", "user" to "me"),
            newPath = BackupUrlFolderRule.folderAfterConnectionEdit("webdav"),
            verify = { candidate, _ -> listed = candidate.listRoot },
        )
        assertEquals("the test lists the URL's own root, not the old folder", "", listed)
        assertEquals("https://nas.local/dav/phone", saved.params["url"])
        assertEquals("", saved.path)
        assertEquals("backup-x.minisbak", saved.join("backup-x.minisbak"))
    }

    @Test fun `a failed test puts the address and the folder back`() {
        try {
            store.update(
                name = "nas",
                newParams = mapOf("url" to "https://wrong.example/dav", "user" to "me"),
                newPath = BackupUrlFolderRule.folderAfterConnectionEdit("webdav"),
                verify = { _, _ -> throw IllegalStateException("401 Unauthorized") },
            )
            fail("the edit must not be saved")
        } catch (_: IllegalStateException) {
        }
        val kept = store.remote("nas")!!
        assertEquals("https://nas.local/dav", kept.params["url"])
        assertEquals("backups", kept.path)
    }

    // -- the screens use the rule ---------------------------------------------

    @Test fun `the add form connects and saves a WebDAV destination without the folder browser`() {
        val screen = ProductionSources.read("ui/settings/backup/RcloneDestinationsScreen.kt")
        assertTrue(screen.contains("val browsesForFolder = pickFolder && !BackupUrlFolderRule.applies(backend.type)"))
        assertTrue(screen.contains("onConnected = if (browsesForFolder) null else {"))
        assertTrue(screen.contains("if (browsesForFolder) R.string.backup_dest_connect"))
        assertTrue(screen.contains("createMissingFolder = pickFolder && BackupUrlFolderRule.applies(backend.type)"))
        assertTrue(screen.contains("R.string.backup_dest_webdav_url_hint"))
        // Seen on the Pixel 4a: after "Connect & Save" the screen showed an
        // empty Add Server form again. The connected candidate briefly sits
        // in `browse`; drawing the folder browser for it threw the form away,
        // and nothing told the screen the save had finished.
        assertTrue(screen.contains("if (pending != null && !BackupUrlFolderRule.applies(pending.remote.backend)) {"))
        val host = screen.substringAfter("if (adding) {").substringBefore("return@SettingsScaffold")
        assertTrue(host, host.contains("onSaved = { savedName ->"))
        assertTrue(host, host.contains("adding = false"))
        assertTrue(host, host.contains("justSaved = savedName"))
    }

    @Test fun `connecting creates the URL's folder only when that folder is what is missing`() {
        val vm = ProductionSources.read("ui/settings/backup/RcloneDestinationsViewModel.kt")
        assertTrue(vm.contains("if (!createMissingFolder || !BackupUrlFolderRule.isMissingFolder(e.message.orEmpty())) throw e"))
        assertTrue(vm.contains("newPath = BackupUrlFolderRule.folderAfterConnectionEdit(backendOf(name))"))
        assertTrue(vm.contains("store.createUrlFolder(remote, secret)"))
        assertFalse("mkdir of the fs root is a no-op on WebDAV", vm.contains("\"remote\" to \"\""))
    }

    @Test fun `saving an edited link creates the URL's folder when only that folder is missing`() {
        // iOS creates it in Edit Connection as well as in Add Server: with no
        // folder browser there is nowhere else to make a new folder.
        val store = ProductionSources.read("backup/remote/RcloneRemoteStore.kt")
        val probe = store.substringAfter("fun probeConnection(").substringBefore("fun dropRcloneSection(")
        assertTrue(probe.contains("if (!BackupUrlFolderRule.applies(probe.backend) || !BackupUrlFolderRule.isMissingFolder(e.message.orEmpty())) throw e"))
        assertTrue(probe.contains("createUrlFolder(candidate, secret)"))
        assertFalse("mkdir of the fs root is a no-op on WebDAV", store.contains("\"remote\" to \"\""))
        assertEquals("listed again after the folder is made", 2, probe.split("RcloneBrowser.listDirectories(probe, probe.listRoot)").size - 1)
    }

    @Test fun `the detail page shows the full address and no folder row for WebDAV`() {
        val detail = ProductionSources.read("ui/settings/backup/BackupDestinationDetail.kt")
        assertTrue(detail.contains("val folderInUrl = BackupUrlFolderRule.applies(r.backend)"))
        assertTrue(detail.contains("if (!folderInUrl) {"))
        assertTrue(detail.contains("BackupUrlFolderRule.url(v, r.path)"))
        assertTrue(detail.contains("R.string.backup_dest_detail_footer_url_folder"))
        assertTrue("the editor opens on the full address", detail.contains("BackupUrlFolderRule.url(remote.params[f.key].orEmpty(), remote.path)"))
    }
}
