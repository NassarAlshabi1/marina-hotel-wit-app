package com.marina.marina.presentation.expenses

import com.marina.marina.domain.model.Employee
import com.marina.marina.domain.model.Expense
import com.marina.marina.domain.util.SalaryEntitlementCalculator
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * تسديد السلفة في حوار المصروفات (نظير Dart): معاملة رابعة، وفتح
 * مصروف تسديد قائم كعملية راتب، وأنواع مخصصة من الإعدادات بلا مصروف
 * اليوم، وأثر التسديد من الاستحقاق على رصيد السلف فقط.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class ExpenseContractRepayTest {

    @Test
    fun repayIsFourthSalaryActionWithTwoModes() {
        assertEquals(
            listOf("سلفة", "سحب من الراتب", "خصم من الراتب", "تسديد سلفة"),
            SALARY_ACTIONS
        )
        assertEquals(listOf("نقدي", "من استحقاق الراتب"), REPAY_MODES)
    }

    @Test
    fun existingRepayExpenseReopensAsSalaryAction() {
        assertTrue(isSalaryAction("تسديد سلفة"))
        assertTrue(isSalaryAction("تسديد سلفة نقدي"))
        assertTrue(isSalaryAction("تسديد سلفة من الراتب"))
        assertEquals(SALARY_REPAY_ACTION, mapExpenseTypeToSalaryAction("تسديد سلفة"))
        assertEquals(
            SALARY_REPAY_ACTION,
            mapExpenseTypeToSalaryAction("تسديد سلفة من الراتب")
        )
        assertEquals(SALARY_REPAY_ACTION, deriveSalaryExpenseType(SALARY_REPAY_ACTION))
    }

    @Test
    fun customExpenseTypesAppearWithoutAnyExpenseToday() {
        val state = ExpensesUiState(
            expenses = emptyList(),
            customExpenseTypes = listOf("وقود مولد", "سلفة", "وقود مولد")
        )
        assertTrue("وقود مولد" in state.typeOptions)
        // سلفة لا تظهر نوعاً مستقلاً في الفلتر/الحوار كما Dart.
        assertTrue(SALARY_ADVANCE_ACTION !in state.typeOptions)
        assertEquals(1, state.typeOptions.count { it == "وقود مولد" })
    }

    @Test
    fun repayFromSalaryLowersAdvanceBalanceOnly() {
        val employee = Employee(
            id = 7, localUuid = "e", name = "E",
            basicSalary = 1000.0, hireDate = "2020-01-01"
        )
        val expenses = listOf(
            Expense(
                employeeUuid = "e", amount = 300.0,
                expenseType = "سلفة", expenseKind = "salary_advance"
            ),
            Expense(
                employeeUuid = "e", amount = 120.0,
                expenseType = "تسديد سلفة", expenseKind = "normal"
            )
        )
        val result = SalaryEntitlementCalculator
            .calculateEmployeeEntitlement(employee, expenses)
        assertEquals(300.0, result.totalAdvances, 0.0)
        assertEquals(120.0, result.installmentsPaid, 0.0)
        assertEquals(0.0, result.totalDeductions, 0.0)
        assertTrue(result.transactions.any { it.category == "تسديد سلفة من الراتب" })
    }
}
