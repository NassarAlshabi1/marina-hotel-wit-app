package com.marina.marina.domain.util

import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.BookingNight
import com.marina.marina.domain.model.BookingPriceAdjustment
import com.marina.marina.domain.model.Payment
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * مجموعة الحسابات: صفر حقيقي، ليالٍ مدفوعة بالسعر الفعلي/الحدي،
 * مغادرة بالخصم الكلي، تفاوض موقّع، تمديد حدي، خصم بلا كسور،
 * إلغاء اليوم الفندقي المحلول، رصيد تراكمي دائن — وقيد المالك:
 * لا كسور عشرية في أي مبلغ/نسبة/متوسط/توزيع.
 */
class BookingFinancialsAccountsTest {

    private fun millis(year: Int, month: Int, day: Int, hour: Int, minute: Int): Long =
        HotelTimeEngine.atHotelTime(year, month, day, hour, minute)

    private fun booking(
        checkin: String = "2026-09-01 14:01",
        checkout: String? = "2026-09-06 14:00",
        discount: Double = 0.0,
        discountType: String = "per_night",
        discountStartDate: String? = null,
        expectedNights: Int = 5
    ) = Booking(
        checkinDate = checkin,
        checkoutDate = checkout,
        discount = discount,
        discountType = discountType,
        discountStartDate = discountStartDate,
        calculatedNights = expectedNights,
        expectedNights = expectedNights,
        status = "نشط"
    )

    private fun night(
        sequence: Int,
        finalRate: Double,
        baseRate: Double = 10_000.0,
        adjustment: Double = finalRate - baseRate,
        nightlyRate: Double = finalRate
    ) = BookingNight(
        sequence = sequence,
        nightlyRate = nightlyRate,
        baseRate = baseRate,
        adjustment = adjustment,
        finalRate = finalRate
    )

    // (1) ليلة صفرية حقيقية لا تفسد الدفتر: 5 ليالٍ بسعر 10000،
    // ليلتان بخصم 100% ← الإجمالي 30000 لا 50000 بصيغة تجهل التعديلات.
    @Test
    fun genuineZeroNightsKeepLedgerAndSumZero() {
        val nights = listOf(
            night(1, 10_000.0),
            night(2, 10_000.0),
            night(3, 0.0, adjustment = -10_000.0, nightlyRate = 10_000.0),
            night(4, 10_000.0),
            night(5, 0.0, adjustment = -10_000.0, nightlyRate = 10_000.0)
        )
        val summary = BookingFinancials.calculate(
            booking(), roomRate = 10_000.0, payments = emptyList(),
            nights = nights, nowMillis = millis(2026, 9, 6, 14, 0)
        )
        assertTrue(summary.nightsAreClean)
        assertEquals(5, summary.actualNights)
        assertEquals(30_000.0, summary.nightTotal, 0.0)
        assertEquals(30_000.0, summary.totalAmount, 0.0)
        assertEquals(2, summary.discountedNights)
        assertEquals(20_000.0, summary.totalDiscount, 0.0)
        assertEquals(6_000.0, summary.effectiveNightlyRate, 0.0)

        // صفر غير مضبوط (بلا تعديل يغطي الأساس) يسقط إلى nightlyRate.
        val unset = night(1, 0.0, adjustment = 0.0, nightlyRate = 10_000.0)
        assertFalse(BookingFinancials.isGenuineZeroRate(unset))
        assertEquals(10_000.0, BookingFinancials.effectiveNightRate(unset), 0.0)
        assertTrue(BookingFinancials.validateNightsIntegrity(listOf(unset), 1))

        // صفر بلا أي سعر: دفتر قذر كما كان.
        val empty = night(1, 0.0, baseRate = 0.0, adjustment = 0.0, nightlyRate = 0.0)
        assertFalse(BookingFinancials.validateNightsIntegrity(listOf(empty), 1))

        // المردود المبكر يحسب الليلة الصفرية صفراً: مستهلك 10000+0،
        // مدفوع 15000 ← مردود 5000 لا صفر.
        val early = BookingFinancials.earlyCheckout(
            booking(checkout = "2026-09-04 14:00", expectedNights = 3),
            roomRate = 10_000.0, paidAmount = 15_000.0,
            nights = listOf(
                night(1, 10_000.0),
                night(2, 0.0, adjustment = -10_000.0, nightlyRate = 10_000.0),
                night(3, 10_000.0)
            ),
            nowMillis = millis(2026, 9, 3, 14, 0)
        )!!
        assertEquals(10_000.0, early.actualNightsCost, 0.0)
        assertEquals(5_000.0, early.refundAmount, 0.0)
    }

    // (2) الليالي المدفوعة بسعر كل ليلة الفعلي ثم الحدي المستقبلي،
    // وحدّ 14:01 للدخول الصباحي.
    @Test
    fun stayBalanceUsesLedgerRatesThenFutureRateAndMorningCutoff() {
        val stay = booking(
            checkout = "2026-09-03 14:00", expectedNights = 2
        )
        val ledger = listOf(night(1, 4_000.0), night(2, 10_000.0))
        val now = millis(2026, 9, 3, 14, 0)

        // مدفوع 8000: ليلة 4000 كاملة والثانية 10000 ناقصة ← 1
        // (القسمة على الخام 10000 كانت تعطي صفراً).
        val one = BookingFinancials.stayBalance(
            stay, 10_000.0, 8_000.0, nowMillis = now, nights = ledger
        )
        assertEquals(1, one.totalPaidNights)
        assertEquals(millis(2026, 9, 2, 12, 0), one.autoCheckoutMillis)

        // 14000 = 4000+10000 ← ليلتان؛ 24000 تضيف مستقبلية 10000 ← 3.
        assertEquals(
            2,
            BookingFinancials.stayBalance(
                stay, 10_000.0, 14_000.0, nowMillis = now, nights = ledger
            ).totalPaidNights
        )
        val three = BookingFinancials.stayBalance(
            stay, 10_000.0, 24_000.0, nowMillis = now, nights = ledger
        )
        assertEquals(3, three.totalPaidNights)
        assertEquals(millis(2026, 9, 4, 12, 0), three.autoCheckoutMillis)
        assertTrue(three.isAutoExtended)

        // زيادة دفترية: مدفوع 10000 لا يكمل ليلة 12000 ← صفر.
        val surchargeLedger = listOf(night(1, 12_000.0), night(2, 12_000.0))
        assertEquals(
            0,
            BookingFinancials.stayBalance(
                stay, 10_000.0, 10_000.0, nowMillis = now, nights = surchargeLedger
            ).totalPaidNights
        )
        assertEquals(
            1,
            BookingFinancials.stayBalance(
                stay, 10_000.0, 12_000.0, nowMillis = now, nights = surchargeLedger
            ).totalPaidNights
        )

        // خصم ليلي بلا دفتر: 10000-6000=4000/ليلة، مدفوع 8000 ← ليلتان.
        val discounted = booking(
            checkout = "2026-09-03 14:00", discount = 6_000.0,
            discountStartDate = "2026-09-01", expectedNights = 2
        )
        assertEquals(
            2,
            BookingFinancials.stayBalance(
                discounted, 10_000.0, 8_000.0, nowMillis = now
            ).totalPaidNights
        )

        // خصم كلي 10000 على ليلتين 10000: صافي 5000/ليلة،
        // مدفوع 10000 ← ليلتان، و20000 ← ثالثة بالمستقبلي 10000.
        val totalDiscount = booking(
            checkout = "2026-09-03 14:00", discount = 10_000.0,
            discountType = "total", expectedNights = 2
        )
        val plainLedger = listOf(night(1, 10_000.0), night(2, 10_000.0))
        assertEquals(
            2,
            BookingFinancials.stayBalance(
                totalDiscount, 10_000.0, 10_000.0,
                nowMillis = now, nights = plainLedger
            ).totalPaidNights
        )
        assertEquals(
            3,
            BookingFinancials.stayBalance(
                totalDiscount, 10_000.0, 20_000.0,
                nowMillis = now, nights = plainLedger
            ).totalPaidNights
        )

        // دخول صباحي 2026-09-01 10:00: يومه الفندقي 2026-08-31،
        // ليلة مدفوعة واحدة مغادرتها التلقائية 2026-09-01 ظهراً.
        val morning = booking(
            checkin = "2026-09-01 10:00",
            checkout = "2026-09-02 14:00",
            expectedNights = 1
        )
        val morningOne = BookingFinancials.stayBalance(
            morning, 10_000.0, 10_000.0,
            nowMillis = millis(2026, 9, 1, 12, 0)
        )
        assertEquals(1, morningOne.totalPaidNights)
        assertEquals(millis(2026, 9, 1, 12, 0), morningOne.autoCheckoutMillis)
        assertFalse(morningOne.isAutoExtended)
        val morningTwo = BookingFinancials.stayBalance(
            morning, 10_000.0, 20_000.0,
            nowMillis = millis(2026, 9, 1, 12, 0)
        )
        assertEquals(2, morningTwo.totalPaidNights)
        assertEquals(millis(2026, 9, 2, 12, 0), morningTwo.autoCheckoutMillis)
    }

    // (3) حوار المغادرة يستخدم متبقي الملخص شاملاً الخصم الكلي:
    // دفتر 20000 وخصم كلي 5000 ومدفوع 16000 ← متبقٍّ -1000 لا تحذير،
    // ومدفوع 12000 ← متبقٍّ 3000 لا 8000.
    @Test
    fun checkoutRemainingIncludesTotalDiscount() {
        val stay = booking(
            checkout = "2026-09-03 14:00", discount = 5_000.0,
            discountType = "total", expectedNights = 2
        )
        val ledger = listOf(night(1, 10_000.0), night(2, 10_000.0))
        val now = millis(2026, 9, 3, 14, 0)
        val overpaid = BookingFinancials.calculate(
            stay, 10_000.0,
            payments = listOf(Payment(amount = 16_000.0, paymentDate = "2026-09-02 15:00")),
            nights = ledger, nowMillis = now
        )
        assertEquals(15_000.0, overpaid.totalAmount, 0.0)
        assertEquals(-1_000.0, overpaid.remainingAmount, 0.0)
        assertFalse(overpaid.remainingAmount > 0)

        val underpaid = BookingFinancials.calculate(
            stay, 10_000.0,
            payments = listOf(Payment(amount = 12_000.0, paymentDate = "2026-09-02 15:00")),
            nights = ledger, nowMillis = now
        )
        assertEquals(3_000.0, underpaid.remainingAmount, 0.0)
    }

    // (4) معاينة التفاوض بالفعلي الصافي والرصيد الموقّع.
    @Test
    fun negotiatedPreviewUsesEffectiveRateAndSignedBalance() {
        val preview = BookingFinancials.negotiatedRatePreview(
            stayTotal = 15_000.0, nightsCount = 2,
            remaining = 3_000.0, amount = 5_000.0,
            increasePerNight = 500
        )
        assertEquals(7_500.0, preview.currentEffectiveRate, 0.0)
        assertEquals(8_000.0, preview.newEffectiveRate, 0.0)
        assertEquals(16_000.0, preview.newStayTotal, 0.0)
        assertEquals(-1_000.0, preview.remainingAfter, 0.0)
    }

    // (5) التمديد بالحدي المستقبلي لا المتوسط.
    @Test
    fun extensionNightsUseMarginalFutureRateNotAverage() {
        val stay = booking(checkout = "2026-09-03 14:00", expectedNights = 2)
        val ledger = listOf(night(1, 4_000.0), night(2, 10_000.0))
        val summary = BookingFinancials.calculate(
            stay, 10_000.0, emptyList(), nights = ledger,
            nowMillis = millis(2026, 9, 3, 14, 0)
        )
        assertEquals(7_000.0, summary.effectiveNightlyRate, 0.0)
        assertEquals(10_000.0, summary.futureNightlyRate, 0.0)

        // فائض 8000: بالمتوسط 7000 ليلتان، بالحدي 10000 ليلة واحدة.
        assertEquals(
            1,
            BookingFinancials.extensionNightsForSurplus(
                stay, 10_000.0, ledger, startNightIndex = 2, surplus = 8_000.0
            )
        )
        assertEquals(
            1,
            BookingFinancials.extensionNightsForSurplus(
                stay, 10_000.0, ledger, startNightIndex = 2, surplus = 10_000.0
            )
        )
        assertEquals(
            2,
            BookingFinancials.extensionNightsForSurplus(
                stay, 10_000.0, ledger, startNightIndex = 2, surplus = 10_001.0
            )
        )
        // ليلة قادمة صفرية (خصم 100% مستمر): لا عدد تمديد منتهٍ.
        val freeLedger = listOf(
            night(1, 0.0, adjustment = -10_000.0, nightlyRate = 10_000.0)
        )
        assertNull(
            BookingFinancials.extensionNightsForSurplus(
                stay, 10_000.0, freeLedger, startNightIndex = 1, surplus = 5_000.0
            )
        )
    }

    // (6) الخصم الإداري يرفض الكسور، والمخزّن صحيح دائماً.
    @Test
    fun adminDiscountRejectsFractionsAndStoresWhole() {
        assertFalse(BookingFinancials.isWholeAmount(100.5))
        assertFalse(BookingFinancials.isWholeAmount(0.1))
        assertTrue(BookingFinancials.isWholeAmount(100.0))
        assertTrue(BookingFinancials.isWholeAmount(0.0))

        // خصم ليلي قائم كسري 1000.4 يُقرَّب 1000 قبل التحويل:
        // 1000×5 ليالٍ + 500 إضافي = 5500 صحيح.
        val stay = booking(discount = 1_000.4)
        assertEquals(
            5_500.0,
            BookingFinancials.adminDiscountTotal(
                stay, additionalAmount = 500.0,
                nowMillis = millis(2026, 9, 6, 14, 0), nights = emptyList()
            ),
            0.0
        )
    }

    // (6ب) قاعدة «لا ليالٍ مجانية» على الخصم الإداري الكلي (قرار
    // المالك): السقف يبقي ريالاً واحداً على الأقل لكل ليلة.
    @Test
    fun adminDiscountCapKeepsOneRiyalPerNight() {
        val now = millis(2026, 9, 6, 14, 0)
        val equalNights = (1..5).map { night(it, 10_000.0) }

        // 5 ليالٍ × 10000 = 50000: السقف 49995، وعنده الصافي 5
        // يوزَّع ريالاً لكل ليلة؛ 49996 فوق السقف فيُرفض.
        val summary = BookingFinancials.calculate(
            booking(), roomRate = 10_000.0, payments = emptyList(),
            nights = equalNights, nowMillis = now
        )
        val cap = BookingFinancials.maxAdditionalAdminDiscount(summary, equalNights)
        assertEquals(49_995.0, cap, 0.0)
        assertTrue(49_996.0 > cap)
        assertEquals(
            listOf(1.0, 1.0, 1.0, 1.0, 1.0),
            BookingFinancials.distributeWholeAmount(
                summary.totalAmount - cap, equalNights.map { it.finalRate }
            )
        )

        // خصم كلي قائم 20000 (الصافي 30000): السقف الإضافي 29995
        // فيبلغ مجموع الخصم 49995 والصافي 5 لا صفراً.
        val discounted = BookingFinancials.calculate(
            booking(discount = 20_000.0, discountType = "total"),
            roomRate = 10_000.0, payments = emptyList(),
            nights = equalNights, nowMillis = now
        )
        assertEquals(30_000.0, discounted.totalAmount, 0.0)
        assertEquals(
            29_995.0,
            BookingFinancials.maxAdditionalAdminDiscount(discounted, equalNights),
            0.0
        )

        // المدفوع لا يغيّر سقف الليالي (حارس المتبقي مستقل):
        // مدفوع 40000 يبقي السقف 49995 والمتبقي وحده يقيّد الإدخال.
        val paid = BookingFinancials.calculate(
            booking(), roomRate = 10_000.0,
            payments = listOf(
                Payment(id = 1, amount = 40_000.0, paymentDate = "2026-09-03 15:00")
            ),
            nights = equalNights, nowMillis = now
        )
        assertEquals(10_000.0, paid.remainingAmount, 0.0)
        assertEquals(
            49_995.0,
            BookingFinancials.maxAdditionalAdminDiscount(paid, equalNights),
            0.0
        )

        // تقسيم نقل غير متساوٍ 8500×3 + 13500 = 39000: حدّ الصافي
        // ceil(39000÷8500)=5 فالسقف 38995، وعنده كل حصة ≥ ريال.
        val splitNights = listOf(
            night(1, 8_500.0, baseRate = 8_500.0),
            night(2, 8_500.0, baseRate = 8_500.0),
            night(3, 8_500.0, baseRate = 8_500.0),
            night(4, 13_500.0, baseRate = 13_500.0)
        )
        val split = BookingFinancials.calculate(
            booking(expectedNights = 4), roomRate = 13_500.0,
            payments = emptyList(), nights = splitNights,
            nowMillis = millis(2026, 9, 5, 14, 0)
        )
        assertEquals(39_000.0, split.totalAmount, 0.0)
        val splitCap = BookingFinancials.maxAdditionalAdminDiscount(split, splitNights)
        assertEquals(38_995.0, splitCap, 0.0)
        assertTrue(
            BookingFinancials.distributeWholeAmount(
                split.totalAmount - splitCap, splitNights.map { it.finalRate }
            ).all { it >= 1.0 }
        )

        // ليالٍ صفرية حقيقية قائمة أصلاً لا يصنعها الخصم الإداري:
        // 3 ليالٍ موجبة ×10000 وليالي صفرية، الصافي 30000 والسقف
        // 29997 (ريال لكل ليلة موجبة).
        val zeroNights = listOf(
            night(1, 10_000.0),
            night(2, 10_000.0),
            night(3, 0.0, adjustment = -10_000.0, nightlyRate = 10_000.0),
            night(4, 10_000.0),
            night(5, 0.0, adjustment = -10_000.0, nightlyRate = 10_000.0)
        )
        val zeroSummary = BookingFinancials.calculate(
            booking(), roomRate = 10_000.0, payments = emptyList(),
            nights = zeroNights, nowMillis = now
        )
        assertEquals(
            29_997.0,
            BookingFinancials.maxAdditionalAdminDiscount(zeroSummary, zeroNights),
            0.0
        )

        // ليلة واحدة بريال واحد: لا خصم إضافي إطلاقاً.
        val oneNight = listOf(night(1, 1.0, baseRate = 1.0))
        val oneSummary = BookingFinancials.calculate(
            booking(expectedNights = 1), roomRate = 1.0,
            payments = emptyList(), nights = oneNight,
            nowMillis = millis(2026, 9, 2, 14, 0)
        )
        assertEquals(
            0.0,
            BookingFinancials.maxAdditionalAdminDiscount(oneSummary, oneNight),
            0.0
        )
    }

    // (7) إلغاء دفعات اليوم بمفتاح اليوم الفندقي المحلول.
    @Test
    fun cancelTodayFilterUsesResolvedHotelDayKey() {
        val payments = listOf(
            // 09-03 10:00 بلا مفتاح ← يوم فندقي 09-02: تُلغى.
            Payment(id = 1, amount = 1_000.0, paymentDate = "2026-09-03 10:00"),
            // 09-02 10:00 بلا مفتاح ← يوم فندقي 09-01: لا تُلغى
            // رغم أن بادئة تاريخها التقويمي تطابق المفتاح.
            Payment(id = 2, amount = 2_000.0, paymentDate = "2026-09-02 10:00"),
            // مفتاح مخزّن يغلب التاريخ.
            Payment(
                id = 3, amount = 3_000.0, paymentDate = "2026-09-01 15:00",
                hotelDayKey = "2026-09-02"
            ),
            // بعد حدّ 09-03 ← يوم قادم.
            Payment(id = 4, amount = 4_000.0, paymentDate = "2026-09-03 15:00"),
            // ملغاة أصلاً لا تدخل.
            Payment(
                id = 5, amount = 5_000.0, paymentDate = "2026-09-03 10:00",
                isVoided = true
            )
        )
        val todays = BookingFinancials.paymentsForHotelDay(payments, "2026-09-02")
        assertEquals(listOf(1L, 3L), todays.map { it.id })
        assertEquals(4_000.0, todays.sumOf { it.amount }, 0.0)
    }

    // (8) رصيد تراكمي دائن: حوار فقط عند متبقٍّ موجب متجاوَز،
    // وبعده دفعات لاحقة بلا حوار ما دام الرصيد دائناً.
    @Test
    fun cumulativeCreditSuppressesSurplusDialogWhileInCredit() {
        assertTrue(BookingFinancials.shouldPromptForSurplus(5_000.0, 3_000.0))
        assertFalse(BookingFinancials.shouldPromptForSurplus(3_000.0, 3_000.0))
        assertFalse(BookingFinancials.shouldPromptForSurplus(5_000.0, 0.0))
        assertFalse(BookingFinancials.shouldPromptForSurplus(5_000.0, -2_000.0))
        assertFalse(
            BookingFinancials.shouldPromptForSurplus(
                5_000.0, 3_000.0, isPendingBalance = true
            )
        )
        // زر الرصيد التراكمي الصريح يقبل مباشرة بلا حوار.
        assertFalse(
            BookingFinancials.shouldPromptForSurplus(
                5_000.0, 3_000.0, isCumulativeBalance = true
            )
        )
        // اختيار التراكمي: متبقٍّ 3000 ودفعة 5000 ← دائن -2000،
        // ثم دفعة لاحقة 5000 ← -7000 وبلا حوار.
        val afterFirst = BookingFinancials.remainingAfterPayment(3_000.0, 5_000.0)
        assertEquals(-2_000.0, afterFirst, 0.0)
        assertFalse(BookingFinancials.shouldPromptForSurplus(5_000.0, afterFirst))
        assertEquals(
            -7_000.0,
            BookingFinancials.remainingAfterPayment(afterFirst, 5_000.0),
            0.0
        )
    }

    // قيد المالك: لا كسور — اقتطاع نحو الصفر كـDart، نسبة، متوسط، توزيع.
    @Test
    fun wholeRiyalTruncationPercentageAverageAndDistribution() {
        assertEquals(1_000.0, BookingFinancials.wholeAmount(1_000.5), 0.0)
        assertEquals(-1_000.0, BookingFinancials.wholeAmount(-1_000.5), 0.0)
        assertEquals(1_000.0, BookingFinancials.wholeAmount(1_000.4), 0.0)
        assertEquals(0.0, BookingFinancials.wholeAmount(-0.4), 0.0)

        // دفعات سريعة باقتطاع: 75% من 10001 = 7500، و50% = 5000.
        assertEquals(7_500.0, BookingFinancials.wholePercentage(10_001.0, 75), 0.0)
        assertEquals(2_500.0, BookingFinancials.wholePercentage(10_001.0, 25), 0.0)
        assertEquals(5_000.0, BookingFinancials.wholePercentage(10_001.0, 50), 0.0)

        // متوسط صحيح: 10000/3 = 3333.
        assertEquals(3_333.0, BookingFinancials.wholeAverage(10_000.0, 3), 0.0)

        // توزيع كلي بمجموع ثابت: 10000/3 و20000/3.
        val equal = BookingFinancials.distributeWholeAmount(
            10_000.0, listOf(1.0, 1.0, 1.0)
        )
        assertEquals(listOf(3_334.0, 3_333.0, 3_333.0), equal)
        assertEquals(10_000.0, equal.sum(), 0.0)
        val net = BookingFinancials.distributeWholeAmount(
            20_000.0, listOf(10_000.0, 10_000.0, 10_000.0)
        )
        assertEquals(listOf(6_667.0, 6_667.0, 6_666.0), net)
        assertEquals(20_000.0, net.sum(), 0.0)

        // نسبة مدفوعة صحيحة: 10000 من 30000 = 33%، و20000 = 67%.
        val stay = booking(
            checkout = "2026-09-04 14:00", expectedNights = 3
        )
        val now = millis(2026, 9, 4, 14, 0)
        val third = BookingFinancials.calculate(
            stay, 10_000.0,
            payments = listOf(Payment(amount = 10_000.0, paymentDate = "2026-09-02 15:00")),
            nowMillis = now
        )
        assertEquals(33.0, third.paidPercentage, 0.0)
        val twoThirds = BookingFinancials.calculate(
            stay, 10_000.0,
            payments = listOf(Payment(amount = 20_000.0, paymentDate = "2026-09-02 15:00")),
            nowMillis = now
        )
        assertEquals(67.0, twoThirds.paidPercentage, 0.0)
    }

    // قيد المالك في الحساب كاملاً: مدخلات كسرية مخزّنة لا تسرّب كسراً.
    @Test
    fun fractionalStoredInputsNeverLeakFractions() {
        // سعر غرفة 10000.5 ← 10000، خصم ليلي 1000.5 ← 1000،
        // ليلتان بسعر فعلي 9000 ← إجمالي 18000، دفعة 1000.5 ← 1000.
        val stay = booking(
            checkout = "2026-09-03 14:00", discount = 1_000.5,
            discountStartDate = "2026-09-01", expectedNights = 2
        )
        val summary = BookingFinancials.calculate(
            stay, roomRate = 10_000.5,
            payments = listOf(
                Payment(amount = 1_000.5, paymentDate = "2026-09-03 10:00")
            ),
            debtRemaining = 500.5,
            nowMillis = millis(2026, 9, 3, 14, 0)
        )
        assertEquals(10_000.0, summary.roomRate, 0.0)
        assertEquals(18_000.0, summary.totalAmount, 0.0)
        assertEquals(2_000.0, summary.totalDiscount, 0.0)
        assertEquals(9_000.0, summary.effectiveNightlyRate, 0.0)
        assertEquals(9_000.0, summary.futureNightlyRate, 0.0)
        assertEquals(1_000.0, summary.paidAmount, 0.0)
        assertEquals(1_000.0, summary.todayPaidAmount, 0.0)
        assertEquals(17_000.0, summary.remainingAmount, 0.0)
        assertEquals(500.0, summary.debtAmount, 0.0)
        listOf(
            summary.roomRate, summary.nightTotal, summary.totalAmount,
            summary.effectiveNightlyRate, summary.futureNightlyRate,
            summary.paidAmount, summary.todayPaidAmount,
            summary.remainingAmount, summary.totalDiscount,
            summary.totalSurcharge, summary.debtAmount, summary.paidPercentage
        ).forEach { assertTrue(BookingFinancials.isWholeAmount(it)) }

        // تعديل كسري في الدفتر: أساس 5000 وتعديل -1000.6 ونهائي
        // 3999.4 ← فعلي 3999 وخصم معروض 1000/ليلة، ليلتان 7998.
        val ledgerSummary = BookingFinancials.calculate(
            booking(checkout = "2026-09-03 14:00", expectedNights = 2),
            roomRate = 5_000.0, payments = emptyList(),
            nights = listOf(
                night(
                    1, 3_999.4, baseRate = 5_000.0,
                    adjustment = -1_000.6, nightlyRate = 3_999.4
                ),
                night(
                    2, 3_999.4, baseRate = 5_000.0,
                    adjustment = -1_000.6, nightlyRate = 3_999.4
                )
            ),
            nowMillis = millis(2026, 9, 3, 14, 0)
        )
        assertEquals(7_998.0, ledgerSummary.totalAmount, 0.0)
        assertEquals(2_000.0, ledgerSummary.totalDiscount, 0.0)
        assertEquals(3_999.0, ledgerSummary.effectiveNightlyRate, 0.0)
        assertEquals(3_999.0, ledgerSummary.futureNightlyRate, 0.0)
    }

    // توزيع الخصم الكلي في الليالي المدفوعة: صافي 20000 على
    // 3 ليالٍ = 6667/6667/6666، ثم مستقبلي 10000.
    @Test
    fun totalDiscountDistributionInStayBalanceIsWhole() {
        val stay = booking(
            checkout = "2026-09-04 14:00", discount = 10_000.0,
            discountType = "total", expectedNights = 3
        )
        val ledger = listOf(
            night(1, 10_000.0), night(2, 10_000.0), night(3, 10_000.0)
        )
        val now = millis(2026, 9, 4, 14, 0)
        assertEquals(
            1,
            BookingFinancials.stayBalance(
                stay, 10_000.0, 6_667.0, nowMillis = now, nights = ledger
            ).totalPaidNights
        )
        assertEquals(
            2,
            BookingFinancials.stayBalance(
                stay, 10_000.0, 13_334.0, nowMillis = now, nights = ledger
            ).totalPaidNights
        )
        assertEquals(
            3,
            BookingFinancials.stayBalance(
                stay, 10_000.0, 20_000.0, nowMillis = now, nights = ledger
            ).totalPaidNights
        )
        assertEquals(
            4,
            BookingFinancials.stayBalance(
                stay, 10_000.0, 30_000.0, nowMillis = now, nights = ledger
            ).totalPaidNights
        )
    }

    // الخصم الكلي يتجمد كما هو (قرار المالك 2026-12-18): خصم كلي
    // 10000 على إقامة 5 ليالٍ ×10000. التمديد لسبع ليالٍ يبقيه
    // 10000 لا 14000 تناسبياً، والمغادرة بعد ليلتين تبقيه 10000
    // لا 4000، ومردودها بمدفوع 40000 هو 30000.
    @Test
    fun totalDiscountFrozenOnExtensionAndEarlyCheckout() {
        val stay = booking(
            checkout = "2026-09-06 14:00",
            discount = 10_000.0, discountType = "total",
            expectedNights = 5
        )
        val planned = BookingFinancials.calculate(
            stay, roomRate = 10_000.0, payments = emptyList(),
            nights = emptyList(), nowMillis = millis(2026, 9, 6, 14, 0)
        )
        assertEquals(5, planned.actualNights)
        assertEquals(40_000.0, planned.totalAmount, 0.0)
        assertEquals(10_000.0, planned.totalDiscount, 0.0)

        val extended = BookingFinancials.calculate(
            stay, roomRate = 10_000.0, payments = emptyList(),
            nights = emptyList(), nowMillis = millis(2026, 9, 8, 14, 0)
        )
        assertEquals(7, extended.actualNights)
        assertEquals(60_000.0, extended.totalAmount, 0.0)
        assertEquals(10_000.0, extended.totalDiscount, 0.0)

        val earlySummary = BookingFinancials.calculate(
            stay, roomRate = 10_000.0, payments = emptyList(),
            nights = emptyList(), nowMillis = millis(2026, 9, 3, 14, 0)
        )
        assertEquals(2, earlySummary.actualNights)
        assertEquals(10_000.0, earlySummary.totalAmount, 0.0)
        assertEquals(10_000.0, earlySummary.totalDiscount, 0.0)

        val early = BookingFinancials.earlyCheckout(
            stay, roomRate = 10_000.0, paidAmount = 40_000.0,
            nights = emptyList(), nowMillis = millis(2026, 9, 3, 14, 0)
        )!!
        assertEquals(2, early.actualNights)
        assertEquals(10_000.0, early.actualNightsCost, 0.0)
        assertEquals(30_000.0, early.refundAmount, 0.0)
    }

    // الفاتورة الشاملة: التخفيض صراحة قبل − مبلغ = صافي،
    // وبلا تخفيض/زيادة لا صفوف تفصيل مضللة.
    @Test
    fun invoiceBreakdownShowsDiscountExplicitly() {
        val oneNight = booking(
            checkout = "2026-09-02 14:00", expectedNights = 1
        )
        val datedDiscount = BookingPriceAdjustment(
            bookingLocalUuid = "booking-1",
            amount = 3_000.0,
            effectiveHotelDay = "2026-09-01",
            adjustmentType = 0,
            adjustmentMode = "per_night",
            reason = "تخفيض مؤرخ",
            localUuid = "adj-discount"
        )
        val summary = BookingFinancials.calculate(
            oneNight, roomRate = 18_000.0, payments = emptyList(),
            nowMillis = millis(2026, 9, 2, 14, 0),
            adjustments = listOf(datedDiscount)
        )
        assertEquals(15_000.0, summary.totalAmount, 0.0)
        assertEquals(18_000.0, summary.grossAmountBeforeAdjustments, 0.0)
        assertEquals(3_000.0, summary.appliedDiscountAmount, 0.0)
        assertEquals(0.0, summary.appliedSurchargeAmount, 0.0)
        assertEquals(
            listOf(
                "الإجمالي قبل التخفيض" to "18,000",
                "التخفيض" to "−3,000",
                "الصافي" to "18,000 − 3,000 = 15,000"
            ),
            BookingFinancials.invoicePriceBreakdownRows(summary) {
                CurrencyFormatter.formatAmount(it)
            }
        )

        // بلا تخفيض ولا زيادة: لا تفصيل.
        val plain = BookingFinancials.calculate(
            oneNight, roomRate = 18_000.0, payments = emptyList(),
            nowMillis = millis(2026, 9, 2, 14, 0)
        )
        assertEquals(18_000.0, plain.totalAmount, 0.0)
        assertTrue(
            BookingFinancials.invoicePriceBreakdownRows(plain) {
                CurrencyFormatter.formatAmount(it)
            }.isEmpty()
        )
    }

    @Test
    fun invoiceBreakdownCombinesSurchargeAndLegacyTotalOnce() {
        val oneNight = booking(
            checkout = "2026-09-02 14:00", expectedNights = 1,
            discount = 3_000.0, discountType = "total"
        )
        val surcharge = BookingPriceAdjustment(
            bookingLocalUuid = "booking-1",
            amount = 2_000.0,
            effectiveHotelDay = "2026-09-01",
            adjustmentType = 1,
            adjustmentMode = "per_night",
            reason = "زيادة مؤرخة",
            localUuid = "adj-surcharge"
        )
        val summary = BookingFinancials.calculate(
            oneNight, roomRate = 18_000.0, payments = emptyList(),
            nowMillis = millis(2026, 9, 2, 14, 0),
            adjustments = listOf(surcharge)
        )
        // 18,000 + 2,000 − 3,000 (إرثي كلي مرة واحدة) = 17,000.
        assertEquals(17_000.0, summary.totalAmount, 0.0)
        assertEquals(3_000.0, summary.totalDiscount, 0.0)
        assertEquals(2_000.0, summary.totalSurcharge, 0.0)
        assertEquals(
            "18,000 + 2,000 − 3,000 = 17,000",
            BookingFinancials.invoicePriceBreakdownRows(summary) {
                CurrencyFormatter.formatAmount(it)
            }.last().second
        )
    }

    // ------------------------------------------------------------------
    // محرك المكتملة الواحد: تقصير/تمديد/تقديم وصول بسعر كل ليلة الأصلي
    // ------------------------------------------------------------------

    private fun completedBooking(
        checkin: String = "2026-09-01 14:01",
        actualCheckout: String,
        checkout: String? = actualCheckout
    ) = booking(checkin = checkin, checkout = checkout).copy(
        status = "مكتمل", actualCheckout = actualCheckout
    )

    private fun ledgerNight(
        sequence: Int,
        day: String,
        rate: Double = 8_000.0
    ) = BookingNight(
        sequence = sequence, hotelDayKey = day,
        nightlyRate = rate, baseRate = rate,
        adjustment = 0.0, finalRate = rate
    )

    private fun ledger(days: List<String>, rate: Double = 8_000.0) =
        days.mapIndexed { index, day -> ledgerNight(index + 1, day, rate) }

    @Test
    fun completedShortenedStayKeepsOriginalNightPrices() {
        // دفتر 5×8000 قُصّت تواريخه لثلاث ليالٍ وسعر الغرفة الحالي
        // 10000: المستحق 24000 بسعر الليالي الأصلي لا 30000 بسعر اليوم.
        val stay = completedBooking(actualCheckout = "2026-09-04 14:00")
        val nights = ledger(
            listOf(
                "2026-09-01", "2026-09-02", "2026-09-03",
                "2026-09-04", "2026-09-05"
            )
        )
        val summary = BookingFinancials.calculate(
            stay, roomRate = 10_000.0, payments = emptyList(),
            nights = nights, nowMillis = millis(2026, 9, 10, 15, 0)
        )
        assertEquals(3, summary.actualNights)
        assertEquals(3, summary.nightsCount)
        assertEquals(24_000.0, summary.nightTotal, 0.0)
        assertEquals(24_000.0, summary.totalAmount, 0.0)
        assertEquals(8_000.0, summary.futureNightlyRate, 0.0)
        val rebuild = BookingFinancials.rebuildCompletedNights(
            stay, nights, millis(2026, 9, 10, 15, 0)
        )!!
        assertEquals(
            listOf("2026-09-01", "2026-09-02", "2026-09-03"),
            rebuild.map { it.hotelDayKey }
        )
        assertTrue(rebuild.all { it.finalRate == 8_000.0 })
    }

    @Test
    fun completedExtendedStayAddsNightsAtOriginalPrice() {
        // دفتر 3×8000 مُدّدت تواريخه لخمس وسعر الغرفة الحالي 10000:
        // المضافة بسعر الليلة الأصلية الأقرب: 40000 لا 44000.
        val stay = completedBooking(actualCheckout = "2026-09-06 14:00")
        val nights = ledger(
            listOf("2026-09-01", "2026-09-02", "2026-09-03")
        )
        val summary = BookingFinancials.calculate(
            stay, roomRate = 10_000.0, payments = emptyList(),
            nights = nights, nowMillis = millis(2026, 9, 10, 15, 0)
        )
        assertEquals(5, summary.actualNights)
        assertEquals(5, summary.nightsCount)
        assertEquals(40_000.0, summary.totalAmount, 0.0)
        assertEquals(8_000.0, summary.futureNightlyRate, 0.0)
        val rebuild = BookingFinancials.rebuildCompletedNights(
            stay, nights, millis(2026, 9, 10, 15, 0)
        )!!
        assertEquals(5, rebuild.size)
        assertTrue(rebuild.drop(3).all {
            it.storedNight == null && it.finalRate == 8_000.0
        })
        // أسعار أصلية متفاوتة: المضافة بسعر آخر ليلة أصلية قبلها.
        val varied = listOf(
            ledgerNight(1, "2026-09-01", 8_000.0),
            ledgerNight(2, "2026-09-02", 9_000.0),
            ledgerNight(3, "2026-09-03", 9_000.0)
        )
        val variedRebuild = BookingFinancials.rebuildCompletedNights(
            stay, varied, millis(2026, 9, 10, 15, 0)
        )!!
        assertEquals(
            listOf(8_000.0, 9_000.0, 9_000.0, 9_000.0, 9_000.0),
            variedRebuild.map { it.finalRate }
        )
    }

    @Test
    fun completedArrivalMovedLaterDropsNightsBeforeNewArrival() {
        // تقديم الوصول فعلياً (تأخيره) من 09-01 إلى 09-03: لا تُحتفظ
        // بليالٍ قبل الوصول الجديد ولو بقيت في الدفتر المخزن.
        val stay = completedBooking(
            checkin = "2026-09-03 14:01",
            actualCheckout = "2026-09-06 14:00"
        )
        val nights = ledger(
            listOf(
                "2026-09-01", "2026-09-02", "2026-09-03",
                "2026-09-04", "2026-09-05"
            )
        )
        val summary = BookingFinancials.calculate(
            stay, roomRate = 10_000.0, payments = emptyList(),
            nights = nights, nowMillis = millis(2026, 9, 10, 15, 0)
        )
        assertEquals(3, summary.actualNights)
        assertEquals(24_000.0, summary.totalAmount, 0.0)
        val rebuild = BookingFinancials.rebuildCompletedNights(
            stay, nights, millis(2026, 9, 10, 15, 0)
        )!!
        assertEquals(
            listOf("2026-09-03", "2026-09-04", "2026-09-05"),
            rebuild.map { it.hotelDayKey }
        )
    }

    @Test
    fun futureArrivalAndReversedCompletedBillZero() {
        // وصول مستقبلي نشط: لا ليلة مستحقة الآن، ودفعة مقدمة رصيد
        // دائن كامل لا تُستهلك بليلة وهمية.
        val future = booking(
            checkin = "2026-09-10 14:01", checkout = "2026-09-12 14:00"
        )
        val futureSummary = BookingFinancials.calculate(
            future, roomRate = 10_000.0,
            payments = listOf(
                Payment(amount = 5_000.0, paymentDate = "2026-09-05 15:00")
            ),
            nowMillis = millis(2026, 9, 5, 15, 0)
        )
        assertEquals(0, futureSummary.actualNights)
        assertEquals(0.0, futureSummary.totalAmount, 0.0)
        assertEquals(-5_000.0, futureSummary.remainingAmount, 0.0)
        assertEquals(5_000.0, futureSummary.creditAmount, 0.0)

        // مكتملة بمجال معكوس ودفتر قديم: صفر صريح لا إحياء للدفتر.
        val reversed = completedBooking(
            checkin = "2026-09-05 14:01",
            actualCheckout = "2026-09-03 14:00"
        )
        val reversedSummary = BookingFinancials.calculate(
            reversed, roomRate = 10_000.0, payments = emptyList(),
            nights = ledger(listOf("2026-09-01", "2026-09-02")),
            nowMillis = millis(2026, 9, 10, 15, 0)
        )
        assertEquals(0, reversedSummary.actualNights)
        assertEquals(0, reversedSummary.nightsCount)
        assertEquals(0.0, reversedSummary.totalAmount, 0.0)
    }

    @Test
    fun openEndedActiveStayAccruesPastPlannedCheckout() {
        // مفتوحة بلا خروج فعلي: الاستحقاق لليوم الجاري ولو مضى
        // المخطط — 09-01 14:01 إلى 09-05 14:00 أربع ليالٍ.
        val stay = booking(checkout = "2026-09-03 14:00")
        val summary = BookingFinancials.calculate(
            stay, roomRate = 10_000.0, payments = emptyList(),
            nowMillis = millis(2026, 9, 5, 14, 0)
        )
        assertEquals(4, summary.actualNights)
        assertEquals(40_000.0, summary.totalAmount, 0.0)
        // عند 14:01:00 من اليوم التالي تبدأ ليلة خامسة، وعند
        // 14:00:59 لا، و14:02 كالحد نفسه.
        assertEquals(4, BookingFinancials.calculate(
            stay, roomRate = 10_000.0, payments = emptyList(),
            nowMillis = HotelTimeEngine.atHotelTime(2026, 9, 5, 14, 0, 59)
        ).actualNights)
        assertEquals(5, BookingFinancials.calculate(
            stay, roomRate = 10_000.0, payments = emptyList(),
            nowMillis = HotelTimeEngine.atHotelTime(2026, 9, 5, 14, 1, 0)
        ).actualNights)
        assertEquals(5, BookingFinancials.calculate(
            stay, roomRate = 10_000.0, payments = emptyList(),
            nowMillis = HotelTimeEngine.atHotelTime(2026, 9, 5, 14, 2, 0)
        ).actualNights)
    }
}
