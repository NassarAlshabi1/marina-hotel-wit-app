package com.marina.marina.data.sync

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * بوابة المحتوى قبل تسجيل تعارض مرئي: فرق مشتق/وصفي فقط لا يُسجَّل،
 * وفرق جوهري يُسجَّل.
 */
class SyncConflictGateTest {

    @Test
    fun `derived and descriptive only differences are not substantive`() {
        val local = mapOf<String, Any?>(
            "local_uuid" to "booking-1",
            "id" to 7L,
            "guest_name" to "ضيف",
            "room_number" to "101",
            "discount" to 10.0,
            // محسوبة بصيغتيها
            "calculated_nights" to 3,
            "totalDueCached" to 300.0,
            "last_night_epoch" to 1_767_225_660,
            "is_overdue" to true,
            "hotelDayCheckin" to "2026-01-01",
            // وصفية
            "version" to 2,
            "updated_at" to 1_700_000_000L,
            "updated_at_iso" to "2026-01-01T00:00:00Z",
            "last_modified" to 1_700_000_000L,
            "last_modified_epoch" to 1_700_000_000L,
            "vector_clock" to "{\"devA\":2}",
            "idempotency_key" to "key-a",
            "server_id" to 42,
            "sync_timestamp" to 1_700_000_000L,
            "sync_origin" to "local",
            "origin" to "local",
            "device_id" to "devA",
            "booking_local_id" to 7L
        )
        val remote = mapOf<String, Any?>(
            "local_uuid" to "booking-1",
            "id" to 99L,
            "guest_name" to "ضيف",
            "room_number" to "101",
            "discount" to 10,
            "calculatedNights" to 5,
            "total_due_cached" to 500.0,
            "lastNightEpoch" to 1_767_312_060L,
            "isOverdue" to false,
            "hotel_day_checkin" to "2025-12-31",
            "version" to 9,
            "updated_at" to 1_800_000_000L,
            "last_modified" to 1_800_000_000L,
            "vector_clock" to "{\"devB\":4}",
            "idempotency_key" to "key-b",
            "server_id" to 43,
            "sync_timestamp" to 1_800_000_000L,
            "origin" to "dart",
            "device_id" to "devB",
            "booking_local_id" to 123L
        )

        assertFalse(SyncConflictGate.hasSubstantiveDifference(local, remote))
    }

    @Test
    fun `substantive field difference is substantive`() {
        val local = mapOf<String, Any?>("guest_name" to "ضيف", "price" to 100.0)
        val remote = mapOf<String, Any?>("guest_name" to "ضيف آخر", "price" to 100.0)

        assertTrue(SyncConflictGate.hasSubstantiveDifference(local, remote))
        assertTrue(
            SyncConflictGate.hasSubstantiveDifference(
                local,
                mapOf("guest_name" to "ضيف", "price" to 150.0)
            )
        )
        // مسح حقل جوهري فرق حقيقي، لا غياب وصفي.
        assertTrue(
            SyncConflictGate.hasSubstantiveDifference(
                local,
                mapOf("guest_name" to null, "price" to 100.0)
            )
        )
    }

    @Test
    fun `representation differences are normalized`() {
        val local = mapOf<String, Any?>(
            "amount" to 100.0,
            "is_active" to true,
            "notes" to "",
            "booking_uuid_cache" to "550e8400-e29b-41d4-a716-446655440000",
            "applied_adjustments_json" to "{\"a\":1,\"b\":2}"
        )
        val remote = mapOf<String, Any?>(
            "amount" to "100",
            "is_active" to 1,
            // notes غائبة = فارغة
            "booking_uuid_cache" to "550E8400E29B41D4A716446655440000",
            "applied_adjustments_json" to "{ \"b\" : 2, \"a\" : 1 }"
        )

        assertFalse(SyncConflictGate.hasSubstantiveDifference(local, remote))
    }
}
