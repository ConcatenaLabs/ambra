package io.sequentia.ambra.store

import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.nio.channels.FileChannel
import java.nio.file.StandardOpenOption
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

/** The store cannot be used: no key, the unwrap fails, the check value does not open, or a file does not read. */
class StoreUnavailable(message: String) : Exception(message)

/** A write or a delete over a value that read as damaged or unavailable in this process. */
class Refused(message: String) : Exception(message)

/** The import is running: every other call is answered so, and tried again later. */
class NotReady : Exception("the store is not ready: the import is running")

/** The one lock of the process. Every engine's plugin instance shares it, so it holds across engines. */
object StoreLock {
    val LOCK = ReentrantLock()
}

internal inline fun <T> locked(body: () -> T): T {
    StoreLock.LOCK.lock()
    try {
        return body()
    } finally {
        StoreLock.LOCK.unlock()
    }
}

/**
 * One store: a directory, one wrapping key under [alias], one random data key wrapped by it and kept with a
 * check value. Values are sealed in the process (AES-256-GCM, a fresh 96-bit IV each, associated data =
 * the version byte and the name) and named by the lowercase hex of the name's bytes.
 */
class EnvelopeStore(
    val dir: File,
    private val alias: String,
    private val keys: KeyMaker,
    private val syncer: Syncer = ChannelSyncer,
    /** Called between the steps of a write, by name; a test throws from it to stand for a kill there. */
    private val step: (String) -> Unit = {},
) {
    companion object {
        private const val VERSION: Byte = 1
        const val KEY_FILE = "key"
        const val CHECK_FILE = "check"
        private val CHECK_TEXT = "ambra store check".toByteArray()
        private val random = SecureRandom()

        /** A value's file name: the lowercase hex of its name's bytes. */
        fun fileName(name: String): String {
            val bytes = name.toByteArray(Charsets.UTF_8)
            // 100 bytes are 200 hex characters, which leaves room under the file system's 255-byte limit
            // for the suffix of a temporary file or of a value set aside.
            require(bytes.isNotEmpty() && bytes.size <= 100) { "a name is 1 to 100 bytes" }
            return bytes.joinToString("") { "%02x".format(it) }
        }

        /** The name a value's file stands for, or null for a file that is not a value. */
        fun nameOf(fileName: String): String? {
            if (fileName.length % 2 != 0 || fileName.isEmpty() || !fileName.all { it in '0'..'9' || it in 'a'..'f' }) return null
            return String(ByteArray(fileName.length / 2) { fileName.substring(2 * it, 2 * it + 2).toInt(16).toByte() }, Charsets.UTF_8)
        }
    }

    private var dataKey: ByteArray? = null

    /** The names that read as damaged or unavailable in this process: a write or a delete over them is refused. */
    private val refused = HashSet<String>()

    /**
     * Makes the store's key and check value in an existing directory that has neither. The wrapping key is
     * made only when its alias is absent; an existing key file is never replaced.
     */
    fun create() = locked {
        check(dir.isDirectory) { "the directory is made, and its parent synced, before its key" }
        check(!File(dir, KEY_FILE).exists()) { "a key file is never replaced" }
        val wrapper = keys.get(alias) ?: keys.make(alias)
        val dk = ByteArray(32).also { random.nextBytes(it) }
        writeFile(KEY_FILE, wrapper.wrap(dk))
        writeFile(CHECK_FILE, seal(dk, CHECK_FILE, CHECK_TEXT))
        dataKey = dk
    }

    /** Unwraps the data key once and checks it; leftovers of interrupted writes are removed. */
    fun open() = locked {
        val wrapper = keys.get(alias) ?: throw StoreUnavailable("no key under the alias")
        val dk = try {
            wrapper.unwrap(File(dir, KEY_FILE).readBytes())
        } catch (e: Exception) {
            throw StoreUnavailable("the unwrap fails: ${e.javaClass.simpleName}")
        }
        val check = try {
            open(dk, CHECK_FILE, File(dir, CHECK_FILE).readBytes())
        } catch (e: Exception) {
            throw StoreUnavailable("the check value does not open")
        }
        if (!check.contentEquals(CHECK_TEXT)) throw StoreUnavailable("the check value does not open")
        dir.listFiles()?.filter { it.name.contains(".tmp.") }?.forEach { it.delete() }
        dataKey = dk
    }

    val isOpen: Boolean get() = locked { dataKey != null }

    fun read(name: String): Read = locked {
        val dk = dataKey ?: return@locked Read.Unavailable
        val f = File(dir, fileName(name))
        if (!f.exists()) return@locked Read.NoSuchValue
        val bytes = try {
            f.readBytes()
        } catch (_: IOException) {
            refused += name
            return@locked Read.Unavailable
        }
        try {
            Read.Value(open(dk, name, bytes))
        } catch (_: Exception) {
            refused += name
            Read.Damaged
        }
    }

    /** Seal; write a uniquely named temporary file; sync it; read it back and compare; rename; sync the directory. */
    fun write(name: String, value: ByteArray) = locked {
        val dk = dataKey ?: throw StoreUnavailable("not open")
        if (name in refused) throw Refused("$name read as damaged or unavailable: it is not written over")
        writeFile(fileName(name), seal(dk, name, value))
    }

    fun delete(name: String) = locked {
        if (dataKey == null) throw StoreUnavailable("not open")
        if (name in refused) throw Refused("$name read as damaged or unavailable: it is not deleted")
        File(dir, fileName(name)).delete()
        syncer.syncDir(dir)
    }

    /** The names of the values held (a directory read). */
    fun names(): List<String> = locked {
        dir.list()?.mapNotNull { if (it == KEY_FILE || it == CHECK_FILE) null else nameOf(it) }?.sorted() ?: emptyList()
    }

    /**
     * Renames a value that read as damaged aside, as `<file>.aside.<time>`: only by the person's explicit act.
     * Nothing is deleted. The name can then be written again.
     */
    fun setValueAside(name: String, now: Date = Date()): File = locked {
        val f = File(dir, fileName(name))
        check(f.exists()) { "no value to set aside" }
        val stamp = SimpleDateFormat("yyyyMMdd'T'HHmmss'Z'", Locale.ROOT).apply { timeZone = TimeZone.getTimeZone("UTC") }.format(now)
        var target = File(dir, "${f.name}.aside.$stamp")
        var i = 1
        while (target.exists()) target = File(dir, "${f.name}.aside.$stamp.${i++}")
        if (!f.renameTo(target)) throw IOException("the rename failed")
        syncer.syncDir(dir)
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
        if (!tmp.readBytes().contentEquals(content)) {
            tmp.delete()
            throw IOException("the temporary file does not read back")
        }
        step("read back")
        if (!tmp.renameTo(File(dir, fileName))) throw IOException("the rename failed")
        step("renamed")
        syncer.syncDir(dir)
        step("dir synced")
    }

    private fun seal(dk: ByteArray, name: String, plain: ByteArray): ByteArray {
        val iv = ByteArray(12).also { random.nextBytes(it) }
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.ENCRYPT_MODE, SecretKeySpec(dk, "AES"), GCMParameterSpec(128, iv))
        c.updateAAD(byteArrayOf(VERSION) + name.toByteArray(Charsets.UTF_8))
        return byteArrayOf(VERSION) + iv + c.doFinal(plain)
    }

    private fun open(dk: ByteArray, name: String, sealed: ByteArray): ByteArray {
        require(sealed.size > 13 && sealed[0] == VERSION) { "not a value of this version" }
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.DECRYPT_MODE, SecretKeySpec(dk, "AES"), GCMParameterSpec(128, sealed, 1, 12))
        c.updateAAD(byteArrayOf(VERSION) + name.toByteArray(Charsets.UTF_8))
        return c.doFinal(sealed, 13, sealed.size - 13)
    }
}

/** The kinds of a store's directory. */
enum class Kind(val prefix: String) { SECURE("secure."), STAGING("staging."), ASIDE("aside.") }

/**
 * The stores under one root. A store is `secure.<n>/` with alias `ambra.store.<n>`; the current one is the
 * highest `n` of a `secure.*` directory; there is no pointer. Every new store is built as `staging.<n>/`
 * (the directory made and its parent synced, then its key, then its wrapped key and check value written
 * and synced) and only then renamed to `secure.<n>/`. A new `n` is one more than the highest of any
 * `secure.*`, `staging.*` or `aside.*` directory.
 */
class StoreRoot(
    val root: File,
    private val keys: KeyMaker,
    private val syncer: Syncer = ChannelSyncer,
    /** Called between the steps of a build or a rename, by name; a test throws from it to stand for a kill. */
    private val step: (String) -> Unit = {},
    private val valueStep: (String) -> Unit = {},
) {
    companion object {
        fun alias(n: Int) = "ambra.store.$n"

        /** While the import runs, every call but the import's own is answered [NotReady]. */
        @Volatile var importing = false
    }

    /** The `n` of each directory of [kind], ascending. */
    fun dirs(kind: Kind): List<Int> = locked {
        root.list()?.mapNotNull { if (it.startsWith(kind.prefix)) it.removePrefix(kind.prefix).toIntOrNull() else null }?.sorted()
            ?: emptyList()
    }

    fun nextN(): Int = locked { (Kind.entries.flatMap { dirs(it) }.maxOrNull() ?: 0) + 1 }

    private fun dir(kind: Kind, n: Int) = File(root, "${kind.prefix}$n")

    private fun ready() {
        if (importing) throw NotReady()
    }

    /** The current store, opened; null when no `secure.*` directory exists. */
    fun openCurrent(): EnvelopeStore? = locked {
        ready()
        val n = dirs(Kind.SECURE).lastOrNull() ?: return@locked null
        EnvelopeStore(dir(Kind.SECURE, n), alias(n), keys, syncer, valueStep).also { it.open() }
    }

    /**
     * Builds a new store as `staging.<n>/` and renames it to `secure.<n>/` once its key and check value are
     * written; [fill] writes values into it before the rename (the import's). A kill at any step leaves a
     * `staging.*` directory and no new `secure.*` one.
     */
    fun build(fill: (EnvelopeStore) -> Unit = {}): EnvelopeStore = locked {
        ready()
        root.mkdirs()
        // A second `secure.*` would silently become current over the one that holds the phrase.
        check(dirs(Kind.SECURE).isEmpty()) { "a store exists: it is set aside before another is built" }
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
    fun setCurrentAside(): Int = locked {
        ready()
        val n = dirs(Kind.SECURE).lastOrNull() ?: throw IllegalStateException("no store to set aside")
        if (!dir(Kind.SECURE, n).renameTo(dir(Kind.ASIDE, n))) throw IOException("the rename to aside.$n failed")
        syncer.syncDir(root)
        n
    }

    /** Opens an aside store to read it, when its key still opens it. */
    fun openAside(n: Int): EnvelopeStore = locked {
        EnvelopeStore(dir(Kind.ASIDE, n), alias(n), keys, syncer, valueStep).also { it.open() }
    }

    /**
     * Discards unfinished builds: a `staging.*` directory holds no phrase unless an import wrote it, and an
     * import starts again from the plugin's files. Its alias is kept and reused when its `n` is built again.
     */
    fun discardStaging() = locked {
        if (!root.isDirectory) return@locked
        for (n in dirs(Kind.STAGING)) {
            val d = dir(Kind.STAGING, n)
            d.listFiles()?.forEach { it.delete() }
            if (!d.delete()) throw IOException("staging.$n was not removed")
        }
        syncer.syncDir(root)
    }
}
