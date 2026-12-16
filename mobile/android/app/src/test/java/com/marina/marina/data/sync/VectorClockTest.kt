package com.marina.marina.data.sync

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Vector clock contract — parity with Flutter `sync/vector_clock.dart`.
 *
 * The push path used to send `"{}"` for every operation, so the Worker could
 * not distinguish a concurrent edit from a sequential one and always applied
 * blind last-write-wins. These tests pin the three behaviours the Worker
 * depends on: own-counter bump, merge, and concurrency detection.
 */
class VectorClockTest {

    @Test
    fun `bump increments only the local device counter`() {
        val first = VectorClock.bump(null, "devA")
        assertEquals("{\"devA\":1}", first)

        val second = VectorClock.bump(first, "devA")
        assertEquals("{\"devA\":2}", second)

        val other = VectorClock.bump(second, "devB")
        assertEquals(2L, counter(other, "devA"))
        assertEquals(1L, counter(other, "devB"))
    }

    @Test
    fun `bump keeps foreign counters untouched`() {
        val clock = "{\"devA\":5,\"devB\":3}"
        val bumped = VectorClock.bump(clock, "devB")
        assertEquals(5L, counter(bumped, "devA"))
        assertEquals(4L, counter(bumped, "devB"))
    }

    @Test
    fun `blank device id never corrupts the clock`() {
        assertEquals("{}", VectorClock.bump(null, "  "))
        assertEquals("{\"devA\":2}", VectorClock.bump("{\"devA\":2}", ""))
    }

    @Test
    fun `malformed input degrades to a usable clock`() {
        assertEquals("{\"devA\":1}", VectorClock.bump("not-json", "devA"))
        assertEquals("{\"devA\":1}", VectorClock.bump("[]", "devA"))
    }

    @Test
    fun `merge takes the maximum per device`() {
        val merged = VectorClock.merge("{\"devA\":2,\"devB\":1}", "{\"devA\":1,\"devB\":4}")
        assertEquals(2L, counter(merged, "devA"))
        assertEquals(4L, counter(merged, "devB"))
    }

    @Test
    fun `concurrent edits are detected`() {
        assertTrue(VectorClock.isConcurrent("{\"devA\":2,\"devB\":1}", "{\"devA\":1,\"devB\":2}"))
        assertFalse(VectorClock.isConcurrent("{\"devA\":2}", "{\"devA\":1}"))
        assertFalse(VectorClock.isConcurrent("{}", "{\"devA\":1}"))
    }

    @Test
    fun `zeroed local clock is missing history not concurrency`() {
        // عدّاد وحيد=1 منفصل عن تاريخ أجهزة Dart الخادمي.
        assertTrue(
            VectorClock.isZeroedLocalClock(
                "{\"cf_dev\":1}",
                "{\"dartA\":5,\"dartB\":2}"
            )
        )
        // عدّاد أكبر، أو تقاطع مفاتيح، أو ساعة خادمية فارغة: ليست مصفّرة.
        assertFalse(VectorClock.isZeroedLocalClock("{\"cf_dev\":2}", "{\"dartA\":5}"))
        assertFalse(VectorClock.isZeroedLocalClock("{\"cf_dev\":1}", "{\"cf_dev\":3}"))
        assertFalse(
            VectorClock.isZeroedLocalClock(
                "{\"cf_dev\":1,\"dartA\":1}",
                "{\"dartA\":5}"
            )
        )
        // تاريخ خادمي متماثل بعدّاد وحيد=1: تزامن حقيقي لا مصفّرة.
        assertFalse(VectorClock.isZeroedLocalClock("{\"devA\":1}", "{\"devB\":1}"))
        assertFalse(VectorClock.isZeroedLocalClock("{\"cf_dev\":1}", "{}"))
        assertFalse(VectorClock.isZeroedLocalClock("not-json", "{\"dartA\":5}"))
        assertFalse(VectorClock.isZeroedLocalClock(null, "{\"dartA\":5}"))
    }

    @Test
    fun `dominates compares every device`() {
        assertTrue(VectorClock.dominates("{\"devA\":2,\"devB\":2}", "{\"devA\":1,\"devB\":2}"))
        assertFalse(VectorClock.dominates("{\"devA\":2}", "{\"devA\":2,\"devB\":1}"))
        assertTrue(VectorClock.dominates("{\"devA\":1}", "{}"))
    }

    private fun counter(clock: String, deviceId: String): Long =
        com.google.gson.JsonParser.parseString(clock).asJsonObject
            .get(deviceId)?.asLong ?: 0L
}
