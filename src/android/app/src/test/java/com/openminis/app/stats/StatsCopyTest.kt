package com.openminis.app.stats

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FEAT-261115-06] The notice and Settings copy name what v3 collects (chat
 * activity, crashes) and no longer claims feature usage counts, which v3
 * does not collect. Wording: privacy draft, sections 3 and 4.
 */
class StatsCopyTest {

    private fun strings(dir: String): Map<String, String> {
        var d: File? = File("").absoluteFile
        while (d != null) {
            for (c in listOf("src/main/res/$dir/strings.xml", "app/src/main/res/$dir/strings.xml")) {
                val f = File(d, c)
                if (f.isFile) {
                    return Regex("""<string name="(stats_[a-z_]+)">(.*?)</string>""", RegexOption.DOT_MATCHES_ALL)
                        .findAll(f.readText()).associate { it.groupValues[1] to it.groupValues[2] }
                }
            }
            d = d.parentFile
        }
        error("$dir/strings.xml not found")
    }

    private val keys = listOf("stats_notice_body", "stats_notice_body_consent", "stats_switch_subtitle")

    private fun file(dir: String): String {
        var d: File? = File("").absoluteFile
        while (d != null) {
            for (c in listOf("src/main/res/$dir/strings.xml", "app/src/main/res/$dir/strings.xml")) {
                val f = File(d, c)
                if (f.isFile) return f.readText()
            }
            d = d.parentFile
        }
        error("$dir/strings.xml not found")
    }

    @Test
    fun `notice is the formal wording with three buttons, and the preview has its fields and five ranges per tier`() {
        val en = strings("values")
        val zh = strings("values-zh")
        assertTrue(en.getValue("stats_notice_title") == "About anonymous usage statistics")
        assertTrue(zh.getValue("stats_notice_title") == "关于匿名使用统计")
        assertFalse(zh.getValue("stats_notice_body").contains("从当前版本开始"))
        assertFalse(en.getValue("stats_notice_body").contains("Starting with this version"))
        assertTrue(zh.getValue("stats_notice_got_it") == "我知道了")
        assertTrue(zh.getValue("stats_notice_learn_more") == "了解更多")
        for (dir in listOf("values", "values-zh")) {
            val s = strings(dir)
            for (f in listOf("date", "launches", "usage_time", "new_chats", "active_chats", "chat_turns", "crashes", "app_version", "channel", "os", "language")) {
                assertTrue("$dir stats_field_$f", s.containsKey("stats_field_$f"))
            }
            val text = file(dir)
            for (a in listOf("stats_tier_launches", "stats_tier_usage_time", "stats_tier_chats", "stats_tier_turns")) {
                val body = Regex("""<string-array name="$a">(.*?)</string-array>""", RegexOption.DOT_MATCHES_ALL).find(text)
                    ?: error("$dir $a missing")
                assertTrue("$dir $a has 5 items", Regex("<item>").findAll(body.groupValues[1]).count() == 5)
            }
        }
    }

    @Test
    fun `the switch explains the opt-out record in the privacy draft's words`() {
        // [FEAT-261115-14] legal/PRIVACY_DRAFT.md, the settings page's "Turn off" / "关闭" item.
        assertEquals(
            "To know how many people turn this off, we send one minimal opt-out record at that moment (date, platform, app version and channel only — no usage data), and nothing after that.",
            strings("values").getValue("stats_switch_optout_note"),
        )
        assertEquals(
            "为了解有多少用户关闭了该功能，我们会在关闭时发送一条最小的关闭记录（仅包含日期、平台、应用版本和渠道，不含任何使用数据），此后不再发送任何数据。",
            strings("values-zh").getValue("stats_switch_optout_note"),
        )
        val ui = File(file("values").let { "" } + "").let {
            var d: File? = File("").absoluteFile
            var found: String? = null
            while (d != null && found == null) {
                for (c in listOf("src/main/java/com/openminis/app/stats/StatsUi.kt", "app/src/main/java/com/openminis/app/stats/StatsUi.kt")) {
                    val f = File(d, c)
                    if (f.isFile) found = f.readText()
                }
                d = d.parentFile
            }
            found ?: error("StatsUi.kt not found")
        }
        assertTrue("shown under the switch", ui.contains("stringResource(R.string.stats_switch_optout_note)"))
    }

    @Test
    fun `english copy names chat activity and crashes, not feature usage`() {
        val s = strings("values")
        for (k in keys) {
            val v = s.getValue(k)
            assertFalse(k, v.contains("feature usage", ignoreCase = true))
            assertTrue(k, v.contains("chat activity") || v.contains("new and active chats"))
            assertTrue(k, v.contains("crash"))
        }
    }

    @Test
    fun `chinese copy names chat activity and crashes, not feature usage`() {
        val s = strings("values-zh")
        for (k in keys) {
            val v = s.getValue(k)
            assertFalse(k, v.contains("功能使用次数"))
            assertTrue(k, v.contains("闪退次数"))
        }
    }
}
