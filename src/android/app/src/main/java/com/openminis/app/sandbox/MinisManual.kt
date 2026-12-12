package com.openminis.app.sandbox

import android.content.Context
import android.util.Log
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.util.zip.ZipInputStream

/**
 * [FEAT-261103-02] The Minis manual: a read-only directory at
 * `/var/minis/docs` that ships with the app and documents Minis' own
 * commands, settings and error messages, so the model can `rg` it instead of
 * guessing how Minis works.
 *
 * Source: `src/android/manual/`, the Android cut of the shared manual that
 * scripts/manual/gen_manual.py writes (DOC-261106-03). The
 * Gradle task `packMinisManual` zips it into the `minis-manual.zip` asset
 * with a stamped `VERSION` (manual version, app build and a content hash),
 * and writes the same stamp to `minis-manual.version`.
 *
 * At launch [syncFromAssets] compares the bundled stamp with the `VERSION`
 * on disk and, when they differ, replaces the whole directory: nothing of an
 * older manual survives, so a page dropped from the app does not linger.
 *
 * It is app content, not user data: it lives in `minis-global/docs`, which
 * the system backup rules exclude and the in-app backup never lists, and it
 * is not offered in Settings > Shared Folders. Files are made read-only on
 * disk, and the file tools refuse writes with [readOnlyError].
 *
 * [DOC-261106-03] The permission bits do not stop the shell: PRoot runs it as
 * a fake root (`-0`), which writes through a read-only file or directory the
 * app owns, as root would. [DOC-261106-05] PRoot's readonly_paths extension
 * therefore refuses those writes itself (EROFS, see [PROOT_READONLY_ENV]).
 * As a fallback a matching stamp is still not trusted on its own: every
 * launch also compares the installed files with the bundled zip and
 * reinstalls when a page was changed, added or removed ([Outcome.REPAIRED]).
 */
object MinisManual {
    private const val TAG = "MinisManual"

    /** Where the model sees the manual. */
    const val LINUX_PATH = "/var/minis/docs"

    /** Subdirectory of `minis-global/` that holds it (see SessionMounts.GLOBAL_SUBDIRS). */
    const val GLOBAL_SUBDIR = "docs"

    const val ASSET_ZIP = "minis-manual.zip"
    const val ASSET_VERSION = "minis-manual.version"

    /** Stamp file inside the manual; compared against [ASSET_VERSION]. */
    const val VERSION_FILE = "VERSION"

    /**
     * The system prompt line that tells the model the manual exists. It is
     * the same text, byte for byte, on iOS, Android and Windows
     * (MinisManualPromptParityTest checks the other platforms' sources).
     */
    const val PROMPT_LINE =
        "Minis manual: /var/minis/docs/ (read-only). For anything about Minis itself — config, providers, models, " +
            "image/voice, env vars, mounts, network, scheduled tasks, deeplinks, Minis CLI commands, or an " +
            "unclear tool error — search it before guessing: rg -il '<keyword>' /var/minis/docs ; " +
            "errors: rg -F '<text>' /var/minis/docs/errors"

    fun hostDir(filesDir: File): File = File(filesDir, "minis-global/$GLOBAL_SUBDIR")

    /**
     * [DOC-261106-05] PRoot's readonly_paths extension (deps/proot) refuses
     * every write under these HOST paths with EROFS ("Read-only file
     * system"), which the permission bits cannot do against PRoot's fake
     * root. Set on every PRoot launch by [applyReadOnlyEnv].
     */
    const val PROOT_READONLY_ENV = "PROOT_READONLY_PATHS"

    /**
     * The manual's host directory as PRoot may spell it after translating a
     * guest path: the path as bound and its canonical form
     * (`/data/user/0/<pkg>` is a link to `/data/data/<pkg>` for user 0).
     */
    fun readOnlyHostPaths(filesDir: File): List<String> {
        val dir = hostDir(filesDir)
        val canonical = runCatching { dir.canonicalPath }.getOrNull()
        return listOfNotNull(dir.absolutePath, canonical).distinct()
    }

    @Volatile private var readOnlyEnvValue: String? = null

    /** Called once the files dir is known (PRootKernel.registerGlobalBindMounts). */
    fun configureReadOnly(filesDir: File) {
        readOnlyEnvValue = readOnlyHostPaths(filesDir).joinToString(":")
    }

    /**
     * Put the manual's read-only guard into a PRoot launch environment. Every
     * launcher calls it LAST, after the user's and per-call variables, so
     * neither can switch the guard off.
     */
    fun applyReadOnlyEnv(env: MutableMap<String, String>) {
        val value = readOnlyEnvValue ?: return
        env[PROOT_READONLY_ENV] = value
    }

    /** True when [linuxPath] (after `.`/`..` folding) is the manual or inside it. */
    fun isManualPath(linuxPath: String): Boolean {
        val normalized = normalize(linuxPath) ?: return false
        return normalized == LINUX_PATH || normalized.startsWith("$LINUX_PATH/")
    }

    /** The file tools' answer to a write into the manual. */
    fun readOnlyError(linuxPath: String): String =
        "Error: $linuxPath is inside the read-only Minis manual ($LINUX_PATH) and cannot be modified. " +
            "Write your own files to /var/minis/workspace/ or /var/minis/shared/ instead."

    enum class Outcome { UP_TO_DATE, INSTALLED, REPAIRED, NOT_BUNDLED, FAILED }

    /** Install the bundled manual when its stamp differs from the one on disk. */
    fun syncFromAssets(context: Context): Outcome {
        val bundled = runCatching {
            context.assets.open(ASSET_VERSION).use { it.readBytes().toString(Charsets.UTF_8) }.trim()
        }.getOrNull()
        val outcome = sync(bundled, { context.assets.open(ASSET_ZIP) }, hostDir(context.filesDir))
        Log.i(TAG, "sync outcome=$outcome bundled=$bundled")
        return outcome
    }

    /**
     * The sync itself, independent of Android so it can be unit tested.
     * [bundledVersion] null means the build carried no manual: whatever is on
     * disk is left alone (a build made without `src/shared/manual` should not
     * wipe a manual a previous build installed).
     */
    internal fun sync(bundledVersion: String?, openZip: () -> InputStream, target: File): Outcome {
        if (bundledVersion.isNullOrEmpty()) return Outcome.NOT_BUNDLED
        val sameStamp = installedVersion(target) == bundledVersion
        if (sameStamp) {
            val intact = try {
                openZip().use { matchesZip(it, target) }
            } catch (e: Exception) {
                Log.w(TAG, "manual check failed, reinstalling: ${e.message}")
                false
            }
            if (intact) {
                // Contents are right; put back any write bit a shell chmod added.
                makeReadOnly(target)
                return Outcome.UP_TO_DATE
            }
            Log.w(TAG, "installed manual differs from the bundled one, reinstalling")
        }

        val parent = target.parentFile ?: return Outcome.FAILED
        val staging = File(parent, ".${target.name}.staging")
        return try {
            parent.mkdirs()
            removeTree(staging)
            if (!staging.mkdirs()) throw IOException("cannot create $staging")
            openZip().use { extract(it, staging) }
            // The zip's own VERSION is the stamp; write it anyway so a zip
            // packed without one still records what was installed.
            File(staging, VERSION_FILE).writeText(bundledVersion + "\n")
            removeTree(target)
            if (target.exists()) throw IOException("cannot remove old $target")
            if (!staging.renameTo(target)) throw IOException("cannot move $staging to $target")
            makeReadOnly(target)
            if (sameStamp) Outcome.REPAIRED else Outcome.INSTALLED
        } catch (e: Exception) {
            Log.e(TAG, "manual sync failed: ${e.message}", e)
            removeTree(staging)
            Outcome.FAILED
        }
    }

    /**
     * True when [target] holds exactly the zip's files (VERSION aside, which
     * [sync] writes itself and compares as the stamp), byte for byte.
     */
    internal fun matchesZip(input: InputStream, target: File): Boolean {
        val expected = HashMap<String, ByteArray>()
        ZipInputStream(input.buffered()).use { zip ->
            while (true) {
                val entry = zip.nextEntry ?: break
                if (!entry.isDirectory && entry.name != VERSION_FILE) expected[entry.name] = zip.readBytes()
            }
        }
        if (!target.isDirectory) return false
        var seen = 0
        for (f in target.walkTopDown()) {
            if (!f.isFile) continue
            val rel = f.relativeTo(target).invariantSeparatorsPath
            if (rel == VERSION_FILE) continue
            val want = expected[rel] ?: return false
            if (!f.readBytes().contentEquals(want)) return false
            seen++
        }
        return seen == expected.size
    }

    fun installedVersion(target: File): String? =
        File(target, VERSION_FILE).takeIf { it.isFile }?.readText()?.trim()

    private fun extract(input: InputStream, dest: File) {
        val root = dest.canonicalFile
        ZipInputStream(input.buffered()).use { zip ->
            while (true) {
                val entry = zip.nextEntry ?: break
                val out = File(root, entry.name).canonicalFile
                // Zip-slip guard: an entry may only land inside dest.
                if (out != root && !out.path.startsWith(root.path + File.separator)) {
                    throw IOException("zip entry escapes the manual: ${entry.name}")
                }
                if (entry.isDirectory) {
                    out.mkdirs()
                } else {
                    out.parentFile?.mkdirs()
                    out.outputStream().use { zip.copyTo(it) }
                }
            }
        }
    }

    /** Files 0444, directories 0555 (the owner keeps no write bit either). */
    private fun makeReadOnly(dir: File) {
        dir.walkBottomUp().forEach { f ->
            f.setWritable(false, false)
            f.setReadable(true, false)
            if (f.isDirectory) f.setExecutable(true, false)
        }
    }

    /** Delete a tree that [makeReadOnly] may have locked. */
    internal fun removeTree(dir: File) {
        if (!dir.exists()) return
        dir.walkTopDown().forEach { if (it.isDirectory) it.setWritable(true, true) }
        dir.deleteRecursively()
    }

    private fun normalize(path: String): String? {
        if (!path.startsWith("/")) return null
        val parts = ArrayDeque<String>()
        for (seg in path.split('/')) {
            when (seg) {
                "", "." -> Unit
                ".." -> parts.removeLastOrNull()
                else -> parts.addLast(seg)
            }
        }
        return "/" + parts.joinToString("/")
    }
}
