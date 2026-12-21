package io.sequentia.ambra.store

import com.google.crypto.tink.Aead
import com.google.crypto.tink.BinaryKeysetWriter
import com.google.crypto.tink.DeterministicAead
import com.google.crypto.tink.KeyTemplates
import com.google.crypto.tink.KeysetHandle
import com.google.crypto.tink.aead.AeadConfig
import com.google.crypto.tink.daead.DeterministicAeadConfig
import com.google.crypto.tink.subtle.AesGcmJce
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.ByteBuffer
import java.nio.file.Files
import java.security.SecureRandom
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.spec.IvParameterSpec
import javax.crypto.spec.SecretKeySpec
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/** The plugin's file as ESP and the older cipher write it, built here the same way, then read back. */
class ImportReaderTest {
    private val rnd = SecureRandom()
    private val prefix = PluginFormat.PREFIX + "_"

    private class Fixture(val entries: Map<String, String>, val master: Aead, val legacyKey: ByteArray)

    private fun hex(b: ByteArray) = b.joinToString("") { "%02x".format(it) }
    private fun b64(b: ByteArray) = Base64.getEncoder().encodeToString(b)

    /** ESP entries for [esp] and readable-name entries for [readable], as the released app would leave them. */
    private fun fixture(esp: Map<String, String>, readable: Map<String, String>): Fixture {
        DeterministicAeadConfig.register()
        AeadConfig.register()
        val master = AesGcmJce(ByteArray(32).also { rnd.nextBytes(it) })
        val names = KeysetHandle.generateNew(KeyTemplates.get("AES256_SIV"))
        val values = KeysetHandle.generateNew(KeyTemplates.get("AES256_GCM"))
        fun sealedKeyset(h: KeysetHandle) = ByteArrayOutputStream().also { h.write(BinaryKeysetWriter.withOutputStream(it), master) }.toByteArray()
        val daead = names.getPrimitive(DeterministicAead::class.java)
        val aead = values.getPrimitive(Aead::class.java)
        val out = LinkedHashMap<String, String>()
        out[PluginFormat.KEY_KEYSET] = hex(sealedKeyset(names))
        out[PluginFormat.VALUE_KEYSET] = hex(sealedKeyset(values))
        for ((n, v) in esp) {
            val encName = b64(daead.encryptDeterministically((prefix + n).toByteArray(), PluginFormat.DATA_FILE.toByteArray()))
            val bytes = v.toByteArray()
            val buf = ByteBuffer.allocate(8 + bytes.size).putInt(0).putInt(bytes.size).put(bytes)
            out[encName] = b64(aead.encrypt(buf.array(), encName.toByteArray()))
        }
        val aes = ByteArray(16).also { rnd.nextBytes(it) }
        for ((n, v) in readable) {
            val iv = ByteArray(16).also { rnd.nextBytes(it) }
            val c = Cipher.getInstance("AES/CBC/PKCS5Padding")
            c.init(Cipher.ENCRYPT_MODE, SecretKeySpec(aes, "AES"), IvParameterSpec(iv))
            // The plugin's Base64 has line breaks every 76 characters.
            out[prefix + n] = Base64.getMimeEncoder().encodeToString(iv + c.doFinal(v.toByteArray()))
        }
        return Fixture(out, master, aes)
    }

    private fun read(f: Fixture) =
        ImportReader.read(PluginFiles.Doc(f.entries, emptyMap()), EspDecoder(f.entries, f.master), LegacyDecoder(SecretKeySpec(f.legacyKey, "AES")))

    @Test fun every_entry_of_both_kinds_comes_out_with_where_it_came_from() {
        val long = "x".repeat(5000)
        val f = fixture(
            esp = mapOf("ambra.mnemonic" to "esp phrase", "ambra.dex.placed" to "[1,2,3]", "ambra.ln.channelMoves" to long),
            readable = mapOf("ambra.mnemonic" to "readable phrase", "ambra.dex.placed" to "[3]"),
        )
        val got = read(f).map { it as Found.Value }.map { Triple(it.name, it.esp, it.value) }.toSet()
        assertEquals(
            setOf(
                Triple("ambra.mnemonic", true, "esp phrase"),
                Triple("ambra.dex.placed", true, "[1,2,3]"),
                Triple("ambra.ln.channelMoves", true, long),
                Triple("ambra.mnemonic", false, "readable phrase"),
                Triple("ambra.dex.placed", false, "[3]"),
            ),
            got,
        )
    }

    /**
     * ambra#300: a name held in both stores, as a fallback start of an earlier version leaves it, comes out
     * twice, each copy with where it came from, the readable one marked as one the released app's next healthy
     * start would move over the encrypted one. The value rule in Dart sees both and keeps the encrypted one live.
     */
    @Test fun a_name_in_both_stores_comes_out_twice_the_readable_copy_marked_as_moved_over_the_other() {
        val both = mapOf(
            "ambra.mnemonic" to ("esp phrase" to "fallback phrase"),
            "ambra.lock.enabled" to ("1" to "0"),
            "ambra.leaves.operator" to ("{\"op\":\"one\"}" to "{\"op\":\"three\"}"),
            "ambra.leaves.node_password" to ("pw-one" to "pw-three"),
            "ambra.sites.default" to ("[1]" to "[2]"),
        )
        val f = fixture(esp = both.mapValues { it.value.first }, readable = both.mapValues { it.value.second })
        val got = read(f)
        assertEquals(both.size * 2, got.size)
        for ((name, copies) in both) {
            assertEquals(Found.Value(name, esp = true, value = copies.first), got.single { it.name == name && it.esp })
            assertEquals(Found.Value(name, esp = false, value = copies.second, moved = true), got.single { it.name == name && !it.esp })
        }
        assertEquals(both.keys.map { prefix + it }.toSet(), ReleasedMove.moved(PluginFiles.Doc(f.entries, emptyMap()), LegacyDecoder(SecretKeySpec(f.legacyKey, "AES"))))
    }

    @Test fun a_value_that_does_not_decrypt_is_unread_never_absent() {
        val f = fixture(esp = mapOf("ambra.refccy" to "USD"), readable = mapOf("ambra.node.origin" to "https://n"))
        val bad = LinkedHashMap(f.entries)
        val espName = bad.keys.first { !it.startsWith("__") && !it.startsWith(prefix) }
        bad[espName] = b64(ByteArray(40))
        bad[prefix + "ambra.node.origin"] = b64(ByteArray(20))
        val got = ImportReader.read(PluginFiles.Doc(bad, emptyMap()), EspDecoder(bad, f.master), LegacyDecoder(SecretKeySpec(f.legacyKey, "AES")))
        assertEquals(2, got.size)
        assertTrue(got.all { it is Found.Unread && !it.mayBePhrase })
        assertEquals(setOf("ambra.refccy", "ambra.node.origin"), got.map { it.name }.toSet())
        assertEquals(setOf(espName, prefix + "ambra.node.origin"), got.map { (it as Found.Unread).storedName }.toSet())
    }

    /** Class 1: the older cipher's key missing. Every readable-name entry is unread; the import goes on. */
    @Test fun the_rsa_key_missing_leaves_every_readable_entry_unread() {
        val f = fixture(esp = mapOf("ambra.mnemonic" to "esp phrase"), readable = mapOf("ambra.mnemonic" to "readable phrase", "ambra.refccy" to "EUR"))
        val got = ImportReader.read(PluginFiles.Doc(f.entries, emptyMap()), EspDecoder(f.entries, f.master), null, legacyWhy = "the RSA key is missing")
        val readable = got.filter { !it.esp }
        assertEquals(2, readable.size)
        assertTrue(readable.all { it is Found.Unread && it.why == "the RSA key is missing" })
        assertEquals(listOf("ambra.mnemonic"), readable.filter { (it as Found.Unread).mayBePhrase }.map { it.name })
        assertEquals(Found.Value("ambra.mnemonic", true, "esp phrase"), got.single { it.esp })
    }

    /** Class 2: the keysets missing or not opening. Every ESP entry is unread, and each may be the phrase. */
    @Test fun keysets_missing_or_not_opening_leave_every_esp_entry_unread() {
        val f = fixture(esp = mapOf("ambra.mnemonic" to "p", "ambra.dex.placed" to "[1]"), readable = mapOf("ambra.mnemonic" to "r"))
        try {
            EspDecoder(f.entries, AesGcmJce(ByteArray(32)))
            fail("another master key opened the keysets")
        } catch (_: KeysetsUnread) {}
        try {
            EspDecoder(f.entries - PluginFormat.VALUE_KEYSET, f.master)
            fail("a missing keyset was not refused")
        } catch (_: KeysetsUnread) {}
        val got = ImportReader.read(PluginFiles.Doc(f.entries, emptyMap()), null, LegacyDecoder(SecretKeySpec(f.legacyKey, "AES")), espWhy = "the keysets do not open")
        val esp = got.filter { it.esp }
        assertEquals(2, esp.size)
        assertTrue(esp.all { it is Found.Unread && it.mayBePhrase && it.why == "the keysets do not open" })
        assertEquals(Found.Value("ambra.mnemonic", false, "r"), got.single { !it.esp })
    }

    /** Class 3: an ESP entry whose name does not decrypt. Unread under its stored name, and it may be the phrase. */
    @Test fun an_esp_name_that_does_not_decrypt_may_be_the_phrase() {
        val f = fixture(esp = mapOf("ambra.mnemonic" to "p", "ambra.refccy" to "USD"), readable = emptyMap())
        val bad = LinkedHashMap<String, String>()
        val esp = EspDecoder(f.entries, f.master)
        for ((k, v) in f.entries) {
            bad[if (esp.name(k) == prefix + "ambra.mnemonic") b64(ByteArray(40) { 7 }) else k] = v
        }
        val got = ImportReader.read(PluginFiles.Doc(bad, emptyMap()), EspDecoder(bad, f.master), null)
        val unread = got.filterIsInstance<Found.Unread>()
        assertEquals(1, unread.size)
        assertTrue(unread.single().mayBePhrase)
        assertEquals("the name does not decrypt", unread.single().why)
        assertEquals(listOf("ambra.refccy"), got.filterIsInstance<Found.Value>().map { it.name })
    }

    @Test fun the_main_file_when_whole_else_a_whole_backup() {
        val dir = Files.createTempDirectory("ambra-reader-choose").toFile()
        val main = File(dir, "FlutterSecureStorage.xml")
        val bak = File(dir, "FlutterSecureStorage.xml.bak")
        fun doc(v: String) = "<?xml version='1.0' encoding='utf-8' standalone='yes' ?>\n<map>\n    <string name=\"a\">$v &amp; more</string>\n</map>\n"
        main.writeText(doc("new"))
        bak.writeText(doc("old"))
        assertEquals("new & more", PluginFiles.choose(main)!!.doc.strings["a"])
        assertEquals(PluginFiles.Source.MAIN, PluginFiles.choose(main)!!.source)
        main.writeText(doc("new").substring(0, 70)) // cut off mid-write
        assertEquals("old & more", PluginFiles.choose(main)!!.doc.strings["a"])
        assertEquals(PluginFiles.Source.BACKUP_MAIN_NOT_WHOLE, PluginFiles.choose(main)!!.source)
        main.delete()
        assertEquals(PluginFiles.Source.BACKUP_ONLY, PluginFiles.choose(main)!!.source)
        bak.writeText("<map><string name=\"a\">")
        assertNull(PluginFiles.choose(main))
        dir.deleteRecursively()
    }

    @Test fun a_readable_value_that_is_not_utf8_is_unread() {
        val f = fixture(esp = emptyMap(), readable = mapOf("ambra.refccy" to "USD"))
        val bad = LinkedHashMap(f.entries)
        // A value whose plaintext is not UTF-8, as a wrong key can give: it is unread, never a value.
        val iv = ByteArray(16).also { rnd.nextBytes(it) }
        val c = Cipher.getInstance("AES/CBC/PKCS5Padding")
        c.init(Cipher.ENCRYPT_MODE, SecretKeySpec(f.legacyKey, "AES"), IvParameterSpec(iv))
        bad[prefix + "ambra.mnemonic"] = Base64.getMimeEncoder().encodeToString(iv + c.doFinal(byteArrayOf(0xff.toByte(), 0xfe.toByte(), 0x41)))
        val got = ImportReader.read(PluginFiles.Doc(bad, emptyMap()), EspDecoder(bad, f.master), LegacyDecoder(SecretKeySpec(f.legacyKey, "AES")))
        val u = got.filterIsInstance<Found.Unread>().single()
        assertEquals("ambra.mnemonic", u.name)
        assertTrue(u.mayBePhrase)
        assertEquals(Found.Value("ambra.refccy", false, "USD"), got.filterIsInstance<Found.Value>().single())
    }

    @Test fun an_entry_that_is_not_a_string_is_kept_unread() {
        val dir = Files.createTempDirectory("ambra-reader-others").toFile()
        val main = File(dir, "FlutterSecureStorage.xml")
        main.writeText("<?xml version='1.0' encoding='utf-8' standalone='yes' ?>\n<map>\n    <string name=\"a\">x</string>\n    <boolean name=\"b\" value=\"true\" />\n</map>\n")
        val doc = PluginFiles.choose(main)!!.doc
        assertEquals(mapOf("a" to "x"), doc.strings)
        val got = ImportReader.read(doc, null, null)
        assertTrue(got.any { it is Found.Unread && it.storedName == "b" && it.why == "not a string entry" })
        dir.deleteRecursively()
    }

    @Test fun base64_as_the_plugin_writes_it_decodes_exactly() {
        repeat(200) { n ->
            val b = ByteArray(n).also { rnd.nextBytes(it) }
            assertTrue(PluginFormat.b64(Base64.getMimeEncoder().encodeToString(b)).contentEquals(b))
            assertTrue(PluginFormat.b64(Base64.getEncoder().encodeToString(b)).contentEquals(b))
        }
    }

    @Test fun every_file_read_is_fingerprinted() {
        assertEquals("absent", fingerprint(null))
        assertEquals("3:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", fingerprint("abc".toByteArray()))
    }

    @Test fun the_released_move_walks_java_hashmap_order_as_the_model_does() {
        // The order the model of the released app computes (test/secret_import/java_hash_map.dart) for these
        // names, inserted in this order: the JVM's own HashMap, copied as the platform copies it, must agree.
        val p = PluginFormat.PREFIX + "_"
        val keys = listOf(
            "${p}ambra.mnemonic", "${p}ambra.lock.enabled", "${p}ambra.node.origin", "${p}ambra.node.token",
            "${p}ambra.subswaps", "${p}ambra.dex.placed", "${p}ambra.ln.channelMoves", "${p}ambra.refccy",
            PluginFormat.KEY_KEYSET, PluginFormat.VALUE_KEYSET, "AQ8gH3kL", "Ab9z00", "Zx1", "${p}ambra.xchain.active", "${p}ambra.leaves.node_password",
        )
        val loaded = java.util.HashMap<String, Any>()
        for (k in keys) loaded[k] = ""
        val walk = java.util.HashMap<String, Any>(loaded).keys.toList()
        val dart = listOf(
            "${p}ambra.node.token", "${p}ambra.leaves.node_password", "${p}ambra.mnemonic", PluginFormat.KEY_KEYSET,
            "${p}ambra.ln.channelMoves", "${p}ambra.lock.enabled", "Ab9z00", "AQ8gH3kL", "${p}ambra.node.origin",
            PluginFormat.VALUE_KEYSET, "${p}ambra.xchain.active", "${p}ambra.subswaps", "Zx1", "${p}ambra.dex.placed", "${p}ambra.refccy",
        )
        assertEquals(dart, walk)
    }

    @Test fun the_released_move_stops_at_the_first_entry_it_cannot_decode() {
        val f = fixture(emptyMap(), mapOf("ambra.mnemonic" to "m", "ambra.lock.enabled" to "1", "ambra.node.token" to "t", "ambra.refccy" to "EUR"))
        val legacy = LegacyDecoder(SecretKeySpec(f.legacyKey, "AES"))
        val order = PluginFiles.Doc(f.entries, emptyMap()).let { d ->
            java.util.HashMap<String, Any>(java.util.HashMap<String, Any>().also { m -> d.order.forEach { m[it] = "" } }).keys.filter { it.startsWith(prefix) }
        }
        // Make the second readable entry in the walk undecodable: the first moves, it and the rest do not.
        val bad = LinkedHashMap(f.entries).also { it[order[1]] = b64(ByteArray(20) { 7 }) }
        val doc = PluginFiles.Doc(bad, emptyMap())
        assertEquals(setOf(order[0]), ReleasedMove.moved(doc, legacy))
        val got = ImportReader.read(doc, null, legacy)
        val byStored = got.associateBy { if (it is Found.Unread) it.storedName else prefix + it.name }
        assertTrue((byStored[order[0]] as Found.Value).moved)
        assertFalse((byStored[order[1]] as Found.Unread).moved)
        for (k in order.drop(2)) assertFalse((byStored[k] as Found.Value).moved)
        // No cipher at all: nothing moves.
        assertEquals(emptySet<String>(), ReleasedMove.moved(PluginFiles.Doc(f.entries, emptyMap()), null))
    }

    @Test fun an_unparseable_data_file_fails_the_import_and_an_unparseable_key_file_marks_readable_entries_unread() {
        try {
            AndroidReader.read("io.sequentia.ambra", mapOf("FlutterSecureStorage.xml" to "<map><string".toByteArray()))
            fail("an unparseable data file returned as empty")
        } catch (_: ImportFailed) {}
        val f = fixture(emptyMap(), mapOf("ambra.node.origin" to "https://own.example"))
        val xml = buildString {
            append("<?xml version='1.0' encoding='utf-8' standalone='yes' ?>\n<map>\n")
            for ((k, v) in f.entries) if (k.startsWith(prefix)) append("    <string name=\"$k\">$v</string>\n")
            append("</map>\n")
        }
        val read = AndroidReader.read(
            "io.sequentia.ambra",
            mapOf(
                "FlutterSecureStorage.xml" to xml.toByteArray(),
                "FlutterSecureKeyStorage.xml" to "<map><broken".toByteArray(),
            ),
        )
        assertTrue(read.present)
        val u = read.found.single() as Found.Unread
        assertEquals("ambra.node.origin", u.name)
        assertEquals("the key file does not parse", u.why)
    }

    @Test fun non_string_readable_entries_strip_the_prefix_and_stay_unmoved() {
        val xml = "<?xml version='1.0' encoding='utf-8' standalone='yes' ?>\n<map>\n" +
            "    <boolean name=\"${prefix}ambra.mnemonic\" value=\"true\" />\n" +
            "    <int name=\"${prefix}ambra.dex.placed\" value=\"1\" />\n" +
            "    <boolean name=\"plain_other\" value=\"false\" />\n</map>\n"
        val doc = PluginFiles.parse(xml.toByteArray())!!
        val got = ImportReader.read(doc, null, null).map { it as Found.Unread }.associateBy { it.storedName }
        val phrase = got.getValue("${prefix}ambra.mnemonic")
        assertEquals("ambra.mnemonic", phrase.name)
        assertFalse(phrase.esp)
        assertFalse(phrase.moved)
        assertTrue(phrase.mayBePhrase)

        val orders = got.getValue("${prefix}ambra.dex.placed")
        assertEquals("ambra.dex.placed", orders.name)
        assertFalse(orders.esp)
        assertFalse(orders.moved)
        assertFalse(orders.mayBePhrase)

        val other = got.getValue("plain_other")
        assertEquals("plain_other", other.name)
        assertTrue(other.esp)
        assertTrue(other.moved)
        assertTrue(other.mayBePhrase)
    }

    @Test fun invalid_or_odd_length_hex_keysets_map_to_KeysetsUnread() {
        val f = fixture(esp = mapOf("ambra.mnemonic" to "p"), readable = emptyMap())
        for (key in listOf(PluginFormat.KEY_KEYSET, PluginFormat.VALUE_KEYSET)) {
            val validHex = f.entries.getValue(key)
            for (bad in listOf("no", "zzzz", "+100", "-100", "a", "abc", validHex + "a")) {
                try {
                    EspDecoder(f.entries + (key to bad), f.master)
                    fail("accepted bad keyset hex '$bad' for $key")
                } catch (_: KeysetsUnread) {}
            }
        }
    }

    @Test fun empty_or_malformed_keysets_map_to_KeysetsUnread() {
        try {
            EspDecoder.hex("")
            fail("accepted empty hex")
        } catch (_: IllegalArgumentException) {}

        val f = fixture(esp = mapOf("ambra.mnemonic" to "p"), readable = emptyMap())
        for (key in listOf(PluginFormat.KEY_KEYSET, PluginFormat.VALUE_KEYSET)) {
            try {
                EspDecoder(f.entries + (key to ""), f.master)
                fail("accepted empty keyset hex for $key")
            } catch (_: KeysetsUnread) {}
        }
        // IllegalStateException during keyset loading maps to KeysetsUnread.
        val badStateMaster = object : Aead {
            override fun encrypt(plaintext: ByteArray, associatedData: ByteArray?) = throw IllegalStateException("bad state")
            override fun decrypt(ciphertext: ByteArray, associatedData: ByteArray?) = throw IllegalStateException("bad state")
        }
        try {
            EspDecoder(f.entries, badStateMaster)
            fail("accepted IllegalStateException from keyset read")
        } catch (_: KeysetsUnread) {}

        // A master-key-sealed protobuf whose inner keyset has no valid keys or duplicate primary.
        val emptyPlain = f.master.encrypt(ByteArray(0), ByteArray(0))
        fun protoField2(bytes: ByteArray): ByteArray {
            val out = java.io.ByteArrayOutputStream()
            out.write(0x12)
            var n = bytes.size
            while (n >= 0x80) {
                out.write((n and 0x7f) or 0x80)
                n = n ushr 7
            }
            out.write(n)
            out.write(bytes)
            return out.toByteArray()
        }
        val emptyInnerHex = hex(protoField2(emptyPlain))
        for (key in listOf(PluginFormat.KEY_KEYSET, PluginFormat.VALUE_KEYSET)) {
            try {
                EspDecoder(f.entries + (key to emptyInnerHex), f.master)
                fail("accepted empty inner keyset for $key")
            } catch (_: KeysetsUnread) {}
        }
        val h = KeysetHandle.generateNew(KeyTemplates.get("AES256_SIV"))
        val rawOut = java.io.ByteArrayOutputStream()
        com.google.crypto.tink.CleartextKeysetHandle.write(h, com.google.crypto.tink.BinaryKeysetWriter.withOutputStream(rawOut))
        val rawKeyset = rawOut.toByteArray()
        val dupSealed = f.master.encrypt(rawKeyset + rawKeyset, ByteArray(0))
        val dupHex = hex(protoField2(dupSealed))
        try {
            EspDecoder(f.entries + (PluginFormat.KEY_KEYSET to dupHex), f.master)
            fail("accepted duplicate-primary keyset")
        } catch (_: KeysetsUnread) {}
    }
}
