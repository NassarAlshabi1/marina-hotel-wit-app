package com.marina.marina.data.repository

import com.marina.marina.data.remote.CloudflareConfig
import com.marina.marina.data.remote.CloudflareSyncService
import com.marina.marina.data.remote.SyncPreferences
import com.marina.marina.data.sync.MAX_SANE_PULL_CURSOR_FUTURE
import com.marina.marina.data.sync.SyncEpochPolicy
import com.marina.marina.data.sync.PullCursorPosition
import com.marina.marina.data.sync.SyncOperationRunner
import com.marina.marina.data.sync.evaluateStoredCursor
import com.marina.marina.data.sync.isPendingCursorSafeToInstall
import com.marina.marina.data.sync.isServerCursorRejected
import com.marina.marina.data.sync.tombstoneSweepDue
import com.marina.marina.domain.model.PullOutcome
import com.marina.marina.domain.model.PushOutcome
import com.marina.marina.domain.model.SyncUiState
import com.marina.marina.domain.repository.SyncRepository
import com.marina.marina.domain.util.HotelDayClock
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CancellationException
import javax.inject.Inject
import javax.inject.Singleton
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.firstOrNull
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.map
import com.marina.marina.data.sync.runCatchingCancellable

/**
 * Unified sync orchestrator — the Kotlin counterpart of the Flutter app's
 * `CloudflareSyncManager` (simplified single-engine version).
 *
 * ✅ (2026-09-24) أُعيدت كتابة دورة السحب على عقد الـ worker الحقيقي:
 *
 * 1. **Login (lazy)**: [CloudflareSyncService.ensureLoggedIn] يضمن JWT
 *    خادمياً قبل أي شيء (admin/admin افتراضياً — دخول تلقائي).
 * 2. **Push**: drains the local outbox in native worker batches
 *    ([OutboxRepository.processPending] — ≤100 عملية/نداء).
 * 3. **Pull**: `GET /api/sync/pull?cursor&limit&exclude_device` — دلتا
 *    عبر كل الجداول دفعة واحدة؛ كل سجل يُوجَّه عبر `_entity` إلى جدوله
 *    المحلي ([SyncIngestorRegistry]). المؤشر المرجع هو مؤشر الخادم
 *    (updated_at)، ويُتحقق من رتابته ولا يُحفظ إلا بعد دورة نظيفة.
 * 4. **Epoch**: جيل D1 يكتشف الاستعادة/إعادة الاستيراد؛ الصفحة القديمة
 *    تُهمَل ويُعاد السحب من الصفر مرة واحدة، مع دعم Worker أقدم بلا epoch.
 * 5. **Echo filter**: exclude_device يستثني سجلات هذا الجهاز (خطة 2.5).
 *
 * Exposes a [SyncUiState] stream the Settings/Dashboard screens can collect.
 */
@Singleton
class SyncManager @Inject constructor(
    private val outboxRepository: OutboxRepository,
    private val syncService: CloudflareSyncService,
    private val preferences: SyncPreferences,
    private val ingestorRegistry: SyncIngestorRegistry,
    private val operationRunner: SyncOperationRunner,
    private val derivedRefresh: BookingDerivedRefreshService,
    // اختياري أخير لاختبارات قائمة؛ إنتاجياً يحقنه Hilt لتنبيه
    // انحراف ساعة الجهاز مقابل server_time (تنبيه فقط).
    private val hotelDayClock: HotelDayClock? = null
) : SyncRepository {

    private val _syncState = MutableStateFlow(SyncUiState())
    override val syncState: StateFlow<SyncUiState> = _syncState.asStateFlow()

    /**
     * آخر حالة عملية (يدوية أو صامتة) — نتيجة الدالة للمستدعي. النشر
     * للواجهة منفصل: الدورات الخلفية الصامتة (رفع تلقائي بعد كل
     * إنشاء/تعديل/حذف، سحب دوري/Realtime، WorkManager) لا تلمس
     * [syncState] إطلاقاً، فلا شريط تقدم يظهر ويختفي ولا أزرار
     * تُعطَّل وتُفعَّل ولا نص «مزامنة جارية» يزاحم التخطيط — كان
     * ذلك اهتزاز الشاشة عند كل مزامنة تلقائية. العمليات مسلسلة
     * بقفل SyncOperationRunner فعدّاد الصمت لا يتداخل بين دورتين.
     */
    @Volatile private var lastOperationState = SyncUiState()
    private val silentOperations = AtomicInteger(0)

    private fun publishState(transform: (SyncUiState) -> SyncUiState) {
        val next = transform(lastOperationState)
        lastOperationState = next
        if (silentOperations.get() == 0) _syncState.value = next
    }


    /**
     * بوابة السحب الموحدة: قبل عدّ الصفوف الحاجبة يُسترد `processing`
     * العالق بمهلة 5 دقائق (#27) كي لا يحبس صف ميت من دورة انهارت
     * داخل العملية الحية البوابةَ حتى إعادة تشغيل التطبيق.
     */
    private suspend fun pullGateBlockCount(): Int {
        runCatchingCancellable { outboxRepository.recoverTimedOutProcessing() }
        return outboxRepository.pullProtectionCount().firstOrNull() ?: 0
    }

    override suspend fun syncNow(silent: Boolean): SyncUiState = runOwned(
        silent = silent,
        onBusy = {
            lastOperationState.copy(isSyncing = true, isError = true, lastMessage = "توجد مزامنة جارية حالياً")
        },
        onFailure = { lastOperationState }
    ) { performSyncNow() }

    override suspend fun pullOnly(silent: Boolean): Int =
        pullOnlyOutcome(silent = silent).let { if (it.isFailure) -1 else it.pulledCount }

    override suspend fun pullOnlyOutcome(onAccepted: () -> Unit, silent: Boolean): PullOutcome =
        runOwned(silent = silent, onBusy = { PullOutcome(busy = true) }, onAccepted = onAccepted) {
            // ✅ P0-17: Outbox pull gate for manual pull too
            val unacknowledged = pullGateBlockCount()
            if (unacknowledged > 0) {
                val message = "سحب يدوي معلق: ${unacknowledged} عملية محلية تنتظر تأكيد الخادم — ارفع التغييرات أولاً"
                publishState { it.copy(lastMessage = message) }
                return@runOwned PullOutcome(failureMessage = message)
            }
            val pulled = performPullOnly()
            if (pulled < 0) {
                PullOutcome(
                    failureMessage = lastOperationState.lastMessage
                        .ifBlank { "تعذر السحب؛ أعد المحاولة" }
                )
            } else {
                PullOutcome(pulledCount = pulled)
            }
        }

    /** Recheck under the shared operation lock, including after a concurrent manual pull. */
    suspend fun pullAutomaticallyIfDue(): Int = runOwned(silent = true, onBusy = { -1 }) {
        if (!preferences.getCloudflareSyncEnabled() || !preferences.getAutoSyncEnabled() ||
            !com.marina.marina.data.sync.automaticPullDue(System.currentTimeMillis(), preferences.getLastPullTs())) {
            publishState { it.copy(lastMessage = "لا حاجة إلى سحب تلقائي الآن") }
            0
        } else {
            // ✅ P0-17: Outbox pull gate - don't pull if local edits waiting to push
            // Mirrors Flutter OutboxPullPolicy (sync/outbox_pull_policy.dart:6)
            val unacknowledged = pullGateBlockCount()
            if (unacknowledged > 0) {
                publishState { it.copy(lastMessage = "سحب معلق: ${unacknowledged} عملية محلية تنتظر تأكيد الخادم") }
                return@runOwned -1
            }
            val pulled = performPullOnly()
            // تجديد اليوم الفندقي صار في AutoNightProcessingService
            // (علامة دائمة، محفّزات إقلاع/واجهة/نبضة) — لا مسار ثانٍ هنا.
            pulled
        }
    }

    override suspend fun pushOnly(silent: Boolean): Int =
        pushOnlyOutcome(silent = silent).let { if (it.isFailure) -1 else it.deliveredCount }

    override suspend fun pushOnlyOutcome(onAccepted: () -> Unit, silent: Boolean): PushOutcome =
        runOwned(silent = silent, onBusy = { PushOutcome(busy = true) }, onAccepted = onAccepted) {
            performPushOnly()
        }

    override fun isCloudflareSyncEnabled(): Boolean =
        preferences.getCloudflareSyncEnabled()

    /**
     * تصريف outbox + إعادة اشتقاق متأثري اعتماد الفائزين (بند 2):
     * اعتماد نسخة خادم لحجز/دفعة يغيّر إجمالياته المخزنة كما السحب،
     * فتُعاد حسابات المتأثرين فقط بلا رفع — لا ليالٍ تُرفع عند الفتح
     * ولا outbox من الاعتماد نفسه.
     */
    private suspend fun drainOutboxWithAdoption(): PushOutcome {
        val drain = outboxRepository.processPendingDetailed()
        outboxRepository.syncOutbox()
        refreshDerivedAfterCycle(outboxRepository.consumeAdoptedAffectedBookingUuids())
        return PushOutcome(
            appliedCount = drain.appliedCount,
            supersededCount = drain.supersededCount,
            transientFailure = drain.transientFailure,
            failureReason = drain.failureReason,
            permissionRevokedCount = drain.permissionRevokedCount
        )
    }

    /**
     * سحب دلتا فوري بعد رفض permission_revoked: يصل app_users
     * المحدّث (تعطيل/نسخة اعتمادات جديدة) فيقطع حارس الجلسة
     * (AppUserSessionGuard عبر observeAccounts) أو يجدّدها فوراً
     * دون انتظار بث Realtime أو دورة قادمة. أفضل جهد داخل قفل
     * العملية الحالي: بوابة السحب (عمليات محلية غير مؤكدة) أو
     * فشل الشبكة يؤجلانه للدورة التالية بلا إخفاء الرفض نفسه.
     *
     * @return true إن اكتمل السحب فعلاً.
     */
    private suspend fun pullAfterPermissionRevoked(): Boolean {
        if (pullGateBlockCount() > 0) return false
        return try {
            val pulled = pullDelta(deltaOnly = true)
            if (pulled >= 0) {
                preferences.saveLastPullTs(System.currentTimeMillis())
                true
            } else {
                false
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            false
        }
    }

    override suspend fun fullPull(): Int = runOwned(onBusy = { -1 }) { performFullPull() }

    /**
     * سحب مُشغَّل بحدث Realtime/FCM — نظير `realtimeTriggeredPull` في
     * Flutter (cloudflare_sync_manager.dart l.4303):
     *
     *  • **دلتا فقط**: `push:false, deltaOnly:true` — الرفع الفوري مسؤولية
     *    مراقب outbox، ومسار الحدث لا يبدأ full sync ولا يرفع بيانات.
     *  • **يتخطى بصمت عند الانشغال**: مزامنة جارية = `false` بلا انتظار
     *    (المستدعي يجدول متابعة بعد التهدئة بدل تكديس دورات).
     *  • **يتجاوز بوابة الساعة عمداً**: الحدث دليل تغيير فعلي — نفس
     *    `forcePull:true` في Dart — فلا معنى لتأجيله ساعة كاملة.
     *  • **✅ P0-17: Outbox pull gate** — لا يسحب إذا هناك عمليات محلية معلقة.
     *
     * @return true إذا اكتملت دورة السحب فعلاً (>= 0 سجل)، وfalse عند
     *   الانشغال أو الفشل — عقد `RemoteChangePull` نفسه في Dart.
     */
    suspend fun pullOnRealtimeEvent(): Boolean {
        if (lastOperationState.isSyncing) return false
        // ✅ P0-17: Outbox pull gate for realtime pulls too
        val unacknowledged = pullGateBlockCount()
        if (unacknowledged > 0) {
            publishState { it.copy(lastMessage = "Realtime سحب معلق: ${unacknowledged} عملية محلية تنتظر تأكيد الخادم") }
            return false
        }
        val pulled = runCatchingCancellable { pullOnly(silent = true) }.getOrNull() ?: -1
        return pulled >= 0
    }

    /**
     * حارس الإقلاع ضد المؤشر المسموم (Dart l.553): مؤشر محفوظ فوق الحد
     * الثابت (ميلي ثانية/ sentinel) يُصفَّر مع علامة full sync ليعيد
     * الجهاز سحباً كاملاً نظيفاً. يعيد true عند حدوث إعادة تعيين.
     */
    suspend fun sanitizeStoredCursorIfNeeded(): Boolean {
        val stored = preferences.getLastPullCursor()
        if (!evaluateStoredCursor(stored).mustReset) return false
        preferences.resetPullCursorForFreshReplay()
        runCatching {
            preferences.recordSyncError(
                operation = "pull_cursor_poisoned",
                message = "مؤشر سحب مسموم ($stored) تجاوز الحد الآمن " +
                    "$MAX_SANE_PULL_CURSOR_FUTURE — صُفّر المؤشر وعلامة full sync لسحب كامل نظيف",
                pullCursor = 0L,
                deviceId = preferences.getDeviceId()
            )
        }
        publishState {
            it.copy(lastMessage = "مؤشر السحب المحفوظ كان مسمّماً — أُعيد الضبط لسحب كامل نظيف")
        }
        return true
    }

    private suspend fun <T> runOwned(
        silent: Boolean = false,
        onBusy: () -> T,
        onFailure: () -> T = onBusy,
        onAccepted: () -> Unit = {},
        operation: suspend () -> T
    ): T = try {
        operationRunner.runIfIdle(
            onBusy = onBusy,
            onAccepted = {
                if (!silent) {
                    publishState {
                        it.copy(isSyncing = true, isError = false, lastMessage = "جارٍ بدء المزامنة...",
                            pushedCount = 0, pulledCount = 0)
                    }
                }
                // بعد قبول القفل فقط — سبينر الاتجاه لا يسبق القبول (#6).
                onAccepted()
            },
            onFinished = { cause ->
                if (!silent) {
                    publishState {
                        if (cause != null && !it.isError) {
                            it.copy(isSyncing = false, isError = true, lastMessage = "توقفت المزامنة قبل اكتمالها")
                        } else {
                            it.copy(isSyncing = false)
                        }
                    }
                } else {
                    // الصامت يحدّث نتيجة العملية فقط، بلا نشر واجهة.
                    lastOperationState = lastOperationState.copy(isSyncing = false)
                }
            },
            operation = {
                if (silent) silentOperations.incrementAndGet()
                try {
                    operation()
                } finally {
                    if (silent) silentOperations.decrementAndGet()
                }
            }
        )
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (error: Exception) {
        // In particular, an Android foreground-start restriction must not crash
        // screens that rely on the repository's error-state / -1 contract.
        onFailure()
    }

    override fun pendingCount(): Flow<Int> = outboxRepository.pendingCount()
    override fun undeliveredCount(): Flow<Int> = outboxRepository.undeliveredCount()
    override fun deadLetterCount(): Flow<Int> = outboxRepository.deadLetterCount()

    /**
     * ✅ علم OutboxPushWorker المستنفد × عدّ pending حي — بمجرد وصول
     * الصفوف (أو مسحها) تصبح القيمة false تلقائياً بلا أي مسح صريح
     * من كل مسار نجاح محتمل.
     */
    override fun hasEscalatedOutboxWork(): Flow<Boolean> =
        outboxRepository.pendingCount().map { pending ->
            pending > 0 && preferences.isOutboxWorkerEscalated()
        }

    /**
     * Runs a full sync cycle: ensure login, push local changes, then pull
     * remote deltas. Safe to call repeatedly; overlapping requests are rejected
     * atomically by SyncOperationRunner, independent of the caller lifecycle.
     */
    private suspend fun performSyncNow(): SyncUiState {
        publishState { it.copy(isSyncing = true, isError = false, lastMessage = "جارٍ الدخول...") }

        // ---- Phase 0: lazy login (admin/admin default — auto-login) ----
        if (!syncService.ensureLoggedIn()) {
            finishWithError("فشل تسجيل الدخول إلى الخادم — تحقق من الشبكة", operation = "login")
            return lastOperationState
        }

        // ---- Phase 1: push -------------------------------------------------
        publishState { it.copy(lastMessage = "جارٍ الدفع...") }
        val outcome = try {
            drainOutboxWithAdoption()
        } catch (cancelled: CancellationException) {

            throw cancelled

        } catch (e: Exception) {
            finishWithError("فشل الدفع: ${e.message}", operation = "push")
            return lastOperationState
        }
        if (outcome.isFailure) {
            // رفض سحب صلاحية وصل قبل الفشل العابر: سحب دلتا فوري
            // (أفضل جهد) حتى يعمل حارس الجلسة بلا انتظار دورة قادمة.
            // في المسار الناجح مرحلة السحب أدناه تغطيه أصلاً.
            if (outcome.permissionRevokedCount > 0) pullAfterPermissionRevoked()
            // فشل شبكة كامل يُسمّى فشلاً ولا يُحفظ وقت «آخر رفع» (#1).
            finishWithError(
                "فشل الرفع: ${outcome.failureReason ?: "تعذر الاتصال بالخادم"} — بقيت التغييرات معلّقة وستُرفع تلقائياً عند عودة الإنترنت",
                operation = "push"
            )
            return lastOperationState
        }
        val pushed = outcome.deliveredCount
        preferences.saveLastPushTs(System.currentTimeMillis())

        // ---- Phase 2: pull -------------------------------------------------
        val unacknowledged = pullGateBlockCount()
        if (unacknowledged > 0) {
            publishState {
                it.copy(
                    isSyncing = false,
                    isError = false,
                    pushedCount = pushed,
                    lastMessage = "تم الدفع؛ أُجّل السحب لحماية ${unacknowledged} عملية محلية لم يؤكدها الخادم"
                )
            }
            return lastOperationState
        }
        publishState { it.copy(lastMessage = "جارٍ السحب...", pushedCount = pushed) }
        val pulled = try {
            pullDelta()
        } catch (cancelled: CancellationException) {

            throw cancelled

        } catch (e: Exception) {
            finishWithError("فشل السحب: ${e.message}", operation = "pull_delta")
            return lastOperationState
        }
        if (pulled < 0) {
            finishWithError("فشل السحب: جداول فاشلة على الخادم — لم يتقدم المؤشر", operation = "pull_delta")
            return lastOperationState
        }
        preferences.saveLastPullTs(System.currentTimeMillis())

        publishState { it.copy(
            isSyncing = false,
            lastSyncAt = System.currentTimeMillis(),
            lastMessage = "تمت المزامنة: دُفع $pushed، سُحب $pulled",
            pulledCount = pulled
        ) }
        return lastOperationState
    }

    /**
     * Silent pull-only cycle — the Kotlin counterpart of the Flutter
     * dashboard's `_runRobustSilentPull` (`sync(push: false, deltaOnly: true,
     * forcePull: true)`): the push side is covered by the outbox watcher, so
     * opening the Dashboard only pulls remote deltas.
     *
     * @return the number of records pulled, or -1 when the cycle failed.
     */
    private suspend fun performPullOnly(): Int {
        // ✅ P0-17: Outbox pull gate - final safety net
        val unacknowledged = pullGateBlockCount()
        if (unacknowledged > 0) {
            publishState { it.copy(lastMessage = "سحب معلق: ${unacknowledged} عملية محلية تنتظر تأكيد الخادم — ارفع التغييرات أولاً") }
            return -1
        }
        publishState { it.copy(isSyncing = true, isError = false, lastMessage = "جارٍ السحب...") }
        if (!syncService.ensureLoggedIn()) {
            finishWithError("فشل تسجيل الدخول إلى الخادم", operation = "login")
            return -1
        }
        val pulled = try {
            // deltaOnly: زر اللوحة والسحب التلقائي وRealtime دلتا دائماً —
            // لا bootstrap صامت على مؤشر صفر (نظير Dart l.1850-1851:
            // «Full Sync عملية صريحة»).
            pullDelta(deltaOnly = true)
        } catch (cancelled: CancellationException) {

            throw cancelled

        } catch (e: Exception) {
            finishWithError("فشل السحب: ${e.message}", operation = "pull_delta")
            return -1
        }
        if (pulled < 0) {
            finishWithError("فشل السحب: جداول فاشلة على الخادم", operation = "pull_delta")
            return -1
        }
        preferences.saveLastPullTs(System.currentTimeMillis())
        publishState { it.copy(
            isSyncing = false,
            lastSyncAt = System.currentTimeMillis(),
            lastMessage = "تم سحب $pulled سجل",
            pulledCount = pulled
        ) }
        return pulled
    }

    /**
     * ✅ (2026-09-24) «رفع التغييرات المحلية» — نقل _runPushNow من
     * unified_sync_settings_screen.dart: رفع فقط بدون سحب — يفرّغ outbox
     * إلى السيرفر بلا أي سحب (فصل الرفع عن السحب الكامل — طلب المستخدم).
     *
     * @return حصيلة صادقة: مطبَّق/متجاوز/فشل عابر أو صريح.
     */
    private suspend fun performPushOnly(): PushOutcome {
        // مفتاح التعطيل يُحترم في الرفع كما في السحب التلقائي (#4):
        // رسالة صريحة بلا أي شبكة.
        if (!preferences.getCloudflareSyncEnabled()) {
            val message = "مزامنة Cloudflare معطّلة — فعّلها من الإعدادات قبل الرفع"
            publishState {
                it.copy(isSyncing = false, isError = true, lastMessage = message)
            }
            return PushOutcome(failureMessage = message)
        }
        // استرداد processing العالق ثم عدّ طازج: صفر معلّق يردّ
        // صراحة دون تسجيل دخول أو شبكة (#3/#8) — ولو وُجد
        // dead-letter وحده فهو ليس معلّقاً وتعرضه الواجهة منفصلاً.
        runCatchingCancellable { outboxRepository.recoverTimedOutProcessing() }
        val outstanding = outboxRepository.undeliveredCount()
            .firstOrNull() ?: 0
        if (outstanding == 0) {
            // لا صفوف معلّقة: أي تصعيد مرئي سابق من OutboxPushWorker
            // لم يعد يصف الواقع — يُغلق هنا بصرف النظر عن المسار
            // الذي أفرغ الطابور (يدوي أو خلفي).
            runCatching { preferences.setOutboxWorkerEscalated(false) }
            publishState {
                it.copy(
                    isSyncing = false, isError = false, pushedCount = 0,
                    lastMessage = "لا تغييرات معلّقة للرفع"
                )
            }
            return PushOutcome()
        }
        publishState { it.copy(isSyncing = true, isError = false, lastMessage = "جارٍ الرفع...") }
        if (!syncService.ensureLoggedIn()) {
            val message = "فشل الرفع: تعذر تسجيل الدخول إلى الخادم — تحقق من الشبكة"
            finishWithError(message, operation = "login")
            return PushOutcome(transientFailure = true, failureMessage = message)
        }
        val outcome = try {
            drainOutboxWithAdoption()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (e: Exception) {
            val message = "فشل الرفع: ${e.message}"
            finishWithError(message, operation = "push")
            return PushOutcome(failureMessage = message)
        }
        // مسار الرفع وحده لا يسحب عادةً — إلا بعد permission_revoked:
        // سحب دلتا فوري (أفضل جهد، داخل القفل نفسه) ليصل app_users
        // المحدّث فيقطع حارس الجلسة/يجدّدها الآن لا عند بث قادم.
        if (outcome.permissionRevokedCount > 0) pullAfterPermissionRevoked()
        if (outcome.isFailure) {
            // شبكة مقطوعة: فشل صريح، ولا وقت «آخر رفع» كأنه نجح (#1).
            val message = "فشل الرفع: ${outcome.failureReason ?: "تعذر الاتصال بالخادم"} — بقيت التغييرات معلّقة وستُرفع تلقائياً عند عودة الإنترنت"
            finishWithError(message, operation = "push")
            return outcome.copy(failureMessage = message)
        }
        preferences.saveLastPushTs(System.currentTimeMillis())
        publishState { it.copy(
            isSyncing = false,
            isError = false,
            lastSyncAt = System.currentTimeMillis(),
            lastMessage = buildString {
                append("تم رفع ${outcome.appliedCount} تغيير")
                if (outcome.supersededCount > 0) {
                    append(" — ${outcome.supersededCount} لم تُطبَّق (بقيت نسخة الخادم)")
                }
                if (outcome.permissionRevokedCount > 0) {
                    append(
                        " — ${outcome.permissionRevokedCount} لم تُرفع: سُحبت صلاحية منفّذها" +
                            " وبقيت محفوظة للمراجعة وإعادة المحاولة يدوياً بعد إعادة المنح"
                    )
                }
                if (outcome.isPartialTransient) {
                    append(" — وتعذر رفع الباقي: ${outcome.failureReason ?: "تعذر الاتصال بالخادم"}")
                }
            },
            pushedCount = outcome.deliveredCount
        ) }
        return outcome
    }

    /**
     * ✅ (2026-09-25) «السحب الكامل من السيرفر» — نقل _runFullSync من
     * unified_sync_settings_screen.dart: fullSync(push: false) — تصفير
     * مؤشر السحب + سحب كل البيانات من الصفر بصفحات أكبر وأسرع
     * ([CloudflareConfig.FULL_PULL_BATCH_SIZE]) — **سحب فقط بدون أي رفع**
     * (فصل صريح عن زر الرفع بناء على طلب المستخدم 2026-09-09).
     *
     * ✅ (2026-09-25) العقد الدارتي الحاسم: السحب الكامل **لا يمرر
     * exclude_device إطلاقاً** (excludeOwnDevice: !wasFullSync) — يجب أن
     * يشمل صفوف الجهاز نفسه كي يتعلم ظلّ server_id لصفوفه هو (إصلاح
     * «107 سجلاً بعلاقات أب غير محلولة»). بدون هذا، جهاز دفع بياناته
     * إلى D1 يسحبها **صفراً** — العلة الجذرية لـ«السحب الكامل لا يعمل».
     *
     * @return عدد السجلات المسحوبة، أو -1 عند الفشل.
     */
    private suspend fun performFullPull(): Int {
        publishState { it.copy(isSyncing = true, isError = false, lastMessage = "جارٍ السحب الكامل...") }
        // Local-first: like manual/automatic delta pulls, do not apply any
        // server page while local mutations are waiting in the outbox.
        // Check before resetting the cursor/replay flags so a deferred full
        // pull leaves the user's current checkpoint untouched.
        val unacknowledged = pullGateBlockCount()
        if (unacknowledged > 0) {
            publishState {
                it.copy(lastMessage = "سحب كامل معلق: ${unacknowledged} عملية محلية تنتظر تأكيد الخادم")
            }
            return -1
        }
        if (!syncService.ensureLoggedIn()) {
            finishWithError("فشل تسجيل الدخول إلى الخادم", operation = "login")
            return -1
        }
        // 1) إعادة ضبط مؤشر السحب — الجلب يبدأ من الصفر.
        preferences.commitPullCheckpoint(
            cursor = 0L, fullReplayPending = true
        )
        val pulled = try {
            pullDelta(batchSize = CloudflareConfig.FULL_PULL_BATCH_SIZE, isFullPull = true)
        } catch (cancelled: CancellationException) {

            throw cancelled

        } catch (e: Exception) {
            finishWithError("فشل السحب الكامل: ${e.message}", operation = "pull_full")
            return -1
        }
        if (pulled < 0) {
            finishWithError("فشل السحب الكامل: جداول فاشلة على الخادم", operation = "pull_full")
            return -1
        }
        preferences.saveLastPullTs(System.currentTimeMillis())
        publishState { it.copy(
            isSyncing = false,
            lastSyncAt = System.currentTimeMillis(),
            lastMessage = if (preferences.isFullReplayPending()) "سُحب $pulled سجل؛ ستُستكمل بقية الصفحات في الدورة القادمة"
                else "اكتمل السحب الكامل: $pulled سجل (بدون رفع)",
            pulledCount = pulled
        ) }
        return pulled
    }

    companion object {
        /**
         * ✅ (2026-09-25) سقف الصفحات في الدورة الواحدة (H2 في Dart = 100):
         * كاتب ساخن بلا توقف يجب ألا يحبس الدورة — خروج نظيف جزئي
         * والمؤشر تقدم عبر ما طُبّق بسلامة، والبقية تُستأنف تلقائياً.
         */
        private const val MAX_PULL_PAGES_PER_CYCLE = 100

        /** ✅ معاينة remaining الخادمية كل 5 صفحات (Dart 2026-09-22 — تخفيف الحمل ~80%). */
        private const val REMAINING_SAMPLE_EVERY_PAGES = 5

        /**
         * سقف صفحات مسح الحذفيات في الدورة الواحدة (فلسفة H2 نفسها):
         * مسح ضخم لا يجوز أن يحبس دورة السحب — البقية تُستأنف من مؤشر
         * المسح المحفوظ في الدورة القادمة (العلم لا يُضبط قبل الاكتمال).
         */
        private const val MAX_TOMBSTONE_SWEEP_PAGES_PER_CYCLE = 20
    }

    /**
     * ✅ (2026-09-25) أُعيدت كتابتها على العقد الدارتي الكامل:
     *
     *  • **السحب الكامل بلا فلتر صدى** ([isFullPull] → بلا exclude_device):
     *    الجهاز يتعلم ظلّ server_id لصفوفه هو — الدلتا تستمر باستبعاده.
     *  • **تطبيق الصفحة داخل معاملة** عبر [SyncIngestorRegistry.ingestPage]
     *    مع ترجمة FK وتعلّم الظل والدمج الطبيعي (تفاصيل السجل هناك).
     *  • **فشل تطبيق حقيقي (SQL) = دورة فاشلة** — المؤشر لا يتقدم إطلاقاً
     *    (عقد «لا نجاح مع جداول ناقصة» 2026-09-08).
     *  • **المؤجلون علاقياً** (أب لم يصل بعد) يُعادون بعد اكتمال الصفحات؛
     *    ما بقي غير محلول لا يفشل الدورة — المؤشر يتقدم (عقد 2026-09-15
     *    ضد تجميد المؤشر) ويُستكمل في السحب الكامل القادم.
     *  • **سقف صفحات** [MAX_PULL_PAGES_PER_CYCLE] — خروج نظيف جزئي.
     *  • **تقدم حي** لكل صفحة في lastMessage (+ المتبقي الخادمي للسحب
     *    الكامل كل 5 صفحات) — لا مزيد «يبدو معلقاً».
     *  • **تطبيع الطوابع** normalize_timestamps في أول صفحة سحب كامل
     *    مرة واحدة (شفاء خادمي لطوابع المللي القديمة).
     *
     * @param batchSize حجم الصفحة — دلتا [CloudflareConfig.DELTA_PULL_BATCH_SIZE]
     *   أو سحب كامل [CloudflareConfig.FULL_PULL_BATCH_SIZE].
     * @param isFullPull true للسحب الكامل: بلا فلتر صدى + remaining + تطبيع.
     * @param deltaOnly يمنع بدء bootstrap صامت على مؤشر صفر (نظير
     *   `deltaOnly` في Dart): سحب تفاضلي بفلتر الصدى دائماً، ولا يمس علم
     *   الـ bootstrap — إكماله من الإجراء الصريح [fullPull].
     * @return عدد السجلات المستوعبة، أو -1 عند الفشل الخادمي.
     * @throws Exception فشل شبكة، أو خطأ في عقد الصفحة (JSON/جداول خادمية)،
     *   أو تدوير epoch متكرر — المؤشر لا يتقدم (المستدعي يلتقط ويعرض الخطأ؛
     *   نقطة التفتيش المحفوظة تبقى كما هي). أما **فشل تطبيق صفٍّ بعينه**
     *   فلا يرمي: الصف يُعزل بحمولته والمؤشر يتقدم (نظير Dart).
     */
    private suspend fun pullDelta(
        batchSize: Int = CloudflareConfig.DELTA_PULL_BATCH_SIZE,
        isFullPull: Boolean = false,
        allowEpochRestart: Boolean = true,
        deltaOnly: Boolean = false
    ): Int {
        // توسّع الدور وسط الدورة يؤجَّل بعلم دائم ويُستهلك عند
        // نهايتها/بداية التالية، فلا تطمس نهاية الدورة تصفيره.
        preferences.beginPullCycle()
        try {
            return pullDeltaInternal(batchSize, isFullPull, allowEpochRestart, deltaOnly)
        } finally {
            preferences.endPullCycle()
        }
    }

    private suspend fun pullDeltaInternal(
        batchSize: Int,
        isFullPull: Boolean,
        allowEpochRestart: Boolean,
        deltaOnly: Boolean
    ): Int {
        // حارس الإقلاع (Dart l.553) ثم مسح التقارب لمرة واحدة (Dart l.1794)
        // قبل أي صفحة — كلاهما لا يمسّ تدفق المؤشر الرئيسي عند الفشل.
        // متأثرو المسح يدخلون مجموعة الدورة: حذفيات مطبَّقة هناك تمسّ
        // إجماليات حجوزاتها ولو جاءت صفحات الدلتا فارغة بعدها.
        sanitizeStoredCursorIfNeeded()
        // لقطة روابط مؤجلة قبل مسح/شفاء الدورة: عند تبنّي epoch جديد
        // من الصفر تُحذف روابط الجيل القديم كما كانت عند البدء فقط،
        // وتبقى ما أنشأه مسح/شفاء هذه الدورة أو صفحات الجيل الجديد.
        val pendingLinksAtCycleStart = ingestorRegistry.snapshotPendingLinks()
        val affectedBookingUuids = performTombstoneSweepIfDue().toMutableSet()

        val deviceId = preferences.getDeviceId()
        var cursor = preferences.getLastPullCursor()
        // ✅ W7: المكوّن الثاني للمؤشر — لا يُخزَّن إلا من رد خادم أعلن
        // دعمه (keyset_cursor)، فلا يُرسل أبداً إلى Worker أقدم.
        var cursorUuid = preferences.getLastPullCursorUuid()
        // ✅ نظير Dart (cloudflare_sync_manager.dart l.1850-1851):
        // «Full Sync عملية صريحة» — سحب الدلتا لا يبدأ bootstrap صامتاً حتى
        // لو كان مؤشر هذا الجهاز صفراً؛ يبقى سحباً تفاضلياً بفلتر الصدى
        // (البيانات كلها تُسحب لأن المؤشر 0)، وإكمال الـ bootstrap مسؤولية
        // الإجراء الصريح fullPull(). الاستئناف المُعلَّم (تدوير epoch/
        // استعادة نسخة) لا يُلغى — العلم يعني «بدأناه ويجب إنهاؤه».
        val pendingReplay = preferences.isFullReplayPending()
        val fullReplay = isFullPull || pendingReplay || (!deltaOnly && cursor == 0L)
        if (fullReplay) {
            preferences.commitPullCheckpoint(
                cursor = cursor, cursorUuid = cursorUuid,
                fullReplayPending = true
            )
        }
        var reachedEnd = false
        var ingested = 0
        var pagesDone = 0
        var epochReset = false
        var repairRetries = 0
        // epoch جديد يُحمل في الذاكرة حتى تثبيت المؤشر: حفظه قبل
        // تطبيق الصفحة كان يجعل إعادة المحاولة بعد فشل تعامل الجيل
        // الجديد مقبولاً بمؤشر الجيل القديم.
        var pendingEpochToPersist: String? = null
        // UUIDs الحجوزات المتأثرة اشتقاقياً بصفوف هذه الدورة المطبَّقة
        // فعلاً (بند 9: إعادة حساب المتأثرين فقط بعد السحب) — تُجمع من
        // المسح والشفاء والصفحات والمؤجَّلين وتُستهلك بعد اكتمال الدورة.
        // صفوف فشل التطبيق في هذه الدورة (تُحاسب مرة واحدة بعد الصفحات).
        val pageFailures = mutableListOf<com.marina.marina.data.repository.DeferredRecord>()

        // ✅ (2026-10-06) شفاء دوري من الحمولة المحفوظة — نظير
        // `collectHealCandidates()` في Dart (`pull_quarantine.dart`): كل دورة
        // تُعيد تطبيق ما عُزل سابقاً من حمولته الكاملة بلا إعادة سحب أي صفحة.
        // سبب العزل قد يزول: وصول الأب، أو إصلاح قيمة على الخادم، أو ترقية
        // التطبيق نفسها (أعمدة/تحويلات كانت ناقصة) — فينجو الصف بلا انتظار
        // إعادة بثّه من الخادم.
        val healed = runCatchingCancellable { ingestorRegistry.healQuarantinedBatch() }.getOrNull()
        affectedBookingUuids += healed?.affectedBookingUuids.orEmpty()
        // المُشفى يدخل عدّاد الاستيعاب (نظير Dart: onApplied يُحسب تطبيقاً فعلياً).
        ingested += healed?.applied ?: 0

        while (true) {
            // سقف الصفحات (H2) — خروج نظيف والبقية دورة قادمة.
            if (pagesDone >= MAX_PULL_PAGES_PER_CYCLE) break

            val includeRemaining = fullReplay &&
                pagesDone % REMAINING_SAMPLE_EVERY_PAGES == 0
            // كل سحب كامل صريح يطلب التطبيع: علم «تم مرة» كان يخفي
            // طوابع ≤0/مللي ظهرت لاحقاً عن المؤشر إلى الأبد. الشفاء
            // من أول سحب كامل، وتكرار الطلب في الكامل وحده لا الدلتا.
            val normalizeTimestamps = pagesDone == 0 && fullReplay
            // ⚠️ العقد الدارتي: السحب الكامل وحده يستثني فلتر الصدى —
            // excludeOwnDevice: !wasFullSync (Dart l.2063).
            val excludeDevice = deviceId
                ?.takeIf { it.isNotBlank() && !fullReplay }

            val result = syncService.pull(
                cursor = cursor,
                limit = batchSize,
                excludeDevice = excludeDevice,
                includeRemaining = includeRemaining,
                normalizeTimestamps = normalizeTimestamps,
                // الموضع صفر لا يحمل مكوّناً ثانياً (سحب من البداية).
                cursorUuid = cursorUuid.takeIf { cursor > 0L }
            )
            val response = result.getOrNull() ?: run {
                throw result.exceptionOrNull() ?: Exception("empty pull response")
            }

            // A page from a previous server generation is not safe to apply.
            // Adopt first observations silently; a changed epoch on a
            // non-zero checkpoint resets and replays the pull from zero.
            val epochDecision = SyncEpochPolicy.evaluate(
                storedEpoch = pendingEpochToPersist ?: preferences.getSyncEpoch(),
                responseEpoch = response.epoch,
                pageBuiltFromZero = cursor == 0L && pagesDone == 0
            )
            if (epochDecision.restartFromZero) {
                preferences.commitPullCheckpoint(
                    cursor = 0L,
                    fullReplayPending = true,
                    fullSyncComplete = false
                )
                ingestorRegistry.clearPendingLinksForEpochReset()
                epochReset = true
                publishState { it.copy(
                    lastMessage = "تغير جيل بيانات الخادم — إعادة السحب من البداية..."
                ) }
                break
            }

            epochDecision.epochToPersist?.let { epoch ->
                val storedEpoch = preferences.getSyncEpoch()
                if (storedEpoch != null && storedEpoch != epoch) {
                    // تبنّي جيل جديد من الصفر: روابط الجيل القديم
                    // تُمسح الآن قبل تطبيق أول صفحة، لا في نهاية
                    // الدورة حيث كان المسح الشامل يحذف روابط الجيل
                    // الجديد المؤجلة أيضاً ويتقدم المؤشر فوقها.
                    // المؤشر المحفوظ صفر وepoch الجديد لا يُحفظ إلا
                    // نهاية الدورة، ففشل لاحق يعيد الجلب من الصفر
                    // ويعيد تأجيل ما يخص الجيل الجديد.
                    ingestorRegistry.clearPendingLinksSnapshot(pendingLinksAtCycleStart)
                }
                pendingEpochToPersist = epoch
            }

            // جداول فاشلة على الخادم (schema drift عادةً) — لا نقدّم المؤشر؛
            // إصلاح D1 وإعادة المحاولة تُكمّل الصفوف (عقد worker).
            if (!response.errors.isNullOrEmpty()) {
                val errorDetails = response.errors.orEmpty()
                    .take(10)
                    .joinToString("; ") { error ->
                        listOfNotNull(
                            error.entity?.takeIf { it.isNotBlank() }?.take(80),
                            error.error?.takeIf { it.isNotBlank() }?.take(300)
                        ).joinToString(": ")
                    }
                    .take(1_500)
                throw IllegalStateException(
                    if (errorDetails.isBlank()) "جداول فشلت على الخادم — لم يتقدم المؤشر"
                    else "جداول فشلت على الخادم — لم يتقدم المؤشر: $errorDetails"
                )
            }

            val nextCursor = response.cursor?.toLongOrNull()
                ?: throw Exception("Pull response is missing a valid cursor")
            val hasMore = response.hasMore
                ?: throw Exception("Pull response is missing has_more")
            // ✅ W7: المكوّن الثاني يُعتمد من خادم يعلن دعمه فقط؛ خادم
            // أقدم لا يرسل keyset_cursor فيبقى العميل على العقد الرقمي.
            val nextUuid = if (response.keysetCursor == true) {
                PullCursorPosition.of(nextCursor, response.cursorUuid).localUuid
            } else {
                null
            }
            val current = PullCursorPosition.of(cursor, cursorUuid)
            val next = PullCursorPosition.of(nextCursor, nextUuid)
            if (next.isBefore(current)) {
                throw Exception("Pull cursor regressed from $current to $next")
            }
            // حارس التسمم أثناء التشغيل (Dart l.2081) — قبل تطبيق الصفحة:
            // مؤشر خادم يتقدم فوق server_time المُعلن في الرد نفسه بأكثر من
            // هامش سنة = صفوف بطوابع sentinel/ميلي ما زالت تُقدَّم (worker
            // غير مُصلح). لا تُطبَّق الصفحة (طوابعها المسمومة كانت ستكسب كل
            // قرارات LWW) ولا يتقدم المؤشر.
            // انحراف ساعة الجهاز مقابل وقت الخادم: تنبيه فقط،
            // لا يبدّل اليوم المحلي ولا يعطّل الدورة.
            hotelDayClock?.noteServerTimeSeconds(response.serverTime?.toLong())
            if (nextCursor > cursor && isServerCursorRejected(nextCursor, response.serverTime?.toLong())) {
                throw IllegalStateException(
                    "مؤشر خادم مسموم رُفض ($nextCursor مقابل server_time=${response.serverTime}) — " +
                        "لم يتقدم المؤشر ولم تُطبَّق الصفحة"
                )
            }
            val changes = response.changes.orEmpty()
            if (changes.isNotEmpty() && !next.isAfter(current)) {
                throw Exception("Pull returned records without advancing the cursor")
            }
            if (hasMore && !next.isAfter(current)) {
                // Acknowledged server repair may need another read of this cursor.
                // Never accept arbitrary stalls or let repair consume the cycle
                // budget and be reported as successful without any progress.
                if (changes.isEmpty() && response.repairPending == true && repairRetries < 3 &&
                    pagesDone + 1 < MAX_PULL_PAGES_PER_CYCLE) {
                    repairRetries++
                    pagesDone++
                    continue
                }
                throw Exception("Pull pagination stalled at cursor $current")
            }
            repairRetries = 0
            if (changes.isNotEmpty()) {
                val report = ingestorRegistry.ingestPage(changes)
                ingested += report.applied
                affectedBookingUuids += report.affectedBookingUuids
                if (report.hasFailures) {
                    // ✅ (2026-10-06) **لا تجميد للمؤشر** — مطابقة `pull_quarantine.dart`:
                    //  • الصفحة نفسها سليمة (شبكة/HTTP/JSON/جداول خادمية)، وقد
                    //    طُبّق منها ما طُبّق.
                    //  • الصفوف الفاشلة تُحاسب (عدّاد + أول عزل) وتُعاد محاولتها
                    //    من حمولتها في كل دورة ([healQuarantinedBatch]).
                    //  • تجميد المؤشر لصف واحد كان يعني «جهاز متوقف نهائياً»
                    //    (عطل مُبلَّغ: الدلتا لا تسحب جدولاً ولا حقلاً) لأن
                    //    إعادة التطبيق تعطي النتيجة نفسها دائماً — إعادة السحب
                    //    لا تُشفي ما لا يُشفيه غيره.
                    // تبقى «جداول فاشلة على الخادم» (`response.errors`) دورة
                    // فاشلة كما هي: تلك تُشفى بإصلاح D1 وإعادة المحاولة.
                    pageFailures += report.failedRecords
                }
            }
            if (normalizeTimestamps && response.normalization?.complete == true &&
                response.normalization.remaining == 0.0) {
                preferences.setTimestampNormalizationDone(true)
            }
            // مؤشر كل صفحة مطبقة يُحفظ ذرياً مع epoch وأعلام
            // replay: فشل صفحة لاحقة أو موت العملية يستأنف من
            // هنا لا من بداية الدورة. المؤجل/المعزول محفوظ
            // بحمولته قبل هذا الحفظ فلا يتجاوزه المؤشر ضائعاً.
            if (isPendingCursorSafeToInstall(nextCursor)) {
                preferences.commitPullCheckpoint(
                    cursor = nextCursor,
                    cursorUuid = nextUuid,
                    epoch = pendingEpochToPersist,
                    fullReplayPending = if (fullReplay) true else null
                )
            }
            pagesDone++

            // تقدم حي — pulled تراكمي + remaining خادمي عند توفره.
            val remainingText = response.remaining?.let { " • المتبقي ${it.toLong()}" } ?: ""
            publishState { it.copy(
                lastMessage = "جارٍ السحب... $ingested$remainingText (صفحة $pagesDone)"
            ) }

            if (!hasMore) {
                reachedEnd = true
                cursor = nextCursor
                cursorUuid = nextUuid
                break
            }
            cursor = nextCursor
            cursorUuid = nextUuid
        }

        if (epochReset) {
            // صفوف طُبّقت فعلاً قبل اكتشاف التدوير (مسح/شفاء/صفحات) تمسّ
            // إجماليات حجوزاتها الآن؛ إعادة اللعب الداخلية تجمع متأثريها
            // وحدها فلا يجوز إسقاط متأثري هذا الشطر.
            refreshDerivedAfterCycle(affectedBookingUuids)
            if (!allowEpochRestart) {
                // Keep the checkpoint at zero and report the repeated change;
                // the next scheduled cycle will retry without an unbounded loop.
                throw Exception("Sync epoch changed repeatedly during one pull cycle")
            }
            if (pageFailures.isNotEmpty()) ingestorRegistry.enforceQuarantineCap()
            // isFullPull=true هنا إعادة لعب كاملة *بعد* تدوير epoch (حماية
            // سلامة بيانات، وليس bootstrap اختياري) — تُنفَّذ بنفس
            // deltaOnly للاستدعاء الأصلي (نظير Dart l.2520:
            // `_pullChanges(deltaOnly: deltaOnly)`)، وعلم الاستئناف
            // full_replay_pending مضبوط قبلها فيبقى fullReplay=true.
            return ingested + pullDelta(
                batchSize = batchSize,
                isFullPull = true,
                allowEpochRestart = false,
                deltaOnly = deltaOnly
            )
        }

        // Every unresolved payload is already durable before advancing the checkpoint.
        // Retry on every cycle, including an empty delta after the parent arrived earlier.
        // روابط الجيل الجديد المؤجلة تُعاد محاولتها في الدورة نفسها
        // (الأب قد وصل في صفحة لاحقة) — روابط الجيل القديم مُسحت
        // عند كشف epoch قبل أول صفحة.
        val retry = ingestorRegistry.retryPendingLinks()
        ingested += retry.applied
        affectedBookingUuids += retry.affectedBookingUuids
        // المؤجَّل الفاشل محفوظ بحمولته في pending_sync_links ويُعاد كل دورة
        // (نظير سجل الانتظار الدارتي) — يُحاسب ولا يجمّد المؤشر.
        pageFailures += retry.failedRecords
        if (pageFailures.isNotEmpty()) {
            // المحاسبة تُبقي الحجر داخل السقف؛ العائد = عدد المُخلَّى بالسقف
            // ولا يدخل في عدّاد المُطبَّق (لا صلة له بعدد الصفوف المطبَّقة).
            ingestorRegistry.enforceQuarantineCap()
            // العدّ للرسالة مُوحَّد بالهوية (كيان + local_uuid): الصف نفسه قد
            // يفشل أكثر من مرة في الدورة (شفاء ثم صفحة، أو صفحة ثم مؤجَّل)
            // — فلا يُعرض رقم مُنفَّخ.
            val quarantinedNow = pageFailures
                .distinctBy { it.entity to (it.record["local_uuid"] as? String ?: "") }
                .size
            publishState {
                it.copy(
                    lastMessage = it.lastMessage +
                        " • عُزل $quarantinedNow سجلاً غير قابل للتطبيق ويُعاد حلّها من حمولتها"
                )
            }
        }

        // دورة نظيفة كاملة — الآن فقط نقدّم نقطة التفتيش المحفوظة.
        // حارس التثبيت النهائي (Dart l.2534 — طبقة الدفاع الثالثة): الحارس
        // الديناميكي أعلاه يحتاج server_time، وworker قديم بلا الحقل كان
        // سيمرر السم؛ هنا حد ثابت صرف (مرآة عتبة الخادم 2e9).
        if (!isPendingCursorSafeToInstall(cursor)) {
            preferences.resetPullCursorForFreshReplay()
            runCatching {
                preferences.recordSyncError(
                    operation = "pull_cursor_install_blocked",
                    message = "منع تثبيت مؤشر مسموم ($cursor) فوق الحد الثابت " +
                        "$MAX_SANE_PULL_CURSOR_FUTURE — صُفّر المؤشر وعلامة full sync",
                    pullCursor = 0L,
                    deviceId = preferences.getDeviceId()
                )
            }
            publishState {
                it.copy(lastMessage = "رُفض تثبيت مؤشر مسموم — ستُعاد المزامنة الكاملة نظيفة")
            }
            refreshDerivedAfterCycle(affectedBookingUuids)
            return ingested
        }
        // epoch والمؤشر وأعلام replay تُثبَّت ذرياً في commit واحدة.
        preferences.commitPullCheckpoint(
            cursor = cursor,
            cursorUuid = cursorUuid,
            epoch = pendingEpochToPersist,
            fullReplayPending = if (fullReplay && reachedEnd) false else null,
            fullSyncComplete = if (fullReplay && reachedEnd) true else null
        )
        refreshDerivedAfterCycle(affectedBookingUuids)
        return ingested
    }

    /**
     * إعادة حساب الحقول المشتقة للمتأثرين فقط بعد دورة سحب — بند النقل 9،
     * تطوير لنظير `_refreshDerivedAfterPull` في Dart
     * (cloudflare_sync_manager.dart l.3780) الذي كان يعيد بناء كل النشطين
     * بشرط `pulledDerivedEntities.isNotEmpty && totalPulled > 0`.
     *
     * البوابة هنا أدق: مجموعة UUIDs الحجوزات التي لمستها صفوف مطبَّقة
     * فعلاً في هذه الدورة (مسح حذفيات + شفاء حجر + صفحات + مؤجَّلون
     * حُلّوا)، لكل مسار بشروطه الدارتية: حجوزات (نشط بلا خروج أو
     * مجمّد فقط)، مدفوعات بطرفَي إعادة الربط، ليالٍ (مكتملة فقط)،
     * تعديلات سعر (`booking_price_adjustments`/`price_adjustments` —
     * وللغرفة بلا خروج فعلي بلا شرط حالة)، تغيّر سعر غرفة لنشطيها،
     * إلغاء دفعات (مع تعليم الدفعة ملغاة حتى عند تخطّي LWW)، وإعادة
     * ربط دفعات بطرفيها. مجموعة فارغة = لا إعادة حساب إطلاقاً، ولو
     * سُحب ألف صف لا يمسّ الإجماليات؛ ومتأثر من المسح وحده يكفي ولو
     * كان عدّاد الدلتا صفراً.
     *
     * بلا رفع: إعادة اشتقاق `enqueueOutbox=false` كما هي السياسة
     * القائمة — القيم تُحدَّث عبر `BookingsDao.updateFinancialCache`
     * التي لا تمس بيانات المزامنة ولا تدرج في الـoutbox.
     *
     * فشل إعادة الحساب لا يُفشل دورة السحب (نظير `try/catch` الدارتي في
     * `_refreshDerivedAfterPull`) — لكنه لا يبتلع الإلغاء: كوريوتين الدورة
     * الملغاة تتوقف هنا كما في أي نقطة أخرى.
     */
    private suspend fun refreshDerivedAfterCycle(affectedBookingUuids: Set<String>) {
        try {
            // كاش كل النشطين محلياً بعد كل سحب — سحب فارغ أو متخطّى
            // LWW لا يترك إجماليات قديمة، وبلا outbox لليالٍ مشتقة
            // وبلا ترقية مؤقت (ليست انتقالاً تجارياً).
            derivedRefresh.refreshAllActiveBookings(
                enqueueOutbox = false,
                promoteProvisional = false
            )
            if (affectedBookingUuids.isNotEmpty()) {
                derivedRefresh.refreshAffectedBookings(
                    affectedBookingUuids,
                    enqueueOutbox = false
                )
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            android.util.Log.w("SyncManager", "تعذّر إعادة حساب الحقول المشتقة للمتأثرين بعد السحب", error)
        }
    }

    // ─── مسح تقارب الحذفيات التاريخي (نظير _sweepHistoricalTombstones) ───

    /**
     * بوابة المسح: علم غير مضبوط + جهاز قائم فعلاً — تُنفَّذ قبل أي دورة
     * سحب في [pullDelta]. أفضل جهد: أي فشل يؤجل المسح للدورة القادمة بلا
     * أي تأثير على المؤشر الرئيسي أو على نتيجة دورة السحب نفسها.
     *
     * @return UUIDs الحجوزات المتأثرة بالحذفيات المطبَّقة في هذا المسح
     *   (ولو لم يكتمل: ما طُبّق فعلاً غيّر إجماليات حجوزاته) لتدخل
     *   إعادة حساب المتأثرين في نهاية الدورة.
     */
    private suspend fun performTombstoneSweepIfDue(): Set<String> {
        if (!tombstoneSweepDue(
                preferences.isTombstoneSweepDone(),
                preferences.getLastPullCursor(),
                preferences.isFullSyncComplete()
            )
        ) {
            return emptySet()
        }
        val outcome = runCatchingCancellable { sweepHistoricalTombstones() }.getOrNull()
            ?: return emptySet()
        // بلوغ سقف الدورة ليس اكتمالاً: المؤشر المحفوظ يستأنف البقية،
        // والعلم يبقى مفتوحاً (لا يجوز إسقاط صفحات حذفيات لم تُطبَّق).
        if (!outcome.completed) return outcome.affectedBookingUuids
        preferences.setTombstoneSweepDone(true)
        preferences.clearTombstoneSweepCursor()
        if (outcome.handled > 0) {
            publishState {
                it.copy(lastMessage = "اكتمل مسح الحذفيات التاريخية: ${outcome.handled} سجلاً")
            }
        }
        return outcome.affectedBookingUuids
    }

    /** نتيجة دورة مسح: ما طُبّق فعلاً + هل نفدت الصفحات + متأثروه. */
    private data class SweepOutcome(
        val handled: Int,
        val completed: Boolean,
        val affectedBookingUuids: Set<String> = emptySet()
    )

    /**
     * مسح تقارب لمرة واحدة للحذفيات التاريخية — نظير
     * `_sweepHistoricalTombstones` في Dart (l.3661):
     *
     *  • `tombstones_only=1` + استبعاد جهازنا: الحذفيات التي لم تُبَث لهذا
     *    الجهاز أثناء نافذة العقد القديم تُطبَّق الآن كحذف محلي.
     *  • مؤشر **مستقل** محفوظ بعد كل صفحة مطبَّقة: فشل شبكي/HTTP يستأنف من
     *    حيث توقف بدل إعادة المسح من الصفر.
     *  • حارس تقدم: مؤشر ثابت مع صفوف = حلقة محتملة → إجهاض بلا ضبط العلم.
     *  • سقف صفحات لكل دورة (فلسفة H2 في هذا الملف): لا نحبس دورة السحب
     *    خلف مسح ضخم — البقية تُستأنف من المؤشر المحفوظ.
     *
     * @return نتيجة الدورة ([SweepOutcome.completed] = نفدت الصفحات فعلاً)؛
     *   الفشل (الشبكة/HTTP/رد ناقص أو مؤشر متوقف) يعيد نتيجة غير مكتملة
     *   بما طُبّق ومتأثريه قبل الفشل — العلم لا يُضبط، ومتأثرو ما طُبّق
     *   لا يُسقَطون. null فقط بلا توكن عامل (لم يُطبَّق شيء).
     */
    private suspend fun sweepHistoricalTombstones(): SweepOutcome? {
        if (!syncService.hasWorkerToken()) return null
        val excludeDevice = preferences.getDeviceId()?.takeIf { it.isNotBlank() }
        var cursor = preferences.getTombstoneSweepCursor()
        var cursorUuid = preferences.getTombstoneSweepCursorUuid()
        var handled = 0
        var pages = 0
        val affectedBookingUuids = mutableSetOf<String>()
        fun incomplete() = SweepOutcome(handled, completed = false, affectedBookingUuids)
        while (pages < MAX_TOMBSTONE_SWEEP_PAGES_PER_CYCLE) {
            val result = syncService.pull(
                cursor = cursor,
                limit = CloudflareConfig.DELTA_PULL_BATCH_SIZE,
                excludeDevice = excludeDevice,
                tombstonesOnly = true,
                cursorUuid = cursorUuid.takeIf { cursor > 0L }
            )
            val response = result.getOrNull() ?: return incomplete()
            // ✅ (مراجعة 2026-12-30) جدول فشل خادمياً = صفحة فاشلة كما في
            // السحب الرئيسي: كان يُتجاهل فيُقدَّم مؤشر المسح فوق صفحات
            // الحذفيات ويُضبط علم الاكتمال، فتبقى السجلات المحذوفة حية
            // محلياً بلا مسار يصلها.
            if (!response.errors.isNullOrEmpty()) return incomplete()
            // ✅ تغيّر جيل D1 (استعادة/إعادة استيراد) أثناء المسح: مؤشر
            // المسح المحفوظ من جيل سابق لا يصف قاعدة البيانات الحالية —
            // يُصفَّر ويُستأنف المسح من أوله في الدورة القادمة.
            val epochDecision = SyncEpochPolicy.evaluate(
                storedEpoch = preferences.getSyncEpoch(),
                responseEpoch = response.epoch,
                pageBuiltFromZero = cursor == 0L
            )
            if (epochDecision.restartFromZero) {
                preferences.clearTombstoneSweepCursor()
                return incomplete()
            }
            val changes = response.changes.orEmpty()
            if (changes.isNotEmpty()) {
                // ✅ فشل تطبيق الصفحة لا يُتجاوز: كان الاستثناء يُبتلع
                // (getOrNull) ثم يُقدَّم المؤشر فوق صفحة لم تُطبَّق
                // فتُفقد حذفياتها نهائياً. الآن دورة غير مكتملة تُستأنف
                // من المؤشر نفسه؛ والإلغاء يُعاد كما هو لا يُبتلع.
                val report = runCatchingCancellable { ingestorRegistry.ingestPage(changes) }
                    .getOrElse { return incomplete() }
                handled += report.applied
                affectedBookingUuids += report.affectedBookingUuids
            }
            val serverCursor = response.cursor?.toLongOrNull() ?: return incomplete()
            val hasMore = response.hasMore ?: return incomplete()
            // ✅ W7: تقدّم المسح يُقاس على الموضع المركّب كاملًا.
            val serverUuid = if (response.keysetCursor == true) {
                PullCursorPosition.of(serverCursor, response.cursorUuid).localUuid
            } else {
                null
            }
            if (PullCursorPosition.of(serverCursor, serverUuid)
                    .isAfter(PullCursorPosition.of(cursor, cursorUuid))
            ) {
                cursor = serverCursor
                cursorUuid = serverUuid
                preferences.saveTombstoneSweepCursor(cursor, cursorUuid)
            } else if (hasMore && changes.isNotEmpty()) {
                // مؤشر متوقف مع صفوف = حلقة لا نهائية محتملة.
                return incomplete()
            }
            pages++
            if (!hasMore || changes.isEmpty()) {
                return SweepOutcome(handled, completed = true, affectedBookingUuids)
            }
        }
        // سقف الدورة: تقدم محفوظ للاستئناف، والعلم يبقى مفتوحاً.
        return incomplete()
    }

    private fun finishWithError(message: String, operation: String) {
        // Diagnostics must never mask the original sync failure if local storage fails.
        runCatching {
            preferences.recordSyncError(
                operation = operation,
                message = message,
                pullCursor = preferences.getLastPullCursor(),
                deviceId = preferences.getDeviceId()
            )
        }
        publishState { it.copy(
            isSyncing = false,
            isError = true,
            lastMessage = message,
            lastSyncAt = System.currentTimeMillis()
        ) }
    }
}
