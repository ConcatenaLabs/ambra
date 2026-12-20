package io.sequentia.ambra.store

import com.google.crypto.tink.Aead
import com.google.crypto.tink.BinaryKeysetReader
import com.google.crypto.tink.DeterministicAead
import com.google.crypto.tink.KeysetHandle
import com.google.crypto.tink.aead.AeadConfig
import com.google.crypto.tink.daead.DeterministicAeadConfig
import java.io.ByteArrayInputStream
import java.io.File
import java.nio.ByteBuffer
import java.nio.charset.CodingErrorAction
import java.security.MessageDigest
import javax.crypto.Cipher
import javax.crypto.SecretKey
import javax.crypto.spec.IvParameterSpec
import javax.xml.parsers.DocumentBuilderFactory
import org.w3c.dom.Element

/** Constants of flutter_secure_storage 9.2.4 and of EncryptedSharedPreferences, read from their sources. */
object PluginFormat {
    const val DATA_FILE = "FlutterSecureStorage"
    const val KEY_FILE = "FlutterSecureKeyStorage"
    const val PREFIX = "VGhpcyBpcyB0aGUgcHJlZml4IGZvciBhIHNlY3VyZSBzdG9yYWdlCg"
    const val KEY_KEYSET = "__androidx_security_crypto_encrypted_prefs_key_keyset__"
    const val VALUE_KEYSET = "__androidx_security_crypto_encrypted_prefs_value_keyset__"
    const val MASTER_ALIAS = "_androidx_security_master_key_"
    const val WRAPPED_AES_NAME = "VGhpcyBpcyB0aGUga2V5IGZvciBhIHNlY3VyZSBzdG9yYWdlIEFFUyBLZXkK"
    val ALGORITHM_NAMES = setOf("FlutterSecureSAlgorithmKey", "FlutterSecureSAlgorithmStorage")
    fun rsaAlias(packageName: String) = "$packageName.FlutterSecureStoragePluginKey"

    private const val ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

    /**
     * Base64 as the plugin and Tink write it (the plugin's with line breaks), read tolerantly; written here
     * because `java.util.Base64` exists on Android only from API 26.
     */
    fun b64(s: String): ByteArray {
        val clean = s.filter { it in ALPHABET }
        val out = java.io.ByteArrayOutputStream(clean.length * 3 / 4)
        var acc = 0
        var bits = 0
        for (c in clean) {
            acc = (acc shl 6) or ALPHABET.indexOf(c)
            bits += 6
            if (bits >= 8) {
                bits -= 8
                out.write((acc shr bits) and 0xff)
            }
        }
        return out.toByteArray()
    }

    /** Base64 without line breaks, for the copies of the files the store keeps. */
    fun b64encode(bytes: ByteArray): String {
        val sb = StringBuilder((bytes.size + 2) / 3 * 4)
        var i = 0
        while (i < bytes.size) {
            val b0 = bytes[i].toInt() and 0xff
            val b1 = if (i + 1 < bytes.size) bytes[i + 1].toInt() and 0xff else 0
            val b2 = if (i + 2 < bytes.size) bytes[i + 2].toInt() and 0xff else 0
            sb.append(ALPHABET[b0 shr 2]).append(ALPHABET[((b0 and 3) shl 4) or (b1 shr 4)])
            sb.append(if (i + 1 < bytes.size) ALPHABET[((b1 and 15) shl 2) or (b2 shr 6)] else '=')
            sb.append(if (i + 2 < bytes.size) ALPHABET[b2 and 63] else '=')
            i += 3
        }
        return sb.toString()
    }

    /** Strict UTF-8: a value that is not valid UTF-8 is not taken as a value. */
    fun utf8(bytes: ByteArray): String =
        Charsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT).onUnmappableCharacter(CodingErrorAction.REPORT)
            .decode(ByteBuffer.wrap(bytes)).toString()
}

/**
 * The plugin's preference files, read as text: never through SharedPreferences, which would rename a
 * backup over the main file and keep the file open for the plugin.
 */
object PluginFiles {
    /**
     * One preferences document: each `<string>` by name, every other element kept as it is, and every
     * element's name in the document's own order.
     */
    class Doc(val strings: Map<String, String>, val others: Map<String, String>, val order: List<String> = (strings.keys + others.keys).toList())

    /** The entries of one preferences document. Null when not a whole document. */
    fun parse(bytes: ByteArray): Doc? = try {
        val doc = DocumentBuilderFactory.newInstance().newDocumentBuilder().parse(ByteArrayInputStream(bytes))
        val root = doc.documentElement
        if (root == null || root.tagName != "map") {
            null
        } else {
            val strings = LinkedHashMap<String, String>()
            val others = LinkedHashMap<String, String>()
            val order = ArrayList<String>()
            val children = root.childNodes
            for (i in 0 until children.length) {
                val e = children.item(i) as? Element ?: continue
                order += e.getAttribute("name")
                if (e.tagName == "string") {
                    strings[e.getAttribute("name")] = e.textContent ?: ""
                } else {
                    // The plugin writes only strings; anything else is kept unread, never dropped.
                    others[e.getAttribute("name")] = "${e.tagName}:${e.getAttribute("value")}${e.textContent ?: ""}"
                }
            }
            Doc(strings, others, order)
        }
    } catch (_: Exception) {
        null
    }

    /** Which copy of a preferences file is read, and why. */
    enum class Source { MAIN, BACKUP_MAIN_NOT_WHOLE, BACKUP_ONLY }

    class Chosen(val doc: Doc, val source: Source)

    /**
     * The main file when it parses as a whole document (it is the newer state: the platform renames the
     * old file to the backup before writing and deletes the backup only after the new one is synced);
     * otherwise the backup when that parses. Null when neither exists or neither parses.
     */
    fun choose(main: File): Chosen? = choose(readOrNull(main), readOrNull(File(main.path + ".bak")))

    fun choose(main: ByteArray?, backup: ByteArray?): Chosen? {
        val m = main?.let { parse(it) }
        if (m != null) return Chosen(m, Source.MAIN)
        val b = backup?.let { parse(it) }
        if (b != null) return Chosen(b, if (main != null) Source.BACKUP_MAIN_NOT_WHOLE else Source.BACKUP_ONLY)
        return null
    }
}

/** One entry found in the plugin's file. */
sealed class Found {
    abstract val name: String
    abstract val esp: Boolean
    /** [moved]: a readable-name entry the released app's next healthy start would move into ESP. */
    data class Value(override val name: String, override val esp: Boolean, val value: String, val moved: Boolean = true) : Found()

    /**
     * An entry that could not be read: kept, encrypted as it was, under the name it is stored under. It
     * never reads as absent and never fails the import. [mayBePhrase]: it could be the recovery phrase.
     */
    data class Unread(
        override val name: String,
        val storedName: String,
        override val esp: Boolean,
        val raw: String,
        val mayBePhrase: Boolean,
        val why: String,
        val moved: Boolean = true,
    ) : Found()
}

/** The import fails as a whole: no file parses, or a keystore call failed in a way that may pass. */
class ImportFailed(message: String) : Exception(message)

/** ESP's keysets cannot be used: missing, or they do not open under the master key. Their entries stay unread. */
class KeysetsUnread(message: String) : Exception(message)

/** The older cipher's key cannot be used: no RSA key, no wrapped AES key, or it does not unwrap. */
class LegacyUnread(message: String) : Exception(message)

/**
 * Decrypts the ESP entries of the parsed data file with its two keysets, read with [masterKey] and no key
 * template: nothing is made or written.
 */
class EspDecoder(entries: Map<String, String>, masterKey: Aead) {
    private val names: DeterministicAead
    private val values: Aead

    init {
        DeterministicAeadConfig.register()
        AeadConfig.register()
        val keyKeyset = entries[PluginFormat.KEY_KEYSET] ?: throw KeysetsUnread("the name keyset is missing")
        val valueKeyset = entries[PluginFormat.VALUE_KEYSET] ?: throw KeysetsUnread("the value keyset is missing")
        try {
            names = KeysetHandle.read(BinaryKeysetReader.withBytes(hex(keyKeyset)), masterKey)
                .getPrimitive(DeterministicAead::class.java)
            values = KeysetHandle.read(BinaryKeysetReader.withBytes(hex(valueKeyset)), masterKey)
                .getPrimitive(Aead::class.java)
        } catch (e: java.security.GeneralSecurityException) {
            // A master key that is not the one that sealed them, or one the keystore invalidated.
            throw KeysetsUnread("the keysets do not open: ${e.javaClass.simpleName}")
        } catch (e: java.io.IOException) {
            throw KeysetsUnread("the keysets do not parse: ${e.javaClass.simpleName}")
        } catch (e: IllegalArgumentException) {
            throw KeysetsUnread("the keysets do not parse: ${e.javaClass.simpleName}")
        } catch (e: IllegalStateException) {
            throw KeysetsUnread("the keysets do not parse: ${e.javaClass.simpleName}")
        }
    }

    /** The plain name of an encrypted name, or null when it does not decrypt. */
    fun name(encrypted: String): String? = try {
        PluginFormat.utf8(names.decryptDeterministically(PluginFormat.b64(encrypted), PluginFormat.DATA_FILE.toByteArray()))
    } catch (_: Exception) {
        null
    }

    /** The string value stored under [encryptedName]. */
    fun value(encryptedName: String, stored: String): String {
        val plain = values.decrypt(PluginFormat.b64(stored), encryptedName.toByteArray(Charsets.UTF_8))
        val buf = ByteBuffer.wrap(plain)
        val type = buf.int
        require(type == 0) { "not a string value (type $type)" }
        val len = buf.int
        val bytes = ByteArray(len)
        buf.get(bytes)
        return PluginFormat.utf8(bytes)
    }

    companion object {
        fun hex(s: String): ByteArray {
            if (s.isEmpty()) throw IllegalArgumentException("empty hex")
            if (s.length % 2 != 0) throw IllegalArgumentException("odd-length hex")
            return ByteArray(s.length / 2) { i ->
                val hi = Character.digit(s[2 * i], 16)
                val lo = Character.digit(s[2 * i + 1], 16)
                if (hi < 0 || lo < 0) throw IllegalArgumentException("not hex")
                ((hi shl 4) or lo).toByte()
            }
        }
    }
}

/**
 * The plugin's older cipher, by hand: the unwrapped AES key, AES/CBC/PKCS7 with a 16-byte IV first. It has
 * no integrity, so under a wrong key a value can still decrypt to garbage: it must be valid UTF-8 here, and
 * the import calls a value a phrase only when it is a valid phrase.
 */
class LegacyDecoder(private val key: SecretKey) {
    fun value(stored: String): String = PluginFormat.utf8(bytes(stored))

    /** The decrypted bytes, as the plugin's own decode gets them (it throws only where this throws). */
    fun bytes(stored: String): ByteArray {
        val all = PluginFormat.b64(stored)
        val cipher = Cipher.getInstance("AES/CBC/PKCS5Padding")
        cipher.init(Cipher.DECRYPT_MODE, key, IvParameterSpec(all.copyOfRange(0, 16)))
        return cipher.doFinal(all, 16, all.size - 16)
    }
}

/**
 * The released app's move (flutter_secure_storage 9.2.4, `checkAndMigrateToEncrypted`, F:219-236): at an
 * encrypted-mode call it walks `getAll()` of the loaded preferences, a `HashMap` copy of the map the XML
 * loaded into, and moves each readable-name entry into ESP; the first entry whose decode throws ends the
 * walk (the exception is caught outside the loop), and every readable-name entry not reached stays.
 * Returns the stored names that walk would move. The order is Java's own: a `java.util.HashMap` filled in
 * the document's order, then copied, as the platform does.
 */
object ReleasedMove {
    fun moved(doc: PluginFiles.Doc, legacy: LegacyDecoder?): Set<String> {
        val loaded = java.util.HashMap<String, Any>()
        for (n in doc.order) loaded[n] = doc.strings[n] ?: doc.others[n] ?: ""
        val walk = java.util.HashMap<String, Any>(loaded)
        val out = HashSet<String>()
        for ((key, v) in walk) {
            if (v !is String || !doc.strings.containsKey(key) || !key.contains(PluginFormat.PREFIX)) continue
            if (legacy == null) break // no cipher: the decode throws at the first entry
            try {
                legacy.bytes(v)
            } catch (_: Exception) {
                break
            }
            out += key
        }
        return out
    }
}

/**
 * The import's reader. Reads the parsed data file: ESP entries through [esp], readable-name entries through
 * [legacy]; a side that is null could not be opened, for the reason given, and its entries are kept unread.
 * Every entry is returned, with where it came from. Three failure classes are told apart: the older
 * cipher's key missing (every readable-name entry unread), the keysets missing or not opening (every ESP
 * entry unread, and each may be the phrase, since no name can be read), and an ESP entry whose name does not
 * decrypt (unread, and it may be the phrase).
 */
object ImportReader {
    const val PHRASE = "ambra.mnemonic"

    fun read(
        doc: PluginFiles.Doc,
        esp: EspDecoder?,
        legacy: LegacyDecoder?,
        espWhy: String = "the keysets are not available",
        legacyWhy: String = "the older cipher's key is not available",
    ): List<Found> {
        val out = ArrayList<Found>()
        val prefix = PluginFormat.PREFIX + "_"
        val moved = ReleasedMove.moved(doc, legacy)
        for ((stored, value) in doc.strings) {
            if (stored == PluginFormat.KEY_KEYSET || stored == PluginFormat.VALUE_KEYSET) continue
            if (stored in PluginFormat.ALGORITHM_NAMES) continue
            if (stored.startsWith(prefix)) {
                val name = stored.removePrefix(prefix)
                val m = stored in moved
                out += if (legacy == null) {
                    Found.Unread(name, stored, esp = false, raw = value, mayBePhrase = name == PHRASE, why = legacyWhy, moved = m)
                } else try {
                    Found.Value(name, esp = false, value = legacy.value(value), moved = m)
                } catch (e: Exception) {
                    Found.Unread(name, stored, esp = false, raw = value, mayBePhrase = name == PHRASE, why = e.javaClass.simpleName, moved = m)
                }
                continue
            }
            if (esp == null) {
                out += Found.Unread(stored, stored, esp = true, raw = value, mayBePhrase = true, why = espWhy)
                continue
            }
            val plainName = esp.name(stored)
            if (plainName == null) {
                out += Found.Unread(stored, stored, esp = true, raw = value, mayBePhrase = true, why = "the name does not decrypt")
                continue
            }
            val name = plainName.removePrefix(prefix)
            out += try {
                Found.Value(name, esp = true, value = esp.value(stored, value))
            } catch (e: Exception) {
                Found.Unread(name, stored, esp = true, raw = value, mayBePhrase = name == PHRASE, why = e.javaClass.simpleName)
            }
        }
        for ((stored, value) in doc.others) {
            val isEsp = !stored.startsWith(prefix)
            val name = if (isEsp) stored else stored.removePrefix(prefix)
            out += Found.Unread(name, stored, esp = isEsp, raw = value, mayBePhrase = isEsp || name == PHRASE, why = "not a string entry", moved = isEsp)
        }
        return out
    }
}

/** What the import read from the phone, for the value rule in Dart. */
class PluginRead(
    /** Whether any of the plugin's files exists (a main file or a backup). */
    val present: Boolean,
    /** The copy of the data file read, or null when none parses. */
    val source: PluginFiles.Source?,
    val found: List<Found>,
    /** The six trade lists' plain files, by list name, as their bytes say (not decoded here). */
    val mirrors: Map<String, String>,
    /** Every file read, by name: its size and SHA-256 (what `import.done` records). */
    val files: Map<String, String>,
    /** Whether the encrypted part opens here: when it has entries and does not, the released app's starts are fallback sessions. */
    val espOpens: Boolean = true,
)

/** Hash and size of a file's bytes, or "absent". */
fun fingerprint(bytes: ByteArray?): String =
    if (bytes == null) "absent" else "${bytes.size}:" + MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") {
        (it.toInt() and 0xff).toString(16).padStart(2, '0')
    }
