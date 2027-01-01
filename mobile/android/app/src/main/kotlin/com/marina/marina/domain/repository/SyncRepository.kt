package com.marina.marina.domain.repository

import com.marina.marina.domain.model.PullOutcome
import com.marina.marina.domain.model.PushOutcome
import com.marina.marina.domain.model.SyncUiState
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.flowOf

interface SyncRepository {
    val syncState: StateFlow<SyncUiState>
    fun pendingCount(): Flow<Int>
    fun undeliveredCount(): Flow<Int> = pendingCount()
    /** Dead-letter rows kept for manual review; never counted as pending. */
    fun deadLetterCount(): Flow<Int> = flowOf(0)
    /**
     * صفوف pending تجاوزت سقف محاولات [OutboxPushWorker] غير العابرة
     * وتوقّف الوركر عن إعادة المحاولة تلقائياً — مرئية فقط عبر شاشة
     * تشخيص المزامنة حتى الآن؛ هذه تتيح شارة تحذير على الشاشة
     * الرئيسية أيضاً. تُبنى من علم محفوظ × عدّ pending حي، فتُغلق
     * تلقائياً بمجرد وصول الصفوف (لا حاجة لمسح صريح من كل مسار نجاح).
     */
    fun hasEscalatedOutboxWork(): Flow<Boolean> = flowOf(false)
    /** مفتاح مزامنة Cloudflare الرئيسي — الواجهة تُظهر التعطيل صراحة. */
    fun isCloudflareSyncEnabled(): Boolean = true
    /** [silent]: دورة خلفية تلقائية لا تنشر حالة واجهة أبداً (لا اهتزاز شاشة). */
    suspend fun syncNow(silent: Boolean = false): SyncUiState
    /** Incremental pull from the saved cursor, without push or a manual cursor reset.
     * Initial bootstrap / pending replay / epoch recovery remain manager-owned safeguards. */
    suspend fun pullOnly(silent: Boolean = false): Int

    /**
     * سحب بنتيجة مهيكلة. [onAccepted] يُستدعى لحظة قبول قفل
     * المزامنة فعلاً — لا قبلها — كي لا يعرض الزر سبينر اتجاهي
     * بينما الجاري مزامنة تلقائية سبقته (مراجعة 2026-12-18 #6).
     */
    suspend fun pullOnlyOutcome(onAccepted: () -> Unit = {}, silent: Boolean = false): PullOutcome {
        val count = pullOnly(silent)
        return if (count < 0) {
            PullOutcome(
                failureMessage = syncState.value.lastMessage
                    .ifBlank { "تعذر السحب؛ أعد المحاولة" }
            )
        } else {
            PullOutcome(pulledCount = count)
        }
    }

    /** ✅ رفع فقط بدون سحب — يفرّغ outbox إلى السيرفر (نظير sync(push:true, pull:false) في Dart). */
    suspend fun pushOnly(silent: Boolean = false): Int

    /**
     * رفع بنتيجة مهيكلة صادقة: مطبَّق مقابل متجاوز/مكرر، وفشل
     * شبكة كامل مميَّز عن «رُفع 0». [onAccepted] عند قبول القفل فقط.
     */
    suspend fun pushOnlyOutcome(onAccepted: () -> Unit = {}, silent: Boolean = false): PushOutcome {
        val count = pushOnly(silent)
        return if (count < 0) {
            PushOutcome(
                failureMessage = syncState.value.lastMessage
                    .ifBlank { "تعذر الرفع؛ أعد المحاولة" }
            )
        } else {
            PushOutcome(appliedCount = count)
        }
    }

    /**
     * ✅ السحب الكامل — إعادة ضبط مؤشر السحب + جلب كل البيانات من الصفر
     * (سحب فقط بدون رفع — نظير fullSync(push:false) في Dart).
     */
    suspend fun fullPull(): Int
}
