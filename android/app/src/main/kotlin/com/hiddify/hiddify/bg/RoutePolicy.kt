// Codex (OpenAI) — 23.12.2026
package com.hiddify.hiddify.bg

/** The group may contain direct, hidden and nested routes. Only use known VLESS leaves. */
internal object RoutePolicy {
    data class Sample(val tag: String, val delay: Int, val time: Long)
    fun candidates(
        tests: List<Sample>, allowed: Set<String>, reachable: List<String>,
        failed: String?, since: Long, now: Long
    ): List<String> {
        val eligible = tests.filter { it.tag in allowed && it.tag != failed }
        val measured = eligible.filter { it.delay in 1..60000 && it.time in since..now }
            .sortedBy { it.delay }.map { it.tag }
        // TCP is a shortlist only. A new route still needs an HTTPS 204 through Most.
        return (measured + reachable.filter { tag -> eligible.any { it.tag == tag } }).distinct().take(3)
    }
    fun automatic(selected: String, lastPicked: String?, strict: Boolean) =
        !strict && (selected == "balance" || selected == "lowest" || selected == lastPicked)
}
