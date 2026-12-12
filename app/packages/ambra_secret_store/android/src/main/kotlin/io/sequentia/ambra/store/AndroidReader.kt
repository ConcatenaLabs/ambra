package io.sequentia.ambra.store

import android.content.Context
import com.google.crypto.tink.Aead
import com.google.crypto.tink.integration.android.AndroidKeystoreAesGcm
import java.io.File
import java.security.KeyStore
import java.security.PrivateKey
import javax.crypto.Cipher
import javax.crypto.SecretKey

/**
 * Reads, on the phone, what the released app left: the storage plugin's two preference files (as text, with
 * their backups), the keystore keys they were sealed with (used, never made), and the six trade lists' plain
 * files. It writes nothing anywhere: no SharedPreferences, no plugin class, no key generation, no directory.
 */
object AndroidReader {
    private fun keyStore(): KeyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }

    fun prefs(context: Context, name: String) = File(context.dataDir, "shared_prefs/$name.xml")

    /** Where the released app's trade lists kept their plain files (path_provider's documents directory). */
    fun mirrorDir(context: Context) = File(context.dataDir, "app_flutter/trade-mirror")

    /** ESP's master key as Tink's Aead; when its alias is absent the ESP entries stay unread. */
    fun espMaster(): Aead {
        if (!keyStore().containsAlias(PluginFormat.MASTER_ALIAS)) throw KeysetsUnread("the master key's alias is missing")
        return AndroidKeystoreAesGcm(PluginFormat.MASTER_ALIAS)
    }

    /** The older cipher's AES key: the wrapped key from the key file, unwrapped by the existing RSA key. */
    fun legacyKey(packageName: String, wrappedB64: String): SecretKey {
        val key = keyStore().getKey(PluginFormat.rsaAlias(packageName), null) as? PrivateKey ?: throw LegacyUnread("the RSA key is missing")
        try {
            val c = Cipher.getInstance("RSA/ECB/PKCS1Padding", "AndroidKeyStoreBCWorkaround")
            c.init(Cipher.UNWRAP_MODE, key)
            return c.unwrap(PluginFormat.b64(wrappedB64), "AES", Cipher.SECRET_KEY) as SecretKey
        } catch (e: java.security.GeneralSecurityException) {
            throw LegacyUnread("the AES key does not unwrap: ${e.javaClass.simpleName}")
        }
    }

    /**
     * Everything the import needs. Throws [ImportFailed] when a plugin file is present and none parses; a
     * keystore error that is neither a missing key nor a failed decryption propagates (the import fails as a
     * whole and is tried again at the next start).
     */
    /** The four preference files' names, as [bytes] and the store's copies key them. */
    val PREF_FILES = listOf(
        "${PluginFormat.DATA_FILE}.xml", "${PluginFormat.DATA_FILE}.xml.bak",
        "${PluginFormat.KEY_FILE}.xml", "${PluginFormat.KEY_FILE}.xml.bak",
    )

    /** Every file the released app's storage left, by name (`<pref file>` or `trade-mirror/<list>.json`). */
    fun files(context: Context): Map<String, File> {
        val out = LinkedHashMap<String, File>()
        for (n in PREF_FILES) out[n] = File(context.dataDir, "shared_prefs/$n")
        val dir = mirrorDir(context)
        for (f in listOrEmpty(dir).filter { it.endsWith(".json") }.sorted()) out["trade-mirror/$f"] = File(dir, f)
        return out
    }

    /** The bytes of every one of those files that exists. */
    fun bytes(context: Context): Map<String, ByteArray> =
        files(context).mapNotNull { (n, f) -> readOrNull(f)?.let { n to it } }.toMap()

    fun read(context: Context): PluginRead = read(context.packageName, bytes(context))

    /**
     * Everything the import needs, from the files' [bytes] (read from the phone, or the copies the store
     * keeps). Throws [ImportFailed] when a preference file is present and none parses.
     */
    fun read(packageName: String, bytes: Map<String, ByteArray>): PluginRead {
        val files = LinkedHashMap<String, String>()
        for (n in PREF_FILES) files[n] = fingerprint(bytes[n])
        val mirrors = LinkedHashMap<String, String>()
        for ((n, b) in bytes.entries.filter { it.key.startsWith("trade-mirror/") }.sortedBy { it.key }) {
            files[n] = fingerprint(b)
            mirrors[n.removePrefix("trade-mirror/").removeSuffix(".json")] = try {
                PluginFormat.utf8(b)
            } catch (_: Exception) {
                String(b, Charsets.ISO_8859_1) // kept as it is; it will not decode as a list
            }
        }
        // The plain trade files alone are storage too: the released app adopts them.
        val present = PREF_FILES.any { bytes[it] != null } || mirrors.isNotEmpty()
        if (!present) return PluginRead(false, null, emptyList(), mirrors, files, espOpens = true)
        val chosen = PluginFiles.choose(bytes[PREF_FILES[0]], bytes[PREF_FILES[1]]) ?: run {
            // Only the key file, or nothing that parses: nothing to read from the data file.
            if (bytes[PREF_FILES[0]] == null && bytes[PREF_FILES[1]] == null) return PluginRead(true, null, emptyList(), mirrors, files, espOpens = true)
            throw ImportFailed("the plugin's file does not parse")
        }
        val prefix = PluginFormat.PREFIX + "_"
        val hasEsp = chosen.doc.strings.keys.any { !it.startsWith(prefix) && it !in PluginFormat.ALGORITHM_NAMES }
        var espWhy = "no ESP entries"
        val esp = if (!hasEsp) null else try {
            EspDecoder(chosen.doc.strings, espMaster())
        } catch (e: KeysetsUnread) {
            espWhy = e.message ?: "the keysets do not open"
            null
        }
        var legacyWhy = "the wrapped AES key is missing"
        val keyFile = PluginFiles.choose(bytes[PREF_FILES[2]], bytes[PREF_FILES[3]])
        // A key file that is there and does not parse is "could not read", never "no key": say so.
        if (keyFile == null && (bytes[PREF_FILES[2]] != null || bytes[PREF_FILES[3]] != null)) legacyWhy = "the key file does not parse"
        val wrapped = keyFile?.doc?.strings?.get(PluginFormat.WRAPPED_AES_NAME)
        val legacy = wrapped?.let {
            try {
                LegacyDecoder(legacyKey(packageName, it))
            } catch (e: LegacyUnread) {
                legacyWhy = e.message ?: "the older cipher's key is not available"
                null
            }
        }
        // The released app's next start opens its encrypted part when this reader can: with entries there
        // and keysets that do not open, every start of the released app is a fallback session.
        return PluginRead(true, chosen.source, ImportReader.read(chosen.doc, esp, legacy, espWhy, legacyWhy), mirrors, files, espOpens = !hasEsp || esp != null)
    }
}
