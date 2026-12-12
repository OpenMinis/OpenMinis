package com.openminis.app.sandbox

import com.openminis.app.sandbox.SeccompFallbackPolicy.ProbeVerdict

/**
 * [FIX-261030-12] The retry decisions of one fresh-process command, lifted
 * out of [ExecutionCoordinator.executeFresh] so they can be tested with fake
 * runs: how many times the command runs is the safety property here.
 *
 * Two paths may want a second run:
 * - GH#186: an instant, silent death by signal ([SeccompFallbackPolicy.shouldRetryWithoutSeccomp]);
 * - FIX-261030-09: an ENOSYS storm, now confirmed by [SeccompFallbackPolicy.PROBE_COMMAND]
 *   before anything is switched or re-run.
 *
 * They share ONE re-run: whichever comes first spends it, so the command runs
 * at most twice. The probe is a separate, fixed command; it never re-runs the
 * user's command.
 */
internal class ProotRetryFlow(
    private val compat: Compat,
    private val tracker: SeccompFallbackPolicy.EnosysStormTracker,
    private val log: (String) -> Unit,
) {

    /** What the flow needs from [ProotCompatMode]; an interface so tests can fake it. */
    interface Compat {
        val useNoSeccomp: Boolean
        val mayProbe: Boolean
        /** Whether later commands now run in compatibility mode ([ProotCompatMode.recordConfirmed]). */
        fun recordConfirmed(why: String): Boolean
        fun recordIneffective(why: String)
        fun recordFalseAlarm()
    }

    /** One finished proot run. */
    data class Run(val output: String, val exitCode: Int, val outputChars: Long, val durationMs: Long)

    /**
     * @property runs how many times the USER's command ran (1 or 2).
     * @property note text for the caller to show after the output, or null.
     */
    data class Outcome(val run: Run, val runs: Int, val note: String?)

    /**
     * @param attempt runs the user's command; `true` = compatibility mode.
     * @param probe runs [SeccompFallbackPolicy.PROBE_COMMAND]; `true` = compatibility mode.
     * @param switchNote, ineffectiveNote texts for the caller (see [ProotCompatMode]).
     */
    suspend fun run(
        command: String,
        why: String,
        attempt: suspend (Boolean) -> Run,
        probe: suspend (Boolean) -> Run,
        switchNote: (rerun: Boolean) -> String,
        ineffectiveNote: () -> String,
        assertionNote: (rerun: Boolean) -> String = switchNote,
    ): Outcome {
        val compatAtStart = compat.useNoSeccomp
        // Starting in compatibility mode already spent the one switch the
        // signal path could make.
        var rerunSpent = compatAtStart
        var runs = 1
        var r = attempt(compatAtStart)

        if (SeccompFallbackPolicy.shouldRetryWithoutSeccomp(
                exitCode = r.exitCode,
                durationMs = r.durationMs,
                // [FIX-261027-18] What the command printed, not the kept text.
                producedOutput = r.outputChars > 0,
                alreadyRetried = rerunSpent,
            )
        ) {
            rerunSpent = true
            runs++
            log(SeccompFallbackPolicy.retryLogLine(r.exitCode, r.durationMs, "fresh shell command"))
            r = attempt(true)
        }

        // [FIX-261031-11, GH #424] proot's seccomp-path assertion is its own
        // proof: switch without a probe (it is intermittent; a probe would
        // most likely pass). The re-run rule is the ENOSYS one.
        if (!compatAtStart && SeccompFallbackPolicy.isSeccompPathAssertion(r.exitCode, r.output)) {
            // [FIX-261031-12] Only a switch that happened is announced or re-run.
            if (!compat.recordConfirmed("$why: proot seccomp-path assertion")) {
                log("[proot-compat] seccomp-path assertion, but compatibility mode is off on this device - not switched, not re-run")
                return Outcome(r, runs, null)
            }
            val rerun = !rerunSpent && SeccompFallbackPolicy.isSafeToRerun(command, r.output)
            log(SeccompFallbackPolicy.assertionSwitchLogLine("fresh shell command", rerun))
            if (rerun) {
                runs++
                r = attempt(true)
            }
            return Outcome(r, runs, assertionNote(rerun))
        }

        if (!tracker.record(r.exitCode, r.output)) return Outcome(r, runs, null)
        if (!compat.mayProbe) {
            log("[proot-compat] ENOSYS storm ignored: probe budget for this process spent on false alarms")
            return Outcome(r, runs, null)
        }

        if (compatAtStart) {
            // Already in compatibility mode: is it still working?
            val p = probe(true)
            if (SeccompFallbackPolicy.probePasses(p.exitCode, p.output)) {
                compat.recordFalseAlarm()
                log("[proot-compat] ENOSYS storm in compatibility mode, but the probe passes - the program's own ENOSYS")
                return Outcome(r, runs, null)
            }
            compat.recordIneffective(why)
            log("[proot-compat] probe fails in compatibility mode too - turning it off (FIX-261030-12)")
            return Outcome(r, runs, ineffectiveNote())
        }

        val fast = probe(false)
        // The compatibility-mode probe only matters when the fast one failed
        // with ENOSYS; any other failure is INCONCLUSIVE whatever it says.
        val compatProbe = if (
            SeccompFallbackPolicy.probePasses(fast.exitCode, fast.output) ||
            !SeccompFallbackPolicy.hasEnosysText(fast.output)
        ) null else probe(true)
        val verdict = SeccompFallbackPolicy.probeVerdict(fast.exitCode, fast.output, compatProbe?.exitCode, compatProbe?.output)
        log("[proot-compat] ENOSYS storm probe verdict: $verdict")
        return when (verdict) {
            ProbeVerdict.FALSE_ALARM -> {
                compat.recordFalseAlarm()
                Outcome(r, runs, null)
            }
            ProbeVerdict.INCONCLUSIVE -> Outcome(r, runs, null)
            ProbeVerdict.INEFFECTIVE -> {
                compat.recordIneffective(why)
                Outcome(r, runs, ineffectiveNote())
            }
            ProbeVerdict.CONFIRMED -> {
                // [FIX-261031-12] Only a switch that happened is announced or re-run.
                if (!compat.recordConfirmed(why)) {
                    log("[proot-compat] probe confirmed, but compatibility mode is off on this device - not switched, not re-run")
                    return Outcome(r, runs, null)
                }
                val rerun = !rerunSpent && SeccompFallbackPolicy.isSafeToRerun(command, r.output)
                log(SeccompFallbackPolicy.enosysRetryLogLine("fresh shell command", rerun))
                if (rerun) {
                    runs++
                    r = attempt(true)
                }
                Outcome(r, runs, switchNote(rerun))
            }
        }
    }
}
