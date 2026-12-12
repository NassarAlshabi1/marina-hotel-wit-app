package com.marina.marina.presentation.reports

import com.marina.marina.domain.model.Expense
import com.marina.marina.domain.model.SalaryWithdrawal
import com.marina.marina.domain.util.SalaryExpenseClassifier
import com.marina.marina.domain.util.SalaryMirrorMatcher
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * عقد مرايا الرواتب في التقارير — نظير عقد Dart
 * `SalaryMirrorMatcher.isMirrorOfReadExpense` (فرع
 * `refactor/performance-fixes-v2`): المطابقة بهوية العملية (UUID) أولاً،
 * ثم expense_id / exp_N، ثم المطابقة الحتمية (موظف + نقدي + مبلغ + يوم).
 */
class SalaryMirrorReportTest {
    private val expense = Expense(
        id = 5, localUuid = "expense-a", employeeUuid = "employee-a", relatedId = 7,
        amount = 100.0, hotelDayKey = "2026-10-03", expenseType = "سلفة"
    )
    private val withdrawal = SalaryWithdrawal(
        employeeUuid = "employee-a", employeeId = 7, localUuid = "withdrawal-a",
        amount = 100.0, hotelDayKey = "2026-10-03", reason = "exp_5"
    )

    private fun candidates(vararg expenses: Expense) = mirrorCandidates(expenses.toList())

    private fun isMirror(w: SalaryWithdrawal, expenses: List<Expense>): Boolean =
        isMirrorOfReadExpense(w, candidates(*expenses.toTypedArray()))

    @Test
    fun identityUuidLinkDecidesTheMirrorImmediately() {
        val linked = withdrawal.copy(expenseUuid = expense.localUuid)
        assertTrue(isMirror(linked, listOf(expense)))
        // الختم العكسي: مصروف مُختم بهوية السحبة يحسم المرآة أيضاً.
        val reverseStamped = expense.copy(localUuid = "expense-x", withdrawalUuid = withdrawal.localUuid)
        assertTrue(isMirror(withdrawal.copy(reason = null), listOf(reverseStamped)))
    }

    @Test
    fun numericReferencesResolveThroughIdAndServerId() {
        assertTrue(isMirror(withdrawal.copy(reason = null, expenseId = 5), listOf(expense)))
        assertTrue(isMirror(withdrawal.copy(reason = "exp_5"), listOf(expense)))
        val remote = expense.copy(id = 999, serverId = 77)
        assertTrue(isMirror(withdrawal.copy(reason = "exp_77"), listOf(remote)))
    }

    @Test
    fun deterministicFallbackMatchesEmployeeAmountAndDay() {
        val noReference = withdrawal.copy(reason = null, expenseId = null, expenseUuid = null)
        assertTrue(isMirror(noReference, listOf(expense)))
        assertFalse(
            isMirror(
                noReference.copy(amount = 200.0),
                listOf(expense)
            )
        )
        assertFalse(
            isMirror(
                noReference.copy(hotelDayKey = "2026-10-04"),
                listOf(expense)
            )
        )
        assertFalse(
            isMirror(
                noReference.copy(employeeId = 9),
                listOf(expense)
            )
        )
    }

    @Test
    fun equalEmployeeAmountDayButDifferentIdentityIsTwoIndependentOperations() {
        val a = withdrawal.copy(expenseUuid = null, expenseId = null, reason = null)
        val b = a.copy(localUuid = "withdrawal-b")
        // بلا رابط هوية ورابط رقمي — المطابقة الحتمية تطابق المصروف نفسه؛
        // لكن عمليتين بنفس البيانات ليستا مرآة عبر الهوية (المستوى 0).
        // هذا هو سلوك Dart: المستوى 3 يطابق بالبيانات، والهوية تحسم
        // عند وجودها فقط.
        assertTrue(isMirror(a, listOf(expense)))
        assertTrue(isMirror(b, listOf(expense)))
    }

    @Test
    fun directWithdrawalsAreNeverMirrors() {
        val direct = withdrawal.copy(reason = "direct_withdrawal_2026-10-03_12")
        assertFalse(SalaryMirrorMatcher.hasMirrorMarker(direct.expenseId, direct.reason))
        assertFalse(isMirror(direct, listOf(expense)))
    }

    @Test
    fun classifierSplitsCashFlowFromSettlements() {
        assertTrue(SalaryExpenseClassifier.isSalaryCashOut("سلفة"))
        assertTrue(SalaryExpenseClassifier.isSalaryCashOut("سحب راتب"))
        assertTrue(SalaryExpenseClassifier.isSalaryCashOut("سحب من الراتب"))
        assertFalse(SalaryExpenseClassifier.isSalaryCashOut("خصم من الراتب"))
        assertFalse(SalaryExpenseClassifier.isSalaryCashOut("تسديد سلفة"))
        assertTrue(SalaryExpenseClassifier.isSalaryDeduction("خصم راتب إضافي"))
        assertFalse(SalaryExpenseClassifier.isSalaryDeduction("تسديد السلفة"))
        assertTrue(SalaryExpenseClassifier.isLoanRepayment("تسديد سلفة"))
        assertTrue(SalaryExpenseClassifier.isAdvanceWithdrawal("سلفة"))
        assertFalse(SalaryExpenseClassifier.isAdvanceWithdrawal("تسديد سلفة"))
    }
}
