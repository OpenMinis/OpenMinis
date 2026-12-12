package com.openminis.app.data.session

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/**
 * [PAR-261120-01] The Rootfs Management page counted the whole rootfs every
 * time it opened, and nothing could stop the walk. The count is now asked
 * for, one at a time, and stops when told to.
 */
class DirectorySizeCancelTest {

    @get:Rule
    val tmp = TemporaryFolder()

    private fun tree(files: Int, name: String = "rootfs"): File {
        val root = tmp.newFolder(name)
        repeat(files) { i ->
            val f = File(root, "d${i % 7}/f$i")
            f.parentFile?.mkdirs()
            f.writeBytes(ByteArray(10))
        }
        return root
    }

    @Test
    fun `a count that is never cancelled is the plain size`() {
        val root = tree(600)
        assertEquals(6000L, SessionStorage.directorySizeOrNull(root) { false })
        assertEquals(6000L, SessionStorage.directorySize(root))
    }

    @Test
    fun `a missing folder is zero, not cancelled`() {
        assertEquals(0L, SessionStorage.directorySizeOrNull(File(tmp.root, "absent")) { true })
    }

    @Test
    fun `a count cancelled from the start gives no size`() {
        assertNull(SessionStorage.directorySizeOrNull(tree(600)) { true })
        // Fewer entries than one check interval: the look after the walk catches it.
        assertNull(SessionStorage.directorySizeOrNull(tree(3, "small")) { true })
    }

    @Test
    fun `a count cancelled part way stops walking`() {
        val root = tree(2000)
        var asked = 0
        val result = SessionStorage.directorySizeOrNull(root) { ++asked >= 2 }
        assertNull(result)
        // Stopped at the second look, not after all ~2000 entries.
        assertEquals(2, asked)
    }

    @Test
    fun `the cancel flag is read every 256 entries, not for every file`() {
        val root = tree(1000)
        var asked = 0
        SessionStorage.directorySizeOrNull(root) { asked++; false }
        // 1000 files + 7 folders + the root = 1008 entries: 3 looks, plus the last one.
        assertEquals(4, asked)
        assertEquals(256, SessionStorage.CANCEL_CHECK_INTERVAL)
    }

    @Test
    fun `the page counts on request only and stops when it is left`() {
        val base = generateSequence(File("").absoluteFile) { it.parentFile }
            .first { File(it, "src/main/java/com/openminis/app").isDirectory }
        val vm = File(base, "src/main/java/com/openminis/app/ui/sandbox/RootfsManagementViewModel.kt").readText()
        val refresh = vm.substringAfter("fun refresh(context: Context)").substringBefore("fun calculateSize")
        assertFalse("refresh() must not start a count", refresh.contains("getRootfsSize"))
        assertTrue(vm.substringAfter("fun calculateSize").substringBefore("fun cancelSizeCalculation").contains("getRootfsSize"))
        val screen = File(base, "src/main/java/com/openminis/app/ui/sandbox/RootfsManagementScreen.kt").readText()
        assertTrue(screen.contains("onDispose { viewModel.cancelSizeCalculation() }"))
        val manager = File(base, "src/main/java/com/openminis/app/sandbox/RootfsManager.kt").readText()
        assertTrue(manager.substringAfter("suspend fun getRootfsSize").substringBefore("suspend fun restoreUserData").contains("directorySizeOrNull"))
    }
}
