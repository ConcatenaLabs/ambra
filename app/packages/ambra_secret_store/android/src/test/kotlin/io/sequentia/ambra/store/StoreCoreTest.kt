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

    /** A store's directory inside a root of its own (the lock file lives in the root). */
    private fun newDir(): File = File(Files.createTempDirectory("ambra-store").toFile().also { made += it }, "s").apply { mkdir() }

    private fun newRoot(): File = File(Files.createTempDirectory("ambra-root").toFile().also { made += it }, "secret_store")

    @After fun cleanUp() {
        made.forEach { it.setReadable(true); it.walkTopDown().forEach { f -> f.setReadable(true); f.setExecutable(true) }; it.deleteRecursively() }
    }

    private fun Read.text() = String((this as Read.Value).bytes)

    // ---- one store ----------------------------------------------------------------------------------

    @Test fun names_of_any_length_and_character_round_trip_under_digest_file_names() {
        assertEquals(64, EnvelopeStore.fileName("ambra.ln.channelMoves").length)
        // Bytes at or above 128 are formatted unsigned: the digest of "é" (bytes c3 a9) as Python gives it.
        assertEquals("4a99557e4033c3539de2eb65472017cad5f9557f7a0625a09f1c3f6e2ba69c4c", EnvelopeStore.fileName("é"))
        val s = EnvelopeStore(newDir(), "a1", MemKeys()).also { it.create() }
        // An unread ESP entry's stored name is over 116 characters; names of any length now fit.
        val names = listOf("ambra.ln.channelMoves", "Ä/ b", "名前.ä€😀", "x".repeat(100), "y".repeat(500), "AQ" + "z".repeat(200) + "==")
        for (n in names) {
            s.write(n, n.toByteArray())
            assertArrayEquals(n.toByteArray(), (s.read(n) as Read.Value).bytes)
        }
        assertEquals(names.sorted(), s.names())
        assertEquals(names.size, s.dir.list()!!.count { it.length == 64 })
    }

    @Test fun a_value_holding_another_name_reads_as_damaged_never_as_the_other() {
        val dir = newDir()
        val s = EnvelopeStore(dir, "a1", MemKeys()).apply { create(); write("a", "A".toByteArray()) }
        File(dir, EnvelopeStore.fileName("a")).copyTo(File(dir, EnvelopeStore.fileName("b")))
        assertEquals(Read.Damaged, s.read("b"))
        assertEquals("A", s.read("a").text())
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

    @Test fun a_keystore_that_throws_is_unavailable() {
        val dir = newDir()
        EnvelopeStore(dir, "a1", MemKeys()).create()
        val broken = object : KeyMaker {
            override fun get(alias: String): Wrapper? = throw IllegalStateException("keystore down")
            override fun make(alias: String): Wrapper = throw IllegalStateException("keystore down")
        }
        try {
            EnvelopeStore(dir, "a1", broken).open(); fail("opened")
        } catch (_: StoreUnavailable) {}
    }

    @Test fun a_file_or_a_listing_that_does_not_read_is_unavailable_never_absent() {
        val dir = newDir()
        val s = EnvelopeStore(dir, "a1", MemKeys()).apply { create() }
        File(dir, EnvelopeStore.fileName("v")).mkdir() // a value's file that cannot be read
        assertEquals(Read.Unavailable, s.read("v"))
        try {
            s.write("v", "x".toByteArray()); fail("written over an unavailable value")
        } catch (_: Refused) {}
        // A directory that cannot be listed: unavailable, never "no values" (and never "no store").
        dir.setReadable(false)
        try {
            s.names(); fail("an unreadable directory listed as empty")
        } catch (_: StoreUnavailable) {}
        dir.setReadable(true)
        val root = newRoot()
        StoreRoot(root, MemKeys()).build()
        root.setReadable(false)
        try {
            StoreRoot(root, MemKeys()).dirs(Kind.SECURE); fail("an unreadable root listed as no store")
        } catch (_: StoreUnavailable) {}
        root.setReadable(true)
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
        // The listing shows the value set aside, so a start that lists names sees it.
        val e = s.entries()
        assertEquals(1, e.count { it.asideAt != null && it.damaged })
        assertEquals(listOf("phrase"), s.names())
    }

    @Test fun a_good_value_set_aside_is_listed_with_its_name() {
        val s = EnvelopeStore(newDir(), "a1", MemKeys()).apply { create(); write("ambra.mnemonic", "words".toByteArray()) }
        s.setValueAside("ambra.mnemonic")
        assertEquals(listOf("ambra.mnemonic"), s.entries().filter { it.asideAt != null }.map { it.name })
        assertEquals(emptyList<String>(), s.names())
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

    @Test fun a_commit_killed_at_any_step_is_all_or_nothing_after_the_next_open() {
        // The pick: two choices deleted, the chosen phrase and the kept one written, in ONE commit.
        val before = mapOf("phrase.choice.1" to "P", "phrase.choice.2" to "Q", "other" to "o")
        val after = mapOf("ambra.mnemonic" to "P", "kept.phrase.1" to "Q", "other" to "o")
        // Count the steps of an uncut commit, then cut it at each.
        var total = 0
        run {
            val dir = newDir()
            val keys = MemKeys()
            EnvelopeStore(dir, "a1", keys).apply { create(); before.forEach { (n, v) -> write(n, v.toByteArray()) } }
            EnvelopeStore(dir, "a1", keys, step = { total++ }).apply {
                open()
                commit(mapOf("ambra.mnemonic" to "P".toByteArray(), "kept.phrase.1" to "Q".toByteArray()), listOf("phrase.choice.1", "phrase.choice.2"))
            }
        }
        assertTrue(total > 10)
        val seen = HashSet<String>()
        for (cut in 1..total) {
            val dir = newDir()
            val keys = MemKeys()
            EnvelopeStore(dir, "a1", keys).apply { create(); before.forEach { (n, v) -> write(n, v.toByteArray()) } }
            var k = 0
            var afterJournal = false
            var cutInApply = false
            val dying = EnvelopeStore(dir, "a1", keys, step = {
                if (++k == cut) {
                    cutInApply = afterJournal
                    throw RuntimeException("killed at step $cut ($it)")
                }
                if (it == "journal written") afterJournal = true
            })
            dying.open()
            try {
                dying.commit(mapOf("ambra.mnemonic" to "P".toByteArray(), "kept.phrase.1" to "Q".toByteArray()), listOf("phrase.choice.1", "phrase.choice.2"))
                fail("no kill at $cut")
            } catch (_: Exception) {} // a kill while applying reaches the caller as "unavailable": the opening is closed
            // A cut commit leaves this opening closed: nothing reads a half-applied state in this process.
            if (cutInApply) assertFalse("a commit that failed while applying left the opening open at $cut", dying.isOpen)
            if (dying.isOpen) assertTrue("a half state read in the same process at $cut", dying.names().let { it.toSet() == before.keys || it.toSet() == after.keys })
            val next = EnvelopeStore(dir, "a1", keys).apply { open() }
            val now = next.names().associateWith { next.read(it).text() }
            assertTrue("cut at $cut gave $now", now == before || now == after)
            assertFalse("the journal stays after the next open at $cut", File(dir, EnvelopeStore.JOURNAL_FILE).exists())
            seen += if (now == before) "before" else "after"
        }
        assertEquals(setOf("before", "after"), seen)
    }

    @Test fun a_name_that_is_not_valid_text_is_refused_and_question_mark_keeps_its_own_file() {
        val s = EnvelopeStore(newDir(), "a1", MemKeys()).also { it.create() }
        s.write("?", "q".toByteArray())
        for (bad in listOf("\uD800", "a\uDC00b", "")) {
            try {
                s.write(bad, "x".toByteArray()); fail("written under ${bad.length}")
            } catch (_: IllegalArgumentException) {}
            try {
                s.commit(mapOf(bad to "x".toByteArray()), emptyList()); fail("committed under ${bad.length}")
            } catch (_: IllegalArgumentException) {}
        }
        assertEquals("q", s.read("?").text())
        assertEquals(listOf("?"), s.names())
    }

    @Test fun the_released_files_are_removed_only_where_the_store_holds_their_bytes() {
        val s = EnvelopeStore(newDir(), "a1", MemKeys()).also { it.create() }
        val home = newDir()
        val a = File(home, "a.xml").apply { writeText("<map>a</map>") }
        val b = File(home, "b.xml").apply { writeText("<map>b</map>") }
        val c = File(home, "c.json").apply { writeText("[1]") }
        for ((n, v) in KeptFiles.values(mapOf("a.xml" to a.readBytes(), "b.xml" to "<map>older</map>".toByteArray()))) s.write(n, v)
        assertEquals(mapOf("a.xml" to "<map>a</map>", "b.xml" to "<map>older</map>"), KeptFiles.read(s).mapValues { String(it.value) })
        val removed = KeptFiles.removeKept(s, mapOf("a.xml" to a, "b.xml" to b, "c.json" to c))
        assertEquals(listOf("a.xml"), removed)
        assertFalse(a.exists())
        assertTrue("bytes the store does not hold stay", b.exists() && c.exists())
        // Every length of the encoder round-trips.
        for (n in 0..40) {
            val bytes = ByteArray(n) { (it * 37 + 11).toByte() }
            assertArrayEquals(bytes, PluginFormat.b64(PluginFormat.b64encode(bytes)))
        }
    }

    @Test fun a_commit_over_a_name_that_read_as_damaged_is_refused() {
        val dir = newDir()
        val keys = MemKeys()
        EnvelopeStore(dir, "a1", keys).apply { create(); write("p", "x".toByteArray()) }
        // The file is replaced by bytes that do not open: the read says damaged, and a commit over it is refused.
        File(dir, EnvelopeStore.fileName("p")).writeBytes(ByteArray(40) { 2 })
        val s = EnvelopeStore(dir, "a1", keys).apply { open() }
        assertTrue(s.read("p") is Read.Damaged)
        try {
            s.commit(mapOf("p" to "y".toByteArray()), emptyList()); fail("committed over a damaged value")
        } catch (_: Refused) {}
        try {
            s.commit(emptyMap(), listOf("p")); fail("deleted a damaged value")
        } catch (_: Refused) {}
        assertTrue(File(dir, EnvelopeStore.fileName("p")).readBytes().contentEquals(ByteArray(40) { 2 }))
    }

    @Test fun a_write_whose_read_back_differs_fails_and_keeps_the_old_value() {
        val dir = newDir()
        val keys = MemKeys()
        EnvelopeStore(dir, "a1", keys).apply { create(); write("v", "old".toByteArray()) }
        // Between the sync and the read-back, the temporary file's bytes change (a disk that lies).
        val s = EnvelopeStore(dir, "a1", keys, step = { at ->
            if (at == "synced") dir.listFiles()!!.filter { it.name.contains(".tmp.") }.forEach { it.writeBytes(ByteArray(3) { 9 }) }
        }).apply { open() }
        try {
            s.write("v", "new".toByteArray()); fail("a write whose read-back differs returned")
        } catch (_: java.io.IOException) {}
        assertEquals("old", EnvelopeStore(dir, "a1", keys).apply { open() }.read("v").text())
    }

    @Test fun a_second_opening_never_reads_or_writes_over_half_a_commit() {
        val dir = newDir()
        val keys = MemKeys()
        EnvelopeStore(dir, "a1", keys).apply { create(); write("a", "1".toByteArray()); write("b", "1".toByteArray()) }
        val second = EnvelopeStore(dir, "a1", keys).apply { open() }
        // The first opening dies right after its journal is written, before applying it.
        val first = EnvelopeStore(dir, "a1", keys, step = { if (it == "journal written") throw RuntimeException("killed") }).apply { open() }
        try {
            first.commit(mapOf("a" to "2".toByteArray(), "b" to "2".toByteArray()), emptyList()); fail("no kill")
        } catch (_: RuntimeException) {}
        // The second, opened before, reads the whole change, never half of it.
        assertEquals("2", second.read("a").text())
        assertEquals("2", second.read("b").text())
        // And its own commit does not rename over a pending journal: it applies it first.
        val third = EnvelopeStore(dir, "a1", keys).apply { open() }
        val fourth = EnvelopeStore(dir, "a1", keys, step = { if (it == "journal written") throw RuntimeException("killed") }).apply { open() }
        try {
            fourth.commit(mapOf("a" to "3".toByteArray(), "b" to "3".toByteArray()), emptyList()); fail("no kill")
        } catch (_: RuntimeException) {}
        third.commit(mapOf("c" to "1".toByteArray()), emptyList())
        val after = EnvelopeStore(dir, "a1", keys).apply { open() }
        assertEquals(listOf("3", "3", "1"), listOf("a", "b", "c").map { after.read(it).text() })
        assertFalse(File(dir, EnvelopeStore.JOURNAL_FILE).exists())
    }

    @Test fun a_store_whose_journal_cannot_be_applied_does_not_open_and_never_throws_from_the_list() {
        val root = newRoot()
        val keys = MemKeys()
        val rs = StoreRoot(root, keys)
        rs.build()
        // A commit cut after its journal, in the store that is then set aside.
        val dying = EnvelopeStore(File(root, "secure.1"), StoreRoot.alias(1), keys, step = { if (it == "journal written") throw RuntimeException("killed") }).apply { open() }
        try {
            dying.commit(mapOf("x" to "1".toByteArray()), emptyList()); fail("no kill")
        } catch (_: RuntimeException) {}
        rs.setCurrentAside()
        rs.build()
        // The aside directory cannot be written: its journal cannot be applied.
        File(root, "aside.1").setWritable(false)
        try {
            val others = rs.others()
            assertEquals(listOf("aside.1" to null), others.map { it.first to it.second })
            // Opening it directly says unavailable, and leaves it closed.
            val s = EnvelopeStore(File(root, "aside.1"), StoreRoot.alias(1), keys)
            try {
                s.open(); fail("opened with a journal it could not apply")
            } catch (_: StoreUnavailable) {}
            assertFalse(s.isOpen)
        } finally {
            File(root, "aside.1").setWritable(true)
        }
        // Once it can be written, it opens and the commit is whole.
        assertEquals("1", rs.others().single().second!!.read("x").text())
    }

    @Test fun two_writers_of_one_name_never_leave_a_torn_value() {
        val dir = newDir()
        val keys = MemKeys()
        EnvelopeStore(dir, "a1", keys).create()
        // Two instances, as two engines' plugin instances would be, sharing only the locks.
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

    @Test fun the_file_lock_holds_across_processes() {
        val root = newRoot().apply { mkdirs() }
        val javaBin = File(System.getProperty("java.home"), "bin/java").path
        val child = ProcessBuilder(javaBin, "-cp", System.getProperty("java.class.path"), "io.sequentia.ambra.store.LockHolderKt", root.path)
            .redirectErrorStream(true).start()
        val held = File(root, "held")
        val until = System.currentTimeMillis() + 20_000
        while (!held.exists() && System.currentTimeMillis() < until) Thread.sleep(10)
        assertTrue("the other process never took the lock", held.exists())
        // While the other process holds the lock, this one waits; it enters only after the other releases.
        val entered = java.util.concurrent.atomic.AtomicLong(0)
        val attempt = Thread { locked(File(root, "lock")) { entered.set(System.currentTimeMillis()) } }.apply { start() }
        Thread.sleep(1_000)
        assertEquals("entered while the other process held the lock", 0L, entered.get())
        val released = System.currentTimeMillis()
        File(root, "release").writeText("release")
        attempt.join(20_000)
        child.waitFor()
        assertTrue("never entered after the release", entered.get() >= released)
        assertEquals(0, child.exitValue())
    }

    // ---- the stores under one root ------------------------------------------------------------------

    @Test fun a_fresh_phone_builds_secure_1_through_staging() {
        val keys = MemKeys()
        val root = StoreRoot(newRoot(), keys)
        root.recoverAtStart() // nothing to discard, and the root does not exist yet
        assertNull(root.openCurrent())
        val s = root.build()
        assertEquals(listOf(1), root.dirs(Kind.SECURE))
        assertEquals(emptyList<Int>(), root.dirs(Kind.STAGING))
        s.write("ambra.mnemonic", "words".toByteArray())
        assertEquals("words", root.openCurrent()!!.read("ambra.mnemonic").text())
        assertTrue(keys.keys.containsKey("ambra.store.1"))
    }

    @Test fun a_kill_at_any_step_of_a_build_leaves_a_staging_directory_that_is_discarded() {
        val steps = listOf("staging made", "key file written", "key written", "filled", "renamed", "root synced")
        for (at in steps) {
            val keys = MemKeys()
            val dir = newRoot()
            val kill: (String) -> Unit = { if (it == at) throw RuntimeException("killed at $it") }
            // "key file written" is a step inside the key's creation; the others are the build's own.
            val dying = if (at == "key file written") StoreRoot(dir, keys, valueStep = kill) else StoreRoot(dir, keys, step = kill)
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
            try {
                root.build(); fail("$at: built beside an unfinished staging directory")
            } catch (_: IllegalStateException) {}
            root.recoverAtStart()
            root.build()
            assertEquals(at, listOf(1), root.dirs(Kind.SECURE))
            assertTrue("$at: at most one key made for alias 1", keys.made <= 1)
        }
    }

    @Test fun a_discard_cut_midway_is_finished_by_the_next() {
        val keys = MemKeys()
        val dir = newRoot()
        try {
            StoreRoot(dir, keys, step = { if (it == "filled") throw RuntimeException("killed") }).build { it.write("v", "x".toByteArray()) }
        } catch (_: RuntimeException) {}
        var removed = 0
        try {
            StoreRoot(dir, keys, step = { if (it == "staging file removed" && ++removed == 1) throw RuntimeException("cut") }).discardStaging()
            fail("no cut")
        } catch (_: RuntimeException) {}
        val root = StoreRoot(dir, keys)
        assertEquals(listOf(1), root.dirs(Kind.STAGING))
        root.recoverAtStart()
        assertEquals(emptyList<Int>(), root.dirs(Kind.STAGING))
        root.build()
        assertEquals(listOf(1), root.dirs(Kind.SECURE))
    }

    @Test fun set_up_again_sets_the_store_aside_and_builds_the_next_with_a_new_alias() {
        val keys = MemKeys()
        val root = StoreRoot(newRoot(), keys)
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
        val others = root.others()
        assertEquals(listOf("aside.1"), others.map { it.first })
        assertEquals("old words", others.single().second!!.read("ambra.mnemonic").text())
        assertEquals("new words", root.openCurrent()!!.read("ambra.mnemonic").text())
    }

    @Test fun a_store_that_does_not_open_is_listed_among_the_others_as_such() {
        val keys = MemKeys()
        val root = StoreRoot(newRoot(), keys)
        root.build()
        root.setCurrentAside()
        root.build()
        keys.keys.remove("ambra.store.1")
        assertEquals(listOf("aside.1" to null), root.others().map { it.first to it.second })
    }

    @Test fun a_new_n_is_above_every_directory_of_every_kind() {
        val dir = newRoot().apply { mkdirs() }
        File(dir, "aside.4").mkdir()
        File(dir, "secure.2").mkdir()
        File(dir, "staging.3").mkdir()
        assertEquals(5, StoreRoot(dir, MemKeys()).nextN())
    }

    @Test fun while_importing_every_other_call_is_not_ready_in_every_process() {
        val dir = newRoot()
        val keys = MemKeys()
        val root = StoreRoot(dir, keys)
        root.beginImport()
        // A second instance stands for another engine or process: it reads the state from the disk.
        val other = StoreRoot(dir, keys)
        for (call in listOf<() -> Unit>({ other.openCurrent() }, { other.build() }, { other.setCurrentAside() })) {
            try {
                call(); fail("answered while importing")
            } catch (_: NotReady) {}
        }
        root.build(asImport = true) { it.write("ambra.mnemonic", "w".toByteArray()) }
        root.endImport()
        assertFalse(other.importing())
        assertEquals("w", other.openCurrent()!!.read("ambra.mnemonic").text())
    }

    @Test fun a_stale_importing_state_is_cleared_by_the_start_only() {
        val dir = newRoot()
        val root = StoreRoot(dir, MemKeys())
        root.beginImport()
        try {
            root.build(asImport = true, fill = { throw RuntimeException("killed mid-import") })
        } catch (_: RuntimeException) {}
        assertTrue(root.importing())
        assertEquals(listOf(1), root.dirs(Kind.STAGING))
        root.recoverAtStart()
        assertFalse(root.importing())
        assertEquals(emptyList<Int>(), root.dirs(Kind.STAGING))
    }

    @Test fun a_failed_pending_apply_closes_the_opening_and_subsequent_operations_fail() {
        // Case 1: corrupt journal (finishCommit throws StoreUnavailable) on both open() and an already-open store.
        val dir1 = newDir()
        val keys1 = MemKeys()
        EnvelopeStore(dir1, "a1", keys1).apply { create(); write("a", "1".toByteArray()) }
        val alreadyOpen = EnvelopeStore(dir1, "a1", keys1).apply { open() }
        assertTrue(alreadyOpen.isOpen)
        File(dir1, EnvelopeStore.JOURNAL_FILE).writeBytes(ByteArray(32) { 9 })

        val fresh = EnvelopeStore(dir1, "a1", keys1)
        try {
            fresh.open()
            fail("opened with a corrupt journal")
        } catch (_: StoreUnavailable) {}
        assertFalse(fresh.isOpen)

        assertEquals(Read.Unavailable, alreadyOpen.read("a"))
        assertFalse(alreadyOpen.isOpen)
        // Even after the corrupt journal is removed from disk, the closed opening stays closed and refuses calls.
        File(dir1, EnvelopeStore.JOURNAL_FILE).delete()
        assertFalse(alreadyOpen.isOpen)
        assertEquals(Read.Unavailable, alreadyOpen.read("a"))
        for (op in listOf<() -> Unit>(
            { alreadyOpen.write("a", "2".toByteArray()) },
            { alreadyOpen.delete("a") },
            { alreadyOpen.entries() },
            { alreadyOpen.commit(mapOf("a" to "2".toByteArray()), emptyList()) },
        )) {
            try {
                op()
                fail("operated on an opening closed by a failed pending() apply")
            } catch (_: StoreUnavailable) {}
        }

        // Case 2: I/O failure during pending() apply on an already-open store also closes the opening.
        val dir2 = newDir()
        val keys2 = MemKeys()
        EnvelopeStore(dir2, "a1", keys2).apply { create(); write("x", "old".toByteArray()) }
        val open2 = EnvelopeStore(dir2, "a1", keys2).apply { open() }
        val writer = EnvelopeStore(dir2, "a1", keys2, step = {
            if (it == "journal written") throw RuntimeException("cut after journal")
        }).apply { open() }
        try {
            writer.commit(mapOf("x" to "new".toByteArray()), emptyList())
        } catch (_: Exception) {}
        dir2.setWritable(false)
        try {
            try {
                open2.write("y", "1".toByteArray())
                fail("wrote while pending journal could not be applied")
            } catch (_: StoreUnavailable) {}
            assertFalse(open2.isOpen)
        } finally {
            dir2.setWritable(true)
        }
        assertFalse(open2.isOpen)
        assertEquals(Read.Unavailable, open2.read("x"))
        try {
            open2.write("y", "1".toByteArray())
            fail("wrote on a closed opening after dir became writable again")
        } catch (_: StoreUnavailable) {}
    }

    @Test fun a_commit_failing_during_apply_throws_CommitPending_and_recovers_on_reopen() {
        val dir = newDir()
        val keys = MemKeys()
        EnvelopeStore(dir, "a1", keys).apply { create(); write("a", "1".toByteArray()) }
        var afterJournal = false
        val dying = EnvelopeStore(dir, "a1", keys, step = {
            if (afterJournal) throw java.io.IOException("apply write failed")
            if (it == "journal written") afterJournal = true
        }).apply { open() }
        try {
            dying.commit(mapOf("a" to "2".toByteArray()), emptyList())
            fail("commit did not throw on apply failure")
        } catch (_: CommitPending) {}
        assertFalse(dying.isOpen)
        val reopened = EnvelopeStore(dir, "a1", keys).apply { open() }
        assertEquals("2", reopened.read("a").text())
    }

    @Test fun a_write_failing_in_dir_sync_after_rename_throws_CommitPending() {
        val dir = newDir()
        val keys = MemKeys()
        EnvelopeStore(dir, "a1", keys).apply { create(); write("a", "old".toByteArray()) }

        var failSync = false
        val syncer = Syncer { d ->
            if (failSync) throw java.io.IOException("fsync failed after rename")
            ChannelSyncer.syncDir(d)
        }
        val store = EnvelopeStore(dir, "a1", keys, syncer = syncer).apply { open() }
        failSync = true
        try {
            store.write("a", "new".toByteArray())
            fail("write did not throw when syncDir failed after rename")
        } catch (e: CommitPending) {
            assertTrue(e.cause is java.io.IOException)
        }
        // The value was already renamed into place on disk.
        val reopened = EnvelopeStore(dir, "a1", keys).apply { open() }
        assertEquals("new", reopened.read("a").text())
    }

    @Test fun a_second_open_failing_to_apply_an_unsealed_journal_throws_CommitPending_while_corrupt_journal_stays_StoreUnavailable() {
        // Case A: valid unsealed write journal failing on second open() -> CommitPending & closed.
        val dir1 = newDir()
        val keys1 = MemKeys()
        EnvelopeStore(dir1, "a1", keys1).apply { create(); write("a", "1".toByteArray()) }
        val cut1 = EnvelopeStore(dir1, "a1", keys1, step = {
            if (it == "journal written") throw RuntimeException("killed after journal")
        }).apply { open() }
        try {
            cut1.commit(mapOf("a" to "2".toByteArray()), emptyList())
        } catch (_: RuntimeException) {}
        assertTrue(File(dir1, EnvelopeStore.JOURNAL_FILE).exists())

        val secondOpen = EnvelopeStore(dir1, "a1", keys1, step = {
            if (it == "written") throw java.io.IOException("apply write failed on retry")
        })
        try {
            secondOpen.open()
            fail("second open did not throw when journal apply failed")
        } catch (_: CommitPending) {}
        assertFalse(secondOpen.isOpen)
        assertTrue(File(dir1, EnvelopeStore.JOURNAL_FILE).exists())

        // Case B: valid unsealed delete journal failing on second open() (injected syncDir failure) -> CommitPending.
        val dirDel = newDir()
        val keysDel = MemKeys()
        EnvelopeStore(dirDel, "a1", keysDel).apply { create(); write("a", "1".toByteArray()) }
        val cutDel = EnvelopeStore(dirDel, "a1", keysDel, step = {
            if (it == "journal written") throw RuntimeException("killed after delete journal")
        }).apply { open() }
        try {
            cutDel.commit(emptyMap(), listOf("a"))
        } catch (_: RuntimeException) {}
        val failingDelSyncer = Syncer { throw java.io.IOException("syncDir failed during delete journal apply") }
        val secondDel = EnvelopeStore(dirDel, "a1", keysDel, syncer = failingDelSyncer)
        try {
            secondDel.open()
            fail("second open did not throw when delete journal apply failed")
        } catch (_: CommitPending) {}
        assertFalse(secondDel.isOpen)

        // Clean third open finishes both journals.
        assertEquals("2", EnvelopeStore(dir1, "a1", keys1).apply { open() }.read("a").text())
        assertEquals(Read.NoSuchValue, EnvelopeStore(dirDel, "a1", keysDel).apply { open() }.read("a"))

        // Case C: corrupt/unsealable journal still throws plain StoreUnavailable (NOT CommitPending).
        val dir2 = newDir()
        val keys2 = MemKeys()
        EnvelopeStore(dir2, "a1", keys2).apply { create(); write("a", "1".toByteArray()) }
        File(dir2, EnvelopeStore.JOURNAL_FILE).writeBytes(ByteArray(32) { 7 })
        val corruptOpen = EnvelopeStore(dir2, "a1", keys2)
        try {
            corruptOpen.open()
            fail("opened with a corrupt journal")
        } catch (e: StoreUnavailable) {
            assertFalse("corrupt journal must stay plain StoreUnavailable, not CommitPending", e is CommitPending)
        }
        assertFalse(corruptOpen.isOpen)
    }

    @Test fun read_propagates_CommitPending_when_applying_a_journal_fails() {
        val dir = newDir()
        val keys = MemKeys()
        EnvelopeStore(dir, "a1", keys).apply { create(); write("a", "1".toByteArray()) }
        var failApply = false
        val reader = EnvelopeStore(dir, "a1", keys, step = {
            if (failApply && it == "written") throw java.io.IOException("apply write failed during read")
        }).apply { open() }
        val cut = EnvelopeStore(dir, "a1", keys, step = {
            if (it == "journal written") throw RuntimeException("killed after journal")
        }).apply { open() }
        try {
            cut.commit(mapOf("a" to "2".toByteArray()), emptyList())
        } catch (_: RuntimeException) {}

        failApply = true
        try {
            reader.read("a")
            fail("read() swallowed CommitPending instead of propagating")
        } catch (_: CommitPending) {}
        assertFalse(reader.isOpen)
        // Clean reopen applies the journal and reads the committed value.
        assertEquals("2", EnvelopeStore(dir, "a1", keys).apply { open() }.read("a").text())
    }

    @Test fun delete_setValueAside_and_setCurrentAside_wrap_post_op_syncDir_failures_as_CommitPending() {
        // 1. EnvelopeStore.delete()
        val dirDel = newDir()
        val keysDel = MemKeys()
        EnvelopeStore(dirDel, "a1", keysDel).apply { create(); write("a", "val".toByteArray()) }
        var failDelSync = false
        val delStore = EnvelopeStore(dirDel, "a1", keysDel, syncer = Syncer { d ->
            if (failDelSync) throw java.io.IOException("fsync failed after delete")
            ChannelSyncer.syncDir(d)
        }).apply { open() }
        failDelSync = true
        try {
            delStore.delete("a")
            fail("delete did not throw CommitPending when syncDir failed after unlink")
        } catch (e: CommitPending) {
            assertTrue(e.cause is java.io.IOException)
        }
        assertEquals(Read.NoSuchValue, EnvelopeStore(dirDel, "a1", keysDel).apply { open() }.read("a"))

        // 2. EnvelopeStore.setValueAside()
        val dirAside = newDir()
        val keysAside = MemKeys()
        EnvelopeStore(dirAside, "a1", keysAside).apply { create(); write("a", "val".toByteArray()) }
        var failAsideSync = false
        val asideStore = EnvelopeStore(dirAside, "a1", keysAside, syncer = Syncer { d ->
            if (failAsideSync) throw java.io.IOException("fsync failed after setValueAside")
            ChannelSyncer.syncDir(d)
        }).apply { open() }
        failAsideSync = true
        try {
            asideStore.setValueAside("a")
            fail("setValueAside did not throw CommitPending when syncDir failed after rename")
        } catch (e: CommitPending) {
            assertTrue(e.cause is java.io.IOException)
        }
        val reopenedAside = EnvelopeStore(dirAside, "a1", keysAside).apply { open() }
        assertEquals(Read.NoSuchValue, reopenedAside.read("a"))
        assertEquals(listOf("a"), reopenedAside.entries().filter { it.asideAt != null }.map { it.name })

        // 3. StoreRoot.setCurrentAside()
        val rootDir = newRoot()
        val keysRoot = MemKeys()
        StoreRoot(rootDir, keysRoot).build().write("ambra.mnemonic", "words".toByteArray())
        var failRootSync = false
        val root = StoreRoot(rootDir, keysRoot, syncer = Syncer { d ->
            if (failRootSync) throw java.io.IOException("fsync failed after setCurrentAside")
            ChannelSyncer.syncDir(d)
        })
        failRootSync = true
        try {
            root.setCurrentAside()
            fail("setCurrentAside did not throw CommitPending when syncDir failed after rename")
        } catch (e: CommitPending) {
            assertTrue(e.cause is java.io.IOException)
        }
        val reopenedRoot = StoreRoot(rootDir, keysRoot)
        assertEquals(emptyList<Int>(), reopenedRoot.dirs(Kind.SECURE))
        assertEquals(listOf(1), reopenedRoot.dirs(Kind.ASIDE))
        assertEquals("words", reopenedRoot.others().single().second!!.read("ambra.mnemonic").text())
    }

    @Test fun setStoreAside_clears_cached_opened_when_syncDir_throws_CommitPending() {
        val rootDir = newRoot()
        val keys = MemKeys()
        var failSync = false
        val root = StoreRoot(rootDir, keys, syncer = Syncer { d ->
            if (failSync) throw java.io.IOException("fsync failed after setCurrentAside")
            ChannelSyncer.syncDir(d)
        })
        val plugin = AmbraSecretStorePlugin().apply { stores = root }
        AmbraSecretStorePlugin.opened = null
        try {
            plugin.handle(io.flutter.plugin.common.MethodCall("build", null))
            plugin.handle(io.flutter.plugin.common.MethodCall("write", mapOf("name" to "ambra.mnemonic", "value" to "words")))
            assertEquals("words", plugin.handle(io.flutter.plugin.common.MethodCall("read", mapOf("name" to "ambra.mnemonic"))))
            assertTrue(AmbraSecretStorePlugin.opened != null)

            failSync = true
            try {
                plugin.handle(io.flutter.plugin.common.MethodCall("setStoreAside", null))
                fail("setStoreAside did not throw CommitPending when syncDir failed after rename")
            } catch (_: CommitPending) {}

            // The cached store handle must be cleared even when syncDir throws CommitPending.
            assertNull("opened stayed non-null after setStoreAside threw CommitPending", AmbraSecretStorePlugin.opened)
            assertEquals(emptyList<Int>(), root.dirs(Kind.SECURE))
            assertEquals(listOf(1), root.dirs(Kind.ASIDE))

            // Next call must reopen via openCurrent() (throwing NoStore), never serve the renamed-away directory.
            failSync = false
            try {
                plugin.handle(io.flutter.plugin.common.MethodCall("read", mapOf("name" to "ambra.mnemonic")))
                fail("read served the renamed-away store instead of throwing NoStore")
            } catch (_: AmbraSecretStorePlugin.NoStore) {}
            try {
                plugin.handle(io.flutter.plugin.common.MethodCall("entries", null))
                fail("entries served the renamed-away store instead of throwing NoStore")
            } catch (_: AmbraSecretStorePlugin.NoStore) {}
        } finally {
            AmbraSecretStorePlugin.opened = null
        }
    }
}
