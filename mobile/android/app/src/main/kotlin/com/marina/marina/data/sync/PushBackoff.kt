package com.marina.marina.data.sync

import kotlin.math.min
import kotlin.math.pow

/**
 * Exponential backoff with jitter for the outbox push loop.
 *
 * Parity with Flutter `sync/retry_strategy.dart` (l.45-96): a failing push used
 * to be retried every 30 s forever. On a blocked network that means a hot loop
 * of doomed requests, burning the Worker rate-limit quota and battery.
 *
 * Delays: 15 s, 30 s, 60 s, 120 s, 240 s, 480 s, capped at 10 min, plus up to
 * 30 % jitter so devices that failed together do not retry in lockstep.
 */
object PushBackoff {

    /** First retry delay. */
    const val BASE_MS = 15_000L

    /** Hard ceiling for a single retry delay. */
    const val MAX_MS = 10L * 60L * 1_000L

    /** Jitter fraction applied on top of the exponential delay. */
    const val JITTER_FRACTION = 0.30

    /**
     * @param streak consecutive failed push cycles (1 = first failure).
     * @param random value in `[0, 1)` — injected so tests are deterministic.
     */
    fun nextDelayMs(streak: Int, random: Double = Math.random()): Long {
        val attempt = streak.coerceIn(1, 10)
        val exponential = BASE_MS.toDouble() * 2.0.pow(attempt - 1)
        val capped = min(exponential, MAX_MS.toDouble())
        val jitter = capped * JITTER_FRACTION * random.coerceIn(0.0, 1.0)
        return (capped + jitter).toLong()
    }

    /** Delay after a *successful* drain that still left rows pending. */
    const val PENDING_AFTER_SUCCESS_MS = 30_000L
}

/**
 * بوابة شبكة الرفع التلقائي.
 *
 * لا نشترط `NET_CAPABILITY_VALIDATED`: التحقق يعتمد على خوادم Google
 * التي قد تُحجب على شبكات اليمن بينما يصل Worker فعلاً، فكانت الصفوف
 * تبقى عالقة بلا أي محاولة رغم عودة الاتصال (حادثة 2026-12-18).
 * المحاولة نفسها هي الدليل، وفشلها يخضع لـ[PushBackoff] فلا حلقة ساخنة.
 * يبقى قيد «Wi-Fi فقط» كما اختاره المستخدم.
 */
object PushNetworkPolicy {
    fun isAllowed(hasInternet: Boolean, wifiOnly: Boolean, wifiOrEthernet: Boolean): Boolean =
        hasInternet && (!wifiOnly || wifiOrEthernet)
}
