package io.sequentia.ambra.store

import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.nio.ByteBuffer
import java.nio.channels.FileChannel
import java.nio.channels.FileLock
import java.io.RandomAccessFile
import java.nio.file.StandardOpenOption
import java.security.MessageDigest
import java.security.SecureRandom
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.concurrent.locks.ReentrantLock
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/** A key that wraps a store's data key: on a phone, a keystore AES-256-GCM key that never leaves it. */
interface Wrapper {
    fun wrap(plain: ByteArray): ByteArray
    fun unwrap(blob: ByteArray): ByteArray
}

/** Where wrapping keys live. [make] is called only when [get] gives none. */
interface KeyMaker {
    fun get(alias: String): Wrapper?
    fun make(alias: String): Wrapper
}

/** Syncing a directory's entries to the disk. */
fun interface Syncer {
    fun syncDir(dir: File)
}

/** On Linux, a directory opened for reading can be synced. */
val ChannelSyncer = Syncer { dir -> FileChannel.open(dir.toPath(), StandardOpenOption.READ).use { it.force(true) } }

/** A read: the value, or one of the three errors told apart. */
sealed class Read {
    class Value(val bytes: ByteArray) : Read()
    object NoSuchValue : Read()
    object Unavailable : Read()
    object Damaged : Read()
}

/** The store cannot be used: no key, the unwrap fails, the check value does not open, or a file or a listing does not read. */
open class StoreUnavailable(message: String, cause: Throwable? = null) : Exception(message, cause)

/** A journal commit is on disk, and applying its changes did not finish: the next open applies it whole. */
class CommitPending(message: String, cause: Throwable? = null) : StoreUnavailable(message, cause)

/** A write or a delete over a value that read as damaged or unavailable in this process. */
class Refused(message: String) : Exception(message)

/** The import is running: every other call is answered so, and tried again later. */
class NotReady : Exception("the store is not ready: the import is running")

/** The process's lock. Every engine's plugin instance shares it; [locked] adds a file lock across processes. */
object StoreLock {
    val LOCK = ReentrantLock()
}

/**
 * Runs [body] under the process lock and, at the outermost level, an exclusive lock on [lockFile], so two
 * processes cannot interleave either. The file lock is taken once per thread (the process lock is
 * reentrant, a file lock is not).
 */
internal inline fun <T> locked(lockFile: File, body: () -> T): T {
    StoreLock.LOCK.lock()
    var file: RandomAccessFile? = null
    var fileLock: FileLock? = null
    try {
        if (StoreLock.LOCK.holdCount == 1) {
            lockFile.parentFile?.mkdirs()
            file = RandomAccessFile(lockFile, "rw")
            fileLock = file.channel.lock()
        }
        return body()
    } finally {
        try {
            fileLock?.release()
        } finally {
            file?.close()
            StoreLock.LOCK.unlock()
        }
    }
}

/** One file of a store, as its listing gives it. */
data class Entry(val name: String?, val file: String, val asideAt: String?, val damaged: Boolean)

/**
 * One store: a directory, one wrapping key under [alias], one random data key wrapped by it and kept with a
 * check value. A value's file is named by the hex SHA-256 of its name, so a name of any length or character
 * fits; the name is sealed inside the value and checked at every read. Values are sealed in the process
 * (AES-256-GCM, a fresh 96-bit IV each, associated data = the version byte and the file name).
 */
class EnvelopeStore(
    val dir: File,
    private val alias: String,
    private val keys: KeyMaker,
    private val syncer: Syncer = ChannelSyncer,
    /** Called between steps, by name; a test throws from it to stand for a kill there. */
    private val step: (String) -> Unit = {},
) {
    companion object {
        private const val VERSION: Byte = 2
        const val KEY_FILE = "key"
        const val CHECK_FILE = "check"
        private val CHECK_TEXT = "ambra store check".toByteArray()
        private val random = SecureRandom()
        private val VALUE_FILE = Regex("^[0-9a-f]{64}$")
        private val ASIDE_FILE = Regex("^([0-9a-f]{64})\\.aside\\.(.+)$")

        const val JOURNAL_FILE = "journal"

        /**
         * A name is text: not empty, and its UTF-8 bytes read back as the same name. A name holding an
         * unpaired surrogate would be written as "?" and share a file with the name "?"; it is refused.
         */
        fun checkName(name: String) {
            require(name.isNotEmpty()) { "a name is not empty" }
            val bytes = name.toByteArray(Charsets.UTF_8)
            require(String(bytes, Charsets.UTF_8) == name) { "a name is valid text (no unpaired surrogate)" }
        }

        /** A value's file name: the lowercase hex of the SHA-256 of its name's UTF-8 bytes. */
        fun fileName(name: String): String {
            checkName(name)
            return MessageDigest.getInstance("SHA-256").digest(name.toByteArray(Charsets.UTF_8)).joinToString("") {
                (it.toInt() and 0xff).toString(16).padStart(2, '0')
            }
        }
    }

    private val lockFile = File(dir.parentFile, "lock")
    private var dataKey: ByteArray? = null

    /** The names that read as damaged or unavailable in this process: a write or a delete over them is refused. */
    private val refused = HashSet<String>()

    /**
     * Makes the store's key and check value in an existing directory that has neither. The wrapping key is
     * made only when its alias is absent; an existing key file is never replaced.
     */
    fun create() = locked(lockFile) {
        check(dir.isDirectory) { "the directory is made, and its parent synced, before its key" }
        check(readOrNull(File(dir, KEY_FILE)) == null) { "a key file is never replaced" }
        val wrapper = keys.get(alias) ?: keys.make(alias)
        val dk = ByteArray(32).also { random.nextBytes(it) }
        writeFile(KEY_FILE, wrapper.wrap(dk))
        step("key file written")
        writeFile(CHECK_FILE, seal(dk, CHECK_FILE, CHECK_TEXT))
        dataKey = dk
    }

    /** Unwraps the data key once and checks it; leftovers of interrupted writes are removed. */
    fun open() = locked(lockFile) {
        val wrapper = try {
            keys.get(alias)
        } catch (e: Exception) {
            throw StoreUnavailable("the keystore does not answer: ${e.javaClass.simpleName}")
        } ?: throw StoreUnavailable("no key under the alias")
        val wrapped = readOrNull(File(dir, KEY_FILE)) ?: throw StoreUnavailable("no key file")
        val dk = try {
            wrapper.unwrap(wrapped)
        } catch (e: Exception) {
            throw StoreUnavailable("the unwrap fails: ${e.javaClass.simpleName}")
        }
        val check = readOrNull(File(dir, CHECK_FILE)) ?: throw StoreUnavailable("no check value")
        val text = try {
            unseal(dk, CHECK_FILE, check).second
        } catch (e: Exception) {
            throw StoreUnavailable("the check value does not open")
        }
        if (!text.contentEquals(CHECK_TEXT)) throw StoreUnavailable("the check value does not open")
        for (f in listOrEmpty(dir)) if (f.contains(".tmp.")) File(dir, f).delete()
        dataKey = dk
        pending()
    }

    /**
     * A journal another opening (or a kill) left is applied, whole, before anything reads or writes, under the
     * lock: no opening reads half a change or writes over a pending one. One that cannot be applied leaves
     * this opening closed and the store unavailable, never half-applied.
     */
    private fun pending() {
        if (dataKey == null) return
        try {
            finishCommit()
        } catch (e: StoreUnavailable) {
            dataKey = null
            throw e
        } catch (e: Exception) {
            dataKey = null
            throw StoreUnavailable("a commit could not be finished: ${e.javaClass.simpleName}")
        }
    }

    /**
     * Several writes and deletes as ONE commit. The commit is the journal's rename: a journal holding every
     * change is written (sealed, synced, read back, renamed, the directory synced); then each change is
     * applied; then the journal is removed. A kill before the journal's rename leaves every value as it was;
     * a kill after it leaves a journal that the next opening of this store applies again, whole (each change
     * is a whole-value write or a delete, so applying one twice changes nothing).
     */
    fun commit(writes: Map<String, ByteArray>, deletes: Collection<String>) = locked(lockFile) {
        pending()
        val dk = dataKey ?: throw StoreUnavailable("not open")
        for (n in writes.keys + deletes) {
            checkName(n)
            require(n.toByteArray(Charsets.UTF_8).size <= 0xffff) { "a name is at most 65,535 bytes" }
            if (n in refused) throw Refused("$n read as damaged or unavailable: it is not changed")
        }
        require(writes.keys.intersect(deletes.toSet()).isEmpty()) { "a name is written or deleted, not both" }
        val out = java.io.ByteArrayOutputStream()
        val data = java.io.DataOutputStream(out)
        data.writeInt(writes.size + deletes.size)
        for ((n, v) in writes) {
            data.writeByte(1)
            data.writeInt(v.size)
            val nb = n.toByteArray(Charsets.UTF_8)
            data.writeInt(nb.size)
            data.write(nb)
            data.write(v)
        }
        for (n in deletes) {
            data.writeByte(0)
            data.writeInt(0)
            val nb = n.toByteArray(Charsets.UTF_8)
            data.writeInt(nb.size)
            data.write(nb)
        }
        data.flush()
        try {
            writeFile(JOURNAL_FILE, seal(dk, JOURNAL_FILE, out.toByteArray()))
        } catch (e: Exception) {
            if (File(dir, JOURNAL_FILE).exists()) {
                dataKey = null
                throw CommitPending("a commit could not be finished: ${e.javaClass.simpleName}")
            }
            throw e
        }
        step("journal written")
        try {
            finishCommit()
        } catch (e: Exception) {
            // Committed but not all applied: this opening is closed, so nothing reads a half-applied state;
            // the next opening applies the journal again.
            dataKey = null
            throw CommitPending("a commit could not be finished: ${e.javaClass.simpleName}")
        }
    }

    /** Applies a journal that a commit left (all of it, again), then removes it. */
    private fun finishCommit() {
        val dk = dataKey ?: return
        val raw = readOrNull(File(dir, JOURNAL_FILE)) ?: return
        val plain = try {
            unsealRaw(dk, JOURNAL_FILE, raw)
        } catch (e: Exception) {
            throw StoreUnavailable("the commit journal does not open", e)
        }
        try {
            val data = java.io.DataInputStream(java.io.ByteArrayInputStream(plain))
            val count = data.readInt()
            repeat(count) {
                val op = data.readByte().toInt()
                val vlen = data.readInt()
                val nb = ByteArray(data.readInt()).also { data.readFully(it) }
                val name = String(nb, Charsets.UTF_8)
                val file = fileName(name)
                if (op == 1) {
                    val v = ByteArray(vlen).also { data.readFully(it) }
                    writeFile(file, seal(dk, file, frame(name, v)))
                } else {
                    deleteIfExists(File(dir, file))
                    syncer.syncDir(dir)
                }
                step("change applied")
            }
            deleteIfExists(File(dir, JOURNAL_FILE))
            syncer.syncDir(dir)
            step("journal removed")
        } catch (e: CommitPending) {
            throw e
        } catch (e: Exception) {
            throw CommitPending("a commit could not be finished: ${e.javaClass.simpleName}", e)
        }
    }

    val isOpen: Boolean get() = locked(lockFile) { dataKey != null }

    fun read(name: String): Read = locked(lockFile) {
        try {
            pending()
        } catch (e: CommitPending) {
            throw e
        } catch (_: StoreUnavailable) {
            return@locked Read.Unavailable
        }
        val dk = dataKey ?: return@locked Read.Unavailable
        val file = fileName(name)
        val bytes = try {
            readOrNull(File(dir, file)) ?: return@locked Read.NoSuchValue
        } catch (_: StoreUnavailable) {
            refused += name
            return@locked Read.Unavailable
        }
        try {
            val (held, value) = unseal(dk, file, bytes)
            if (held != name) throw IllegalStateException("another name under this file")
            Read.Value(value)
        } catch (_: Exception) {
            refused += name
            Read.Damaged
        }
    }

    /** Seal; write a uniquely named temporary file; sync it; read it back and compare; rename; sync the directory. */
    fun write(name: String, value: ByteArray) = locked(lockFile) {
        pending()
        val dk = dataKey ?: throw StoreUnavailable("not open")
        if (name in refused) throw Refused("$name read as damaged or unavailable: it is not written over")
        val file = fileName(name)
        writeFile(file, seal(dk, file, frame(name, value)))
    }

    fun delete(name: String) = locked(lockFile) {
        pending()
        if (dataKey == null) throw StoreUnavailable("not open")
        if (name in refused) throw Refused("$name read as damaged or unavailable: it is not deleted")
        deleteIfExists(File(dir, fileName(name)))
        try {
            syncer.syncDir(dir)
        } catch (e: Exception) {
            throw CommitPending("the directory sync failed after delete: ${e.javaClass.simpleName}", e)
        }
    }

    /** Every value and every value set aside, each with its name when it opens (a directory read). */
    fun entries(): List<Entry> = locked(lockFile) {
        pending()
        val dk = dataKey ?: throw StoreUnavailable("not open")
        listOrEmpty(dir).sorted().mapNotNull { f ->
            val aside = ASIDE_FILE.matchEntire(f)
            val valueFile = when {
                VALUE_FILE.matches(f) -> f
                aside != null -> aside.groupValues[1]
                else -> return@mapNotNull null
            }
            val bytes = readOrNull(File(dir, f)) ?: return@mapNotNull null
            val name = try {
                unseal(dk, valueFile, bytes).first
            } catch (_: Exception) {
                null
            }
            Entry(name, f, aside?.groupValues?.get(2), damaged = name == null)
        }
    }

    /** The names of the values held, not set aside, that open. */
    fun names(): List<String> = entries().filter { it.asideAt == null }.mapNotNull { it.name }.sorted()

    /**
     * Renames a value aside, as `<file>.aside.<time>`: only by the person's explicit act. Nothing is deleted;
     * the name can then be written again.
     */
    fun setValueAside(name: String, now: Date = Date()): File = locked(lockFile) {
        pending()
        val f = File(dir, fileName(name))
        check(readOrNull(f) != null) { "no value to set aside" }
        val stamp = SimpleDateFormat("yyyyMMdd'T'HHmmss'Z'", Locale.ROOT).apply { timeZone = TimeZone.getTimeZone("UTC") }.format(now)
        var target = File(dir, "${f.name}.aside.$stamp")
        var i = 1
        while (target.exists()) target = File(dir, "${f.name}.aside.$stamp.${i++}")
        if (!f.renameTo(target)) throw IOException("the rename failed")
        try {
            syncer.syncDir(dir)
        } catch (e: Exception) {
            throw CommitPending("the directory sync failed after rename: ${e.javaClass.simpleName}", e)
        }
        refused -= name
        target
    }

    private fun writeFile(fileName: String, content: ByteArray) {
        val tmp = File(dir, "$fileName.tmp.${System.nanoTime()}.${random.nextInt(1 shl 30)}")
        FileOutputStream(tmp).use { out ->
            out.write(content)
            step("written")
            out.fd.sync()
        }
        step("synced")
        if (!(readOrNull(tmp) ?: ByteArray(0)).contentEquals(content)) {
            tmp.delete()
            throw IOException("the temporary file does not read back")
        }
        step("read back")
        if (!tmp.renameTo(File(dir, fileName))) throw IOException("the rename failed")
        step("renamed")
        try {
            syncer.syncDir(dir)
        } catch (e: Exception) {
            throw CommitPending("the directory sync failed after rename: ${e.javaClass.simpleName}", e)
        }
        step("dir synced")
    }

    /** The sealed content: the name's length (2 bytes), the name, the value. */
    private fun frame(name: String, value: ByteArray): ByteArray {
        val n = name.toByteArray(Charsets.UTF_8)
        require(n.size <= 0xffff) { "a name is at most 65,535 bytes" }
        return ByteBuffer.allocate(2 + n.size + value.size).putShort(n.size.toShort()).put(n).put(value).array()
    }

    private fun seal(dk: ByteArray, file: String, plain: ByteArray): ByteArray {
        val iv = ByteArray(12).also { random.nextBytes(it) }
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.ENCRYPT_MODE, SecretKeySpec(dk, "AES"), GCMParameterSpec(128, iv))
        c.updateAAD(byteArrayOf(VERSION) + file.toByteArray(Charsets.UTF_8))
        return byteArrayOf(VERSION) + iv + c.doFinal(plain)
    }

    private fun unsealRaw(dk: ByteArray, file: String, sealed: ByteArray): ByteArray {
        require(sealed.size > 13 && sealed[0] == VERSION) { "not a value of this version" }
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.DECRYPT_MODE, SecretKeySpec(dk, "AES"), GCMParameterSpec(128, sealed, 1, 12))
        c.updateAAD(byteArrayOf(VERSION) + file.toByteArray(Charsets.UTF_8))
        return c.doFinal(sealed, 13, sealed.size - 13)
    }

    /** The name and the value of a sealed value file (the check value has no frame). */
    private fun unseal(dk: ByteArray, file: String, sealed: ByteArray): Pair<String, ByteArray> {
        require(sealed.size > 13 && sealed[0] == VERSION) { "not a value of this version" }
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.DECRYPT_MODE, SecretKeySpec(dk, "AES"), GCMParameterSpec(128, sealed, 1, 12))
        c.updateAAD(byteArrayOf(VERSION) + file.toByteArray(Charsets.UTF_8))
        val plain = c.doFinal(sealed, 13, sealed.size - 13)
        if (file == CHECK_FILE) return "" to plain
        val buf = ByteBuffer.wrap(plain)
        val len = buf.short.toInt() and 0xffff
        val name = ByteArray(len).also { buf.get(it) }
        val value = ByteArray(buf.remaining()).also { buf.get(it) }
        return String(name, Charsets.UTF_8) to value
    }
}

/** The kinds of a store's directory. */
enum class Kind(val prefix: String) { SECURE("secure."), STAGING("staging."), ASIDE("aside.") }

/**
 * The stores under one root. A store is `secure.<n>/` with alias `ambra.store.<n>`; the current one is the
 * highest `n` of a `secure.*` directory; there is no pointer. Every new store is built as `staging.<n>/`
 * (the directory made and its parent synced, then its key, then its wrapped key and check value, then the
 * import's values) and only then renamed to `secure.<n>/`. A staging directory that was not renamed is
 * never used: the start discards it. A new `n` is one more than the highest of any directory. While the
 * file `importing` exists, every call but the import's own is answered [NotReady].
 */
class StoreRoot(
    val root: File,
    private val keys: KeyMaker,
    private val syncer: Syncer = ChannelSyncer,
    /** Called between the steps of a build or a discard, by name; a test throws from it to stand for a kill. */
    private val step: (String) -> Unit = {},
    private val valueStep: (String) -> Unit = {},
) {
    companion object {
        fun alias(n: Int) = "ambra.store.$n"
        const val IMPORTING = "importing"
    }

    private val lockFile = File(root, "lock")

    /** The `n` of each directory of [kind], ascending. */
    fun dirs(kind: Kind): List<Int> = locked(lockFile) {
        listOrEmpty(root).mapNotNull { if (it.startsWith(kind.prefix)) it.removePrefix(kind.prefix).toIntOrNull() else null }.sorted()
    }

    fun nextN(): Int = locked(lockFile) { (Kind.entries.flatMap { dirs(it) }.maxOrNull() ?: 0) + 1 }

    private fun dir(kind: Kind, n: Int) = File(root, "${kind.prefix}$n")

    /** Whether the import is running, or was cut off: a file, so every process sees it. */
    fun importing(): Boolean = locked(lockFile) { readOrNull(File(root, IMPORTING)) != null }

    private fun ready() {
        if (importing()) throw NotReady()
    }

    /** The import's start: the state every other call answers not ready to. */
    fun beginImport() = locked(lockFile) {
        root.mkdirs()
        FileOutputStream(File(root, IMPORTING)).use { it.fd.sync() }
        syncer.syncDir(root)
    }

    /** The import's end, committed or failed. */
    fun endImport() = locked(lockFile) {
        deleteIfExists(File(root, IMPORTING))
        if (root.isDirectory) syncer.syncDir(root)
    }

    /** The current store, opened; null only when no `secure.*` directory exists. */
    fun openCurrent(): EnvelopeStore? = locked(lockFile) {
        ready()
        val n = dirs(Kind.SECURE).lastOrNull() ?: return@locked null
        EnvelopeStore(dir(Kind.SECURE, n), alias(n), keys, syncer, valueStep).also { it.open() }
    }

    /** Every `secure.*` below the current one and every `aside.*`, each opened when it can be (null when not). */
    fun others(): List<Pair<String, EnvelopeStore?>> = locked(lockFile) {
        val secure = dirs(Kind.SECURE)
        (secure.dropLast(1).map { Kind.SECURE to it } + dirs(Kind.ASIDE).map { Kind.ASIDE to it }).map { (k, n) ->
            "${k.prefix}$n" to try {
                EnvelopeStore(dir(k, n), alias(n), keys, syncer, valueStep).also { it.open() }
            } catch (_: Exception) {
                // Any failure to open, a journal that cannot be applied included: that store does not open.
                null
            }
        }
    }

    /**
     * Builds a new store as `staging.<n>/` and renames it to `secure.<n>/` once its key, its check value and
     * [fill]'s values (the import's) are written. A kill at any step leaves a `staging.*` directory and no
     * new `secure.*` one. [asImport]: the import's own call, made while `importing` exists.
     */
    fun build(asImport: Boolean = false, fill: (EnvelopeStore) -> Unit = {}): EnvelopeStore = locked(lockFile) {
        if (!asImport) ready()
        root.mkdirs()
        // A second `secure.*` would silently become current over the one that holds the phrase.
        check(dirs(Kind.SECURE).isEmpty()) { "a store exists: it is set aside before another is built" }
        check(dirs(Kind.STAGING).isEmpty()) { "an unfinished build is discarded first" }
        val n = nextN()
        val staging = dir(Kind.STAGING, n)
        if (!staging.mkdir()) throw IOException("the staging directory was not made")
        syncer.syncDir(root)
        step("staging made")
        val store = EnvelopeStore(staging, alias(n), keys, syncer, valueStep)
        store.create()
        step("key written")
        fill(store)
        step("filled")
        val secure = dir(Kind.SECURE, n)
        if (!staging.renameTo(secure)) throw IOException("the rename to secure.$n failed")
        step("renamed")
        syncer.syncDir(root)
        step("root synced")
        EnvelopeStore(secure, alias(n), keys, syncer, valueStep).also { it.open() }
    }

    /** Set up again's first step: the current `secure.<n>/` becomes `aside.<n>/`. Nothing is deleted. */
    fun setCurrentAside(): Int = locked(lockFile) {
        ready()
        val n = dirs(Kind.SECURE).lastOrNull() ?: throw IllegalStateException("no store to set aside")
        if (!dir(Kind.SECURE, n).renameTo(dir(Kind.ASIDE, n))) throw IOException("the rename to aside.$n failed")
        try {
            syncer.syncDir(root)
        } catch (e: Exception) {
            throw CommitPending("the directory sync failed after rename: ${e.javaClass.simpleName}", e)
        }
        n
    }

    /**
     * Every `staging.*` directory discarded: a build that was not renamed is never used (an import starts
     * again from the plugin's files, which it only reads). An alias is kept and reused when its `n` is built
     * again.
     */
    fun discardStaging() = locked(lockFile) {
        for (n in dirs(Kind.STAGING)) {
            val d = dir(Kind.STAGING, n)
            for (f in listOrEmpty(d)) {
                deleteIfExists(File(d, f))
                step("staging file removed")
            }
            deleteIfExists(d)
        }
        if (root.isDirectory) syncer.syncDir(root)
    }

    /** Removing the wallet: every `aside.*` directory deleted (its files, then itself). */
    fun deleteAsides() = locked(lockFile) {
        for (n in dirs(Kind.ASIDE)) {
            val d = dir(Kind.ASIDE, n)
            for (f in listOrEmpty(d)) deleteIfExists(File(d, f))
            deleteIfExists(d)
        }
        if (root.isDirectory) syncer.syncDir(root)
    }

    /** The screen's start, before anything else: unfinished builds discarded, a stale `importing` cleared. */
    fun recoverAtStart() = locked(lockFile) {
        discardStaging()
        endImport()
    }
}
