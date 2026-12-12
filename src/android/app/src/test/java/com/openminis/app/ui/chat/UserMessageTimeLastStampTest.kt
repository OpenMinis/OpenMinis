package com.openminis.app.ui.chat

import androidx.room.Room
import com.openminis.app.data.db.AppDatabase
import com.openminis.app.data.repository.ChatRepository
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import java.time.ZoneId

/**
 * [FIX-261029-22] "The last stamp" is the newest user row that HAS a sentTime
 * (ChatDao.lastSentTime), not the newest user row: sub agents' reports and
 * prompts sent within 15 minutes carry none and take no part.
 */
@RunWith(RobolectricTestRunner::class)
class UserMessageTimeLastStampTest {

    private lateinit var db: AppDatabase
    private lateinit var repo: ChatRepository
    private val sh = ZoneId.of("Asia/Shanghai")
    // 2026-10-29 10:00:00 +08:00
    private val ten = 1_793_239_200_000L

    @Before fun setUp() {
        db = Room.inMemoryDatabaseBuilder(org.robolectric.RuntimeEnvironment.getApplication(), AppDatabase::class.java)
            .allowMainThreadQueries().build()
        repo = ChatRepository(db.chatDao())
    }

    @After fun tearDown() { db.close() }

    /** What userPromptSentTime does, against the real table, at a given clock. */
    private suspend fun send(sid: String, minute: Int, text: String = "hi"): String? {
        val now = ten + minute * 60_000L
        val stamp = if (UserMessageTime.hasText(text) && UserMessageTime.isDue(now, repo.lastSentTime(sid)))
            UserMessageTime.stamp(now, sh) else null
        repo.appendMessage(sid, "user", "[]", sentTime = stamp)
        repo.appendMessage(sid, "assistant", "[]")
        return stamp
    }

    @Test fun `the chain 10-00 stamped, 10-05 and 10-10 not, 10-16 stamped, 10-31 not, 10-32 stamped`() = runBlocking {
        val sid = repo.createSession("chain").id
        assertNull(repo.lastSentTime(sid))
        val chain = listOf(0, 5, 10, 16, 20, 31, 32).map { m ->
            val s = send(sid, m)
            // A sub agent's report between prompts: stored without a stamp.
            repo.appendMessage(sid, "user", "[]", sentTime = null)
            "$m=" + (s?.takeLast(12) ?: "-")
        }
        assertEquals(listOf("0=10:00 +08:00", "5=-", "10=-", "16=10:16 +08:00", "20=-", "31=-", "32=10:32 +08:00"), chain)
        assertEquals("2026-10-29 10:32 +08:00", repo.lastSentTime(sid))
    }

    @Test fun `a session from before stamps gets one on its next prompt, old rows stay unstamped`() = runBlocking {
        val sid = repo.createSession("old").id
        repo.appendMessage(sid, "user", "[]")
        repo.appendMessage(sid, "assistant", "[]")
        assertNull(repo.lastSentTime(sid))
        assertEquals("2026-10-29 10:01 +08:00", send(sid, 1))
    }

    @Test fun `an image alone is not stamped and does not reset the 15 minutes`() = runBlocking {
        val sid = repo.createSession("img").id
        assertNull("an image alone, even first in a new chat", send(sid, 0, text = ""))
        assertEquals("2026-10-29 10:00 +08:00", send(sid, 0, text = "hello"))
        assertNull("10:05 image alone", send(sid, 5, text = ""))
        assertNull("10:07 whitespace and an image", send(sid, 7, text = " \n "))
        assertEquals("10:16 text: 16 minutes after 10:00", "2026-10-29 10:16 +08:00", send(sid, 16, text = "and this?"))
    }

    @Test fun `sessions do not see each other's stamps`() = runBlocking {
        val a = repo.createSession("a").id
        val b = repo.createSession("b").id
        send(a, 0)
        assertNull(repo.lastSentTime(b))
    }
}
