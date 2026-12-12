package com.openminis.app.ui.sessions

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.double
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * [PAR-261028-08] The Unread section's rules run against the cases iOS ships
 * (src/shared/session-list/unread-partition-cases.json): 39 partition cases and
 * 18 lifecycle cases replayed through [UnreadRetention.reduce].
 *
 * [FEAT-261107-09] Spec v2: the `recent` block (28 partition cases, 27
 * lifecycle cases) runs against [UnreadPartition.partitionRecent] and
 * [RecentRetention.reduce]. Both suites run whichever mode ships.
 */
class UnreadPartitionSharedCasesTest {

    private val root: JsonObject by lazy {
        var dir: File? = File("").absoluteFile
        var f: File? = null
        while (dir != null && f == null) {
            f = File(dir, "src/shared/session-list/unread-partition-cases.json").takeIf { it.isFile }
            dir = dir.parentFile
        }
        Json.parseToJsonElement(requireNotNull(f) { "shared cases not found" }.readText()).jsonObject
    }

    private fun JsonObject.bool(k: String, d: Boolean) = this[k]?.jsonPrimitive?.boolean ?: d
    private fun times(e: JsonElement?): Map<String, Double> =
        (e as? JsonObject)?.mapValues { it.value.jsonPrimitive.double } ?: emptyMap()

    private fun sessions(c: JsonObject) = c["sessions"]!!.jsonArray.map {
        val o = it.jsonObject
        UnreadPartition.Session(
            id = o["id"]!!.jsonPrimitive.content,
            updatedAt = o["updatedAt"]!!.jsonPrimitive.double,
            isPinned = o.bool("pinned", false),
            folderId = o["folderId"]?.jsonPrimitive?.content,
            isChild = o["parentId"] != null && o["parentId"] !is JsonNull,
        )
    }

    private fun folders(c: JsonObject) = (c["folders"] as? JsonArray).orEmpty().map {
        UnreadPartition.Folder(it.jsonObject["id"]!!.jsonPrimitive.content, it.jsonObject["name"]!!.jsonPrimitive.content)
    }

    private fun sourceName(s: UnreadPartition.Source) = when (s) {
        UnreadPartition.Source.None -> "none"
        UnreadPartition.Source.Pinned -> "pinned"
        is UnreadPartition.Source.InFolder -> "folder:${s.id}"
    }

    /**
     * [PAR-261028-09] The cases predate the "more than 4 pinned + groups" gate
     * (their fixture has 1 pin and 2 groups), so a case runs gated only when
     * it says so with "activationThreshold". The gate's own cases are in
     * UnreadSectionGateTest.
     */
    private fun threshold(c: JsonObject): Int =
        c["activationThreshold"]?.jsonPrimitive?.int ?: UnreadPartition.NO_THRESHOLD

    /** The section as plain values, in the JSON's shape. */
    private fun render(section: UnreadPartition.Section?): Any? = section?.let { s ->
        mapOf(
            "rows" to s.rows.map { listOf(it.id, it.rowId, sourceName(it.source), it.isRead) },
            "hiddenCount" to s.hiddenCount, "totalUnread" to s.totalUnread,
            "readCount" to s.readCount, "collapsed" to s.collapsed,
        )
    }

    private fun expected(e: JsonElement?): Any? = (e as? JsonObject)?.let { s ->
        mapOf(
            "rows" to s["rows"]!!.jsonArray.map {
                val r = it.jsonObject
                listOf(r["id"]!!.jsonPrimitive.content, r["rowId"]!!.jsonPrimitive.content,
                    r["source"]!!.jsonPrimitive.content, r.bool("read", false))
            },
            "hiddenCount" to s["hiddenCount"]!!.jsonPrimitive.int, "totalUnread" to s["totalUnread"]!!.jsonPrimitive.int,
            "readCount" to (s["readCount"]?.jsonPrimitive?.int ?: 0), "collapsed" to s.bool("collapsed", false),
        )
    }

    private fun recentRender(section: UnreadPartition.Section?): Any? = section?.let { s ->
        mapOf(
            "rows" to s.rows.map { listOf(it.id, it.rowId, sourceName(it.source), it.isRead, it.isRunning) },
            "hiddenCount" to s.hiddenCount, "totalUnread" to s.totalUnread,
            "readCount" to s.readCount, "collapsed" to s.collapsed,
        )
    }

    private fun recentExpected(e: JsonElement?): Any? = (e as? JsonObject)?.let { s ->
        mapOf(
            "rows" to s["rows"]!!.jsonArray.map {
                val r = it.jsonObject
                listOf(r["id"]!!.jsonPrimitive.content, r["rowId"]!!.jsonPrimitive.content,
                    r["source"]!!.jsonPrimitive.content, r.bool("read", false), r.bool("running", false))
            },
            "hiddenCount" to s["hiddenCount"]!!.jsonPrimitive.int, "totalUnread" to s["totalUnread"]!!.jsonPrimitive.int,
            "readCount" to (s["readCount"]?.jsonPrimitive?.int ?: 0), "collapsed" to s.bool("collapsed", false),
        )
    }

    private fun ids(e: JsonElement?): Set<String> =
        (e as? JsonArray).orEmpty().mapTo(HashSet()) { it.jsonPrimitive.content }

    /** v2 names the gate's input aboveFoldCount; absent = no gate. */
    private fun recentGate(c: JsonObject): Pair<Int?, Int> =
        c["aboveFoldCount"]?.jsonPrimitive?.int?.let { it to UnreadPartition.ACTIVATION_THRESHOLD }
            ?: (null to UnreadPartition.NO_THRESHOLD)

    private val recent: JsonObject get() = root["recent"]!!.jsonObject

    @Test
    fun `the shipped mode and window match the spec`() {
        assertEquals(if (HomeSection.RECENT) "recent" else "unread", root["mode"]!!.jsonPrimitive.content)
        assertEquals(recent["windowSeconds"]!!.jsonPrimitive.double, HomeSection.RECENT_WINDOW_SECONDS, 0.0)
        assertEquals(5, recent["defaultMaxVisible"]!!.jsonPrimitive.int)
    }

    @Test
    fun `recent partition cases`() {
        val cases = recent["cases"]!!.jsonArray
        assertTrue(cases.size >= 28)
        for (el in cases) {
            val c = el.jsonObject
            val label = "recent case ${c["id"]!!.jsonPrimitive.content}: ${c["name"]?.jsonPrimitive?.content}"
            val (anchor, threshold) = recentGate(c)
            val out = UnreadPartition.partitionRecent(
                sessions = sessions(c), folders = folders(c),
                unread = times(c["unread"]), activeAt = times(c["activeAt"]), running = ids(c["running"]),
                searchActive = c.bool("search", false), enabled = c.bool("enabled", true),
                maxVisible = c["maxVisible"]?.jsonPrimitive?.int ?: 5,
                collapsed = c.bool("collapsed", false), showAll = c.bool("showAll", false),
                anchorCount = anchor, activationThreshold = threshold,
            )
            val exp = c["expect"]!!.jsonObject
            assertEquals(label, recentExpected(exp["section"]), recentRender(out.section))
            exp["mirrored"]?.let { m -> assertEquals(label, ids(m), out.mirroredIds) }
        }
    }

    @Test
    fun `recent lifecycle cases`() {
        val cases = recent["lifecycle"]!!.jsonArray
        assertTrue(cases.size >= 27)
        val window = recent["windowSeconds"]!!.jsonPrimitive.double
        for (el in cases) {
            val c = el.jsonObject
            val label = "recent lifecycle ${c["id"]!!.jsonPrimitive.content}: ${c["name"]?.jsonPrimitive?.content}"
            var s = RecentRetention.State()
            for (ev in c["events"]!!.jsonArray) {
                val o = ev.jsonObject
                val id = o["id"]?.jsonPrimitive?.content
                val at = o["at"]?.jsonPrimitive?.double ?: 0.0
                val ret = o["retention"]?.jsonPrimitive?.double ?: window
                val e = when (val t = o["type"]!!.jsonPrimitive.content) {
                    "unread" -> RecentRetention.Event.Unread(id!!, at)
                    "read" -> RecentRetention.Event.Read(id!!, at)
                    "markAllRead" -> RecentRetention.Event.MarkAllRead(at)
                    "undo" -> RecentRetention.Event.Undo
                    "active" -> RecentRetention.Event.Active(id!!, at)
                    "runStart" -> RecentRetention.Event.RunStart(id!!, at)
                    "runEnd" -> RecentRetention.Event.RunEnd(id!!, at)
                    "remoteUpdate" -> RecentRetention.Event.RemoteUpdate(id!!, at)
                    "expire" -> RecentRetention.Event.Expire(at, ret)
                    "foreground" -> RecentRetention.Event.Foreground(at, ret)
                    "coldStart" -> RecentRetention.Event.ColdStart(at, ret)
                    else -> error("$label: unknown event $t")
                }
                s = RecentRetention.reduce(s, e)
            }
            val exp = c["expect"]!!.jsonObject
            assertEquals(label, times(exp["unread"]), s.unread)
            assertEquals(label, times(exp["activeAt"]), s.activeAt)
            assertEquals(label, ids(exp["running"]), s.running)
            if ("section" in exp) {
                val (anchor, threshold) = recentGate(c)
                val out = UnreadPartition.partitionRecent(
                    sessions = sessions(c), folders = folders(c),
                    unread = s.unread, activeAt = s.activeAt, running = s.running,
                    searchActive = false, enabled = true, maxVisible = 5, collapsed = false, showAll = false,
                    anchorCount = anchor, activationThreshold = threshold,
                )
                assertEquals(label, recentExpected(exp["section"]), recentRender(out.section))
            }
        }
    }

    @Test
    fun `partition cases`() {
        val cases = root["cases"]!!.jsonArray
        assertTrue(cases.size >= 39)
        for (el in cases) {
            val c = el.jsonObject
            val label = "case ${c["id"]!!.jsonPrimitive.content}: ${c["name"]?.jsonPrimitive?.content}"
            val out = UnreadPartition.partition(
                sessions = sessions(c), folders = folders(c),
                unread = times(c["unread"]), readAt = times(c["readAt"]),
                searchActive = c.bool("search", false), enabled = c.bool("enabled", true),
                maxVisible = c["maxVisible"]?.jsonPrimitive?.int ?: 5,
                collapsed = c.bool("collapsed", false), showAll = c.bool("showAll", false),
                anchorCount = c["anchorCount"]?.jsonPrimitive?.int,
                activationThreshold = threshold(c),
            )
            val exp = c["expect"]!!.jsonObject
            assertEquals(label, expected(exp["section"]), render(out.section))
            exp["mirrored"]?.let { m ->
                assertEquals(label, m.jsonArray.map { it.jsonPrimitive.content }.toSet(), out.mirroredIds)
            }
        }
    }

    @Test
    fun `lifecycle cases`() {
        val cases = root["lifecycle"]!!.jsonArray
        assertTrue(cases.size >= 18)
        for (el in cases) {
            val c = el.jsonObject
            val label = "lifecycle ${c["id"]!!.jsonPrimitive.content}: ${c["name"]?.jsonPrimitive?.content}"
            var s = UnreadRetention.State()
            for (ev in c["events"]!!.jsonArray) {
                val o = ev.jsonObject
                val id = o["id"]?.jsonPrimitive?.content
                val at = o["at"]?.jsonPrimitive?.double ?: 0.0
                val ret = o["retention"]?.jsonPrimitive?.double ?: UnreadRetention.DEFAULT_SECONDS
                val e = when (val t = o["type"]!!.jsonPrimitive.content) {
                    "unread" -> UnreadRetention.Event.Unread(id!!, at)
                    "read" -> UnreadRetention.Event.Read(id!!, at)
                    "markAllRead" -> UnreadRetention.Event.MarkAllRead(at)
                    "undo" -> UnreadRetention.Event.Undo
                    "expire" -> UnreadRetention.Event.Expire(at, ret)
                    "foreground" -> UnreadRetention.Event.Foreground(at, ret)
                    "coldStart" -> UnreadRetention.Event.ColdStart(at, ret)
                    else -> error("$label: unknown event $t")
                }
                s = UnreadRetention.reduce(s, e)
            }
            val exp = c["expect"]!!.jsonObject
            assertEquals(label, times(exp["unread"]), s.unread)
            assertEquals(label, times(exp["readAt"]), s.readAt)
            if ("section" in exp) {
                val out = UnreadPartition.partition(
                    sessions = sessions(c), folders = folders(c), unread = s.unread, readAt = s.readAt,
                    searchActive = false, enabled = true, maxVisible = 5, collapsed = false, showAll = false,
                    anchorCount = c["anchorCount"]?.jsonPrimitive?.int, activationThreshold = threshold(c),
                )
                assertEquals(label, expected(exp["section"]), render(out.section))
            }
        }
    }
}
