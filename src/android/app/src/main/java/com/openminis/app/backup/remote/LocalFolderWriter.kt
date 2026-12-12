package com.openminis.app.backup.remote

import java.io.File
import java.io.OutputStream

/**
 * [FIX-261029-02] How [LocalFolderDelivery] puts a package into a folder,
 * written against a small [Ops] seam so the choice of strategy runs in a JVM
 * test without a ContentResolver. [D] is the document handle (a SAF Uri in the
 * app, a fake in tests).
 *
 * Preferred: write `<name>.partial`, then rename it, so an interrupted write
 * never leaves a truncated file under a name the restore picker offers.
 *
 * OpenMinis#496: some providers cannot rename at all (HarmonyOS's SAF layer).
 * The old code wrote the whole package to the partial, saw the rename fail,
 * deleted the partial and failed - every time, with an empty folder. Now:
 *  - a partial that does not say [Ops.supportsRename] is dropped before any
 *    byte is written, and the package goes straight to its final name;
 *  - a rename that is claimed but fails drops the partial first (freeing the
 *    space) and writes the package again under its final name.
 *
 * The cost of a direct write: a process killed mid-copy leaves a truncated
 * `.minisbak`. Restoring one is refused before anything is written - the
 * forward zip scan stops at the cut, or the manifest is missing, or the
 * manifest's integrity list names members that are not there.
 */
internal class LocalFolderWriter<D>(private val ops: Ops<D>) {

    interface Ops<D> {
        /** Delete a direct child by display name, if present; never throws. */
        fun deleteChild(parent: D, displayName: String)
        fun create(parent: D, displayName: String): D?
        /** False only when the provider says it cannot rename [doc]. */
        fun supportsRename(doc: D): Boolean
        fun openOutput(doc: D): OutputStream?
        /** The renamed document, or null when the provider refused. */
        fun rename(doc: D, displayName: String): D?
        fun delete(doc: D)
    }

    enum class Mode {
        /** Written to the partial and renamed. */
        RENAMED,
        /** The provider cannot rename: written under the final name. */
        DIRECT,
        /** The rename failed after the write: written again under the final name. */
        REWRITTEN,
    }

    fun write(
        parent: D,
        name: String,
        source: File,
        isCancelled: () -> Boolean,
        onProgress: ((sent: Long, total: Long) -> Unit)?,
    ): Mode {
        val partialName = "$name.$PARTIAL_SUFFIX"
        // Re-delivering the same backup id, or retrying after a failure, must
        // not accumulate "name (1).minisbak" copies: SAF's createDocument
        // de-duplicates names silently rather than overwriting.
        ops.deleteChild(parent, partialName)
        val partial = ops.create(parent, partialName) ?: throw cannotCreate()

        if (!ops.supportsRename(partial)) {
            ops.delete(partial)
            writeFinal(parent, name, source, isCancelled, onProgress)
            return Mode.DIRECT
        }

        copy(partial, source, isCancelled, onProgress)

        // Replacing an existing package of the same name is deliberate: the
        // name carries the backup id, so a same-name file IS this backup being
        // re-delivered. SAF will not rename onto an existing name.
        ops.deleteChild(parent, name)
        if (ops.rename(partial, name) != null) return Mode.RENAMED

        // Free the space before writing the package a second time: on a
        // nearly full card the partial is what would make the retry fail.
        ops.delete(partial)
        try {
            writeFinal(parent, name, source, isCancelled, onProgress)
        } catch (e: LocalFolderDelivery.DeliveryException) {
            if (isCancelled()) throw e
            throw LocalFolderDelivery.DeliveryException(
                "The folder refused to rename the finished file, and writing it under its final name failed: ${e.message}",
            )
        }
        return Mode.REWRITTEN
    }

    private fun writeFinal(
        parent: D,
        name: String,
        source: File,
        isCancelled: () -> Boolean,
        onProgress: ((sent: Long, total: Long) -> Unit)?,
    ) {
        ops.deleteChild(parent, name)
        val doc = ops.create(parent, name) ?: throw cannotCreate()
        copy(doc, source, isCancelled, onProgress)
    }

    /** Copy [source] into [doc]; on any failure [doc] is deleted, so nothing half-written stays. */
    private fun copy(
        doc: D,
        source: File,
        isCancelled: () -> Boolean,
        onProgress: ((sent: Long, total: Long) -> Unit)?,
    ) {
        val total = source.length()
        try {
            ops.openOutput(doc)?.use { out ->
                source.inputStream().use { input ->
                    val buf = ByteArray(DEFAULT_BUFFER_SIZE)
                    var sent = 0L
                    while (true) {
                        if (isCancelled()) throw LocalFolderDelivery.DeliveryException("Delivery stopped.")
                        val read = input.read(buf)
                        if (read <= 0) break
                        out.write(buf, 0, read)
                        sent += read
                        onProgress?.invoke(sent, total)
                    }
                    // The provider buffers; without this the rename can
                    // promote a file whose tail is still in flight, producing
                    // a `.minisbak` that fails to unzip.
                    out.flush()
                }
            } ?: throw LocalFolderDelivery.DeliveryException("Couldn't open that folder for writing.")
        } catch (e: Exception) {
            runCatching { ops.delete(doc) }
            throw e as? LocalFolderDelivery.DeliveryException
                ?: LocalFolderDelivery.DeliveryException(e.message ?: "Couldn't write to that folder.")
        }
    }

    // A persisted permission outlives the folder: an SD card removed, a USB
    // drive unplugged, the directory deleted in a file manager. All of them
    // surface here, so say the folder is unreachable rather than leaking a
    // provider-specific exception.
    private fun cannotCreate() = LocalFolderDelivery.DeliveryException(
        "Couldn't create a file in that folder — it may have been moved or removed.",
    )

    companion object {
        const val PARTIAL_SUFFIX = "partial"
    }
}
