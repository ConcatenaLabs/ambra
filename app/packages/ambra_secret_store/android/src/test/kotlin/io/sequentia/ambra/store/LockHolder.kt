package io.sequentia.ambra.store

import java.io.File

/**
 * Run in a second process by the host test: takes the store's file lock, says so in the file `held`, and
 * keeps the lock until the file `release` appears.
 */
fun main(args: Array<String>) {
    val root = File(args[0])
    locked(File(root, "lock")) {
        File(root, "held").writeText("held")
        val until = System.currentTimeMillis() + 30_000
        while (!File(root, "release").exists() && System.currentTimeMillis() < until) Thread.sleep(10)
    }
}
