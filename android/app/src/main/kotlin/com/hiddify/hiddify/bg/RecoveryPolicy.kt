// Codex (OpenAI) — 21.12.2026
package com.hiddify.hiddify.bg

/** Decision logic independent of Android, time is elapsedRealtime. */
internal class RecoveryPolicy {
    enum class Step { WAIT, HEALTHY, CONFIRM, REFRESH, RESTART, HOLD }
    var failures = 0
        private set
    private var next = 0L
    private var attempts = 0
    private var slow = 0
    private val baseline = mutableMapOf<String,Long>()
    private var networkKey: Any? = null
    // Only a different usable network clears the restart budget. A DNS or
    // validation callback on the same network must not trigger a restart loop.
    fun onReady(key: Any) {
        if (key == networkKey) return
        networkKey = key
        transition()
        next = 0
        attempts = 0
    }
    fun remaining(now: Long) = (next - now).coerceAtLeast(0L)
    fun transition() { failures=0; slow=0 }
    fun decide(now:Long, kind:String, ready:Boolean, elapsed:Long?, auto:Boolean, detectSlow:Boolean, validated:Boolean=true): Step {
        if(!ready) { transition(); return Step.WAIT }
        if(elapsed!=null) {
            val usual=baseline[kind]
            if(usual!=null && elapsed > maxOf(1500L,usual*5)) {
                slow++
                if(detectSlow && auto && slow==3 && now>=next) {
                    next=now+120000
                    return Step.REFRESH
                }
            } else {
                baseline[kind]=if(usual==null) elapsed else (usual*3+elapsed)/4
                slow=0
            }
            failures=0
            attempts=0
            next=0
            return Step.HEALTHY
        }
        failures++
        if(failures==1) return Step.CONFIRM
        if(!auto) return Step.HOLD
        if(failures==2) return Step.REFRESH
        if(!validated || now<next) return Step.HOLD
        next=now+(5000L shl minOf(attempts++,3))
        return Step.RESTART
    }
}
