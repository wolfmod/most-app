// Codex (OpenAI) — 23.12.2026
package com.hiddify.hiddify.bg

import com.google.gson.Strictness
import com.google.gson.stream.JsonReader
import com.google.gson.stream.JsonToken
import java.io.File
import java.io.RandomAccessFile
import java.util.UUID

internal object CoreCache {
    // UNKNOWN (2) alone can also mean a port, rules or permission error.
    fun damaged(message: String?): Boolean {
        val text = message.orEmpty().lowercase().replace("%20", " ")
        return "panic: invalid page type:" in text && "bbolt" in text && "cachefile" in text
    }

    // hcore writes the effective config before starting sing-box. Never accept a
    // filesystem path from the UI or use a custom cache path from a subscription.
    private fun target(root: File, since: Long): File {
        require(root.isAbsolute && root.isDirectory)
        val dir = root.canonicalFile
        val config = File(dir, "data/current-config.json")
        require(config == config.canonicalFile && config.isFile && config.length() in 1..16777216L)
        require(config.lastModified() >= since - 2000L)
        // Skip all profile content, including endpoint credentials.
        var hasOutbounds = false
        var cache = ""
        JsonReader(config.bufferedReader()).use { reader ->
            reader.strictness = Strictness.STRICT
            reader.beginObject()
            while (reader.hasNext()) {
                when (reader.nextName()) {
                    "outbounds" -> {
                        hasOutbounds = reader.peek() == JsonToken.BEGIN_ARRAY
                        reader.skipValue()
                    }
                    "experimental" -> {
                        reader.beginObject()
                        while (reader.hasNext()) {
                            if (reader.nextName() == "cache_file") {
                                reader.beginObject()
                                while (reader.hasNext()) {
                                    if (reader.nextName() == "path") cache = reader.nextString()
                                    else reader.skipValue()
                                }
                                reader.endObject()
                            } else reader.skipValue()
                        }
                        reader.endObject()
                    }
                    else -> reader.skipValue()
                }
            }
            reader.endObject()
            require(hasOutbounds && reader.peek() == JsonToken.END_DOCUMENT)
        }
        val path = cache.ifEmpty { "cache.db" }
        require(path in setOf("data/clash.db", "data/most-apps.db", "cache.db"))
        return File(dir, path).also { require(it == it.canonicalFile) }
    }

    // Only while the core is stopped. Keep the old inode in the same directory:
    // a panic in preStart can leave an open descriptor outside StartedService.
    fun isolate(root: File, since: Long = 0): String {
        return try {
            val file = target(root, since)
            if (!file.exists()) return "missing"
            require(file.isFile)
            RandomAccessFile(file, "r").use {
                it.seek(16)
                require(Integer.reverseBytes(it.readInt()) == 0xED0CDAED.toInt()) // bbolt meta
            }
            val backup = File(file.parentFile, file.name + ".isolated-" + UUID.randomUUID())
            check(!backup.exists() && file.renameTo(backup))
            "isolated"
        } catch (_: Exception) {
            "failed"
        }
    }
}
