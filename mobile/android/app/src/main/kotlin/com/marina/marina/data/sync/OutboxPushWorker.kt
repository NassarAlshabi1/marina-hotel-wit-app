package com.marina.marina.data.sync

import android.content.Context
import androidx.work.BackoffPolicy
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import com.marina.marina.data.remote.SyncPreferences
import com.marina.marina.data.repository.OutboxRepository
import com.marina.marina.data.repository.SyncManager
import dagger.hilt.EntryPoint
import dagger.hilt.InstallIn
import dagger.hilt.android.EntryPointAccessors
import dagger.hilt.components.SingletonComponent
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.flow.first

/**
 * رفع outbox مضمون في الخلفية (offline-first): عمل فريد واحد بقيد شبكة
 * وباك أوف أسي، ينجو من موت العملية وإعادة التشغيل ويعمل عند عودة
 * الإنترنت دون فتح التطبيق أو تدخل المستخدم — توصية Android الرسمية
 * للعمل المؤجل المضمون (WorkManager). المسار الفوري في الواجهة
 * (AutoSyncEngine) يبقى كما هو؛ هذا شبكة أمان لا بديل، وقفل
 * SyncOperationRunner يمنع أي تصريفين متوازيين.
 *
 * لا علاقة له بتوليد الليالي: الليالي مشتقة محلياً بلا outbox بقرار
 * المالك، وهذا العامل يرفع صفوف outbox القائمة فقط.
 */
class OutboxPushWorker(
    appContext: Context,
    params: WorkerParameters
) : CoroutineWorker(appContext, params) {

    override suspend fun doWork(): Result {
        val entry = EntryPointAccessors.fromApplication(
            applicationContext, OutboxPushEntryPoint::class.java
        )
        val preferences = entry.preferences()
        // مفاتيح المستخدم تُحترم: معطّل = لا إعادة محاولة أبدية.
        if (!preferences.getCloudflareSyncEnabled() ||
            !preferences.getAutoSyncEnabled()
        ) {
            return Result.success()
        }
        if (entry.outboxRepository().pendingCount().first() <= 0) {
            return Result.success()
        }
        val outcome = entry.syncManager().pushOnlyOutcome()
        val stillPending = entry.outboxRepository().pendingCount().first()
        return when {
            stillPending <= 0 -> Result.success()
            // انشغال أو فشل عابر (شبكة/خادم/دخول): إعادة بباك أوف
            // أسي حتى تصل الصفوف — قيد الشبكة يمنع الحلقة الساخنة
            // والصفوف لا تُدفن أبداً من هنا.
            outcome.busy || outcome.transientFailure -> Result.retry()
            // فشل غير عابر متكرر: سقف وتصعيد مرئي بدل إعادة أبدية.
            // الصفوف تبقى pending (لا دفن) وتُستأنف عند فتح التطبيق/
            // تبديل إعداد/تعديل جديد يعيد الجدولة.
            runAttemptCount >= MAX_NON_TRANSIENT_ATTEMPTS -> {
                runCatching {
                    preferences.recordSyncError(
                        operation = "outbox_worker_escalated",
                        message = "توقف عامل الرفع بعد $runAttemptCount محاولات " +
                            "غير عابرة وبقاء $stillPending صفاً معلّقاً: " +
                            (outcome.failureMessage ?: "فشل غير عابر"),
                        pullCursor = preferences.getLastPullCursor(),
                        deviceId = preferences.getDeviceId()
                    )
                }
                Result.failure()
            }
            else -> Result.retry()
        }
    }

    @EntryPoint
    @InstallIn(SingletonComponent::class)
    interface OutboxPushEntryPoint {
        fun syncManager(): SyncManager
        fun preferences(): SyncPreferences
        fun outboxRepository(): OutboxRepository
    }

    companion object {
        const val UNIQUE_WORK_NAME = "marina-outbox-push"

        /** سقف محاولات الفشل غير العابر قبل التصعيد (لا دفن للصفوف). */
        const val MAX_NON_TRANSIENT_ATTEMPTS = 5

        /**
         * جدولة فريدة (REPLACE؛ UPDATE غير متاح في WorkManager 2.9.1): عشر تعديلات سريعة لا تصنع عشر
         * مزامنات، وتبديل Wi-Fi/إعادة التفعيل يحدّث قيد العمل
         * المعلّق بدل KEEP الذي كان يبقي UNMETERED قديماً بعد إيقاف
         * «Wi-Fi فقط» فيعلق الرفع على بيانات الجوال إلى الأبد.
         */
        fun enqueue(context: Context, wifiOnly: Boolean) {
            val constraints = Constraints.Builder()
                .setRequiredNetworkType(
                    if (wifiOnly) NetworkType.UNMETERED else NetworkType.CONNECTED
                )
                .build()
            val request = OneTimeWorkRequestBuilder<OutboxPushWorker>()
                .setConstraints(constraints)
                .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 30, TimeUnit.SECONDS)
                .build()
            WorkManager.getInstance(context.applicationContext)
                .enqueueUniqueWork(UNIQUE_WORK_NAME, ExistingWorkPolicy.REPLACE, request)
        }

        /** إلغاء عند تعطيل المزامنة: لا عمل قديم ينهض بعد إعادة تفعيل بقيد منتهٍ. */
        fun cancel(context: Context) {
            WorkManager.getInstance(context.applicationContext)
                .cancelUniqueWork(UNIQUE_WORK_NAME)
        }
    }
}
