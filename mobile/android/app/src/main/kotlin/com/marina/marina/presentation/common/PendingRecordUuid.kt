package com.marina.marina.presentation.common

import androidx.lifecycle.SavedStateHandle
import java.util.UUID

/**
 * هوية مزامنة (local_uuid) ثابتة لسجل قيد الإنشاء عبر إعادات المحاولة.
 *
 * ✅ (مراجعة 2026-12-30) النماذج كانت تُنشئ السجل بلا هوية فيمنحه
 * المستودع UUID جديداً عند كل محاولة: نقرة مزدوجة، أو إعادة محاولة بعد
 * أن نُفِّذ الإدراج وضاع حدث نجاحه (انهيار/قتل العملية قبل عرض النجاح)،
 * تُنشئ سجلاً **ثانياً** بمالية ثانية — دفعة أو سداد دين أو مصروفاً —
 * ولا مستودع يستطيع كشف التكرار لأن الهوية مختلفة.
 *
 * العقد:
 *  - [get]: هوية الطلب الجاري. تُنشأ مرة وتُحفظ في [SavedStateHandle]
 *    فتبقى عبر إعادة إنشاء الشاشة وموت العملية؛ كل إعادة محاولة للطلب
 *    نفسها تحملها فيعيدة المستودع الصف القائم (إدراج idempotent).
 *  - [consume]: بعد نجاح مثبت يُستهل طلب جديد بهوية جديدة — بلا ذلك
 *    كان السجل الثاني في الشاشة نفسها يُردّ بصف الأول.
 *  - عند الفشل لا تُستهلك: إعادة المحاولة بهوية الطلب نفسه.
 */
class PendingRecordUuid(
    private val handle: SavedStateHandle,
    private val key: String
) {
    private var cached: String? = handle.get<String>(key)?.takeIf { it.isNotBlank() }

    /** هوية الطلب الجاري (تُنشأ عند أول طلب وتثبت حتى تُستهلك). */
    fun get(): String = cached ?: UUID.randomUUID().toString().also { minted ->
        cached = minted
        handle[key] = minted
    }

    /** اكتمل الطلب بنجاح: الطلب التالي سجل جديد. */
    fun consume() {
        cached = null
        handle.remove<String>(key)
    }
}
