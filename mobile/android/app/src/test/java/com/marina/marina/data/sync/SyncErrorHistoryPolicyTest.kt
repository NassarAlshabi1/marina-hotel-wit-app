package com.marina.marina.data.sync

import com.marina.marina.data.remote.SyncErrorRecord
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class SyncErrorHistoryPolicyTest {

    private val now = 1_797_800_000_000L

    private fun dns(at: Long, operation: String = "push") = SyncErrorRecord(
        id = "e$at", occurredAtMillis = at, operation = operation,
        message = "فشل الرفع: تعذر حل اسم الخادم (DNS) — بقيت التغييرات معلّقة"
    )

    @Test
    fun repeatedDnsAggregatesAcrossPushAndPullIntoOneRecord() {
        var history = emptyList<SyncErrorRecord>()
        repeat(20) { i ->
            history = SyncErrorHistoryPolicy.record(
                history, dns(now - (20 - i) * 60_000L), now
            )
        }
        history = SyncErrorHistoryPolicy.record(
            history,
            SyncErrorRecord(
                occurredAtMillis = now, operation = "pull_delta",
                message = "فشل السحب: Unable to resolve host \"x.workers.dev\""
            ),
            now
        )
        assertEquals(1, history.size)
        assertEquals(21, history[0].repeatCount)
        assertEquals(now, history[0].occurredAtMillis)
        assertEquals(now - 20 * 60_000L, history[0].firstOccurredAtMillis)
    }

    @Test
    fun legacyDuplicatesCompactAndExpiredExpire() {
        val legacy = (0 until 32).map { dns(now - it * 3_600_000L) } +
            SyncErrorRecord(
                occurredAtMillis = now - SyncErrorHistoryPolicy.RETENTION_MILLIS - 1,
                operation = "push", message = "خطأ قديم منتهٍ"
            )
        val compacted = SyncErrorHistoryPolicy.compact(legacy, now)
        assertEquals(1, compacted.size)
        assertEquals(32, compacted[0].repeatCount)
    }

    @Test
    fun distinctErrorsCappedAtMaxRecords() {
        var history = emptyList<SyncErrorRecord>()
        repeat(SyncErrorHistoryPolicy.MAX_RECORDS + 15) { i ->
            history = SyncErrorHistoryPolicy.record(
                history,
                SyncErrorRecord(
                    occurredAtMillis = now - i * 1000L, operation = "push",
                    message = "خطأ مميز رقم ${'a' + (i % 26)}${'a' + (i / 26)}"
                ),
                now
            )
        }
        assertEquals(SyncErrorHistoryPolicy.MAX_RECORDS, history.size)
        assertTrue(history.zipWithNext().all { (a, b) -> a.occurredAtMillis >= b.occurredAtMillis })
    }

    @Test
    fun differentErrorsDoNotMerge() {
        val history = SyncErrorHistoryPolicy.compact(
            listOf(
                dns(now),
                SyncErrorRecord(
                    occurredAtMillis = now, operation = "push",
                    message = "يلزم تحديث Worker وترحيل D1 رقم 0015 قبل رفع أنواع المصروفات"
                )
            ),
            now
        )
        assertEquals(2, history.size)
    }
}
