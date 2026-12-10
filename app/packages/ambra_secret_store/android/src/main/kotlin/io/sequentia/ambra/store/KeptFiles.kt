package io.sequentia.ambra.store

import java.io.File

/**
 * The released app's storage files, kept whole inside the store: every import (and Continue without it)
 * writes each file's bytes as a value `import.file.<file>` before `import.done`, so whatever those files hold
 * stays on this phone, in the store, even when the files themselves are later removed. A file is removed
 * only when the store holds exactly its bytes.
 */
object KeptFiles {
    const val PREFIX = "import.file."

    /** The values that keep [bytes]: one per file. */
    fun values(bytes: Map<String, ByteArray>): Map<String, ByteArray> =
        bytes.entries.associate { (n, b) -> "$PREFIX$n" to PluginFormat.b64encode(b).toByteArray(Charsets.UTF_8) }

    /** The files' bytes as the store keeps them. */
    fun read(store: EnvelopeStore): Map<String, ByteArray> {
        val out = LinkedHashMap<String, ByteArray>()
        for (n in store.names().filter { it.startsWith(PREFIX) }) {
            val r = store.read(n)
            if (r is Read.Value) out[n.removePrefix(PREFIX)] = PluginFormat.b64(String(r.bytes, Charsets.UTF_8))
        }
        return out
    }

    /**
     * Removes each of [files] whose bytes the store holds exactly (its backup and the plain trade files
     * included); a file the store does not hold stays. Returns the names removed.
     */
    fun removeKept(store: EnvelopeStore, files: Map<String, File>): List<String> {
        val kept = read(store)
        val removed = ArrayList<String>()
        for ((n, f) in files) {
            val on = readOrNull(f) ?: continue
            if (kept[n]?.contentEquals(on) == true) {
                deleteIfExists(f)
                removed += n
            }
        }
        return removed
    }
}
