package com.marina.marina.domain.model

import org.junit.Assert.assertEquals
import org.junit.Test

class UserReceiptSummariesTest {

    private fun payment(
        uuid: String,
        name: String,
        amount: Double,
        userId: Long? = null,
        userUuid: String? = null,
        cloudId: String? = null,
        hotelDayKey: String? = "2026-12-21",
        paymentDate: String = "2026-12-21T20:00:00",
        voided: Boolean = false,
        pending: Boolean = false
    ) = Payment(
        amount = amount,
        paymentDate = paymentDate,
        paymentMethod = "cash",
        revenueType = "room",
        hotelDayKey = hotelDayKey,
        isVoided = voided,
        isPendingBalance = pending,
        receivedByName = name,
        receivedByUserId = userId,
        receivedByUserUuid = userUuid,
        receivedByCloudId = cloudId,
        localUuid = uuid
    )

    @Test
    fun everyReceiverForHotelDayWithWholeRiyals() {
        val summaries = paymentUserHotelDaySummaries(
            payments = listOf(
                payment("p1", "محمد احمد", 12000.0, userUuid = "user-mohamed"),
                // نفس المستخدم من جهاز آخر: بلا معرف رقمي محلي هنا.
                payment("p2", "محمد احمد", 8000.0, cloudId = "user-mohamed"),
                payment("p3", "احمد الحضرمي", 50000.0, userId = 7L),
                payment("p4", "محمد احمد", 999.0, userUuid = "user-mohamed", voided = true),
                payment("p5", "احمد الحضرمي", 888.0, userId = 7L, pending = true),
                // صف إرثي بلا مفتاح: 01:00 قبل حد 14:01 = اليوم الفندقي السابق.
                payment(
                    "p6", "احمد الحضرمي", 777.0, userId = 7L,
                    hotelDayKey = null, paymentDate = "2026-12-21T01:00:00"
                ),
                payment(
                    "p7", "احمد الحضرمي", 100.9, userId = 7L,
                    hotelDayKey = null, paymentDate = "2026-12-21T15:00:00"
                )
            ),
            hotelDayKey = "2026-12-21"
        )
        assertEquals(2, summaries.size)
        assertEquals("احمد الحضرمي", summaries[0].userName)
        assertEquals(50100.0, summaries[0].totalAmount, 0.001)
        assertEquals(2, summaries[0].paymentCount)
        assertEquals("محمد احمد", summaries[1].userName)
        assertEquals(20000.0, summaries[1].totalAmount, 0.001)
        assertEquals(2, summaries[1].paymentCount)
        assertEquals(70100.0, summaries.sumOf { it.totalAmount }, 0.001)
    }
}
