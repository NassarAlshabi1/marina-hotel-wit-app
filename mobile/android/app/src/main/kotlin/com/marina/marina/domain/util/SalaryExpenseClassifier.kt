package com.marina.marina.domain.util

/**
 * تصنيف أنواع مصاريف الرواتب — مصدر الحقيقة الموحّد للتدفق النقدي.
 * Port 1:1 من `lib/services/salary_expense_classifier.dart`
 * (فرع `refactor/performance-fixes-v2`).
 *
 * ✅ القاعدة المحاسبية (طلب صاحب الفندق):
 * «مصروفات الرواتب يجب أن تساوي استحقاقات الموظف» — أي أن كل ما يُحسب
 * مصروف رواتب في التقارير يجب أن يكون نقداً خرج فعلاً للموظف، وكل نقد
 * خرج للموظف يجب أن يُخصم من استحقاقه — بطريقة متطابقة في الطرفين.
 *
 * 1. **تدفق نقدي (Cash Out)** — `رواتب` / `سحب راتب` / `سحب من الراتب` /
 *    `سلفة`: المبلغ خرج من الصندوق إلى الموظف فعلاً.
 * 2. **تسويات استحقاق (Deductions)** — `خصم من الراتب` / `خصم راتب` /
 *    `خصم` / `غياب`: لا يخرج منها نقد، إنما تنقص صافي الاستحقاق فقط.
 *    تُخزَّن في جدول expenses موجبة المبلغ لكنها ليست مصروفات نقدية ولا
 *    تدخل التقارير النقدية إطلاقاً.
 * 3. **تسديد سلفة** — عملية سداد لا سحب ولا خصم: يُفحص قبل «سلفة» لأن
 *    النص يحتويها، وإلا عُدّت سلفة جديدة خطأً.
 *
 * ملاحظة توافق: مُصنّف السجل اليتيم أوسع عمداً (يشمل الخصوم) — لا
 * تستخدمه للتقارير النقدية.
 */
object SalaryExpenseClassifier {

    /** أنواع التدفق النقدي للموظف (سحب + سلفة). */
    private val cashOutTypes = listOf("رواتب", "سحب راتب", "سحب من الراتب", "سلفة")

    /** أنواع تسويات الاستحقاق (خصوم بلا تدفق نقدي). */
    private val deductionTypes = listOf("خصم من الراتب", "خصم راتب", "خصم", "غياب")

    /** نوع تسديد السلفة — سداد رصيد لا سحباً جديداً ولا خصماً. */
    const val LOAN_REPAYMENT_TYPE = "تسديد سلفة"

    /** هل النوع عملية تسديد سلفة (سداد رصيد لا سحباً جديداً)؟ */
    fun isLoanRepayment(type: String?): Boolean {
        val normalized = (type ?: "").trim()
        if (normalized.isEmpty()) return false
        return normalized.contains("تسديد سلفة") || normalized.contains("تسديد السلفة")
    }

    /**
     * هل النtype يمثل نقداً خرج للموظف فعلاً (سحب راتب أو سلفة)؟
     * هذا التعريف الصحيح لـ«مصروفات الرواتب» في كل التقارير النقدية.
     * تسديد السلفة ليس نقداً خرج للموظف — يُفحص أولاً لأن النص يحتوي «سلفة».
     */
    fun isSalaryCashOut(type: String): Boolean {
        val normalized = type.trim()
        if (normalized.isEmpty()) return false
        if (isLoanRepayment(normalized)) return false
        if (normalized.contains("سلفة")) return true
        for (keyword in cashOutTypes) {
            if (normalized.contains(keyword)) return true
        }
        return false
    }

    /**
     * هل النوع تسوية استحقاق بلا تدفق نقدي (خصم / غياب)؟
     * تسديد السلفة ليس خصماً — يُحتسب في خانة التسديدات المستقلة.
     */
    fun isSalaryDeduction(type: String?): Boolean {
        val normalized = (type ?: "").trim()
        if (normalized.isEmpty()) return false
        if (isLoanRepayment(normalized)) return false
        for (keyword in deductionTypes) {
            if (normalized.contains(keyword)) return true
        }
        return false
    }

    /** هل النوع مرتبط بالرواتب بأي شكل (نقدي أو تسوية أو تسديد)؟ */
    fun isSalaryRelated(type: String): Boolean =
        isSalaryCashOut(type) || isSalaryDeduction(type) || isLoanRepayment(type)

    /** هل السحب من نوع سلفة (يُحسب ضمن السلف لا ضمن السحبيات)؟ */
    fun isAdvanceWithdrawal(withdrawalType: String?): Boolean {
        val normalized = (withdrawalType ?: "").trim()
        if (normalized.isEmpty()) return false
        if (isLoanRepayment(normalized)) return false
        return normalized.contains("سلفة")
    }
}
