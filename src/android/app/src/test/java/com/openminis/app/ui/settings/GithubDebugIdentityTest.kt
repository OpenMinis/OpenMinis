package com.openminis.app.ui.settings

import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class GithubDebugIdentityTest {

    @Test
    fun `only GithubDebug changes package and launcher name`() {
        val gradle = File("build.gradle.kts").readText()
        val manifest = File("src/githubDebug/AndroidManifest.xml").readText()
        val shortcuts = File("src/githubDebug/res/xml/shortcuts.xml").readText()

        assertTrue(gradle.contains("selector().withName(\"githubDebug\")"))
        assertTrue(gradle.contains("variant.applicationId.set(\"com.openminis.app.githubdebug\")"))
        assertTrue(manifest.contains("android:label=\"OpenMinis Debug\""))
        assertTrue(shortcuts.contains("android:targetPackage=\"com.openminis.app.githubdebug\""))
        assertTrue(gradle.contains("applicationId = \"com.openminis.app\""))
    }
}
