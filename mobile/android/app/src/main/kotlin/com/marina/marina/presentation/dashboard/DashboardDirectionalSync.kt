package com.marina.marina.presentation.dashboard

import com.marina.marina.domain.repository.SyncRepository
import kotlinx.coroutines.flow.first

const val DASHBOARD_SYNC_BUSY_MESSAGE = "توجد عملية مزامنة أخرى جارية"

/**
 * Manual directional sync. [onAccepted] fires only when the shared
 * sync lock actually accepts this direction — the spinner direction
 * must never claim a push while an automatic sync won the race (#6).
 * Busy is a fixed message from the outcome contract, never whatever
 * stale success text lastMessage happens to hold.
 */
internal suspend fun runDashboardDirectionalSync(
    sync: SyncRepository,
    push: Boolean,
    onAccepted: () -> Unit = {}
): DashboardEvent {
    if (sync.syncState.value.isSyncing) {
        return DashboardEvent.Error(DASHBOARD_SYNC_BUSY_MESSAGE)
    }
    val outstanding = sync.undeliveredCount().first()
    if (!push && outstanding > 0) {
        return DashboardEvent.Error("يجب رفع $outstanding تغييراً محلياً قبل السحب")
    }
    if (!push) {
        // pullOnly uses the durable delta cursor. Full pull belongs to
        // the explicit settings action.
        val outcome = sync.pullOnlyOutcome(onAccepted)
        if (outcome.busy) return DashboardEvent.Error(DASHBOARD_SYNC_BUSY_MESSAGE)
        outcome.failureMessage?.let { return DashboardEvent.SyncFailed(it) }
        return DashboardEvent.SyncCompleted(
            pushedCount = 0,
            pulledCount = outcome.pulledCount,
            isPush = false
        )
    }
    val outcome = sync.pushOnlyOutcome(onAccepted)
    if (outcome.busy) return DashboardEvent.Error(DASHBOARD_SYNC_BUSY_MESSAGE)
    if (outcome.isFailure) {
        return DashboardEvent.SyncFailed(
            outcome.failureMessage ?: "فشل الرفع: تعذر الاتصال بالخادم — بقيت التغييرات معلّقة"
        )
    }
    // صفوف dead-letter تبقى بعد دورة ناجحة — تُعرض منفصلة بجانب
    // النجاح بدل ادعاء «كل شيء رُفع». والباقي قد يشمل صفوفاً أُنشئت
    // أثناء الرفع لم تُحاوَل بعد، فالصياغة «لم تُرفع بعد» (#9).
    val remaining = sync.undeliveredCount().first()
    val deadLetters = sync.deadLetterCount().first()
    return DashboardEvent.SyncCompleted(
        pushedCount = outcome.appliedCount,
        pulledCount = 0,
        remainingCount = remaining,
        isPush = true,
        deadLetterCount = deadLetters,
        supersededCount = outcome.supersededCount,
        partialTransientFailure = outcome.isPartialTransient,
        failureReason = outcome.failureReason
    )
}

/** نص نتيجة المزامنة ونوعها — مصدر واحد للسناك-بار والبطاقة الدائمة. */
internal data class DashboardSyncMessage(val text: String, val isWarning: Boolean)

internal fun dashboardSyncMessage(
    event: DashboardEvent,
    canOpenConflicts: Boolean
): DashboardSyncMessage = when (event) {
    is DashboardEvent.SyncCompleted -> {
        val warning = event.remainingCount > 0 || event.deadLetterCount > 0 ||
            event.supersededCount > 0 || event.partialTransientFailure
        DashboardSyncMessage(
            text = buildString {
                when {
                    event.isPush && event.pushedCount == 0 &&
                        event.supersededCount == 0 && event.remainingCount == 0 ->
                        append("لا تغييرات معلّقة للرفع")
                    event.isPush -> append("تم رفع ${event.pushedCount} تغيير")
                    else -> append("تم سحب ${event.pulledCount} سجل")
                }
                if (event.supersededCount > 0) {
                    append(" — ${event.supersededCount} لم تُطبَّق وبقيت نسخة الخادم (سُجّلت تعارضاً)")
                }
                if (event.partialTransientFailure) {
                    append(" — وتعذر رفع الباقي: ${event.failureReason ?: "تعذر الاتصال بالخادم"}")
                }
                if (event.remainingCount > 0) {
                    append(" — تبقّى ${event.remainingCount} لم تُرفع بعد")
                }
                if (event.deadLetterCount > 0) {
                    append(" — ${event.deadLetterCount} في dead-letter تحتاج مراجعة")
                    append(if (canOpenConflicts) " من شاشة معالجة التعارضات" else " — أبلغ المدير")
                }
            },
            isWarning = warning
        )
    }
    is DashboardEvent.SyncFailed -> DashboardSyncMessage(event.message, isWarning = true)
    is DashboardEvent.Error -> DashboardSyncMessage(event.message, isWarning = true)
    is DashboardEvent.AutoPullSucceeded ->
        DashboardSyncMessage("تم سحب ${event.pulledCount} سجل جديد من Cloudflare تلقائياً", false)
    is DashboardEvent.RoomStatusUpdated ->
        DashboardSyncMessage("تم تحديث حالة الغرفة ${event.roomNumber} إلى ${event.newStatus}", false)
}
