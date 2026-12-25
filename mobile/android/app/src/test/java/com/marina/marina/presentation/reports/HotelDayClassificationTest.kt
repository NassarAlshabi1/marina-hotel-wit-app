package com.marina.marina.presentation.reports

import com.marina.marina.domain.model.Employee
import com.marina.marina.domain.model.Expense
import com.marina.marina.domain.model.SalaryWithdrawal
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.SalaryEntitlementCalculator
import com.marina.marina.domain.util.SalaryMirrorMatcher
import com.marina.marina.presentation.debts.effectiveDebtPaymentDate
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * تصنيف اليوم الفندقي (حدّ 14:01 Asia/Aden، المفتاح المخزّن يغلب)
 * في الإشغال وسداد الديون ودورة الرواتب ومطابقة المرايا — لا
 * التاريخ التقويمي لوقت التسجيل.
 */
class HotelDayClassificationTest {

    @Test
    fun `occupancy follows hotel day window not calendar prefixes`() {
        // دخول 01:00 صباح 25 يحتل اليوم الفندقي 24.
        assertTrue(
            occupiedOnHotelDay(
                "2026-12-25 01:00", "2026-12-26 12:00", null, "2026-12-24"
            )
        )
        assertTrue(
            occupiedOnHotelDay(
                "2026-12-25 01:00", "2026-12-26 12:00", null, "2026-12-25"
            )
        )
        assertFalse(
            occupiedOnHotelDay(
                "2026-12-25 01:00", "2026-12-26 12:00", null, "2026-12-26"
            )
        )
        // خروج 15:00 بعد القطع يحتل يومه الفندقي جزئياً.
        assertTrue(
            occupiedOnHotelDay(
                "2026-12-24 15:00", "2026-12-26 15:00", null, "2026-12-26"
            )
        )
        // تاريخ بلا وقت يدل على يومه نفسه لا السابق.
        assertFalse(
            occupiedOnHotelDay("2026-12-24", "2026-12-26", null, "2026-12-23")
        )
        assertTrue(
            occupiedOnHotelDay("2026-12-24", "2026-12-26", null, "2026-12-24")
        )
        assertFalse(
            occupiedOnHotelDay("2026-12-24", "2026-12-26", null, "2026-12-26")
        )
    }

    @Test
    fun `debt partial payment picked hotel day stamps actual time only for today`() {
        // الآن 2026-12-25 01:00: اليوم الفندقي الحالي 2026-12-24.
        val now = HotelTimeEngine.atHotelTime(2026, 12, 25, 1, 0)
        assertEquals(
            HotelTimeEngine.formatIso(now),
            effectiveDebtPaymentDate("2026-12-24", now)
        )
        // اختيار 25 صراحة يوم فندقي قادم يبقى كما اختير، لا يُختم الآن.
        assertEquals(
            "2026-12-25",
            effectiveDebtPaymentDate("2026-12-25", now)
        )
    }

    @Test
    fun `salary cycle classifies withdrawals by resolved hotel day`() {
        val employee = Employee(
            id = 1, localUuid = "emp-1", name = "موظف",
            basicSalary = 100_000.0, hireDate = "2026-01-15", status = "نشط"
        )
        // الدورة الحالية 15 أبريل–14 مايو؛ سحب 01:00 صباح 15 أبريل
        // يومه الفندقي 14 أبريل فهو من الدورة السابقة لا الحالية.
        val expenses = listOf(
            Expense(
                employeeUuid = "emp-1", amount = 10_000.0,
                expenseKind = "salary_withdrawal", date = "2026-04-15 01:00"
            ),
            Expense(
                employeeUuid = "emp-1", amount = 20_000.0,
                expenseKind = "salary_withdrawal", date = "2026-04-15 15:00"
            ),
            // مفتاح مخزّن داخل الدورة يغلب وقت تسجيل قبلها.
            Expense(
                employeeUuid = "emp-1", amount = 40_000.0,
                expenseKind = "salary_withdrawal", date = "2026-04-10 15:00",
                hotelDayKey = "2026-04-16"
            )
        )
        val cycle = SalaryEntitlementCalculator.calculateCurrentCycle(
            employee, expenses,
            nowMillis = HotelTimeEngine.atHotelTime(2026, 4, 20, 15, 0)
        )
        assertEquals(60_000.0, cycle.withdrawals, 0.0)

        // معاملة الاستحقاق تعرض يومها الفندقي المحلول.
        val entitlement = SalaryEntitlementCalculator.calculateEmployeeEntitlement(
            employee, expenses,
            nowMillis = HotelTimeEngine.atHotelTime(2026, 4, 20, 15, 0)
        )
        assertEquals(
            setOf("2026-04-14", "2026-04-15", "2026-04-16"),
            entitlement.transactions.map { it.hotelDayKey }.toSet()
        )
    }

    @Test
    fun `salary mirror matches by resolved hotel day across midnight`() {
        // مصروف بمفتاح 2026-12-24 وسحبة مرآة سُجّلت 01:00 صباح 25
        // بلا مفتاح: نفس اليوم الفندقي فلا احتساب مزدوج.
        val candidate = SalaryMirrorMatcher.fromExpense(
            Expense(
                id = 9, employeeUuid = "emp-1", relatedId = 1,
                expenseType = "سحب راتب", amount = 30_000.0,
                date = "2026-12-24 15:00", hotelDayKey = "2026-12-24",
                localUuid = "exp-uuid"
            )
        )
        assertTrue(
            SalaryMirrorMatcher.isMirrorOfReadExpense(
                expenseUuid = null,
                withdrawalLocalUuid = "wd-uuid",
                expenseId = null,
                reason = null,
                amount = 30_000.0,
                hotelDayKey = null,
                withdrawDate = "2026-12-25T01:00:00",
                employeeId = 1,
                expenses = listOf(candidate)
            )
        )
        // سحبة اليوم الفندقي التالي ليست مرآة لهذا المصروف.
        assertFalse(
            SalaryMirrorMatcher.isMirrorOfReadExpense(
                expenseUuid = null,
                withdrawalLocalUuid = "wd-uuid",
                expenseId = null,
                reason = null,
                amount = 30_000.0,
                hotelDayKey = null,
                withdrawDate = "2026-12-25T15:00:00",
                employeeId = 1,
                expenses = listOf(candidate)
            )
        )
        // سحب مباشر بمفتاح مخزّن يغلب لحظته في عرض المعاملة.
        val direct = SalaryWithdrawal(
            employeeId = 1, employeeUuid = "emp-1", amount = 5_000.0,
            withdrawDate = HotelTimeEngine.atHotelTime(2026, 12, 25, 1, 0),
            hotelDayKey = "2026-12-20", withdrawalType = "سحب راتب",
            localUuid = "wd-direct", reason = "direct_withdrawal_1"
        )
        val employee = Employee(
            id = 1, localUuid = "emp-1", name = "موظف",
            basicSalary = 100_000.0, hireDate = "2026-01-15", status = "نشط"
        )
        val entitlement = SalaryEntitlementCalculator.calculateEmployeeEntitlement(
            employee, emptyList(), withdrawals = listOf(direct),
            nowMillis = HotelTimeEngine.atHotelTime(2026, 12, 26, 15, 0)
        )
        assertEquals("2026-12-20", entitlement.transactions.single().hotelDayKey)
    }
}
