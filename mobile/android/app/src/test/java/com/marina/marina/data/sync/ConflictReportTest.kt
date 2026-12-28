package com.marina.marina.data.sync

import com.marina.marina.data.local.entity.OutboxEntity
import com.marina.marina.data.local.entity.SyncConflictEntity
import com.marina.marina.data.remote.SyncErrorRecord
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class ConflictReportTest {

    private fun conflict() = SyncConflictEntity(
        id = 7,
        logId = 0,
        targetTable = "bookings",
        uuid = "uuid-1",
        resolution = "last_write_wins",
        localPayload = """{"local_uuid":"uuid-1","paid_amount":767000,"version":3,"updated_at":10}""",
        remotePayload = """{"local_uuid":"uuid-1","paid_amount":751000,"version":4,"updated_at":11}""",
        createdAt = "2026-12-18T00:00:00Z"
    )

    @Test
    fun fieldDiffsExcludeNoiseAndShowSubstantive() {
        val diffs = ConflictReport.fieldDiffs(conflict().localPayload, conflict().remotePayload)
        assertEquals(1, diffs.size)
        assertEquals("paid_amount", diffs[0].field)
        assertEquals("767000", diffs[0].localValue)
        assertEquals("751000", diffs[0].serverValue)
    }

    @Test
    fun fieldDiffsEmptyForNonJsonRemote() {
        assertTrue(ConflictReport.fieldDiffs("""{"a":1}""", "server error text").isEmpty())
    }

    @Test
    fun fullReportContainsAllSectionsOnce() {
        val report = ConflictReport.fullReport(
            conflicts = listOf(conflict()),
            errors = listOf(
                SyncErrorRecord(id = "e1", occurredAtMillis = 1_700_000_000_000, operation = "push", message = "boom")
            ),
            deadLetter = listOf(
                OutboxEntity(
                    id = 3, entity = "payments", op = "update", localUuid = "uuid-2",
                    payload = """{"amount":16000}""", clientTs = 1_700_000_000_000,
                    primaryAttempts = 5, primaryLastError = "validation_error"
                )
            ),
            generatedAtMillis = 1_700_000_100_000
        )
        assertTrue(report.contains("التعارضات: 1 · الأخطاء: 1 · الصفوف المدفونة: 1"))
        assertTrue(report.contains("[تعارض 1]"))
        assertTrue(report.contains("paid_amount: 767000 ← 751000"))
        assertTrue(report.contains("[خطأ 1]"))
        assertTrue(report.contains("boom"))
        assertTrue(report.contains("[مدفون 1]"))
        assertTrue(report.contains("validation_error"))
    }

    @Test
    fun hiddenConflictIsMarkedInExportTextAndHeader() {
        val hidden = conflict().copy(
            id = 8,
            resolution = "dropped_fields:__upload_booking_totals",
            hiddenAt = 1_700_000_050_000
        )
        assertTrue(ConflictReport.conflictText(hidden).contains("مخفي تاريخياً"))
        assertTrue(!ConflictReport.conflictText(conflict()).contains("مخفي تاريخياً"))
        val report = ConflictReport.fullReport(
            conflicts = listOf(conflict(), hidden),
            errors = emptyList(),
            deadLetter = emptyList(),
            generatedAtMillis = 1_700_000_100_000
        )
        assertTrue(report.contains("التعارضات: 2 (منها مخفية تاريخياً: 1)"))
        assertTrue(report.contains("dropped_fields:__upload_booking_totals"))
    }

    @Test
    fun fullReportEmptyStatesClearly() {
        val report = ConflictReport.fullReport(emptyList(), emptyList(), emptyList(), 1_700_000_000_000)
        assertTrue(report.contains("لا توجد تعارضات أو أخطاء أو صفوف مدفونة محفوظة."))
    }
}
