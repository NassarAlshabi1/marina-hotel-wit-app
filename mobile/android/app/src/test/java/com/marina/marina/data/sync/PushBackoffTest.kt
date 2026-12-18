package com.marina.marina.data.sync

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Push retry backoff contract — parity with Flutter `sync/retry_strategy.dart`.
 *
 * Before this, a failing push retried every 30 s forever: on a blocked network
 * that is a hot loop of doomed requests that burns the Worker rate-limit quota.
 */
class PushBackoffTest {

    @Test
    fun `first failure waits the base delay`() {
        assertEquals(PushBackoff.BASE_MS, PushBackoff.nextDelayMs(1, random = 0.0))
    }

    @Test
    fun `delay doubles per consecutive failure`() {
        assertEquals(15_000L, PushBackoff.nextDelayMs(1, 0.0))
        assertEquals(30_000L, PushBackoff.nextDelayMs(2, 0.0))
        assertEquals(60_000L, PushBackoff.nextDelayMs(3, 0.0))
        assertEquals(120_000L, PushBackoff.nextDelayMs(4, 0.0))
        assertEquals(240_000L, PushBackoff.nextDelayMs(5, 0.0))
    }

    @Test
    fun `delay is capped at ten minutes`() {
        assertEquals(PushBackoff.MAX_MS, PushBackoff.nextDelayMs(20, 0.0))
        assertEquals(PushBackoff.MAX_MS, PushBackoff.nextDelayMs(Int.MAX_VALUE, 0.0))
    }

    @Test
    fun `jitter stays inside the documented band`() {
        val base = PushBackoff.nextDelayMs(3, 0.0)
        val maxJitter = PushBackoff.nextDelayMs(3, 1.0)
        assertEquals(60_000L, base)
        assertEquals(78_000L, maxJitter) // 60s + 30 %
        assertTrue(maxJitter > base)
    }

    @Test
    fun `streak below one is treated as the first failure`() {
        assertEquals(PushBackoff.BASE_MS, PushBackoff.nextDelayMs(0, 0.0))
        assertEquals(PushBackoff.BASE_MS, PushBackoff.nextDelayMs(-5, 0.0))
    }

    @Test
    fun `random outside the unit interval is clamped`() {
        assertEquals(PushBackoff.nextDelayMs(2, 1.0), PushBackoff.nextDelayMs(2, 4.2))
        assertEquals(PushBackoff.nextDelayMs(2, 0.0), PushBackoff.nextDelayMs(2, -1.0))
    }
}

/** بوابة شبكة الرفع: غياب التحقق لا يحجب، وWi-Fi فقط يُحترم. */
class PushNetworkPolicyTest {
    @org.junit.Test
    fun `internet capability alone allows push attempt`() {
        org.junit.Assert.assertTrue(
            PushNetworkPolicy.isAllowed(hasInternet = true, wifiOnly = false, wifiOrEthernet = false)
        )
    }

    @org.junit.Test
    fun `no internet blocks attempt but keeps rows pending`() {
        org.junit.Assert.assertFalse(
            PushNetworkPolicy.isAllowed(hasInternet = false, wifiOnly = false, wifiOrEthernet = true)
        )
    }

    @org.junit.Test
    fun `wifi only setting is honoured`() {
        org.junit.Assert.assertFalse(
            PushNetworkPolicy.isAllowed(hasInternet = true, wifiOnly = true, wifiOrEthernet = false)
        )
        org.junit.Assert.assertTrue(
            PushNetworkPolicy.isAllowed(hasInternet = true, wifiOnly = true, wifiOrEthernet = true)
        )
    }
}
