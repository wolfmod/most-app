// Codex (OpenAI) — 21.12.2026
package com.hiddify.hiddify.bg

import com.hiddify.hiddify.bg.RecoveryPolicy.Step.*

fun main() {
    val p=RecoveryPolicy()
    var t=0L
    fun sample(ms:Long?=null, online:Boolean=true, auto:Boolean=true, slow:Boolean=false, kind:String="wifi")=
        p.decide(++t,kind,online,ms,auto,slow)
    repeat(600) { check(sample(online=false)==WAIT) }
    check(sample(90)==HEALTHY)
    check(sample()==CONFIRM)
    check(sample(120)==HEALTHY)
    check(sample()==CONFIRM)
    p.transition()
    check(sample()==CONFIRM)
    check(sample()==REFRESH)
    check(sample()==RESTART)
    repeat(10){ check(sample()==HOLD) }
    t+=16000
    check(sample()==RESTART)
    check(sample(80)==HEALTHY)
    check(sample(auto=false)==CONFIRM)
    check(sample(auto=false)==HOLD)
    t+=500000
    repeat(4){check(sample(2000)==HEALTHY)}
    check(sample(100)==HEALTHY)
    repeat(2){check(sample(2200,slow=true)==HEALTHY)}
    check(sample(2200,slow=true)==REFRESH)
    check(sample(2300,kind="cellular",slow=true)==HEALTHY)
    p.onReady("wifi-a")
    check(sample()==CONFIRM && sample()==REFRESH)
    for (delay in listOf(0, 16, 31, 61, 121, 241)) {
        t += delay*1000
        check(sample()==RESTART)
    }
    check(sample(online=false)==WAIT)
    p.onReady("wifi-a")
    check(sample()==CONFIRM && sample()==REFRESH && sample()==HOLD)
    p.onReady("mobile")
    check(sample()==CONFIRM && sample()==REFRESH && sample()==RESTART)
    p.onReady("mobile")
    check(sample()==HOLD)
    t+=16000
    check(sample()==RESTART)
    p.onReady("wifi-b")
    check(sample()==CONFIRM && sample()==REFRESH && sample()==RESTART)
    p.onReady("unvalidated")
    repeat(10) { check(p.decide(++t,"wifi",true,null,true,false,false)!=RESTART) }
    check(sample()==RESTART)
    println("RecoveryPolicy OK")
}
