package io.sequentia.ambra.store

import android.content.Context

/** The debug build's kill hook (src/debug) is not in this build: every call does nothing. */
object BuildHooks {
    @Suppress("UNUSED_PARAMETER")
    fun attach(context: Context) {}

    @Suppress("UNUSED_PARAMETER")
    fun step(name: String) {}
}
