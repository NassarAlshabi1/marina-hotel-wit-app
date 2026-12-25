package com.marina.marina.presentation.payments

import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.util.HotelTimeEngine
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PaymentSummaryStateTest {

    @Test
    fun `history hides voided rows like Dart and excludes them from amount and count`() {
        val state = PaymentHistoryUiState(
            payments = listOf(
                Payment(id = 1, amount = 750.0),
                Payment(id = 2, amount = 5000.0, isVoided = true)
            )
        )

        assertEquals(1, state.visible.size)
        assertEquals(1L, state.visible.single().id)
        assertEquals(1, state.nonVoidedVisible.size)
        assertEquals(1, state.paymentCount)
        assertEquals(750.0, state.totalAmount, 0.001)
    }

    @Test
    fun `history with only voided rows shows empty list and zero counted payments`() {
        val state = PaymentHistoryUiState(
            payments = listOf(Payment(id = 7, amount = 2000.0, isVoided = true))
        )

        assertEquals(0, state.visible.size)
        assertEquals(0, state.paymentCount)
        assertEquals(0.0, state.totalAmount, 0.001)
    }

    @Test
    fun `payments overview card shows current hotel day amounts only`() {
        val now = HotelTimeEngine.formatIso(System.currentTimeMillis())
        val todayKey = HotelTimeEngine.currentHotelDayKey()
        val previousKey = HotelTimeEngine.shiftCalendarDateKey(todayKey, -1)!!
        // التجميع يُحسب مسبقًا على Default في ViewModel عبر هذه الدالة.
        val today = todayHotelDayPayments(
            listOf(
                Payment(id = 1, amount = 750.0, paymentDate = now, hotelDayKey = todayKey),
                Payment(id = 2, amount = 5000.0, paymentDate = now, hotelDayKey = todayKey, isVoided = true),
                // دفعة يوم فندقي سابق لا تدخل بطاقة اليوم الحالي مهما كبرت.
                Payment(id = 3, amount = 9000.0, paymentDate = now, hotelDayKey = previousKey)
            ),
            todayKey
        )

        assertEquals(1, today.size)
        assertEquals(750.0, today.sumOf { it.amount }, 0.001)
    }

    @Test
    fun `cancelled checkout refund and void markers stay out of today total`() {
        val todayKey = HotelTimeEngine.currentHotelDayKey()
        val active = Booking(id = 401, localUuid = "booking-401", actualCheckout = null)
        val departed = Booking(
            id = 402, localUuid = "booking-402",
            actualCheckout = "2026-12-25T22:45:04"
        )
        val today = todayHotelDayPayments(
            listOf(
                Payment(id = 1, amount = 15000.0, hotelDayKey = todayKey),
                // مغادرة أُلغيت وعاد الحجز نشطًا، ولو لم يصل is_voided بعد.
                Payment(
                    id = 2, amount = -134000.0, hotelDayKey = todayKey,
                    referenceNumber = "CHECKOUT_REFUND",
                    bookingUuidCache = "booking-401", bookingLocalId = 401
                ),
                // علامة إلغاء بلا علم isVoided.
                Payment(
                    id = 3, amount = -5000.0, hotelDayKey = todayKey,
                    voidedAt = 1798228247L, voidReason = "مغادرة سُجلت بالخطأ"
                ),
                // رد مغادرة صحيحة يبقى محسوبًا.
                Payment(
                    id = 4, amount = -2000.0, hotelDayKey = todayKey,
                    referenceNumber = "CHECKOUT_REFUND",
                    bookingUuidCache = "booking-402", bookingLocalId = 402
                )
            ),
            todayKey,
            listOf(active, departed)
        )

        assertEquals(listOf(1L, 4L), today.map { it.id })
        assertEquals(13000.0, today.sumOf { it.amount }, 0.001)
    }

    @Test
    fun `pending legacy payments stay visible but out of every total until resolved`() {
        val now = HotelTimeEngine.formatIso(System.currentTimeMillis())
        val todayKey = HotelTimeEngine.currentHotelDayKey()
        val rows = listOf(
            Payment(id = 1, amount = 750.0, paymentDate = now, hotelDayKey = todayKey),
            Payment(id = 2, amount = 5000.0, paymentDate = now, hotelDayKey = todayKey,
                isPendingBalance = true)
        )
        val history = PaymentHistoryUiState(payments = rows)
        assertEquals(2, history.visible.size)
        assertEquals(1, history.pendingCount)
        assertEquals(1, history.paymentCount)
        assertEquals(750.0, history.totalAmount, 0.001)

        val overviewToday = todayHotelDayPayments(rows, todayKey)
        assertEquals(1, overviewToday.size)
        assertEquals(750.0, overviewToday.sumOf { it.amount }, 0.001)
    }

    @Test
    fun `payments overview legacy rows follow hotel day not calendar prefix`() {
        val now = System.currentTimeMillis()
        val todayKey = HotelTimeEngine.currentHotelDayKey()
        val previousKey = HotelTimeEngine.shiftCalendarDateKey(todayKey, -1)!!
        // صباح اليوم التقويمي التالي قبل 14:01 = اليوم الفندقي الحالي.
        val nextMorning = HotelTimeEngine.formatIso(
            HotelTimeEngine.hotelDayEnd(now) - 13L * 3600 * 1000
        )
        // قبل بداية اليوم الفندقي الحالي = يوم سابق ولو شارك التاريخ.
        val beforeStart = HotelTimeEngine.formatIso(
            HotelTimeEngine.hotelDayStart(now) - 5L * 3600 * 1000
        )
        val today = todayHotelDayPayments(
            listOf(
                Payment(id = 1, amount = 1000.0, paymentDate = nextMorning, hotelDayKey = ""),
                Payment(id = 2, amount = 2000.0, paymentDate = beforeStart),
                // المفتاح المخزّن يغلب وقت التسجيل.
                Payment(
                    id = 3, amount = 4000.0,
                    paymentDate = HotelTimeEngine.formatIso(now),
                    hotelDayKey = previousKey
                )
            ),
            todayKey
        )
        assertEquals(listOf(1L), today.map { it.id })
        assertEquals(1000.0, today.sumOf { it.amount }, 0.001)
    }

    @Test
    fun `history date range classifies by resolved hotel day`() {
        val from = HotelTimeEngine.atHotelTime(2026, 12, 24, 14, 1)
        val state = PaymentHistoryUiState(
            payments = listOf(
                // 01:00 صباح 25 = اليوم الفندقي 24.
                Payment(id = 1, amount = 1000.0, paymentDate = "2026-12-25 01:00"),
                // 09:00 صباح 24 = اليوم الفندقي 23.
                Payment(id = 2, amount = 2000.0, paymentDate = "2026-12-24 09:00"),
                // مفتاح مخزّن داخل النطاق يغلب وقت تسجيل خارجه.
                Payment(
                    id = 3, amount = 4000.0, paymentDate = "2026-12-26 15:00",
                    hotelDayKey = "2026-12-24"
                ),
                Payment(
                    id = 4, amount = 8000.0, paymentDate = "2026-12-24 15:00",
                    hotelDayKey = "2026-12-25"
                )
            ),
            fromDate = from,
            toDate = HotelTimeEngine.hotelDayEnd(from) - 1L
        )
        assertEquals(setOf(1L, 3L), state.visible.map { it.id }.toSet())
        assertEquals(5000.0, state.totalAmount, 0.001)
    }

    @Test
    fun `void button only for counted payments of current hotel day`() {
        val todayKey = HotelTimeEngine.currentHotelDayKey()
        val previousKey = HotelTimeEngine.shiftCalendarDateKey(todayKey, -1)!!
        val state = PaymentHistoryUiState(canVoidPayments = true)

        assertTrue(state.canVoidPayment(
            Payment(id = 1, amount = 7000.0, hotelDayKey = todayKey), todayKey
        ))
        assertFalse(state.canVoidPayment(
            Payment(id = 2, amount = 7000.0, hotelDayKey = previousKey), todayKey
        ))
        assertFalse(state.canVoidPayment(
            Payment(id = 3, amount = 7000.0, hotelDayKey = todayKey,
                isPendingBalance = true), todayKey
        ))
        assertFalse(PaymentHistoryUiState(canVoidPayments = false).canVoidPayment(
            Payment(id = 4, amount = 7000.0, hotelDayKey = todayKey), todayKey
        ))
    }
}
