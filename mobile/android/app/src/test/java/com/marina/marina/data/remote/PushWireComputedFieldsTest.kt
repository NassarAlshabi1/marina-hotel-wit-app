package com.marina.marina.data.remote

import com.marina.marina.data.local.entity.OutboxEntity
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * ✅ P0-1 (PLAN_SYNC_FIELDS_CALCULATIONS.md §2.1): حقول الحجز المحسوبة
 * لا تُرفع إلى Cloudflare D1 — تُحذف من الحمولة في buildOperation قبل بناء
 * العملية، بحمل تمامي لتمثيلي camelCase وsnake_case.
 */
class PushWireComputedFieldsTest {

    private fun bookingRow(payloadJson: String) = OutboxEntity(
        entity = "bookings",
        op = "update",
        localUuid = "booking-1",
        payload = payloadJson,
        clientTs = 1_700_000_000_000L,
        idempotencyKey = "bookings_update_booking-1_k1"
    )

    @Test
    fun bookingPayloadLosesComputedFieldsOnWire() {
        val payload = """
            {
              "local_uuid": "booking-1",
              "guest_name": "ضيف",
              "calculated_nights": 3,
              "total_due_cached": 250.0,
              "totalNightsCached": 3,
              "is_fully_paid": 1,
              "hotel_day_checkin": "2026-01-01",
              "stay_duration_iso": "a/b",
              "last_night_epoch": 1767225660000,
              "is_overdue": 0,
              "needs_checkout_review": 0,
              "total_paid_cached": 100.0,
              "remaining_balance_cached": 150.0,
              "hotelDayCheckout": "2026-01-03"
            }
        """.trimIndent()
        val operation = PushWireContract.buildOperation(bookingRow(payload), "device-A")
        assertEquals("bookings", operation.entity)
        // كل الحقول المحسوبة الـ12 بتمثيليها لا تصل السلك:
        HotelTimeEngineWireProbe.computedWireNames.forEach { name ->
            assertFalse("يجب ألا يُرفع $name", operation.data.containsKey(name))
        }
        // حقول العقد الحقيقية تبقى:
        assertEquals("booking-1", operation.data["local_uuid"])
        assertEquals("ضيف", operation.data["guest_name"])
    }

    @Test
    fun priceAdjustmentMarkerLetsTotalsTravelAndIsConsumed() {
        // قرار المالك: إجماليات الحجز تسافر فقط في عملية تعديل سعر
        // تحمل العلامة المحجوزة، والعلامة نفسها لا تصل السلك.
        val payload = """
            {
              "local_uuid": "booking-1",
              "__upload_booking_totals": 1,
              "calculated_nights": 3,
              "total_due_cached": 250.0,
              "total_paid_cached": 100.0,
              "remaining_balance_cached": 150.0,
              "is_fully_paid": 0
            }
        """.trimIndent()
        val operation = PushWireContract.buildOperation(bookingRow(payload), "device-A")
        assertFalse(operation.data.containsKey("__upload_booking_totals"))
        assertEquals(3L, (operation.data["calculated_nights"] as Number).toLong())
        assertEquals(250.0, (operation.data["total_due_cached"] as Number).toDouble(), 0.0)
        assertEquals(150.0, (operation.data["remaining_balance_cached"] as Number).toDouble(), 0.0)
    }

    @Test
    fun bookingNightMarkerIsStrippedFromWireData() {
        // الليلة المسموحة تحمل العلامة في حمولتها المخزنة؛ التجريد
        // غير المشروط يمنع سفرها مع الليلة (كانت ترجع dropped_fields
        // تعارضاً مرئياً لكل ليلة بقصر دائرة &&).
        val payload = """
            {
              "local_uuid": "night-1",
              "booking_uuid_cache": "booking-1",
              "hotel_day_key": "2026-01-01",
              "__upload_booking_totals": 1,
              "night_price": 15000
            }
        """.trimIndent()
        val row = OutboxEntity(
            entity = "booking_nights",
            op = "update",
            localUuid = "night-1",
            payload = payload,
            clientTs = 1_700_000_000_000L,
            idempotencyKey = "booking_nights_update_night-1_k1"
        )
        val operation = PushWireContract.buildOperation(row, "device-A")
        assertFalse(operation.data.containsKey("__upload_booking_totals"))
        assertEquals("night-1", operation.data["local_uuid"])
        assertEquals(15000L, (operation.data["night_price"] as Number).toLong())
    }

    @Test
    fun visibleDroppedFieldsFiltersInternalControlKeysOnly() {
        // الداخلية وحدها: لا تعارض. المجهول يبقى مرئياً، ومنه
        // clear_employee_link الجوهرية.
        assertEquals(
            emptyList<String>(),
            PushWireContract.visibleDroppedFields(listOf("__upload_booking_totals"))
        )
        assertEquals(
            emptyList<String>(),
            PushWireContract.visibleDroppedFields(
                listOf("__base", "__actor", "__upload_booking_totals")
            )
        )
        assertEquals(
            listOf("mystery_field", "clear_employee_link"),
            PushWireContract.visibleDroppedFields(
                listOf("__upload_booking_totals", "mystery_field", "clear_employee_link")
            )
        )
        assertEquals(
            emptyList<String>(),
            PushWireContract.visibleDroppedFields(null)
        )
    }

    @Test
    fun nonBookingEntitiesKeepSameNamedFields() {
        // القيود على الحجوزات فقط — لا جدول آخر يحمل هذه الأسماء أصلاً،
        // والفلتر لا يمس حمولاتها لو ظهرت لأي سبب.
        val payload = """{"local_uuid": "x1", "guest_name": "ز", "is_fully_paid": 1}"""
        val row = OutboxEntity(
            entity = "debts",
            op = "update",
            localUuid = "x1",
            payload = payload,
            clientTs = 1_700_000_000_000L,
            idempotencyKey = "debts_update_x1_k1"
        )
        val operation = PushWireContract.buildOperation(row, "device-A")
        assertTrue("حمولات غير الحجوزات تمر كما هي", operation.data.containsKey("is_fully_paid"))
    }

    @Test
    fun vectorClockAndIdempotencySurviveStripping() {
        val payload = """
            {"local_uuid": "booking-1", "vector_clock": {"device-A": 4}, "total_due_cached": 9.0}
        """.trimIndent()
        val operation = PushWireContract.buildOperation(bookingRow(payload), "device-A")
        // مفتاح الصف نفسه يُحفظ كما هو (إعادة الإرسال بنفس الهوية).
        assertEquals("bookings_update_booking-1_k1", operation.idempotencyKey)
        // bumpVectorClock يزيد عدّاد الجهاز داخل الساعة بعد الحذف.
        assertTrue((operation.data["vector_clock"] as? String).orEmpty().contains("device-A"))
    }
}

/** جسر قراءة داخلي لأسماء الحقول المحسوبة (نفس مجموعة HotelTimeEngine). */
private object HotelTimeEngineWireProbe {
    val computedWireNames: Set<String> =
        com.marina.marina.domain.util.HotelTimeEngine.bookingComputedFields
            .map { PushWireContract.toSnakeCase(it) }
            .toSet() + com.marina.marina.domain.util.HotelTimeEngine.bookingComputedFields
}
