package com.marina.marina.domain.model

data class SyncUiState(
    val isSyncing: Boolean = false,
    val lastSyncAt: Long = 0,
    val lastMessage: String = "",
    val isError: Boolean = false,
    val pushedCount: Int = 0,
    val pulledCount: Int = 0
)

/**
 * نتيجة دفع مهيكلة صادقة (مراجعة زر رفع Dashboard 2026-12-18):
 * [appliedCount] طُبّق فعلاً على الخادم، و[supersededCount] سُلّم
 * من الطابور دون تطبيق كما هو (superseded/lost_race/duplicate/
 * تعارض دمج أو حقول مسقَطة — نسخة الخادم بقيت وسُجّل تعارض مرئي).
 * خلطهما في «تم رفع X» كان يدّعي وصول تعديلات لم تصل.
 */
data class PushOutcome(
    val appliedCount: Int = 0,
    val supersededCount: Int = 0,
    /** فشل عابر (شبكة/408/429/5xx/دخول) أثناء الدورة. */
    val transientFailure: Boolean = false,
    /** عملية مزامنة أخرى كانت جارية فلم يبدأ الدفع أصلاً. */
    val busy: Boolean = false,
    /** سبب فشل صريح يصلح للعرض كما هو. */
    val failureMessage: String? = null,
    /** سبب الاتصال الدقيق (DNS/مهلة/TLS/HTTP) عند فشل عابر. */
    val failureReason: String? = null,
    /**
     * عمليات رفضها الخادم permission_revoked (سُحبت صلاحية
     * منفّذها) وبقيت dead-letter مرئية — ليست مسلَّمة ولا فشلاً
     * عابراً؛ SyncManager يسحب دلتا بعدها ليعمل حارس الجلسة فوراً.
     */
    val permissionRevokedCount: Int = 0
) {
    val deliveredCount: Int get() = appliedCount + supersededCount

    /** فشل كامل: لم يُسلَّم شيء والسبب انشغال أو رسالة أو شبكة. */
    val isFailure: Boolean
        get() = busy || failureMessage != null ||
            (transientFailure && deliveredCount == 0)

    /** نجاح جزئي: سُلّم بعضها وبقي فشل عابر على الباقي. */
    val isPartialTransient: Boolean get() = transientFailure && deliveredCount > 0
}

/** نتيجة سحب مهيكلة: الانشغال مميَّز عن الفشل الحقيقي. */
data class PullOutcome(
    val pulledCount: Int = 0,
    val busy: Boolean = false,
    val failureMessage: String? = null
) {
    val isFailure: Boolean get() = busy || failureMessage != null
}
