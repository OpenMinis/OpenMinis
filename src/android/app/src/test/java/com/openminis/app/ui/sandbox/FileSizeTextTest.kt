package com.openminis.app.ui.sandbox

import android.text.format.Formatter
import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import java.io.File

/**
 * [FIX-261121-04] (OpenMinis/OpenMinis#593) Every file size in the file
 * browser and the file preview was blank on a device: FileItem.formattedSize
 * called Formatter.formatFileSize(null, size), and Android returns "" for a
 * null context. Not R8, not the locale: the same empty string comes back
 * here, in a debug JVM. The size is now formatted with a context, in one
 * place, and no caller can pass null.
 */
@RunWith(RobolectricTestRunner::class)
class FileSizeTextTest {
    private val context get() = RuntimeEnvironment.getApplication()

    private fun item(size: Long) = FileItem(file = File("/tmp/a.bin"), name = "a.bin", isDirectory = false, isSymlink = false, size = size)

    @Test fun `the cause - Android formats nothing without a context`() {
        assertEquals("", Formatter.formatFileSize(null, 1_500_000L))
    }

    @Test fun `a file's size is written out, digits and unit`() {
        for (bytes in listOf(0L, 1L, 999L, 1_500L, 5_242_687L, 150_000_000L, 1_887_436_800L)) {
            val text = item(bytes).formattedSize(context)
            assertTrue("$bytes -> '$text'", text.isNotBlank())
            assertTrue("$bytes -> '$text' has a number", text.any { it.isDigit() })
            assertTrue("$bytes -> '$text' has a unit", text.any { it.isLetter() })
            assertEquals("the same as the system writes it", Formatter.formatFileSize(context, bytes), text)
        }
    }

    @Test fun `larger files read as larger units`() {
        val kb = item(1_500L).formattedSize(context)
        val mb = item(5_242_687L).formattedSize(context)
        val gb = item(1_887_436_800L).formattedSize(context)
        assertEquals("three different texts", 3, setOf(kb, mb, gb).size)
        assertTrue(mb, mb.contains("5"))
        assertTrue(gb, gb.contains("1"))
    }

    @Test fun `no sandbox screen formats a size without a context`() {
        for (f in listOf("ui/sandbox/FileBrowserViewModel.kt", "ui/sandbox/FilePreviewScreen.kt", "ui/sandbox/FileBrowserScreen.kt")) {
            val src = ProductionSources.read(f)
            assertFalse("$f passes a null context", Regex("format(Short)?FileSize\\(\\s*null").containsMatchIn(src))
            assertFalse("$f still reads the old property", Regex("\\.formattedSize(?!\\()").containsMatchIn(src))
        }
        val all = ProductionSources.allKotlinFiles().filter { Regex("format(Short)?FileSize\\(\\s*null").containsMatchIn(it.readText()) }
        assertTrue("null context anywhere in the app: ${all.map { it.name }}", all.isEmpty())
    }

    @Test fun `the preview's places and the browser's row go through the one formatter`() {
        val preview = ProductionSources.read("ui/sandbox/FilePreviewScreen.kt")
        assertEquals("image, audio, video, CSV note, APK, archive header, attributes", 7, preview.split("item.formattedSize(").size - 1)
        assertEquals("archive entries and the truncation notice", 2, preview.split("FileSizeText.format(LocalContext.current,").size - 1)
        assertTrue(ProductionSources.read("ui/sandbox/FileBrowserScreen.kt").contains("item.formattedSize(androidx.compose.ui.platform.LocalContext.current)"))
        assertTrue(ProductionSources.read("ui/sandbox/FileBrowserViewModel.kt").contains("fun format(context: android.content.Context, bytes: Long): String = Formatter.formatFileSize(context, bytes)"))
    }
}
