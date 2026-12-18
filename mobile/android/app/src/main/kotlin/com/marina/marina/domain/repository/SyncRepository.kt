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
    /** مفتاح مزامنة Cloudflare الرئيسي — الواجهة تُظهر التعطيل صراحة. */
    fun isCloudflareSyncEnabled(): Boolean = true
    suspend fun syncNow(): SyncUiState
    /** Incremental pull from the saved cursor, without push or a manual cursor reset.
     * Initial bootstrap / pending replay / epoch recovery remain manager-owned safeguards. */
    suspend fun pullOnly(): Int

    /**
     * سحب بنتيجة مهيكلة. [onAccepted] يُستدعى لحظة قبول قفل
     * المزامنة فعلاً — لا قبلها — كي لا يعرض الزر سبينر اتجاهي
     * بينما الجاري مزامنة تلقائية سبقته (مراجعة 2026-12-18 #6).
     */
    suspend fun pullOnlyOutcome(onAccepted: () -> Unit = {}): PullOutcome {
        val count = pullOnly()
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
    suspend fun pushOnly(): Int

    /**
     * رفع بنتيجة مهيكلة صادقة: مطبَّق مقابل متجاوز/مكرر، وفشل
     * شبكة كامل مميَّز عن «رُفع 0». [onAccepted] عند قبول القفل فقط.
     */
    suspend fun pushOnlyOutcome(onAccepted: () -> Unit = {}): PushOutcome {
        val count = pushOnly()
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
