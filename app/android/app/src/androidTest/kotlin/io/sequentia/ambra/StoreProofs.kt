package io.sequentia.ambra

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Log
import androidx.test.platform.app.InstrumentationRegistry
import com.it_nomads.fluttersecurestorage.FlutterSecureStoragePlugin
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.FlutterException
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.StandardMethodCodec
import io.sequentia.ambra.store.AndroidReader
import io.sequentia.ambra.store.EspDecoder
import io.sequentia.ambra.store.Found
import io.sequentia.ambra.store.ImportReader
import io.sequentia.ambra.store.KeptFiles
import io.sequentia.ambra.store.KeystoreKeys
import io.sequentia.ambra.store.LegacyDecoder
import io.sequentia.ambra.store.OsSyncer
import io.sequentia.ambra.store.PluginFiles
import io.sequentia.ambra.store.PluginFormat
import io.sequentia.ambra.store.Read
import io.sequentia.ambra.store.ReleasedPluginGate
import io.sequentia.ambra.store.StoreRoot
import io.sequentia.ambra.store.fingerprint
import java.io.File
import java.io.FileOutputStream
import java.nio.ByteBuffer
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.spec.IvParameterSpec
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

// The secret store's device proofs. They run in the app's own process (this is the app's own test source
// set), on what the released app (v0.17.28) left on the phone, and write their results to files/proof_out.
// No release build contains this file or the deliberate writes below.

private fun app(): Context = InstrumentationRegistry.getInstrumentation().targetContext

private fun arg(name: String): String? = InstrumentationRegistry.getArguments().getString(name)

private fun outDir() = File(app().filesDir, "proof_out").apply { mkdirs() }

private fun out(name: String, text: String) = File(outDir(), "$name.txt").writeText(text)

private fun sha(s: String) = MessageDigest.getInstance("SHA-256").digest(s.toByteArray()).joinToString("") { "%02x".format(it.toInt() and 0xff) }
private fun sha(b: ByteArray) = MessageDigest.getInstance("SHA-256").digest(b).joinToString("") { "%02x".format(it.toInt() and 0xff) }

private fun keyStore() = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }

private fun aesUnder(alias: String) = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").apply {
    init(
        KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).setKeySize(256).build(),
    )
}.generateKey()

/** Each alias with its creation date and a hash of its certificate: what a silent replacement changes. */
private fun identities(): String {
    val ks = keyStore()
    return ks.aliases().toList().sorted().joinToString("\n") { a ->
        val cert = ks.getCertificate(a)?.encoded?.let { c -> MessageDigest.getInstance("SHA-256").digest(c).joinToString("") { "%02x".format(it.toInt() and 0xff) } }
        "alias $a created ${ks.getCreationDate(a)?.time} cert ${cert ?: "none"}"
    }
}

/**
 * What the import must not change: the plugin's two files and their backups (a real `.bak` beside the data
 * file, so a load through SharedPreferences, which renames it over the main file, shows), the trade lists'
 * plain files, and every keystore alias with its creation date and certificate.
 */
private fun snapshot(): String {
    val ctx = app()
    val files = listOf(PluginFormat.DATA_FILE, PluginFormat.KEY_FILE).flatMap { n ->
        val f = AndroidReader.prefs(ctx, n)
        listOf(f, File(f.path + ".bak"))
    } + (AndroidReader.mirrorDir(ctx).listFiles()?.sortedBy { it.name } ?: emptyList())
    return files.joinToString("\n") { "${it.parentFile?.name}/${it.name} ${fingerprint(if (it.exists()) it.readBytes() else null)}" } + "\n" + identities()
}

/** One write the import must never make; only with `-e deliberate <kind>`, in this test build only. */
private fun deliberateWrite(kind: String) {
    val ctx = app()
    when (kind) {
        // A load of the plugin's file through SharedPreferences: the platform renames the backup over it.
        "load" -> ctx.getSharedPreferences(PluginFormat.DATA_FILE, Context.MODE_PRIVATE).all
        // A write that lands after the import returned, as an apply() does.
        "late" -> Thread {
            Thread.sleep(2_000)
            FileOutputStream(AndroidReader.prefs(ctx, PluginFormat.KEY_FILE), true).use { it.write(" ".toByteArray()); it.fd.sync() }
        }.start()
        // The older cipher's RSA key made again under its alias, as the plugin's own class does.
        "regenerate" -> KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_RSA, "AndroidKeyStore").apply {
            initialize(
                KeyGenParameterSpec.Builder(PluginFormat.rsaAlias(ctx.packageName), KeyProperties.PURPOSE_DECRYPT or KeyProperties.PURPOSE_ENCRYPT)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_RSA_PKCS1).setKeySize(2048).build(),
            )
        }.generateKeyPair()
        // A trade list's plain file touched.
        "mirror" -> File(AndroidReader.mirrorDir(ctx), "ambra.subswaps.json").appendText(" ")
        else -> error("no deliberate write $kind")
    }
}

private fun line(f: Found) = when (f) {
    is Found.Value -> "${if (f.esp) "esp" else "readable"} ${f.name} ${sha(f.value)}"
    is Found.Unread -> "unread ${if (f.esp) "esp" else "readable"} ${f.name} phrase?${f.mayBePhrase} ${f.why}"
}

class ReaderProof {
    /**
     * Step 1 of the read-only proof, on what the released code wrote. An older copy of the data file is put
     * beside it as its `.bak` first. Nothing changes across the reader's run, and every value and every plain
     * file comes out equal. The "before" is saved for step 2, in a later process; the test then waits, so
     * that a late write lands before step 2 looks.
     */
    @Test fun read_only_1() {
        val ctx = app()
        val data = AndroidReader.prefs(ctx, PluginFormat.DATA_FILE)
        val bak = File(data.path + ".bak")
        if (!bak.exists()) {
            val older = data.readText().replaceFirst(Regex("""\s*<string name="${PluginFormat.PREFIX}_ambra\.refccy">[^<]*</string>"""), "")
            FileOutputStream(bak).use { it.write(older.toByteArray()); it.fd.sync() }
        }
        val before = snapshot()
        File(outDir(), "readonly_before.txt").writeText(before)
        val r = AndroidReader.read(ctx)
        arg("deliberate")?.let { deliberateWrite(it) }
        val after = snapshot()
        val want = File(ctx.filesDir, "reader_expected.txt").readLines().filter { it.isNotBlank() }.toSortedSet()
        val got = (r.found.map { line(it) } + r.mirrors.map { (k, v) -> "mirror $k ${sha(v)}" }).toSortedSet()
        out(
            "readonly_1",
            "deliberate ${arg("deliberate") ?: "-"}\nsource ${r.source}\nBEFORE\n$before\nAFTER\n$after\nsame ${before == after}\n" +
                "expected ${want.size} got ${got.size} equal ${want == got}\nmissing ${(want - got).map { it.substringBeforeLast(' ') }}\n" +
                "extra ${(got - want).map { it.substringBeforeLast(' ') }}\n",
        )
        Thread.sleep(6_000)
        assertEquals("the plugin's files, the plain files, the aliases with their dates", before, after)
        assertEquals(want, got)
    }

    /** Step 2, in a later process: everything is still as it was before the reader ran. */
    @Test fun read_only_2_later_process() {
        val before = File(outDir(), "readonly_before.txt").readText()
        val now = snapshot()
        out("readonly_2", "same as before the reader, in a later process: ${before == now}\nNOW\n$now\n")
        assertEquals(before, now)
    }

    /** States the released app can leave, built on copies so the originals stay untouched. */
    @Test fun hostile_states() {
        val ctx = app()
        val scratch = File(ctx.cacheDir, "hostile-states").apply { deleteRecursively(); mkdirs() }
        val data = File(scratch, "FlutterSecureStorage.xml")
        val realData = AndroidReader.prefs(ctx, PluginFormat.DATA_FILE).readText()
        val wrapped = PluginFiles.choose(AndroidReader.prefs(ctx, PluginFormat.KEY_FILE))!!.doc.strings[PluginFormat.WRAPPED_AES_NAME]!!
        val legacy = LegacyDecoder(AndroidReader.legacyKey(ctx.packageName, wrapped))
        fun readCopy(): Pair<PluginFiles.Source, List<Found>> {
            val c = PluginFiles.choose(data)!!
            return c.source to ImportReader.read(c.doc, EspDecoder(c.doc.strings, AndroidReader.espMaster()), legacy)
        }
        val report = StringBuilder()
        val older = realData.replaceFirst(Regex("""\s*<string name="${PluginFormat.PREFIX}_ambra\.refccy">[^<]*</string>"""), "")
        data.writeText(realData); File(data.path + ".bak").writeText(older)
        report.append("main beside backup: ${readCopy().first}\n")
        assertEquals(PluginFiles.Source.MAIN, readCopy().first)
        data.writeText(realData.substring(0, realData.length / 2)); File(data.path + ".bak").writeText(realData)
        val (s2, f2) = readCopy()
        report.append("torn main beside good backup: $s2, values ${f2.count { it is Found.Value }}\n")
        assertEquals(PluginFiles.Source.BACKUP_MAIN_NOT_WHOLE, s2)
        File(data.path + ".bak").delete()
        val doc = PluginFiles.parse(realData.toByteArray())!!
        val esp = EspDecoder(doc.strings, AndroidReader.espMaster())
        val victim = doc.strings.keys.first { esp.name(it)?.endsWith("ambra.dex.receipts") == true }
        data.writeText(realData.replace(">${doc.strings[victim]}<", ">AAAA${doc.strings[victim]!!.substring(4)}<"))
        val unread = readCopy().second.filterIsInstance<Found.Unread>()
        report.append("one value corrupted: unread ${unread.map { "${it.name} phrase?${it.mayBePhrase}" }}\n")
        assertEquals(listOf("ambra.dex.receipts"), unread.map { it.name })
        val phraseName = doc.strings.keys.first { esp.name(it)?.endsWith("ambra.mnemonic") == true }
        data.writeText(realData.replace("name=\"$phraseName\"", "name=\"${"B".repeat(56)}\""))
        val u4 = readCopy().second.filterIsInstance<Found.Unread>()
        report.append("the phrase's name garbled: unread ${u4.map { "stored ${it.storedName.take(12)}… phrase?${it.mayBePhrase} ${it.why}" }}\n")
        assertTrue(u4.single().mayBePhrase)
        out("hostile", report.toString())
        scratch.deleteRecursively()
    }

    private fun spoiled(name: String, spoil: () -> Unit, check: (List<Found>) -> Unit) {
        spoil()
        val before = snapshot()
        val r = AndroidReader.read(app())
        check(r.found)
        val after = snapshot()
        val unread = r.found.filterIsInstance<Found.Unread>()
        out(
            name,
            "read: ${r.found.count { it is Found.Value }} values, ${unread.size} unread (${unread.count { it.mayBePhrase }} may be a phrase; " +
                "${unread.map { it.why }.toSet()}); mirrors ${r.mirrors.size}\nunchanged by the reader: ${before == after}\n",
        )
        assertEquals(before, after)
    }

    /** Each destroys part of the seed: run each on a fresh seed. */
    @Test fun master_key_deleted() = spoiled("master_key_deleted", { keyStore().deleteEntry(PluginFormat.MASTER_ALIAS) }) { f ->
        assertTrue(f.filter { it.esp }.all { it is Found.Unread && it.mayBePhrase })
        assertTrue(f.filter { !it.esp }.all { it is Found.Value })
    }

    @Test fun master_key_present_but_invalid() = spoiled("master_key_invalid", { aesUnder(PluginFormat.MASTER_ALIAS) }) { f ->
        assertTrue(f.filter { it.esp }.all { it is Found.Unread && it.mayBePhrase })
        assertTrue(f.filter { !it.esp }.all { it is Found.Value })
    }

    @Test fun rsa_key_missing() = spoiled("rsa_key_missing", { keyStore().deleteEntry(PluginFormat.rsaAlias(app().packageName)) }) { f ->
        assertTrue(f.filter { !it.esp }.all { it is Found.Unread })
        assertTrue(f.filter { it.esp }.all { it is Found.Value })
    }
}

class StoreProof {
    private fun dir(name: String) = File(app().filesDir, name)

    /** The platform replaces a key generated under an existing alias; the store never does. */
    @Test fun alias_rule() {
        val ks = keyStore()
        ks.deleteEntry("ambra.test.alias-exists")
        val blob = KeystoreKeys.GcmWrapper(aesUnder("ambra.test.alias-exists")).wrap("data key".toByteArray())
        val again = try { aesUnder("ambra.test.alias-exists"); "generated again, no error" } catch (e: Exception) { "refused: ${e.javaClass.simpleName}" }
        val firstOpens = try { KeystoreKeys.get("ambra.test.alias-exists")!!.unwrap(blob); true } catch (_: Exception) { false }
        ks.deleteEntry("ambra.test.alias-exists")
        val root = dir("alias-rule").apply { deleteRecursively() }
        ks.deleteEntry(StoreRoot.alias(1))
        val oldBlob = KeystoreKeys.make(StoreRoot.alias(1)).wrap("wrapped before the build".toByteArray())
        val created = keyStore().getCreationDate(StoreRoot.alias(1))
        val makeAgain = try { KeystoreKeys.make(StoreRoot.alias(1)); "made again" } catch (e: IllegalStateException) { "refused" }
        StoreRoot(root, KeystoreKeys, OsSyncer).build().write("v", "x".toByteArray())
        val stillOpens = String(KeystoreKeys.get(StoreRoot.alias(1))!!.unwrap(oldBlob))
        val sameDate = keyStore().getCreationDate(StoreRoot.alias(1)) == created
        out("alias_rule", "platform: $again; the first blob opens afterwards: $firstOpens\nstore: make again: $makeAgain; old blob: \"$stillOpens\"; date unchanged: $sameDate\n")
        keyStore().deleteEntry(StoreRoot.alias(1))
        root.deleteRecursively()
        assertTrue(again.startsWith("generated again") && !firstOpens)
        assertEquals("refused", makeAgain)
        assertEquals("wrapped before the build", stillOpens)
        assertTrue(sameDate)
    }

    private val powerRoot get() = dir("power-cut")
    private val pad = "p".repeat(3000)

    /**
     * Step 1 of a power cut over an existing value: the value is overwritten again and again, and EVERY
     * overwrite that returns is logged at once; the host reads the log as it comes and kills the virtual
     * machine. After the boot the value must be at least the last overwrite the host saw returned.
     */
    @Test fun power_cut_1_overwrite() {
        val run = arg("run") ?: "0"
        val root = StoreRoot(powerRoot, KeystoreKeys, OsSyncer)
        val store = root.openCurrent() ?: root.build().also { it.write("v", "initial-$pad".toByteArray()) }
        var i = 0
        while (true) {
            store.write("v", "run$run-$i-$pad".toByteArray())
            Log.i("AmbraProof", "PROOF-RETURNED run $run index $i")
            i++
        }
    }

    /** Step 2, after a cold boot: the value, whole, and the index it holds. The host compares. */
    @Test fun power_cut_2_read() {
        val r = try {
            StoreRoot(powerRoot, KeystoreKeys, OsSyncer).openCurrent()!!.read("v")
        } catch (e: Exception) {
            null
        }
        val text = (r as? Read.Value)?.bytes?.let { String(it) }
        val whole = text != null && text.endsWith("-$pad")
        val v = text?.substringBefore("-$pad")
        Log.i("AmbraProof", "PROOF-READ ${if (whole) v else "NOT WHOLE: $r"}")
        assertTrue("$r", whole)
    }
}

/** What an upgrade drive looks at: what the store holds, by name and shape, never a value. */
class UpgradeInspect {
    @Test fun dump() {
        val ctx = app()
        val root = StoreRoot(File(ctx.filesDir, "secret_store"), KeystoreKeys, OsSyncer)
        val sb = StringBuilder()
        sb.append("dirs: secure ${root.dirs(io.sequentia.ambra.store.Kind.SECURE)} staging ${root.dirs(io.sequentia.ambra.store.Kind.STAGING)} aside ${root.dirs(io.sequentia.ambra.store.Kind.ASIDE)} importing ${root.importing()}\n")
        val s = try { root.openCurrent() } catch (e: Exception) { sb.append("current store: does not open (${e.javaClass.simpleName})\n"); null }
        if (s != null) {
            val names = s.names()
            val phrase = (s.read("ambra.mnemonic") as? Read.Value)?.let { String(it.bytes) }
            sb.append("phrase: ${if (phrase == null) "none" else "present, ${phrase.trim().split(Regex("\\s+")).size} words, sha ${sha(phrase.trim()).take(12)}"}\n")
            for (list in listOf("ambra.subswaps", "ambra.subasset.buys", "ambra.subasset.sells", "ambra.xrswaps", "ambra.bridges", "ambra.ln.takes")) {
                val v = (s.read(list) as? Read.Value)?.let { String(it.bytes) } ?: continue
                val ids = Regex(""""id":"([^"]+)"""").findAll(v).map { it.groupValues[1] }.toList()
                sb.append("live $list: $ids\n")
            }
            sb.append("found again: ${names.count { it.startsWith("found.") && it != "found.dismissed" }}; kept beside: ${names.count { it.startsWith("kept.") }}; " +
                "phrase choices: ${names.count { it.startsWith("phrase.choice.") }}; kept phrases: ${names.count { it.startsWith("kept.phrase.") }}; " +
                "import.done: ${"import.done" in names}; import.unread: ${"import.unread" in names}\n")
            for (rs in listOf("ambra.ln.channelMoves", "ambra.dex.placed", "ambra.xchain.active", "ambra.refccy")) {
                val v = (s.read(rs) as? Read.Value)?.let { String(it.bytes) } ?: continue
                sb.append("live $rs: ${v.length} bytes, ids ${Regex(""""(?:id|covTxid|hashHex)":"([^"]{1,12})""").findAll(v).map { it.groupValues[1] }.toList()}\n")
            }
            val keptFiles = KeptFiles.read(s)
            val onPhone = AndroidReader.files(ctx)
            for ((n, b) in keptFiles) {
                val f = onPhone[n]?.let { readOrNullForProof(it) }
                sb.append("kept file $n: ${b.size} bytes sha ${sha(b).take(12)}; on the phone: ${if (f == null) "gone" else if (f.contentEquals(b)) "the same bytes" else "DIFFERENT"}\n")
            }
            sb.append("names: ${names.filterNot { it.startsWith("found.") || it.startsWith("kept.") || it.startsWith("import.file.") }}\n")
        }
        out("inspect", sb.toString())
        Log.i("AmbraProof", "PROOF-INSPECT\n$sb")
    }

    /**
     * A drive's event: a cross-chain swap with its bitcoin locked starts after the update (a record the app
     * drives only from its own screen, so nothing ends it by itself).
     */
    @Test fun start_trade() {
        val s = StoreRoot(File(app().filesDir, "secret_store"), KeystoreKeys, OsSyncer).openCurrent()!!
        val h = "ab".repeat(32)
        val rec = """{"step":"btcLocked","seqAsset":"${"aa".repeat(32)}","seqAmount":"1000","btcAmount":"5000","feeBtc":"200",""" +
            """"secretHex":"${"11".repeat(32)}","hashHex":"$h","seqClaimPub":"02${"12".repeat(32)}","btcRefundPub":"02${"13".repeat(32)}",""" +
            """"makerBtcClaimPub":"02${"14".repeat(32)}","makerSeqRefundPub":"02${"15".repeat(32)}","btcLocktime":100,"seqLocktime":200,""" +
            """"quoteId":"drive","btcRedeemScript":"00","btcP2shAddress":"tb1q","btcP2shSpkHex":"00","btcFundingTxid":"","btcVout":-1,""" +
            """"btcHp":-1,"swapId":"","seqLeg":null,"seqClaimTxid":"","btcRefundTxid":""}"""
        s.write("ambra.xchain.active", rec.toByteArray())
        out("started", "a cross-chain swap in flight\n")
    }

    /** A drive's event: every trade in flight ends (live swaps settled, the cross-chain record done and cleared). */
    @Test fun finish_trades() {
        val s = StoreRoot(File(app().filesDir, "secret_store"), KeystoreKeys, OsSyncer).openCurrent()!!
        (s.read("ambra.subswaps") as? Read.Value)?.let { String(it.bytes) }?.let { v ->
            s.write("ambra.subswaps", v.replace(Regex(""""state":"[a-z]+""""), "\"state\":\"settled\"").toByteArray())
        }
        s.delete("ambra.xchain.active")
        out("finished", "trades ended\n")
    }

    /** A drive's state: the current store's phrase file replaced by bytes that do not open (damaged). */
    @Test fun damage_phrase() {
        val n = StoreRoot(File(app().filesDir, "secret_store"), KeystoreKeys, OsSyncer).dirs(io.sequentia.ambra.store.Kind.SECURE).last()
        val f = File(app().filesDir, "secret_store/secure.$n/${io.sequentia.ambra.store.EnvelopeStore.fileName("ambra.mnemonic")}")
        f.writeBytes(ByteArray(64) { 5 })
        out("damaged", "phrase file damaged: ${f.name.take(12)}\n")
    }

    /**
     * A drive's state: a commit of the current store cut right after its journal (as a kill would), then the
     * store set aside (Set up again's first step): the aside store holds a journal.
     */
    @Test fun cut_commit_then_set_aside() {
        val root = File(app().filesDir, "secret_store")
        val rs = StoreRoot(root, KeystoreKeys, OsSyncer)
        val n = rs.dirs(io.sequentia.ambra.store.Kind.SECURE).last()
        val s = io.sequentia.ambra.store.EnvelopeStore(File(root, "secure.$n"), StoreRoot.alias(n), KeystoreKeys, OsSyncer,
            step = { if (it == "journal written") throw IllegalStateException("cut") })
        s.open()
        try {
            s.commit(mapOf("drive.cut" to "1".toByteArray()), emptyList())
        } catch (_: IllegalStateException) {}
        rs.setCurrentAside()
        out("cut", "journal in aside.$n: ${File(root, "aside.$n/journal").exists()}\n")
    }

    /** A drive's state: one readable-name entry of the released app's file stops decrypting (args: its name). */
    @Test fun corrupt_readable() {
        val name = File(app().filesDir, "proof_args.txt").readText().trim()
        val f = File(app().dataDir, "shared_prefs/FlutterSecureStorage.xml")
        val text = f.readText()
        val re = Regex("""(<string name="${Regex.escape(PluginFormat.PREFIX)}_${Regex.escape(name)}">)([^<]*)(</string>)""")
        val m = re.find(text) ?: run { out("corrupt", "no readable entry $name\n"); return }
        // 48 bytes of zeros: an IV and two blocks that do not unpad under the real key.
        f.writeText(text.replaceRange(m.groups[2]!!.range, "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"))
        out("corrupt", "the readable entry $name no longer decrypts\n")
    }

    /**
     * The move's order against the released app's own: files/before.xml is the data file before a released
     * start, the live file is after it. Prints the readable names the reader predicts the move reaches and the
     * names that start in fact moved (present before, gone after).
     */
    @Test fun move_check() {
        val ctx = app()
        val before = File(ctx.filesDir, "before.xml").readBytes()
        val after = File(ctx.dataDir, "shared_prefs/FlutterSecureStorage.xml").readBytes()
        val doc = PluginFiles.parse(before)!!
        val keyDoc = PluginFiles.choose(AndroidReader.prefs(ctx, PluginFormat.KEY_FILE))!!.doc
        val legacy = LegacyDecoder(AndroidReader.legacyKey(ctx.packageName, keyDoc.strings[PluginFormat.WRAPPED_AES_NAME]!!))
        val predicted = io.sequentia.ambra.store.ReleasedMove.moved(doc, legacy).map { it.removePrefix(PluginFormat.PREFIX + "_") }.sorted()
        val afterDoc = PluginFiles.parse(after)!!
        val prefix = PluginFormat.PREFIX + "_"
        val moved = doc.strings.keys.filter { it.startsWith(prefix) && it !in afterDoc.strings.keys }.map { it.removePrefix(prefix) }.sorted()
        val text = "order: ${java.util.HashMap<String, Any>(java.util.HashMap<String, Any>().also { m -> doc.order.forEach { m[it] = "" } }).keys.filter { it.startsWith(prefix) }.map { it.removePrefix(prefix) }}\n" +
            "predicted: $predicted\nmoved by the released start: $moved\nagree: ${predicted == moved}\n"
        out("move", text)
        Log.i("AmbraProof", "PROOF-MOVE\n$text")
    }

    /** The background job's pass, scheduled through the app's own LeafJobs with no delay. */
    @Test fun schedule_job() {
        LeafJobs.schedule(app(), 0)
    }

    /** A row's state: the current store without its phrase (nothing else touched). */
    @Test fun delete_phrase() {
        StoreRoot(File(app().filesDir, "secret_store"), KeystoreKeys, OsSyncer).openCurrent()!!.delete("ambra.mnemonic")
    }

    /** A row's state: the current store's keystore key gone, as on a phone that received the files without it. */
    @Test fun delete_store_alias() {
        val n = StoreRoot(File(app().filesDir, "secret_store"), KeystoreKeys, OsSyncer).dirs(io.sequentia.ambra.store.Kind.SECURE).last()
        keyStore().deleteEntry(StoreRoot.alias(n))
    }

    /** A row's state: Set up again cut off after its first step (the current store set aside, no new one). */
    @Test fun set_store_aside() {
        StoreRoot(File(app().filesDir, "secret_store"), KeystoreKeys, OsSyncer).setCurrentAside()
    }

    /** A drive's step: the earlier storage's master key removed before the updated app's first start. */
    @Test fun delete_master_alias() {
        keyStore().deleteEntry(PluginFormat.MASTER_ALIAS)
        out("deleted", "master alias present now: ${keyStore().containsAlias(PluginFormat.MASTER_ALIAS)}\n")
    }
}

private fun readOrNullForProof(f: File): ByteArray? = if (f.exists()) f.readBytes() else null

/**
 * ambra#300 on a real runtime. The earlier storage plugin's move (`checkAndMigrateToEncrypted`) puts every
 * entry of its fallback store over the encrypted value under the same name. Neither proof changes the phone's
 * own files or keys (each checks that against [snapshot]); neither runs the plugin's move, which would touch
 * the plugin's one key file whatever preference name it is given.
 */
class FallbackGuardProof {
    /** A messenger that keeps one handler per channel, the last one set, as the engine's does. */
    private class Messenger : BinaryMessenger {
        val handlers = HashMap<String, BinaryMessenger.BinaryMessageHandler>()

        override fun send(channel: String, message: ByteBuffer?) {}

        override fun send(channel: String, message: ByteBuffer?, callback: BinaryMessenger.BinaryReply?) {}

        override fun setMessageHandler(channel: String, handler: BinaryMessenger.BinaryMessageHandler?) {
            if (handler == null) handlers.remove(channel) else handlers[channel] = handler
        }

        /** A call as Dart sends it; the reply as Dart reads it, or "none yet" when nothing answered at once. */
        fun call(method: String, args: Any?): String {
            val message = StandardMethodCodec.INSTANCE.encodeMethodCall(MethodCall(method, args)).apply { flip() }
            var reply: ByteBuffer? = null
            handlers[ReleasedPluginGate.CHANNEL]!!.onMessage(message) { reply = it }
            val r = reply ?: return "none yet"
            return try {
                "answered ${StandardMethodCodec.INSTANCE.decodeEnvelope(r.apply { flip() })}"
            } catch (e: FlutterException) {
                "error ${e.code}"
            }
        }
    }

    /**
     * The plugin's own class, registered on a messenger as every engine registers it, then the gate closed as
     * MainActivity and LeafSyncWorker close it. Every call the plugin takes, in its encrypted mode and on a
     * preference name of its own, is answered by the gate; the plugin, which would answer later from its
     * worker thread after loading its preferences, never runs.
     */
    @Test fun the_plugin_is_never_reached() {
        val ctx = app()
        val scratch = "ambra_proof_300"
        val scratchFile = AndroidReader.prefs(ctx, scratch)
        val before = snapshot()
        val m = Messenger()
        FlutterSecureStoragePlugin().initInstance(m, ctx)
        ReleasedPluginGate.close(m)
        val options = mapOf("encryptedSharedPreferences" to "true", "sharedPreferencesName" to scratch, "resetOnError" to "false")
        val replies = listOf("read", "write", "readAll", "containsKey", "delete", "deleteAll").associateWith { method ->
            m.call(method, mapOf("key" to "ambra.mnemonic", "value" to "another phrase", "options" to options))
        }
        Thread.sleep(3_000) // what the plugin's worker thread would have done is on the disk by now
        val after = snapshot()
        out(
            "fallback_guard",
            "replies: $replies\nthe scratch preferences made: ${scratchFile.exists()}\nunchanged: ${before == after}\n",
        )
        assertEquals(replies.keys.associateWith { "error ${ReleasedPluginGate.REFUSED}" }, replies)
        assertTrue("the plugin loaded preferences", !scratchFile.exists())
        assertEquals("the plugin's files, the plain files, the aliases with their dates", before, after)
    }

    /**
     * On a copy of the phone's data file (made by the released app, with a wallet), an entry is added to the
     * fallback store under the phrase's name, sealed with the phone's own older cipher, as an earlier version
     * writes it in a start where the encrypted part does not open. The reader returns both copies, each with where it came from, and marks the
     * fallback one as one the released start would move over the other: the value rule keeps the encrypted one.
     */
    @Test fun both_copies_reach_the_import() {
        val ctx = app()
        val before = snapshot()
        val prefix = PluginFormat.PREFIX + "_"
        val realData = AndroidReader.prefs(ctx, PluginFormat.DATA_FILE).readText()
        val doc = PluginFiles.parse(realData.toByteArray())!!
        val esp = EspDecoder(doc.strings, AndroidReader.espMaster())
        val stored = doc.strings.keys.first { esp.name(it) == prefix + ImportReader.PHRASE }
        val encrypted = esp.value(stored, doc.strings[stored]!!)
        val wrapped = PluginFiles.choose(AndroidReader.prefs(ctx, PluginFormat.KEY_FILE))!!.doc.strings[PluginFormat.WRAPPED_AES_NAME]!!
        val key = AndroidReader.legacyKey(ctx.packageName, wrapped)
        val earlier = listOf(
            "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about",
            "zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo zoo wrong",
        ).first { it != encrypted.trim() }
        val iv = ByteArray(16).also { SecureRandom().nextBytes(it) }
        val cipher = Cipher.getInstance("AES/CBC/PKCS5Padding").apply { init(Cipher.ENCRYPT_MODE, key, IvParameterSpec(iv)) }
        val entry = "<string name=\"$prefix${ImportReader.PHRASE}\">${PluginFormat.b64encode(iv + cipher.doFinal(earlier.toByteArray()))}</string>"
        val copy = PluginFiles.parse(realData.replaceFirst("</map>", "    $entry\n</map>").toByteArray())!!
        val found = ImportReader.read(copy, EspDecoder(copy.strings, AndroidReader.espMaster()), LegacyDecoder(key))
        val phrases = found.filter { it.name == ImportReader.PHRASE }
        val blocked = found.any { it is Found.Unread && !it.esp }
        val after = snapshot()
        out(
            "fallback_both_copies",
            "phrase copies: ${phrases.map { line(it) }}\nmoved: ${phrases.filterIsInstance<Found.Value>().filter { !it.esp }.map { it.moved }}\n" +
                "a readable entry that does not decode (the move would stop there): $blocked\nunchanged: ${before == after}\n",
        )
        assertEquals(setOf(sha(encrypted) to true, sha(earlier) to false), phrases.map { sha((it as Found.Value).value) to it.esp }.toSet())
        if (!blocked) assertTrue(phrases.filterIsInstance<Found.Value>().single { !it.esp }.moved)
        assertEquals("the plugin's files, the plain files, the aliases with their dates", before, after)
    }
}
