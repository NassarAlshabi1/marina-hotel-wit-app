package com.marina.marina.domain.util

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Test

/**
 * متجهات ثابتة مولدة من صيغ Dart في `lib/utils/id.dart`
 * (`Uuid.v5(Namespace.url, name)`) — لا من تنفيذ Kotlin نفسه، حتى
 * يكشف أي انحراف لاحق في الاسم أو الـnamespace أو التطبيع.
 */
class IdGenDartParityTest {

    @Test
    fun bookingNightUuidMatchesDartVectors() {
        assertEquals(
            "2c437819-4488-59fa-895b-735936dbc29e",
            IdGen.bookingNightUuid(
                "123e4567-e89b-12d3-a456-426614174000",
                "2026-12-26"
            )
        )
        assertEquals(
            "4f19b2d2-a36e-544e-aa83-7a186ab9b6a5",
            IdGen.bookingNightUuid(
                "ABCDEF01-2345-6789-ABCD-EF0123456789",
                "2027-01-01"
            )
        )
        // التطبيع نفسه: الشرطات وحالة الأحرف والمسافات لا تغير الهوية.
        assertEquals(
            IdGen.bookingNightUuid("123e4567e89b12d3a456426614174000", "2026-12-26"),
            IdGen.bookingNightUuid(" 123E4567-E89B-12D3-A456-426614174000 ", " 2026-12-26 ")
        )
        assertNotEquals(
            IdGen.bookingNightUuid("123e4567-e89b-12d3-a456-426614174000", "2026-12-26"),
            IdGen.bookingNightUuid("123e4567-e89b-12d3-a456-426614174000", "2026-12-27")
        )
    }

    @Test
    fun checkoutRefundUuidMatchesDartVectorsAndGenerations() {
        assertEquals(
            "5418d20b-47cd-5214-b2ae-5d3cb673b8d4",
            IdGen.checkoutRefundUuid("123e4567-e89b-12d3-a456-426614174000")
        )
        assertEquals(
            "aa0fa738-b3ea-5467-8609-9faef0f39d18",
            IdGen.checkoutRefundUuid(
                "123e4567-e89b-12d3-a456-426614174000",
                generation = 1
            )
        )
        assertEquals(
            "83cbd61f-fd4c-5173-9cb5-30be9ef16319",
            IdGen.checkoutRefundUuid(
                "ABCDEF01-2345-6789-ABCD-EF0123456789",
                generation = 2
            )
        )
        assertEquals(
            "123e4567e89b12d3a456426614174000",
            IdGen.normalizeUuid(" 123E4567-E89B-12D3-A456-426614174000 ")
        )
    }
}
