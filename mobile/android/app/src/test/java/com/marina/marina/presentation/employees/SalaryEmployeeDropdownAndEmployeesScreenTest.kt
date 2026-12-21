package com.marina.marina.presentation.employees

import com.marina.marina.domain.model.Employee
import com.marina.marina.domain.model.Expense
import com.marina.marina.domain.util.StatusUtils
import com.marina.marina.presentation.expenses.ExpensesUiState
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * قائمة «اسم الموظف» في مصروفات الرواتب للنشطين فقط (قرار المالك)،
 * ومراجعة شاشة الموظفين: فلتر المنتهية يشمل كل غير نشط، والبحث
 * العربي مطبَّع، و«فصل» يتحول terminated لا inactive.
 */
class SalaryEmployeeDropdownAndEmployeesScreenTest {

    private fun employee(
        id: Long,
        name: String,
        status: String,
        uuid: String = "uuid-$id",
        position: String = "موظف",
        phone: String = "",
        deletedAt: Long? = null
    ) = Employee(
        id = id,
        name = name,
        status = status,
        localUuid = uuid,
        position = position,
        phone = phone,
        deletedAt = deletedAt
    )

    @Test
    fun salaryDropdownShowsActiveOnly() {
        val state = ExpensesUiState(
            employees = listOf(
                employee(1, "أحمد النشط", "نشط"),
                employee(2, "سارة المفصولة", "terminated"),
                employee(3, "خالد المستقيل", "استقالة"),
                employee(4, "منى المستغنى عنها", "laid_off"),
                employee(5, "عمر المجمد", "مجمد"),
                employee(6, "ليلى المحذوفة", "نشط", deletedAt = 123L),
                employee(7, "حسن الإنجليزي", "active")
            )
        )
        assertEquals(
            listOf("أحمد النشط", "حسن الإنجليزي"),
            state.availableEmployees.map { it.name }
        )
    }

    @Test
    fun terminatedNamesakeDoesNotHideActiveEmployee() {
        // التصفية قبل إزالة التكرار بالاسم: منتهٍ بنفس الاسم أولًا
        // لا يحجب النشط من القائمة.
        val state = ExpensesUiState(
            employees = listOf(
                employee(1, "محمد أحمد", "terminated", uuid = "uuid-old"),
                employee(2, "محمد أحمد", "نشط", uuid = "uuid-new")
            )
        )
        assertEquals(listOf(2L), state.availableEmployees.map { it.id })
    }

    @Test
    fun terminationTypeFaslCanonicalizesToTerminated() {
        assertEquals("terminated", StatusUtils.canonicalEmployeeStatus("فصل"))
        assertTrue(StatusUtils.isEmployeeTerminated("فصل"))
        assertEquals("مفصول", StatusUtils.employeeStatusLabel("فصل"))
    }

    @Test
    fun terminatedFilterIncludesEveryNonActiveEmployee() {
        val rows = listOf(
            employee(1, "نشط", "نشط"),
            employee(2, "مفصول", "terminated"),
            employee(3, "إرثي", "inactive"),
            employee(4, "مجمد", "frozen"),
            employee(5, "بلا حالة", "")
        ).map { EmployeeWithWithdrawals(it, emptyList(), 0.0) }

        val terminated = EmployeesUiState(employees = rows, statusFilter = "terminated")
        assertEquals(
            listOf("مفصول", "إرثي", "مجمد", "بلا حالة"),
            terminated.filtered.map { it.employee.name }
        )
        val active = EmployeesUiState(employees = rows, statusFilter = "active")
        assertEquals(listOf("نشط"), active.filtered.map { it.employee.name })
        assertEquals(1, active.activeCount)
    }

    @Test
    fun employeesSearchNormalizesArabicAndPhoneDigits() {
        val rows = listOf(
            employee(1, "أحمد الحضرمي", "نشط", phone = "٧٧٧١٢٣٤٥٦"),
            employee(2, "فاطمة الزهراء", "نشط", position = "محاسبة")
        ).map { EmployeeWithWithdrawals(it, emptyList(), 0.0) }

        fun search(query: String) =
            EmployeesUiState(employees = rows, statusFilter = "all", searchQuery = query)
                .filtered.map { it.employee.name }

        assertEquals(listOf("أحمد الحضرمي"), search("احمد"))
        assertEquals(listOf("فاطمة الزهراء"), search("فاطمه"))
        assertEquals(listOf("فاطمة الزهراء"), search("محاسبه"))
        assertEquals(listOf("أحمد الحضرمي"), search("777123"))
    }

    @Test
    fun salaryWithdrawalTypeRemovedFromExpenseDropdownButHistoricalRowsStayCounted() {
        // «سحب راتب» أُلغيت من قائمة أنواع المصروفات بقرار المالك،
        // والمصروف التاريخي بهذا النوع يبقى معروضًا ومحسوبًا.
        val state = ExpensesUiState(
            expenses = listOf(
                Expense(id = 1, expenseType = "سحب راتب", amount = 20000.0),
                Expense(id = 2, expenseType = " سحب راتب ", amount = 5000.0),
                Expense(id = 3, expenseType = "ديزل", amount = 3000.0)
            )
        )
        assertTrue(state.typeOptions.none { it.trim() == "سحب راتب" })
        assertTrue(state.typeOptions.contains("رواتب"))
        assertTrue(state.typeOptions.contains("ديزل"))
        assertEquals(3, state.filteredCount)
        assertEquals(28000.0, state.filteredTotal, 0.0)
    }
}
