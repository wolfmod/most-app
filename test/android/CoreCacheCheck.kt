// Codex (OpenAI) — 23.12.2026
package com.hiddify.hiddify.bg

import java.io.File
import java.nio.file.Files

// Standalone JVM regression with the app's Gson dependency and synthetic files.
fun main() {
    val panic = "startmobile panic: invalid page type: 4: 10\nbbolt.(*Cursor).search\ncachefile.LoadBinary"
    check(CoreCache.damaged(panic))
    check(CoreCache.damaged(panic.replace(" ", "%20")))
    check(!CoreCache.damaged("rpc-2"))
    check(!CoreCache.damaged(panic.substringBefore("cachefile")))
    check(!CoreCache.damaged("timeout"))
    val root = Files.createTempDirectory("cache-check").toFile()
    try {
        val data = File(root, "data").apply { mkdir() }
        val config = File(data,"current-config.json")
        val marker = ByteArray(16) + byteArrayOf(-19,-38,12,-19)
        val profile = File(data, "profiles.db").apply { writeText("SQLite format 3") }
        val targets = listOf("data/clash.db","data/most-apps.db","cache.db")
        fun select(path:String) {
            config.writeText("""{"outbounds":[{}],"experimental":{"cache_file":{"path":"$path"}}}""")
        }
        for(path in targets) File(root,path).writeBytes(marker)
        for(path in listOf("data/profiles.db","data/../data/clash.db","../cache.db","/cache.db")) {
            select(path)
            check(CoreCache.isolate(root)=="failed")
        }
        config.writeText("{")
        check(CoreCache.isolate(root)=="failed")
        select(targets.first())
        check(CoreCache.isolate(root,System.currentTimeMillis()+60000)=="failed")
        for((idx,path) in targets.withIndex()) {
            if(path=="cache.db") config.writeText("""{"outbounds":[{}]}""") else select(path)
            check(CoreCache.isolate(root)=="isolated")
            val old=File(root,path)
            check(old.parentFile.listFiles()!!.single { it.name.startsWith(old.name+".isolated-") }
                .readBytes().contentEquals(marker))
            check(CoreCache.isolate(root)=="missing")
            old.writeText("SQLite format 3")
            check(CoreCache.isolate(root)=="failed")
            check(old.readText()=="SQLite format 3")
            check(targets.drop(idx+1).all { File(root,it).readBytes().contentEquals(marker) })
            check(profile.readText()=="SQLite format 3")
        }
        println("PASS cache signature, 3 modes, isolated copies, path restrictions, stale config and SQLite preservation")
    } finally {
        root.deleteRecursively()
    }
}
