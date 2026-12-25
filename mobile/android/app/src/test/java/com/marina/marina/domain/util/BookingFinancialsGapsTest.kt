package com.marina.marina.domain.util

import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.BookingNight
import com.marina.marina.domain.model.Payment
import java.util.TimeZone
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * فجوات تغطية `BookingFinancials` غير المغطاة في [PaymentsCalculationTest]:
 * مدفوع «اليوم» عند حدّ 14:01، حارس الخصم القديم، الزيادات، مشبك الخصم،
 * الرصيد المعلّق/آخر دفعة، `stayBalance`، التمديد، ردّ المغادرة المبكرة،
 * وسلامة دفتر الليالي مباشرة.
 */
class BookingFinancialsGapsTest {

    private fun millis(year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int = 0): Long =
        HotelTimeEngine.atHotelTime(year, month, day, hour, minute, second)

    private fun booking(
        checkin: String = "2026-09-01 14:01",
        checkout: String? = "2026-09-03 14:00",
        discount: Double = 0.0,
        discountType: String = "per_night",
        discountStartDate: String? = null,
        expectedNights: Int = 2
    ) = Booking(
        checkinDate = checkin, checkoutDate = checkout,
        discount = discount, discountType = discountType,
        discountStartDate = discountStartDate,
        calculatedNights = expectedNights, expectedNights = expectedNights
    )

    private fun night(
        sequence: Int,
        finalRate: Double,
        baseRate: Double = 5000.0,
        adjustment: Double = 0.0,
        nightlyRate: Double = finalRate
    ) = BookingNight(
        sequence = sequence, nightlyRate = nightlyRate, baseRate = baseRate,
        adjustment = adjustment, finalRate = finalRate
    )

    // لحظة الحساب: 09-03 14:00 — قبل حدّ 14:01 بدقيقة، فاليوم الفندقي 09-02.
    private val now: Long get() = millis(2026, 9, 3, 14, 0)

    // -------------------------------------------------------------------------
    // todayPaidAmount — حدّ 14:01 وتصنيف الدفعة بلا مفتاح مخزّن
    // -------------------------------------------------------------------------

    @Test
    fun `today paid resolves hotel day across the 1401 boundary`() {
        val payments = listOf(
            // 09-03 10:00 بلا مفتاح: تنتمي لليوم الفندقي 09-02 = اليوم.
            Payment(amount = 1000.0, paymentDate = "2026-09-03 10:00"),
            // 09-02 10:00 بلا مفتاح: يومها الفندقي 09-01 — ليست اليوم
            // رغم أن تاريخها التقويمي يطابق مفتاح اليوم.
            Payment(amount = 2000.0, paymentDate = "2026-09-02 10:00"),
            // بعد حدّ 09-03: يوم فندقي قادم.
            Payment(amount = 4000.0, paymentDate = "2026-09-03 15:00"),
            // المفتاح المخزّن يغلب التاريخ.
            Payment(amount = 500.0, paymentDate = "2026-09-01 15:00", hotelDayKey = "2026-09-02"),
            // ملغاة ومعلّقة لا تدخلان «اليوم» ولا المدفوع.
            Payment(amount = 700.0, paymentDate = "2026-09-03 10:00", isVoided = true),
            Payment(amount = 900.0, paymentDate = "2026-09-03 10:00", isPendingBalance = true)
        )
        val summary = BookingFinancials.calculate(
            booking(), roomRate = 5000.0, payments = payments, nowMillis = now
        )
        assertEquals(1500.0, summary.todayPaidAmount, 0.001)
        assertEquals(7500.0, summary.paidAmount, 0.001)
    }

    @Test
    fun `today paid follows the calculation moment not the wall clock`() {
        val payments = listOf(
            Payment(amount = 1000.0, paymentDate = "2026-09-03 10:00", hotelDayKey = "2026-09-02")
        )
        // لحظة حساب في يوم فندقي لاحق: الدفعة لم تعد «اليوم».
        val later = BookingFinancials.calculate(
            booking(), roomRate = 5000.0, payments = payments,
            nowMillis = millis(2026, 9, 4, 15, 0)
        )
        assertEquals(0.0, later.todayPaidAmount, 0.001)
        assertEquals(1000.0, later.paidAmount, 0.001)
    }

    // -------------------------------------------------------------------------
    // حارس الخصم القديم + الزيادات في دفتر نظيف
    // -------------------------------------------------------------------------

    @Test
    fun `legacy ledger discount without base rates is zeroed`() {
        // تعديل سالب بلا أي سعر أساس والحجز بلا خصم: بقايا قديمة تُصفَّر
        // في العرض، والإجمالي يبقى مجموع الأسعار النهائية كما هو.
        val summary = BookingFinancials.calculate(
            booking(), roomRate = 5000.0, payments = emptyList(),
            nights = listOf(
                night(1, finalRate = 5000.0, baseRate = 0.0, adjustment = -1000.0),
                night(2, finalRate = 5000.0, baseRate = 0.0, adjustment = -1000.0)
            ),
            nowMillis = now
        )
        assertTrue(summary.nightsAreClean)
        assertEquals(10000.0, summary.totalAmount, 0.001)
        assertEquals(0.0, summary.totalDiscount, 0.001)
        assertEquals(0, summary.discountedNights)
        assertEquals(2, summary.normalNights)
    }

    @Test
    fun `legacy ledger discount with final equal to base is zeroed`() {
        val summary = BookingFinancials.calculate(
            booking(), roomRate = 5000.0, payments = emptyList(),
            nights = listOf(
                night(1, finalRate = 5000.0, baseRate = 5000.0, adjustment = -1000.0),
                night(2, finalRate = 5000.0, baseRate = 5000.0, adjustment = -1000.0)
            ),
            nowMillis = now
        )
        assertEquals(0.0, summary.totalDiscount, 0.001)
        assertEquals(0, summary.discountedNights)
        assertEquals(2, summary.normalNights)
    }

    @Test
    fun `surcharge nights counted in clean ledger breakdown`() {
        val summary = BookingFinancials.calculate(
            booking(), roomRate = 5000.0, payments = emptyList(),
            nights = listOf(
                night(1, finalRate = 6000.0, adjustment = 1000.0),
                night(2, finalRate = 6000.0, adjustment = 1000.0)
            ),
            nowMillis = now
        )
        assertEquals(12000.0, summary.totalAmount, 0.001)
        assertEquals(2, summary.surchargeNights)
        assertEquals(2000.0, summary.totalSurcharge, 0.001)
        assertEquals(0, summary.discountedNights)
        assertEquals(0, summary.normalNights)
    }

    // -------------------------------------------------------------------------
    // مشبك الخصم + الرصيد المعلّق + آخر دفعة
    // -------------------------------------------------------------------------

    @Test
    fun `total discount larger than the bill clamps to one riyal per night`() {
        // قرار المالك: الخصم الكلي لا يصنع ليالٍ مجانية — ليلتان
        // بسعر 5000 وخصم 15000 ← مستحق ريال لكل ليلة = 2 لا صفر.
        val summary = BookingFinancials.calculate(
            booking(discount = 15000.0, discountType = "total"),
            roomRate = 5000.0,
            payments = listOf(Payment(amount = 1000.0, paymentDate = "2026-09-02 15:00")),
            nowMillis = now
        )
        assertEquals(2.0, summary.totalAmount, 0.001)
        assertEquals(-998.0, summary.remainingAmount, 0.001)
        assertTrue(summary.isFullyPaid)
        // فائض مدفوع فوق المستحق: النسبة تتجاوز 100 بلا انفجار قسمة.
        assertEquals(50000.0, summary.paidPercentage, 0.001)
    }

    @Test
    fun `per night discount larger than the rate never bills negative`() {
        val summary = BookingFinancials.calculate(
            booking(discount = 7000.0, discountType = "per_night", discountStartDate = "2026-09-01"),
            roomRate = 5000.0, payments = emptyList(), nowMillis = now
        )
        assertEquals(0.0, summary.nightTotal, 0.001)
        assertEquals(0.0, summary.totalAmount, 0.001)
        assertEquals(2, summary.discountedNights)
        assertEquals(0, summary.normalNights)
    }

    @Test
    fun `pending balance excluded and last payment skips voided and pending`() {
        val payments = listOf(
            Payment(amount = 1000.0, paymentDate = "2026-09-02 15:00"),
            Payment(amount = 5000.0, paymentDate = "2026-09-03 12:00", isVoided = true),
            Payment(amount = 3000.0, paymentDate = "2026-09-03 13:00", isPendingBalance = true)
        )
        val summary = BookingFinancials.calculate(
            booking(), roomRate = 5000.0, payments = payments, nowMillis = now
        )
        assertEquals(1000.0, summary.paidAmount, 0.001)
        assertEquals(9000.0, summary.remainingAmount, 0.001)
        assertEquals(1000.0, summary.lastPayment?.amount ?: -1.0, 0.001)
        assertEquals(10.0, summary.paidPercentage, 0.001)
    }

    @Test
    fun `last payment follows hotel day not calendar date`() {
        // دفعة 2026-12-25 01:00 تنتمي لليوم الفندقي 2026-12-24:
        // هي آخر دفعة في يومها، لكنها لا تتقدم دفعة اليوم الفندقي
        // 2026-12-25، والمفتاح المخزّن يغلب تاريخ التسجيل.
        val earlyMorning = Payment(
            id = 2, amount = 12000.0, paymentDate = "2026-12-25 01:00"
        )
        val sameHotelDay = Payment(
            id = 1, amount = 5000.0, paymentDate = "2026-12-24 16:00"
        )
        assertEquals(
            12000.0,
            BookingFinancials.lastPaymentByHotelDay(listOf(sameHotelDay, earlyMorning))
                ?.amount ?: -1.0,
            0.001
        )
        assertEquals(
            "2026-12-24",
            HotelTimeEngine.resolvePaymentHotelDayKey(
                earlyMorning.hotelDayKey, earlyMorning.paymentDate
            )
        )

        val nextHotelDay = Payment(
            id = 3, amount = 7000.0, paymentDate = "2026-12-25 15:00"
        )
        val storedKeyWins = Payment(
            id = 4, amount = 9000.0, paymentDate = "2026-12-26 01:00",
            hotelDayKey = "2026-12-24"
        )
        assertEquals(
            7000.0,
            BookingFinancials.lastPaymentByHotelDay(
                listOf(earlyMorning, nextHotelDay, storedKeyWins)
            )?.amount ?: -1.0,
            0.001
        )
    }

    // -------------------------------------------------------------------------
    // validateNightsIntegrity مباشرة
    // -------------------------------------------------------------------------

    @Test
    fun `ledger integrity edge cases`() {
        assertFalse(BookingFinancials.validateNightsIntegrity(emptyList(), 2))
        // تسلسل يبدأ من صفر ليس 1..n.
        assertFalse(
            BookingFinancials.validateNightsIntegrity(
                listOf(night(0, 5000.0), night(1, 5000.0)), 2
            )
        )
        // ترتيب الإدخال لا يهم ما دام التسلسل كاملاً.
        assertTrue(
            BookingFinancials.validateNightsIntegrity(
                listOf(night(2, 5000.0), night(1, 5000.0)), 2
            )
        )
        // finalRate صفري يسقط إلى nightlyRate الموجب فيبقى الدفتر نظيفاً.
        assertTrue(
            BookingFinancials.validateNightsIntegrity(
                listOf(night(1, finalRate = 0.0, nightlyRate = 5000.0)), 1
            )
        )
        // كلاهما صفري: دفتر قذر.
        assertFalse(
            BookingFinancials.validateNightsIntegrity(
                listOf(night(1, finalRate = 0.0, nightlyRate = 0.0)), 1
            )
        )
    }

    // -------------------------------------------------------------------------
    // stayBalance — ليالٍ مدفوعة ومغادرة تلقائية بمنطقة الفندق
    // -------------------------------------------------------------------------

    @Test
    fun `stay balance floors paid nights and flags extension past planned checkout`() {
        val stay = booking(checkin = "2026-09-01 15:00", checkout = "2026-09-03 14:00")

        val twoNights = BookingFinancials.stayBalance(stay, roomRate = 5000.0, paidAmount = 14999.0)
        assertEquals(2, twoNights.totalPaidNights)
        assertEquals(millis(2026, 9, 3, 12, 0), twoNights.autoCheckoutMillis)
        assertFalse(twoNights.isAutoExtended)

        val threeNights = BookingFinancials.stayBalance(stay, roomRate = 5000.0, paidAmount = 15000.0)
        assertEquals(3, threeNights.totalPaidNights)
        assertEquals(millis(2026, 9, 4, 12, 0), threeNights.autoCheckoutMillis)
        assertTrue(threeNights.isAutoExtended)

        // أقل من ليلة كاملة: صفر ليالٍ مدفوعة والمغادرة يوم الدخول نفسه.
        val partial = BookingFinancials.stayBalance(stay, roomRate = 5000.0, paidAmount = 4999.0)
        assertEquals(0, partial.totalPaidNights)
        assertEquals(millis(2026, 9, 1, 12, 0), partial.autoCheckoutMillis)
        assertFalse(partial.isAutoExtended)
    }

    @Test
    fun `stay balance guards and device timezone independence`() {
        val stay = booking(checkin = "2026-09-01 15:00", checkout = "2026-09-03 14:00")
        assertEquals(
            BookingFinancials.StayBalance(0, null, false),
            BookingFinancials.stayBalance(stay, roomRate = 0.0, paidAmount = 10000.0)
        )
        assertEquals(
            BookingFinancials.StayBalance(0, null, false),
            BookingFinancials.stayBalance(stay, roomRate = 5000.0, paidAmount = 0.0)
        )
        assertEquals(
            BookingFinancials.StayBalance(0, null, false),
            BookingFinancials.stayBalance(booking(checkin = ""), roomRate = 5000.0, paidAmount = 10000.0)
        )

        // منطقة جهاز بعيدة (UTC+14) لا تزحزح تاريخ المغادرة التلقائية:
        // الحساب بمنطقة الفندق Asia/Aden حصراً.
        val original = TimeZone.getDefault()
        try {
            TimeZone.setDefault(TimeZone.getTimeZone("Pacific/Kiritimati"))
            val balance = BookingFinancials.stayBalance(stay, roomRate = 5000.0, paidAmount = 10000.0)
            assertEquals(millis(2026, 9, 3, 12, 0), balance.autoCheckoutMillis)
        } finally {
            TimeZone.setDefault(original)
        }
    }

    // -------------------------------------------------------------------------
    // isExtendedStayActive — حدود المخطط والمتوقع
    // -------------------------------------------------------------------------

    @Test
    fun `extended stay boundaries`() {
        val stay = booking(expectedNights = 2)
        // عند لحظة المغادرة المخططة تماماً: لا تجاوز بعد.
        assertFalse(BookingFinancials.isExtendedStayActive(stay, nowMillis = millis(2026, 9, 3, 14, 0)))
        // ثانية واحدة بعدها: تجاوز ولو لم تكتمل ليلة جديدة.
        assertTrue(BookingFinancials.isExtendedStayActive(stay, nowMillis = millis(2026, 9, 3, 14, 0, 1)))
        // داخل الإقامة المتوقعة: لا تمديد.
        assertFalse(BookingFinancials.isExtendedStayActive(stay, nowMillis = millis(2026, 9, 2, 15, 0)))
        // تجاوز الليالي المتوقعة قبل المغادرة المخططة البعيدة: تمديد.
        val shortExpectation = booking(checkout = "2026-09-10 14:00", expectedNights = 1)
        assertTrue(
            BookingFinancials.isExtendedStayActive(shortExpectation, nowMillis = millis(2026, 9, 2, 15, 0))
        )
        // دخول غير قابل للتحليل: لا تمديد.
        assertFalse(BookingFinancials.isExtendedStayActive(booking(checkin = ""), nowMillis = now))
    }

    // -------------------------------------------------------------------------
    // earlyCheckout — مشبك الردّ وحدود الإلغاء وتكلفة الدفتر
    // -------------------------------------------------------------------------

    @Test
    fun `early checkout refund clamps at zero and vanishes at planned checkout`() {
        val stay = booking(checkout = "2026-09-04 14:00", expectedNights = 3)
        // مدفوع أقل من تكلفة الليلة المستهلكة: لا ردّ سالب.
        val underpaid = BookingFinancials.earlyCheckout(
            stay, roomRate = 5000.0, paidAmount = 3000.0, nowMillis = millis(2026, 9, 2, 14, 0)
        )!!
        assertEquals(1, underpaid.actualNights)
        assertEquals(2, underpaid.unusedNights)
        assertEquals(0.0, underpaid.refundAmount, 0.001)

        // عند المغادرة المخططة أو بعدها لا «مبكرة» أصلاً.
        assertNull(
            BookingFinancials.earlyCheckout(
                stay, roomRate = 5000.0, paidAmount = 15000.0, nowMillis = millis(2026, 9, 4, 14, 0)
            )
        )
        assertNull(
            BookingFinancials.earlyCheckout(
                stay, roomRate = 5000.0, paidAmount = 15000.0, nowMillis = millis(2026, 9, 5, 14, 0)
            )
        )
        // بلا مغادرة مخططة قابلة للتحليل: لا حساب.
        assertNull(
            BookingFinancials.earlyCheckout(
                booking(checkout = null), roomRate = 5000.0, paidAmount = 15000.0, nowMillis = now
            )
        )
    }

    @Test
    fun `early checkout costs consumed nights from the ledger when present`() {
        val stay = booking(checkout = "2026-09-04 14:00", expectedNights = 3)
        val ledger = listOf(
            night(1, finalRate = 4000.0, adjustment = -1000.0),
            night(2, finalRate = 4000.0, adjustment = -1000.0),
            night(3, finalRate = 4000.0, adjustment = -1000.0)
        )
        val early = BookingFinancials.earlyCheckout(
            stay, roomRate = 5000.0, paidAmount = 15000.0, nights = ledger,
            nowMillis = millis(2026, 9, 2, 14, 0)
        )!!
        // ليلة مستهلكة واحدة بسعرها المخفّض من الدفتر لا بسعر الغرفة.
        assertEquals(4000.0, early.actualNightsCost, 0.001)
        assertEquals(11000.0, early.refundAmount, 0.001)
    }

    // -------------------------------------------------------------------------
    // cleanAndFormatPhone — بقية الفروع
    // -------------------------------------------------------------------------

    @Test
    fun `phone normalization remaining branches`() {
        assertEquals("", BookingFinancials.cleanAndFormatPhone(""))
        assertEquals("", BookingFinancials.cleanAndFormatPhone("لا أرقام"))
        assertEquals("967734587456", BookingFinancials.cleanAndFormatPhone("00967734587456"))
        assertEquals("966512345678", BookingFinancials.cleanAndFormatPhone("+966 512 345 678"))
        assertEquals("966512345678", BookingFinancials.cleanAndFormatPhone("512345678"))
        assertEquals("967734587456", BookingFinancials.cleanAndFormatPhone("0734-587 456"))
        assertEquals("96712345", BookingFinancials.cleanAndFormatPhone("12345"))
    }
}
