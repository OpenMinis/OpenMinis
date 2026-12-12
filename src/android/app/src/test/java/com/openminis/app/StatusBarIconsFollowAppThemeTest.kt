package com.openminis.app

import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [UI-261106-02] The status and navigation bar icons follow Minis's own theme.
 *
 * SystemBarStyle.auto decides the icon colour from the system night mode. With
 * the phone dark and Minis set to Light, the icons stayed white on a white page.
 * MainActivity therefore sets the icon colour from `darkTheme` itself, after
 * enableEdgeToEdge (which would otherwise overwrite it).
 */
class StatusBarIconsFollowAppThemeTest {

    @Test
    fun `the bar icons are set from the app theme after edge-to-edge`() {
        val src = ProductionSources.read("MainActivity.kt")
        val edge = src.indexOf("enableEdgeToEdge(statusBarStyle = barStyle")
        val status = src.indexOf("isAppearanceLightStatusBars = !darkTheme")
        val nav = src.indexOf("isAppearanceLightNavigationBars = !darkTheme")
        assertTrue("enableEdgeToEdge call missing", edge > 0)
        assertTrue("status bar icons must follow the app theme, after edge-to-edge", status > edge)
        assertTrue("navigation bar icons must follow the app theme, after edge-to-edge", nav > edge)
    }

    /**
     * [UI-261108-01] Material3's ModalBottomSheet sets its dialog window's bar
     * icons from isSystemInDarkTheme(), which reads LocalConfiguration. MinisTheme
     * provides a Configuration whose night mode is the app's theme, so every
     * sheet keeps the icon colour of the page under it.
     */
    @Test
    fun `sheets read the app theme as the night mode`() {
        val theme = ProductionSources.read("ui/theme/Theme.kt")
        assertTrue(theme.contains("LocalConfiguration provides configuration,"))
        assertTrue(theme.contains("val configuration = appThemeConfiguration(LocalConfiguration.current, darkTheme)"))
        assertTrue(theme.contains("uiMode = (uiMode and mask.inv()) or night"))
    }
}
