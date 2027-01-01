package com.marina.marina.domain.util

import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.BookingNight
import com.marina.marina.domain.model.BookingPriceAdjustment
import com.marina.marina.domain.model.Employee
import com.marina.marina.domain.model.Expense
import com.marina.marina.domain.model.Payment
import com.marina.marina.util.PdfExporter
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * بنود الأخطاء الخفية المالية 19-22 والمتوسطة، بأمثلة الأرقام حرفياً.
 */
class HiddenFinanceFixesTest {

    private fun millis(y: Int, m: Int, d: Int, h: Int, min: Int): Long =
        HotelTimeEngine.atHotelTime(y, m, d, h, min)

    private fun booking(
        discount: Double = 0.0,
        discountType: String = "per_night",
        expectedNights: Int = 10,
        checkout: String? = "2026-09-11 14:00"
    ) = Booking(
        checkinDate = "2026-09-01 14:01",
        checkoutDate = checkout,
        discount = discount,
        discountType = discountType,
        expectedNights = expectedNights,
        calculatedNights = expectedNights,
        status = "نشط"
    )

    private fun night(seq: Int, final: Double, base: Double = 10_000.0) =
        BookingNight(
            sequence = seq,
            nightlyRate = 10_000.0,
            baseRate = base,
            adjustment = final - base,
            finalRate = final
        )

    // (19) 10 ليالٍ انقضت 2، خصم ليلي 1000 ثم إداري 500:
    // الكلي 10500 فلا فقدان لخصم المستقبل.
    @Test
    fun adminDiscountPreservesFuturePerNightDiscount() {
        val stay = booking(discount = 1_000.0, expectedNights = 10)
        assertEquals(
            10_500.0,
            BookingFinancials.adminDiscountTotal(
                stay, 500.0, nowMillis = millis(2026, 9, 3, 14, 0), nights = emptyList()
            ),
            0.0
        )
    }

    // (20) فعلي 5 مخزن 3×10000 مدفوع 50000: رد صفر لا 20000.
    @Test
    fun earlyCheckoutWithLaggingLedgerRefundsZero() {
        val stay = booking(expectedNights = 10)
        val ledger = listOf(night(1, 10_000.0), night(2, 10_000.0), night(3, 10_000.0))
        val early = BookingFinancials.earlyCheckout(
            stay, 10_000.0, paidAmount = 50_000.0, nights = ledger,
            nowMillis = millis(2026, 9, 6, 14, 0)
        )!!
        assertEquals(5, early.actualNights)
        assertEquals(50_000.0, early.actualNightsCost, 0.0)
        assertEquals(0.0, early.refundAmount, 0.0)
    }

    // (20ب) بلا دفتر يسري الخصم الليلي في المغادرة المبكرة.
    @Test
    fun earlyCheckoutWithoutLedgerAppliesPerNightDiscount() {
        val stay = booking(discount = 1_000.0, expectedNights = 10)
        val early = BookingFinancials.earlyCheckout(
            stay, 10_000.0, paidAmount = 50_000.0,
            nowMillis = millis(2026, 9, 6, 14, 0)
        )!!
        assertEquals(45_000.0, early.actualNightsCost, 0.0)
        assertEquals(5_000.0, early.refundAmount, 0.0)
    }

    // (21) ليلة صفرية + 10000 مدفوع 15000: رد 5000 في كل المسارات،
    // لا متبقٍّ 5000 بسعر كامل للصفرية.
    @Test
    fun genuineZeroNightUnifiedAcrossPaths() {
        val stay = booking(expectedNights = 5, checkout = "2026-09-06 14:00")
        val ledger = listOf(night(1, 0.0), night(2, 10_000.0))
        val summary = BookingFinancials.calculate(
            stay, 10_000.0,
            payments = listOf(Payment(amount = 15_000.0, paymentDate = "2026-09-02 15:00")),
            nights = ledger, nowMillis = millis(2026, 9, 3, 14, 0)
        )
        assertEquals(10_000.0, summary.totalAmount, 0.0)
        assertEquals(-5_000.0, summary.remainingAmount, 0.0)
        assertEquals(5_000.0, summary.creditAmount, 0.0)
        val early = BookingFinancials.earlyCheckout(
            stay, 10_000.0, paidAmount = 15_000.0, nights = ledger,
            nowMillis = millis(2026, 9, 3, 14, 0)
        )!!
        assertEquals(10_000.0, early.actualNightsCost, 0.0)
        assertEquals(5_000.0, early.refundAmount, 0.0)
    }

    // (22) 5×10000 خصم كلي مخزن 50000: مستحق 5 لا صفر.
    @Test
    fun storedTotalDiscountKeepsOneRiyalPerNight() {
        val stay = booking(
            discount = 50_000.0, discountType = "total",
            expectedNights = 5, checkout = "2026-09-06 14:00"
        )
        val summary = BookingFinancials.calculate(
            stay, 10_000.0, payments = emptyList(),
            nowMillis = millis(2026, 9, 6, 14, 0)
        )
        assertEquals(5.0, summary.totalAmount, 0.0)
        assertEquals(49_995.0, summary.totalDiscount, 0.0)
    }

    // (22ب) توزيع total ذي نهاية مستقبلية لا يتركز في المنقضية:
    // خصم كلي 40000 على 10 ليالٍ مخططة، انقضت 2 — حصة المنقضية
    // الصافية 12000 لا صفرية.
    @Test
    fun totalDiscountDistributionSpansPlannedHorizon() {
        val stay = booking(discount = 40_000.0, discountType = "total", expectedNights = 10)
        val balance = BookingFinancials.stayBalance(
            stay, 10_000.0, paidAmount = 12_000.0,
            nowMillis = millis(2026, 9, 3, 14, 0),
            nights = listOf(night(1, 10_000.0), night(2, 10_000.0))
        )
        assertEquals(2, balance.totalPaidNights)
    }

    // (22ج) سعر مجدول مستقبلياً: تعديل -2000 يسري من ليلة الغد لا
    // يخفض الليلة الحالية ويخفض القادمة.
    @Test
    fun scheduledFutureAdjustmentAppliesOnlyFromItsDay() {
        val stay = booking(expectedNights = 10)
        val adjustment = BookingPriceAdjustment(
            amount = 2_000.0,
            effectiveHotelDay = "2026-09-03",
            endHotelDay = null,
            isActive = true,
            reason = "خصم مجدول",
            adjustmentType = 0,
            adjustmentMode = "per_night"
        )
        assertEquals(
            10_000.0,
            BookingFinancials.futureNightlyRate(
                stay, 10_000.0, emptyList(), nightIndex = 1,
                adjustments = listOf(adjustment)
            ),
            0.0
        )
        assertEquals(
            8_000.0,
            BookingFinancials.futureNightlyRate(
                stay, 10_000.0, emptyList(), nightIndex = 2,
                adjustments = listOf(adjustment)
            ),
            0.0
        )
    }

    // رواتب: دورة تعيين 31 يناير لا تتداخل فبراير حساباً مزدوجاً،
    // والفائض يرحل، والسلفة لا تختفي.
    @Test
    fun salaryCycleJan31DoesNotOverlapFebruary() {
        val employee = Employee(
            id = 1, localUuid = "emp-1", name = "موظف",
            basicSalary = 30_000.0, hireDate = "2026-01-31", status = "نشط"
        )
        // في 10 مارس: دورة 28 فبراير جارية، سابقة 31 يناير بلا سحب
        // ففائضها 30000 يرحل زيادةً لا يختفي.
        val cycle = SalaryEntitlementCalculator.calculateCurrentCycle(
            employee, emptyList(),
            nowMillis = millis(2026, 3, 10, 12, 0)
        )
        assertEquals(-30_000.0, cycle.carriedOverFromPrevious, 0.0)
        assertEquals(60_000.0, cycle.remainingBalance, 0.0)
    }

    @Test
    fun salaryAdvanceBalanceSurvivesAcrossCycles() {
        val employee = Employee(
            id = 1, localUuid = "emp-1", name = "موظف",
            basicSalary = 30_000.0, hireDate = "2026-01-15", status = "نشط"
        )
        val expenses = listOf(
            Expense(
                employeeUuid = "emp-1", amount = 10_000.0,
                expenseKind = "salary_advance", date = "2026-01-20"
            ),
            Expense(
                employeeUuid = "emp-1", amount = 4_000.0,
                expenseKind = "salary_installment", date = "2026-02-20"
            )
        )
        val cycle = SalaryEntitlementCalculator.calculateCurrentCycle(
            employee, expenses, nowMillis = millis(2026, 2, 25, 12, 0)
        )
        assertEquals(6_000.0, cycle.advanceBalance, 0.0)
    }

    @Test
    fun salaryPartialMonthIsProrated() {
        val employee = Employee(
            id = 1, localUuid = "emp-1", name = "موظف",
            basicSalary = 30_000.0, hireDate = "2026-01-01", status = "نشط"
        )
        // 16 يناير ظهراً: 15 يوماً من دورة 31 يوماً تقريباً نصف راتب.
        val entitlement = SalaryEntitlementCalculator.calculateEmployeeEntitlement(
            employee, emptyList(), nowMillis = millis(2026, 1, 16, 12, 0)
        )
        assertTrue(entitlement.totalEntitlement in 14_000.0..15_500.0)
        assertEquals(
            entitlement.totalEntitlement,
            BookingFinancials.wholeAmount(entitlement.totalEntitlement),
            0.0
        )
    }

    // PDF: حروف فوق 999,999,999 و«ريال ريال».
    @Test
    fun pdfWordsAboveBillionAndNoDoubleRiyal() {
        assertTrue(PdfExporter.formatYemeniAmount(1_000_000_000.0).contains("مليار"))
        assertTrue(
            PdfExporter.formatYemeniAmount(2_500_000_000.0).contains("ملياران")
        )
        assertTrue(PdfExporter.formatYemeniAmount(1_000_000_000_000.0).contains("تريليون"))
        assertEquals("5,000 ريال", PdfExporter.amountWithRiyal("5,000 ريال"))
        assertEquals("5,000 ريال يمني", PdfExporter.amountWithYemeniRiyal("5,000 ريال"))
        assertFalse(PdfExporter.amountWithYemeniRiyal("5,000 ريال").contains("ريال ريال"))
        // مسار فاتورة PDF: المنشئ يمرّر «… ريال» والمصدّر يمرّرها عبر
        // amountWithRiyal — لا «ريال ريال» مهما كانت صيغة الإدخال.
        assertEquals("12,000 ريال", PdfExporter.amountWithRiyal("12,000"))
        assertEquals("12,000 ريال", PdfExporter.amountWithRiyal("12,000 ريال"))
        assertEquals("12,000 ريال", PdfExporter.amountWithRiyal("12,000 ريال يمني"))
        assertEquals("12,000 ريال", PdfExporter.amountWithRiyal(" 12,000 ريال "))
        assertFalse(PdfExporter.amountWithRiyal("12,000 ريال").contains("ريال ريال"))
    }
}
