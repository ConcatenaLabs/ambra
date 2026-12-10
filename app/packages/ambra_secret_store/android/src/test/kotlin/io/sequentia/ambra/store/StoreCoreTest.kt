package io.sequentia.ambra.store

import java.io.File
import java.nio.file.Files
import java.security.SecureRandom
import java.util.concurrent.ConcurrentLinkedQueue
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/** The store's core on the host, with in-memory keys in place of the keystore. */
class StoreCoreTest {
    private class MemKeys : KeyMaker {
        val keys = HashMap<String, ByteArray>()
        var made = 0
        override fun get(alias: String): Wrapper? = keys[alias]?.let { Gcm(it) }
        override fun make(alias: String): Wrapper {
            check(alias !in keys) { "made under an alias that exists" }
            made++
            return Gcm(ByteArray(32).also { SecureRandom().nextBytes(it); keys[alias] = it })
        }
    }

    private class Gcm(val k: ByteArray) : Wrapper {
        override fun wrap(plain: ByteArray): ByteArray {
            val iv = ByteArray(12).also { SecureRandom().nextBytes(it) }
            val c = Cipher.getInstance("AES/GCM/NoPadding")
            c.init(Cipher.ENCRYPT_MODE, SecretKeySpec(k, "AES"), GCMParameterSpec(128, iv))
            return iv + c.doFinal(plain)
        }
        override fun unwrap(blob: ByteArray): ByteArray {
            val c = Cipher.getInstance("AES/GCM/NoPadding")
            c.init(Cipher.DECRYPT_MODE, SecretKeySpec(k, "AES"), GCMParameterSpec(128, blob, 0, 12))
            return c.doFinal(blob, 12, blob.size - 12)
        }
    }

    private val made = ArrayList<File>()

    private fun newDir(): File = Files.createTempDirectory("ambra-store").toFile().also { made += it }

    @After fun cleanUp() {
        StoreRoot.importing = false
        made.forEach { it.deleteRecursively() }
    }

    private fun Read.text() = String((this as Read.Value).bytes)

    // ---- one store ----------------------------------------------------------------------------------

    @Test fun names_are_hex_of_their_bytes_and_every_name_round_trips() {
        assertEquals("616d6272612e6c6e2e6368616e6e656c4d6f766573", EnvelopeStore.fileName("ambra.ln.channelMoves"))
        val s = EnvelopeStore(newDir(), "a1", MemKeys()).also { it.create() }
        val names = listOf("ambra.ln.channelMoves", "ambra.subasset.sells.foundAgain", "Ä/ b", "x".repeat(100))
        for (n in names) {
            s.write(n, n.toByteArray())
            assertArrayEquals(n.toByteArray(), (s.read(n) as Read.Value).bytes)
        }
        assertEquals(names.sorted(), s.names())
        try {
            s.write("x".repeat(101), byteArrayOf(1)); fail("a name over 100 bytes")
        } catch (_: IllegalArgumentException) {}
        // The longest file names the store makes: a 100-byte name's temporary file, and its value set aside.
        assertTrue(EnvelopeStore.fileName("x".repeat(100)).length + ".tmp.${Long.MAX_VALUE}.${Int.MAX_VALUE}".length <= 255)
        assertTrue(EnvelopeStore.fileName("x".repeat(100)).length + ".aside.20261209T235959Z.99".length <= 255)
    }

    @Test fun the_three_errors_are_told_apart() {
        val dir = newDir()
        val keys = MemKeys()
        EnvelopeStore(dir, "a1", keys).apply { create(); write("v", "1".toByteArray()) }
        val s = EnvelopeStore(dir, "a1", keys).apply { open() }
        assertEquals(Read.NoSuchValue, s.read("absent"))
        File(dir, EnvelopeStore.fileName("v")).let { f -> f.writeBytes(f.readBytes().also { it[20] = (it[20] + 1).toByte() }) }
        assertEquals(Read.Damaged, s.read("v"))
        keys.keys["a1"] = ByteArray(32) // a key that is not the one that wrapped the data key
        try {
            EnvelopeStore(dir, "a1", keys).open(); fail("opened under another key")
        } catch (_: StoreUnavailable) {}
        assertEquals(Read.Unavailable, EnvelopeStore(dir, "a1", keys).read("v"))
    }

    @Test fun a_file_that_does_not_read_is_unavailable_not_damaged() {
        val dir = newDir()
        val s = EnvelopeStore(dir, "a1", MemKeys()).apply { create() }
        // A value's file that cannot be read (here a directory in its place stands for an I/O error).
        File(dir, EnvelopeStore.fileName("v")).mkdir()
        assertEquals(Read.Unavailable, s.read("v"))
    }

    @Test fun a_write_or_delete_over_a_damaged_value_is_refused_until_it_is_set_aside() {
        val dir = newDir()
        val keys = MemKeys()
        EnvelopeStore(dir, "a1", keys).apply { create(); write("phrase", "old".toByteArray()) }
        val f = File(dir, EnvelopeStore.fileName("phrase"))
        val damaged = f.readBytes().also { it[20] = (it[20] + 1).toByte() }
        f.writeBytes(damaged)
        val s = EnvelopeStore(dir, "a1", keys).apply { open() }
        assertEquals(Read.Damaged, s.read("phrase"))
        try {
            s.write("phrase", "new".toByteArray()); fail("written over a damaged value")
        } catch (_: Refused) {}
        try {
            s.delete("phrase"); fail("deleted a damaged value")
        } catch (_: Refused) {}
        assertArrayEquals("the damaged bytes are untouched", damaged, f.readBytes())
        val aside = s.setValueAside("phrase")
        assertTrue(aside.name.startsWith("${f.name}.aside."))
        assertArrayEquals("set aside whole, nothing deleted", damaged, aside.readBytes())
        s.write("phrase", "new".toByteArray())
        assertEquals("new", s.read("phrase").text())
        assertEquals(listOf("phrase"), s.names())
    }

    @Test fun a_write_over_a_value_that_did_not_read_is_refused() {
        val dir = newDir()
        val s = EnvelopeStore(dir, "a1", MemKeys()).apply { create() }
        File(dir, EnvelopeStore.fileName("v")).mkdir()
        assertEquals(Read.Unavailable, s.read("v"))
        try {
            s.write("v", "x".toByteArray()); fail("written over an unavailable value")
        } catch (_: Refused) {}
    }

    @Test fun a_key_is_made_only_when_absent_and_a_key_file_never_replaced() {
        val dir = newDir()
        val keys = MemKeys()
        EnvelopeStore(dir, "a1", keys).create()
        try {
            EnvelopeStore(dir, "a1", keys).create(); fail("the key file was replaced")
        } catch (_: IllegalStateException) {}
        EnvelopeStore(newDir(), "a1", keys).create() // reuses the alias: no second key
        assertEquals(1, keys.made)
    }

    @Test fun a_kill_at_any_step_of_a_write_leaves_the_old_value_or_the_new_one_whole() {
        for (at in listOf("written", "synced", "read back", "renamed", "dir synced")) {
            val dir = newDir()
            val keys = MemKeys()
            EnvelopeStore(dir, "a1", keys).apply { create(); write("v", "old".toByteArray()) }
            val dying = EnvelopeStore(dir, "a1", keys, step = { if (it == at) throw RuntimeException("killed at $it") })
            dying.open()
            try {
                dying.write("v", "new".toByteArray()); fail("no kill at $at")
            } catch (_: RuntimeException) {}
            val next = EnvelopeStore(dir, "a1", keys).apply { open() }
            val v = next.read("v").text()
            assertTrue("$at gave $v", v == "old" || v == "new")
            if (at == "renamed" || at == "dir synced") assertEquals("new", v)
            assertTrue("leftovers removed at the next open", dir.listFiles()!!.none { it.name.contains(".tmp.") })
        }
    }

    @Test fun two_writers_of_one_name_never_leave_a_torn_value() {
        val dir = newDir()
        val keys = MemKeys()
        EnvelopeStore(dir, "a1", keys).create()
        // Two instances, as two engines' plugin instances would be, sharing only the process's lock.
        val a = EnvelopeStore(dir, "a1", keys).apply { open() }
        val b = EnvelopeStore(dir, "a1", keys).apply { open() }
        val errors = ConcurrentLinkedQueue<Throwable>()
        val threads = listOf(a to "A", b to "B").map { (s, tag) ->
            Thread {
                try {
                    repeat(300) { i ->
                        s.write("one", "$tag-$i-${"y".repeat(2000)}".toByteArray())
                        check(s.read("one") is Read.Value)
                    }
                } catch (t: Throwable) {
                    errors += t
                }
            }
        }
        threads.forEach { it.start() }
        threads.forEach { it.join() }
        assertTrue(errors.joinToString(), errors.isEmpty())
        assertTrue((a.read("one") as Read.Value).bytes.size > 2000)
    }

    // ---- the stores under one root ------------------------------------------------------------------

    @Test fun a_fresh_phone_builds_secure_1_through_staging() {
        val keys = MemKeys()
        val root = StoreRoot(File(newDir(), "secret_store"), keys)
        root.discardStaging() // nothing to discard, and the root does not exist yet
        assertNull(root.openCurrent())
        val s = root.build()
        assertEquals(listOf(1), root.dirs(Kind.SECURE))
        assertEquals(emptyList<Int>(), root.dirs(Kind.STAGING))
        s.write("ambra.mnemonic", "words".toByteArray())
        assertEquals("words", root.openCurrent()!!.read("ambra.mnemonic").text())
        assertTrue(keys.keys.containsKey("ambra.store.1"))
    }

    @Test fun a_kill_at_any_step_of_a_build_leaves_no_half_made_store() {
        for (at in listOf("staging made", "key written", "filled", "renamed", "root synced")) {
            val keys = MemKeys()
            val dir = File(newDir(), "secret_store")
            val dying = StoreRoot(dir, keys, step = { if (it == at) throw RuntimeException("killed at $it") })
            try {
                dying.build { it.write("v", "x".toByteArray()) }; fail("no kill at $at")
            } catch (_: RuntimeException) {}
            val root = StoreRoot(dir, keys)
            if (at == "renamed" || at == "root synced") {
                assertEquals(at, listOf(1), root.dirs(Kind.SECURE))
                assertEquals("x", root.openCurrent()!!.read("v").text())
                continue
            }
            assertEquals(at, emptyList<Int>(), root.dirs(Kind.SECURE))
            assertEquals(at, listOf(1), root.dirs(Kind.STAGING))
            root.discardStaging()
            root.build()
            assertEquals(at, listOf(1), root.dirs(Kind.SECURE))
            assertTrue("$at: at most one key made for alias 1", keys.made <= 1)
        }
    }

    @Test fun set_up_again_sets_the_store_aside_and_builds_the_next_with_a_new_alias() {
        val keys = MemKeys()
        val root = StoreRoot(File(newDir(), "secret_store"), keys)
        root.build().write("ambra.mnemonic", "old words".toByteArray())
        try {
            root.build(); fail("a second store built beside the current one")
        } catch (_: IllegalStateException) {}
        assertEquals(1, root.setCurrentAside())
        assertEquals(listOf(1), root.dirs(Kind.ASIDE))
        assertNull(root.openCurrent())
        root.build().write("ambra.mnemonic", "new words".toByteArray())
        assertEquals(listOf(2), root.dirs(Kind.SECURE))
        assertTrue(keys.keys.keys.containsAll(listOf("ambra.store.1", "ambra.store.2")))
        assertEquals("old words", root.openAside(1).read("ambra.mnemonic").text())
        assertEquals("new words", root.openCurrent()!!.read("ambra.mnemonic").text())
    }

    @Test fun a_new_n_is_above_every_directory_of_every_kind() {
        val dir = File(newDir(), "secret_store").apply { mkdirs() }
        File(dir, "aside.4").mkdir()
        File(dir, "secure.2").mkdir()
        File(dir, "staging.3").mkdir()
        assertEquals(5, StoreRoot(dir, MemKeys()).nextN())
    }

    @Test fun while_importing_every_call_is_not_ready() {
        val root = StoreRoot(File(newDir(), "secret_store"), MemKeys())
        root.build()
        StoreRoot.importing = true
        for (call in listOf<() -> Unit>({ root.openCurrent() }, { root.setCurrentAside() })) {
            try {
                call(); fail("answered while importing")
            } catch (_: NotReady) {}
        }
        StoreRoot.importing = false
        assertFalse(root.openCurrent() == null)
    }
}
