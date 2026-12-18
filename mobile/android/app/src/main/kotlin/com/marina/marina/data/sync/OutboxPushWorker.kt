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
            // انشغال بمزامنة أخرى أو فشل عابر (شبكة/5xx/دخول): إعادة
            // بباك أوف WorkManager الأسي حتى تصل الصفوف.
            outcome.busy || outcome.transientFailure -> Result.retry()
            // فشل صريح غير عابر مع بقاء صفوف: إعادة أيضاً — الصفوف
            // لا تُدفن هنا، والباك أوف يمنع الحلقة الساخنة.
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

        /**
         * جدولة فريدة (KEEP): عشر تعديلات سريعة لا تصنع عشر مزامنات،
         * وعمل جارٍ لا يُلغى بجدولة جديدة. قيد الشبكة يطابق إعداد
         * المستخدم: CONNECTED عادة، UNMETERED عند «Wi-Fi فقط».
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
                .enqueueUniqueWork(UNIQUE_WORK_NAME, ExistingWorkPolicy.KEEP, request)
        }
    }
}
