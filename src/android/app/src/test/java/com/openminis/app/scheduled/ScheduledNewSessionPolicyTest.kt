package com.openminis.app.scheduled

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [T-android-scheduled-new-session-policy] The newSessionPolicy sub-option on
 * a NewSession-targeted task: JSON compat with tasks written before the field
 * existed, and the policy-parse fallbacks the runner relies on.
 */
class ScheduledNewSessionPolicyTest {

    private fun task(policy: String) = ScheduledTask(
        id = "T1",
        label = "Weather",
        timeOfDayHour = 8,
        timeOfDayMinute = 0,
        repeatMode = ScheduledRepeatMode.DAILY,
        prompt = "Summarise the weather",
        targetMode = ScheduledTargetMode.NewSession,
        newSessionPolicy = policy,
        createdAt = 1L,
    )

    @Test
    fun `default tasks deserialize to ALWAYS_NEW`() {
        val json = task(ScheduledTask.NEW_SESSION_POLICY_ALWAYS_NEW).toJson()
        // Default is omitted from the JSON entirely (old-store byte compat).
        assertTrue(!json.has("newSessionPolicy"))
        assertEquals(
            ScheduledTask.NEW_SESSION_POLICY_ALWAYS_NEW,
            ScheduledTask.fromJson(json).newSessionPolicy,
        )
    }

    @Test
    fun `a legacy task without the field reads as ALWAYS_NEW`() {
        // Same shape an older build wrote: no newSessionPolicy key at all.
        val json = task(ScheduledTask.NEW_SESSION_POLICY_ALWAYS_NEW).toJson()
        assertEquals(
            ScheduledTask.NEW_SESSION_POLICY_ALWAYS_NEW,
            ScheduledTask.fromJson(json).newSessionPolicy,
        )
    }

    @Test
    fun `THEN_FOLLOW_UP round-trips`() {
        val back = ScheduledTask.fromJson(
            task(ScheduledTask.NEW_SESSION_POLICY_THEN_FOLLOW_UP).toJson(),
        )
        assertEquals(ScheduledTask.NEW_SESSION_POLICY_THEN_FOLLOW_UP, back.newSessionPolicy)
    }

    @Test
    fun `an unknown policy value falls back to ALWAYS_NEW`() {
        assertEquals(
            ScheduledTask.NEW_SESSION_POLICY_ALWAYS_NEW,
            ScheduledTask.parseNewSessionPolicy("SOMETHING_ELSE"),
        )
        assertEquals(
            ScheduledTask.NEW_SESSION_POLICY_ALWAYS_NEW,
            ScheduledTask.parseNewSessionPolicy(null),
        )
        assertEquals(
            ScheduledTask.NEW_SESSION_POLICY_THEN_FOLLOW_UP,
            ScheduledTask.parseNewSessionPolicy(ScheduledTask.NEW_SESSION_POLICY_THEN_FOLLOW_UP),
        )
    }

    @Test
    fun `withFollowUpTarget rewrites the task as an explicit follow-up`() {
        val converted = task(ScheduledTask.NEW_SESSION_POLICY_THEN_FOLLOW_UP)
            .withFollowUpTarget("S1")

        // The edit screen reads targetMode, so this is what makes it open on
        // "Follow up in" with the freshly created chat preselected.
        assertEquals(ScheduledTargetMode.AppendToSession("S1"), converted.targetMode)
        assertEquals(ScheduledTask.NEW_SESSION_POLICY_ALWAYS_NEW, converted.newSessionPolicy)
        assertEquals("S1", converted.lastResultSessionId)

        // And it survives the store round-trip the next fire reads.
        val back = ScheduledTask.fromJson(converted.toJson())
        assertEquals(ScheduledTargetMode.AppendToSession("S1"), back.targetMode)
        assertEquals(ScheduledTask.NEW_SESSION_POLICY_ALWAYS_NEW, back.newSessionPolicy)
        assertEquals("S1", back.lastResultSessionId)
    }
}
