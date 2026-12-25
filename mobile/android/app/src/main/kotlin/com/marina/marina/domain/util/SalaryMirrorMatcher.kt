package com.marina.marina.domain.util

import com.marina.marina.domain.model.Expense

/**
 * مطابِق مرايا السحوبات — مصدر الحقيقة الموحّد لمنع الاحتساب المزدوج.
 * Port 1:1 من `lib/services/salary_mirror_matcher.dart`
 * (فرع `refactor/performance-fixes-v2`).
 *
 * المشكلة المُثبتة (حالة «الاورمو محمد»): جهاز المصدر ينشئ مصروف «سحب
 * راتب» + سحبة مرآة reason=exp_<id>؛ عند الدفع للسحابة لا يحمل المصروف
 * معرفاً رقمياً، فعلى أي جهاز آخر يأخذ المصروف id محلياً جديداً وتبقى
 * السحبة تشير لمعرف ميت — المطابقة بالمعرفات تفشل والسحبة تُعَد مرة
 * ثانية (عد مزدوج في الاستحقاق والتقارير).
 *
 * المستويات:
 *  0 — الهوية (الحاسم، عابر للأجهزة): `سحبة.expenseUuid == مصروف.localUuid`
 *      أو العكس `مصروف.withdrawalUuid == سحبة.localUuid`.
 *  1 — عمود `expense_id` يشير لمصروف محلي مقروء.
 *  2 — `reason=exp_N`: N معرف محلي أو serverId لمصروف مقروء.
 *  3 — مطابقة حتمية ضمن مصروفات نفس الموظف: نوع نقدي + مبلغ + يوم.
 *
 * المستوى الرابع (تجاهل المبلغ) أُزيل من المطابقة التشغيلية بقرار وثيقة
 * الربط §6.3 — المطابقة الاستدلالية لا تُستخدم تشغيلياً.
 *
 * قراءة فقط — بلا أي كتابة في قاعدة البيانات.
 */
object SalaryMirrorMatcher {

    /** أبسط تمثيل لمصروف لغرض المطابقة — يعزل المطابِق عن نموذج المجال. */
    data class MirrorExpenseCandidate(
        val id: Long,
        val serverId: Int?,
        val expenseType: String,
        val amount: Double,
        val date: String?,
        val hotelDayKey: String?,
        val relatedId: Long?,
        /** هوية المصروف الثابتة عبر الأجهزة (المستوى 0). */
        val localUuid: String?,
        /** الختم العكسي: هوية المرآة المرتبطة بهذا المصروف (المستوى 0). */
        val withdrawalUuid: String?
    )

    fun fromExpense(expense: Expense): MirrorExpenseCandidate = MirrorExpenseCandidate(
        id = expense.id,
        serverId = expense.serverId,
        expenseType = expense.expenseType,
        amount = expense.amount,
        date = expense.date,
        hotelDayKey = expense.hotelDayKey,
        relatedId = expense.relatedId,
        localUuid = expense.localUuid,
        withdrawalUuid = expense.withdrawalUuid
    )

    /** نمط معرف المرآة في `reason`: `exp_<رقم>`. */
    private val expReasonRegex = Regex("""exp_(\d+)""")

    /** حارس الختم الذاتي الفاسد: مصروف مُختم بهويته هو. */
    private fun isSelfStamped(candidate: MirrorExpenseCandidate): Boolean =
        candidate.withdrawalUuid?.trim().orEmpty() == candidate.localUuid?.trim().orEmpty() &&
            candidate.localUuid?.trim().orEmpty().isNotEmpty()

    /**
     * هل سحبة الرواتب هذه مرآة لمصروف مقروء (فلا تُعَد نقداً مرة ثانية)؟
     */
    fun isMirrorOfReadExpense(
        expenseUuid: String?,
        withdrawalLocalUuid: String?,
        expenseId: Long?,
        reason: String?,
        amount: Double,
        hotelDayKey: String?,
        withdrawDate: String,
        employeeId: Long,
        expenses: List<MirrorExpenseCandidate>
    ): Boolean {
        // ── الحارس: السحوبات المباشرة الحقيقية ليست مرايا أبداً ──
        val rawReason0 = (reason ?: "").trim()
        if (rawReason0.startsWith("direct_withdrawal_")) return false

        // ── المستوى 0: هوية العملية (UUID) — حتمي وعابر للأجهزة ──
        val eu = (expenseUuid ?: "").trim()
        if (eu.isNotEmpty()) {
            for (e in expenses) {
                val candUuid = (e.localUuid ?: "").trim()
                if (candUuid.isNotEmpty() && candUuid == eu) return true
            }
        }
        val wlu = (withdrawalLocalUuid ?: "").trim()
        if (wlu.isNotEmpty()) {
            for (e in expenses) {
                val stamped = (e.withdrawalUuid ?: "").trim()
                if (stamped.isEmpty() || isSelfStamped(e)) continue
                if (stamped == wlu) return true
            }
        }

        // ── المستوى 1: عمود expense_id → مصروف محلي مقروء ──
        if (expenseId != null && expenseId > 0) {
            for (e in expenses) {
                if (e.id == expenseId) return true
            }
        }

        // ── المستوى 2: reason=exp_N → معرف مصروف محلي مقروء ──
        val rawReason = (reason ?: "").trim()
        if (rawReason.isNotEmpty()) {
            val match = expReasonRegex.find(rawReason)
            if (match != null) {
                val n = match.groupValues[1].toLongOrNull()
                if (n != null) {
                    for (e in expenses) {
                        if (e.id == n) return true
                    }
                    // 2-ب: معرف جهاز المصدر محفوظ في serverId للمصروف
                    for (e in expenses) {
                        val sourceServerId = e.serverId
                        if (sourceServerId != null && sourceServerId.toLong() == n) return true
                    }
                }
            }
        }

        // ── المستوى 3: مطابقة بيانات حتمية (نفس الموظف + نقدي + مبلغ + يوم) ──
        for (e in expenses) {
            if (!SalaryExpenseClassifier.isSalaryCashOut(e.expenseType)) continue
            if (e.relatedId != employeeId) continue
            if (kotlin.math.abs(e.amount) != kotlin.math.abs(amount)) continue
            if (!sameDay(e, hotelDayKey, withdrawDate)) continue
            return true
        }
        return false
    }

    /**
     * المستويات 0/1/2: حلّ رابط المرآة إلى id مصروف محلي **حقيقي**.
     * يعيد null إن لم يوجد رابط مباشر (سحبة مباشرة، رابط أجنبي، أو بلا
     * علامة مرآة إطلاقاً).
     */
    fun resolveLinkedExpenseId(
        expenseUuid: String?,
        expenseId: Long?,
        reason: String?,
        expenses: List<MirrorExpenseCandidate>
    ): Long? {
        val rawReason = (reason ?: "").trim()
        if (rawReason.startsWith("direct_withdrawal_")) return null

        val eu = (expenseUuid ?: "").trim()
        if (eu.isNotEmpty()) {
            for (e in expenses) {
                val candUuid = (e.localUuid ?: "").trim()
                if (candUuid.isNotEmpty() && candUuid == eu) return e.id
            }
        }

        if (expenseId != null && expenseId > 0) {
            for (e in expenses) {
                if (e.id == expenseId) return e.id
            }
        }

        if (rawReason.isNotEmpty()) {
            val match = expReasonRegex.find(rawReason)
            if (match != null) {
                val n = match.groupValues[1].toLongOrNull()
                if (n != null) {
                    for (e in expenses) {
                        if (e.id == n) return e.id
                    }
                    for (e in expenses) {
                        val sourceServerId2 = e.serverId
                        if (sourceServerId2 != null && sourceServerId2.toLong() == n) return e.id
                    }
                }
            }
        }
        return null
    }

    /** هل تحمل السحبة علامة مرآة (رابط لمصروف) بغض النظر عن نجاح حلّه؟ */
    fun hasMirrorMarker(expenseId: Long?, reason: String?): Boolean {
        val rawReason = (reason ?: "").trim()
        if (rawReason.startsWith("direct_withdrawal_")) return false
        if (expenseId != null && expenseId > 0) return true
        return expReasonRegex.containsMatchIn(rawReason)
    }

    /**
     * مقارنة اليوم الفندقي المحلول للطرفين (المخزّن يغلب، والغائب
     * يُشتق من وقت التسجيل بحدّ 14:01): مرآة سُجّلت 01:00 صباحاً
     * بلا مفتاح تطابق مصروف يومها الفندقي السابق، لا تسقط لمقارنة
     * تاريخ تقويمي لا يتساوى أصلاً مع طابع كامل.
     */
    private fun sameDay(
        e: MirrorExpenseCandidate,
        withdrawalHotelDayKey: String?,
        withdrawDate: String
    ): Boolean {
        val eDay = HotelTimeEngine.resolvePaymentHotelDayKey(e.hotelDayKey, e.date)
            ?: return false
        val wDay = HotelTimeEngine.resolvePaymentHotelDayKey(
            withdrawalHotelDayKey, withdrawDate
        ) ?: return false
        return eDay == wDay
    }
}
