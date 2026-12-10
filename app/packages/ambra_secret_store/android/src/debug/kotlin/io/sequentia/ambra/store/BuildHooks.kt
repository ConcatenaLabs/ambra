package io.sequentia.ambra.store

import android.content.Context
import android.os.Process
import android.util.Log
import java.io.File

/**
 * Debug builds only (release and profile have a no-op of the same name): kills the app's process at a named
 * step of a build or an import, to show that a kill there leaves the store as the design says. The step and
 * how many times to pass it first are read from `files/secret_store_kill_at` ("<step>" or "<step>:<n>"),
 * which a test writes with `run-as`; the file is removed before the kill, so the next start runs whole.
 */
object BuildHooks {
    private var file: File? = null
    private var seen = 0

    fun attach(context: Context) {
        file = File(context.filesDir, "secret_store_kill_at")
        seen = 0
    }

    fun step(name: String) {
        val f = file ?: return
        val want = (if (f.exists()) f.readText().trim() else return).split(":")
        if (want[0] != name) return
        seen++
        if (seen < (want.getOrNull(1)?.toIntOrNull() ?: 1)) return
        f.delete()
        Log.i("AmbraStore", "killed at step $name")
        Process.killProcess(Process.myPid())
    }
}
