package com.marina.marina.data.sync

import android.content.Context
import android.util.Log
import androidx.core.content.ContextCompat
import androidx.work.BackoffPolicy
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkInfo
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
        val outcome = entry.syncManager().pushOnlyOutcome(silent = true)
        val stillPending = entry.outboxRepository().pendingCount().first()
        return when {
            stillPending <= 0 -> {
                // رفع استُؤنف بنجاح: العلم المرئي على الشاشة الرئيسية
                // (إن كان مضبوطاً من تصعيد سابق) لم يعد يصف الواقع.
                runCatching { preferences.setOutboxWorkerEscalated(false) }
                Result.success()
            }
            // انشغال أو فشل عابر (شبكة/خادم/دخول): إعادة بباك أوف
            // أسي حتى تصل الصفوف — قيد الشبكة يمنع الحلقة الساخنة
            // والصفوف لا تُدفن أبداً من هنا.
            outcome.busy || outcome.transientFailure -> Result.retry()
            // فشل غير عابر متكرر: سقف وتصعيد مرئي بدل إعادة أبدية.
            // الصفوف تبقى pending (لا دفن) وتُستأنف عند فتح التطبيق/
            // تبديل إعداد/تعديل جديد يعيد الجدولة.
            runAttemptCount >= MAX_NON_TRANSIENT_ATTEMPTS -> {
                val message = "توقف عامل الرفع بعد $runAttemptCount محاولات " +
                    "غير عابرة وبقاء $stillPending صفاً معلّقاً: " +
                    (outcome.failureMessage ?: "فشل غير عابر")
                android.util.Log.w(TAG, message)
                runCatching {
                    preferences.recordSyncError(
                        operation = "outbox_worker_escalated",
                        message = message,
                        pullCursor = preferences.getLastPullCursor(),
                        deviceId = preferences.getDeviceId()
                    )
                }
                runCatching { preferences.setOutboxWorkerEscalated(true) }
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
        private const val TAG = "OutboxPushWorker"
        const val UNIQUE_WORK_NAME = "marina-outbox-push"

        /** سقف محاولات الفشل غير العابر قبل التصعيد (لا دفن للصفوف). */
        const val MAX_NON_TRANSIENT_ATTEMPTS = 5

        /**
         * سياسة الجدولة بحسب حالة العمل الفريد (تدقيق 2026-12-20
         * بند 15؛ UPDATE غير متاح في WorkManager 2.9.1):
         *  • عمل جارٍ (RUNNING): APPEND_OR_REPLACE — لا يُلغى رفع
         *    بدأ فعلاً (REPLACE كان يلغيه في منتصف الدفعة)، ويُلحق
         *    تشغيل لاحق بالقيد الجديد يلتقط ما أُدرج بعد فحص
         *    المعلّق في التشغيل الجاري فلا يعلق صف حتى محفّز آخر.
         *  • غير ذلك (معلّق/منتهٍ/لا عمل): REPLACE — تحديث قيد
         *    المعلّق عند تبديل Wi-Fi/إعادة التفعيل بدل KEEP الذي
         *    كان يبقي UNMETERED قديماً بعد إيقاف «Wi-Fi فقط»
         *    فيعلق الرفع على بيانات الجوال إلى الأبد. إلغاء المعلّق
         *    وحده لا يمس رفعاً جارياً.
         */
        internal fun policyFor(states: List<WorkInfo.State>): ExistingWorkPolicy = when {
            // متابِع معلّق خلف الجاري أصلاً: جدولة أخرى لا تضيف إلا
            // حلقة سلسلة تنتهي بفحص طابور فارغ.
            states.any { it == WorkInfo.State.RUNNING } &&
                states.any {
                    it == WorkInfo.State.ENQUEUED || it == WorkInfo.State.BLOCKED
                } -> ExistingWorkPolicy.KEEP
            states.any { it == WorkInfo.State.RUNNING } ->
                ExistingWorkPolicy.APPEND_OR_REPLACE
            else -> ExistingWorkPolicy.REPLACE
        }

        /**
         * جدولة فريدة: عشر تعديلات سريعة لا تصنع عشر مزامنات.
         * الحالة تُقرأ أولاً ثم تُجدول بالسياسة المناسبة أعلاه؛
         * سباق ضيّق يبقى بين القراءة والجدولة (عمل يبدأ بينهما
         * فيُلغى بـREPLACE) لكن نافذته لحظة بدل كل جدولة، وصفوفه
         * تبقى pending يعيدها التشغيل البديل نفسه.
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
            // غياب التهيئة (Robolectric بلا مزوّد androidx.startup، أو
            // مزوّد معطّل في بناء مستقبلي) لا يجوز أن يُسقط الإطلاق:
            // شبكة الأمان الخلفية وحدها تتوقف، والرفع الفوري في
            // الواجهة (AutoSyncEngine) يبقى يعمل. في الإنتاج المزوّد
            // مدمج فيهيّئ WorkManager قبل أي نشاط فلا يتغير شيء.
            val appContext = context.applicationContext
            try {
                val workManager = WorkManager.getInstance(appContext)
                val infos = workManager.getWorkInfosForUniqueWork(UNIQUE_WORK_NAME)
                infos.addListener(
                    {
                        val states = runCatching { infos.get() }
                            .getOrNull().orEmpty().map { it.state }
                        try {
                            workManager.enqueueUniqueWork(
                                UNIQUE_WORK_NAME, policyFor(states), request
                            )
                        } catch (notInitialized: IllegalStateException) {
                            Log.w(
                                TAG,
                                "WorkManager غير مهيأ — تخطي جدولة رفع الخلفية",
                                notInitialized
                            )
                        }
                    },
                    ContextCompat.getMainExecutor(appContext)
                )
            } catch (notInitialized: IllegalStateException) {
                Log.w(TAG, "WorkManager غير مهيأ — تخطي جدولة رفع الخلفية", notInitialized)
            }
        }

        /** إلغاء عند تعطيل المزامنة: لا عمل قديم ينهض بعد إعادة تفعيل بقيد منتهٍ. */
        fun cancel(context: Context) {
            try {
                WorkManager.getInstance(context.applicationContext)
                    .cancelUniqueWork(UNIQUE_WORK_NAME)
            } catch (notInitialized: IllegalStateException) {
                Log.w(TAG, "WorkManager غير مهيأ — لا عمل خلفي لإلغائه", notInitialized)
            }
        }
    }
}
