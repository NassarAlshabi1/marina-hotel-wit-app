package com.marina.marina.data.sync

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.SystemClock
import com.google.firebase.messaging.FirebaseMessaging
import com.marina.marina.data.remote.CloudflareSyncService
import com.marina.marina.data.remote.SyncPreferences
import com.marina.marina.data.remote.realtime.CloudflareRealtimeClient
import com.marina.marina.data.repository.AutoNightProcessingService
import com.marina.marina.data.repository.OutboxRepository
import com.marina.marina.data.repository.SyncManager
import com.marina.marina.domain.util.HotelDayTicker
import dagger.Lazy
import dagger.hilt.android.qualifiers.ApplicationContext
import javax.inject.Inject
import javax.inject.Singleton
import kotlinx.coroutines.CancellationException
import kotlin.coroutines.resume
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine

/** فحص دوري لعمل outbox معلّق — نظير `SyncGuardian._startPendingMonitor`
 * في Flutter (كل 5 دقائق، يعتمد على علم `auto_sync_pending`): شبكة أمان
 * إن لم يصل حدث تغيّر (فشل تسجيل callback الاتصال مثلاً) فلا يبقى رفع
 * معلّق بلا مراقب. */
private const val PENDING_PUSH_MONITOR_MS = 5L * 60L * 1_000L

/** Offline-first process engine. Upload watching is independent from hourly delta pulling.
 * App entry never awaits network. All automatic pulls share one health/hour gate;
 * SyncManager retains cursor, epoch, foreground lifetime and atomic operation admission.
 */
@Singleton
class AutoSyncEngine @Inject constructor(
    @ApplicationContext private val context: Context,
    private val syncManagerProvider: Lazy<SyncManager>,
    private val outboxRepositoryProvider: Lazy<OutboxRepository>,
    private val preferences: SyncPreferences,
    private val serviceProvider: Lazy<CloudflareSyncService>,
    private val realtimeProvider: Lazy<CloudflareRealtimeClient>,
    private val uuidBackfillProvider: Lazy<BookingChildUuidBackfillService>,
    private val autoNightProvider: Lazy<AutoNightProcessingService>,
    private val hotelDayTicker: HotelDayTicker
) {
    private val syncManager: SyncManager get() = syncManagerProvider.get()
    /**
     * عميل Realtime يُحلّ عند الحاجة فقط — لا يفتح مقبساً ولا يكلّف شبكة
     * أثناء الإقلاع (نمط `Lazy` المستخدم لباقي التبعات الثقيلة هنا).
     */
    private val realtime: CloudflareRealtimeClient get() = realtimeProvider.get()
    private val outboxRepository: OutboxRepository get() = outboxRepositoryProvider.get()
    private val connectivityManager by lazy {
        context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
    }
    private val pullGate by lazy {
        AutomaticDeltaGate(
            enabled = ::masterSyncEnabled, networkAllowed = ::networkAllowed,
            lastSuccess = preferences::getLastPullTs, now = System::currentTimeMillis,
            monotonicNow = SystemClock::elapsedRealtime,
            probe = { serviceProvider.get().checkD1Connection() },
            pullIfDue = { syncManager.pullAutomaticallyIfDue() },
            canStart = { foreground }
        )
    }
    val automaticStatus get() = pullGate.status
    private var scope: CoroutineScope? = null
    private var pushJob: Job? = null
    private var pullCheckJob: Job? = null

    /**
     * حلقات دورية تعمل في الواجهة فقط (تدقيق 2026-12-20 بند 17):
     * سحب دوري ومراقب رفع كل 5 دقائق ونبضة حدّ اليوم. تُطلق عند
     * onForeground وتُلغى عند onBackground فلا استيقاظات دورية في
     * الخلفية. ما يبقى خارجها مقصود: مراقب pendingCount الحدثي
     * (يجدول WorkManager شبكةَ أمان الأوفلاين)، وcallback الشبكة،
     * ودورة رفع جارية فعلاً لا تُلغى أبداً.
     */
    private var periodicJob: Job? = null
    private var pendingMonitorJob: Job? = null
    private var hotelDayJob: Job? = null
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    @Volatile private var started = false
    @Volatile private var foreground = false

    /** عدد دورات الرفع الفاشلة المتتالية — يقود backoff التصاعدي. */
    private var pushFailureStreak = 0

    /**
     * أقرب لحظة مسموحة لمحاولة دفع قادمة بعد فشل عابر (بند 3):
     * مجمّع pendingCount يعيد الجدولة بعد 3s عند عودة الصفوف
     * pending فيلغي تأخير backoff المجدول — هذا الحارس يجعل
     * الجدولة العادية تحترم المتبقي، ولا يكسره إلا عودة واجهة/
     * تغيّر شبكة (فرصة جديدة فعلاً).
     */
    @Volatile private var pushNotBeforeMs = 0L

    /** إشارة تغيير بعيد وصلت والتطبيق في الخلفية — تُستهلك عند العودة. */
    @Volatile private var remoteSignalWhileBackgrounded = false

    /** عمل outbox ظهر والتطبيق في الخلفية — يُرفع عند العودة للواجهة. */
    @Volatile private var pushDeferredWhileBackgrounded = false

    /**
     * دورة تصريف جارية فعلاً. جدولة جديدة أثناءها لا تلغيها أبداً:
     * إلغاء الدورة كان يترك صفوفاً محجوزة `processing` ويمنع حساب
     * backoff (مجمّع pendingCount ينبعث عند عودة الصفوف pending بعد
     * فشل شبكة فيلغي الدورة قبل تصعيد التأخير — حلقة إعادة كل 3s
     * وصفوف عالقة). بدلاً من ذلك تُسجَّل إعادة تُستهلك بعد الدورة.
     */
    @Volatile private var pushDraining = false
    @Volatile private var pushAgainAfterDrain = false
    @Volatile private var pushForceAfterDrain = false

    /** إعادة جدولة طلبتها الدورة نفسها (backoff/باقٍ بعد نجاح). */
    @Volatile private var drainRescheduleDelayMs: Long? = null

    @Synchronized
    fun start() {
        if (started) return
        started = true
        val appScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        scope = appScope
        // المزامنة الفورية: مسار سحب الحدث = دلتا فقط عبر المحرك (نفس
        // realtimeTriggeredPull في Dart) — لا رفع ولا full sync من حدث.
        realtime.setPullTrigger { syncManager.pullOnRealtimeEvent() }
        appScope.launch {
            // حارس الإقلاع ضد المؤشر المسموم (Dart l.553) — قبل أي دورة.
            recover { syncManager.sanitizeStoredCursorIfNeeded() }
            // نظير استدعاء main.dart: تعبئة UUID الحجز على أبنائه القدامى
            // وإدراجها لإعادة الرفع مرة واحدة — حتى تحلّها الأجهزة الأخرى
            // بـ UUID لا بظلال server_id.
            recover { uuidBackfillProvider.get().runIfNeeded() }
            val recovered = recover { outboxRepository.recoverStaleProcessing() } ?: 0
            if (recovered > 0) schedulePush(3_000L)
            // ✅ P1: تسجيل الجهاز وتوكن FCM بعد توفر توكن الخادم —
            // `/api/devices/register` لم يكن يُستدعى إطلاقاً من Android،
            // فلا إشعارات دفع ولا صف `devices` للجهاز على D1.
            // Firebase may already have a token before onNewToken ever fires
            // (upgrade/reinstall with retained registration). Fetch and save
            // the current token first; failure is non-fatal and offline work
            // continues, with onNewToken/register retrying on a later cycle.
            recover {
                // No kotlinx-coroutines-play-services dependency: bridge the
                // Play services Task with a cancellable continuation instead.
                val fcmToken = suspendCancellableCoroutine<String?> { continuation ->
                    FirebaseMessaging.getInstance().token
                        .addOnSuccessListener { token ->
                            if (continuation.isActive) continuation.resume(token)
                        }
                        .addOnFailureListener {
                            if (continuation.isActive) continuation.resume(null)
                        }
                }
                fcmToken?.takeIf { it.isNotBlank() }
                    ?.let(preferences::saveFcmToken)
            }
            recover { serviceProvider.get().registerDeviceIfNeeded() }
        }
        appScope.launch {
            outboxRepository.pendingCount().collect { count ->
                if (count > 0) {
                    schedulePush(3_000L)
                    // شبكة أمان مضمونة: لو أُغلق التطبيق أو ماتت العملية
                    // قبل الرفع، WorkManager يرفع عند عودة الشبكة.
                    if (masterSyncEnabled()) {
                        OutboxPushWorker.enqueue(context, preferences.getWifiOnly())
                    }
                }
            }
        }
        // معالجة الليالي التلقائية (خوارزمية المالك): عند البدء، وعند
        // عودة الواجهة، وعند نبضة حد 14:01 أثناء الواجهة — بلا
        // Alarm/WorkManager وبلا outbox لليالي المولّدة. بوابة
        // العلامة الدائمة وقفل الخدمة يجعلان تعدد المحفّزات آمناً:
        // أول دورة ناجحة تكتب العلامة والبقية تتخطّى، وعبور الحدّ في
        // الخلفية يُعالج عند عودة الواجهة.
        appScope.launch { recover { autoNightProvider.get().processIfNeeded() } }
        // الحلقات الدورية واجهة فقط (بند 17): إن بدأ المحرك والواجهة
        // حاضرة أصلاً تُطلق هنا، وإلا عند أول onForeground.
        if (foreground) startForegroundLoops(appScope)
        registerNetworkCallback(appScope)
    }

    /** إطلاق الحلقات الدورية الواجهية إن لم تكن تعمل (بند 17). */
    @Synchronized
    private fun startForegroundLoops(appScope: CoroutineScope) {
        if (periodicJob?.isActive != true) {
            periodicJob = appScope.launch { periodicLoop(appScope) }
        }
        if (pendingMonitorJob?.isActive != true) {
            pendingMonitorJob = appScope.launch { pendingPushMonitor(appScope) }
        }
        if (hotelDayJob?.isActive != true) {
            hotelDayJob = appScope.launch {
                hotelDayTicker.ticks().collect {
                    recover { autoNightProvider.get().processIfNeeded() }
                }
            }
        }
    }

    /** إيقاف الحلقات الدورية وفحص السحب عند الخلفية (بند 17). */
    @Synchronized
    private fun stopForegroundLoops() {
        periodicJob?.cancel()
        periodicJob = null
        pendingMonitorJob?.cancel()
        pendingMonitorJob = null
        hotelDayJob?.cancel()
        hotelDayJob = null
        pullCheckJob?.cancel()
        pullCheckJob = null
    }

    /** Called at real Activity entry/resume, not each Dashboard recomposition. */
    fun onForeground() {
        if (foreground) return
        foreground = true
        // عودة الواجهة تعيد الحلقات الدورية (بند 17)؛ فحص السحب
        // والرفع الفوري أدناه يغطيان ما فات أثناء الخلفية فلا انتظار
        // لموعد الحلقة التالي.
        scope?.let { startForegroundLoops(it) }
        // Realtime في الواجهة فقط (نفس مرحلة Flutter 3.3): استئناف المقبس
        // عند العودة، ثم إن كان قد وصل حدث أثناء الغياب نسحبه فوراً.
        if (masterSyncEnabled()) realtime.ensureStarted()
        if (remoteSignalWhileBackgrounded &&
            RemoteSignalPolicy.shouldConsumeDeferred(masterSyncEnabled(), networkAllowed())
        ) {
            remoteSignalWhileBackgrounded = false
            realtime.noteRemoteChange("foreground")
        }
        // عودة الواجهة فرصة جديدة فعلاً: حاول رفع أي معلّق فوراً وكاسراً
        // backoff، لا فقط ما أُجّل من الخلفية — دورة حُجبت ببوابة شبكة
        // أو فشلت قبل الإغلاق لا تنتظر مراقب الخمس دقائق بعد فتح
        // التطبيق. طابور فارغ يردّ بلا شبكة داخل performPushOnly.
        pushDeferredWhileBackgrounded = false
        if (masterSyncEnabled()) {
            schedulePush(0L, force = true)
            // إعادة تفعيل/عودة واجهة تنهض بعمل WorkManager أيضاً —
            // عامل انتهى أثناء التعطيل لا يترك صفوفاً بلا مجدول.
            OutboxPushWorker.enqueue(context, preferences.getWifiOnly())
        }
        if (preferences.getSyncOnStartup()) requestPullCheck(probeWhenFresh = true)
        // عودة الواجهة محفّز معالجة ليلية أيضاً (عبور 14:01 أثناء الغياب).
        scope?.launch { recover { autoNightProvider.get().processIfNeeded() } }
    }

    fun onBackground() {
        foreground = false
        // بند 17: لا حلقات دورية في الخلفية. دورة رفع جارية لا تُلغى
        // (إلغاؤها يترك صفوفاً processing)، ومراقب pendingCount
        // الحدثي يبقى ليجدول WorkManager عند ظهور عمل جديد، والصفوف
        // المعلّقة تُرفع عند عودة الواجهة أو عبر WorkManager بشبكته.
        stopForegroundLoops()
        realtime.stop()
    }

    /**
     * إشارة تغيير بعيد من FCM (رسالة بيانات) — نظير `_triggerPull` في
     * Flutter `fcm_service.dart`:
     *
     *  • المفتاح معطّل → لا شيء.
     *  • التطبيق في الواجهة → شارة UI + سحب دلتا مُدمج مباشرة.
     *  • التطبيق في الخلفية → تُحفظ الإشارة وتُستهلك عند العودة للواجهة
     *    بدل بدء شبكة من عملية غير ظاهرة (قيد Android على حدود الخلفية؛
     *    بديل صريح لا ادعاء مطابقة).
     */
    fun onRemoteSignal(source: String) {
        when (RemoteSignalPolicy.decide(masterSyncEnabled(), foreground)) {
            RemoteSignalPolicy.Decision.IGNORE -> Unit
            RemoteSignalPolicy.Decision.DELIVER -> realtime.noteRemoteChange(source)
            RemoteSignalPolicy.Decision.DEFER -> remoteSignalWhileBackgrounded = true
        }
    }

    @Synchronized
    fun stop() {
        foreground = false
        realtime.stop()
        remoteSignalWhileBackgrounded = false
        pushJob?.cancel()
        pushJob = null
        pushDraining = false
        pushAgainAfterDrain = false
        pushForceAfterDrain = false
        drainRescheduleDelayMs = null
        stopForegroundLoops()
        networkCallback?.let { runCatching { connectivityManager?.unregisterNetworkCallback(it) } }
        networkCallback = null
        scope?.cancel()
        scope = null
        started = false
    }

    @Synchronized
    private fun requestPullCheck(probeWhenFresh: Boolean) {
        val appScope = scope ?: return
        if (!foreground || pullCheckJob?.isActive == true) return
        pullCheckJob = appScope.launch {
            do {
                if (!foreground) break
                pullGate.check(probeWhenFresh)
                if (!pullGate.status.value.needsRetry || !masterSyncEnabled()) break
                delay(30_000L)
            } while (foreground)
        }
    }

    @Synchronized
    private fun schedulePush(delayMs: Long, force: Boolean = false) {
        val appScope = scope ?: return
        // دورة جارية لا تُلغى أبداً بجدولة جديدة (انظر pushDraining):
        // تُسجَّل إعادة تُستهلك فور انتهائها، وforce يكسر backoff عندها.
        if (pushDraining) {
            pushAgainAfterDrain = true
            if (force) pushForceAfterDrain = true
            return
        }
        val effectiveDelay = if (force) {
            pushNotBeforeMs = 0L
            delayMs
        } else {
            maxOf(delayMs, pushNotBeforeMs - System.currentTimeMillis())
        }
        pushJob?.cancel()
        pushJob = appScope.launch {
            delay(effectiveDelay)
            drainOutbox()
        }
    }

    private suspend fun drainOutbox() {
        synchronized(this) {
            if (pushDraining) {
                pushAgainAfterDrain = true
                return
            }
            pushDraining = true
        }
        try {
            drainOutboxOnce()
        } finally {
            val again: Boolean
            val forceAgain: Boolean
            val rescheduleDelay: Long?
            synchronized(this) {
                pushDraining = false
                again = pushAgainAfterDrain
                forceAgain = pushForceAfterDrain
                rescheduleDelay = drainRescheduleDelayMs
                pushAgainAfterDrain = false
                pushForceAfterDrain = false
                drainRescheduleDelayMs = null
            }
            // طلب خارجي أثناء الدورة (عودة شبكة/واجهة) يتقدم فوراً،
            // وإلا تُحترم إعادة جدولة الدورة نفسها بتأخير backoff.
            if (again) schedulePush(0L, force = forceAgain)
            else if (rescheduleDelay != null) schedulePush(rescheduleDelay)
        }
    }

    private suspend fun drainOutboxOnce() {
        if (!masterSyncEnabled()) return
        if (!networkAllowed()) {
            // أوفلاين: العمل المحلي لا يُحجب، والصفوف تنتظر عودة الشبكة
            // (callback الاتصال أو عودة الواجهة أو مراقب الخمس دقائق).
            pushDeferredWhileBackgrounded = true
            return
        }
        // لا يُبدأ Foreground Service من عملية غير ظاهرة (قيد Android 12+).
        // الصفوف تبقى `pending` في outbox (لا فقدان) وتُرفع فور العودة —
        // نفس عقد Dart («الرفع يُؤجَّل، الـ outbox يحتفظ بالصفوف»)، بديل
        // صريح لا ادعاء مطابقة: Flutter يرفع من الخلفية عبر WorkManager.
        if (!foreground) {
            pushDeferredWhileBackgrounded = true
            return
        }
        val pushed = recover { syncManager.pushOnly(silent = true) }
        val stillPending = recover { outboxRepository.pendingCount().first() } ?: 0
        if (stillPending > 0) {
            // ✅ P1: backoff + jitter بدل 30s ثابتة أبدية — نفس retry_strategy
            // في Flutter. الشبكة المحجوبة كانت تُنتج دورات فاشلة متتالية
            // سريعة تُحرق حصة rate-limit والبطارية.
            //
            // دورة ناجحة أبقت صفوفاً (دفعة أكبر من السقف) ليست فشلاً:
            // تُعاد بعد 30s ثابتة. الفشل الحقيقي يصعد أسّياً: إما
            // pushed < 0 (دخول/انشغال) أو إشارة فشل عابر صريحة من
            // دورة الدفع (بند 3 — شبكة محجوبة كانت تعود pushed=0
            // فتُعاد كل 30s بلا تصاعد وتدفن الصفوف بعد 5 محاولات).
            val transientFailure = recover { outboxRepository.lastDrainHadTransientFailure } ?: false
            if (pushed != null && pushed >= 0 && !transientFailure) {
                pushFailureStreak = 0
                pushNotBeforeMs = 0L
                drainRescheduleDelayMs = PushBackoff.PENDING_AFTER_SUCCESS_MS
            } else {
                pushFailureStreak = (pushFailureStreak + 1).coerceAtMost(8)
                val backoffMs = PushBackoff.nextDelayMs(pushFailureStreak)
                pushNotBeforeMs = System.currentTimeMillis() + backoffMs
                drainRescheduleDelayMs = backoffMs
            }
        } else {
            pushFailureStreak = 0
            pushNotBeforeMs = 0L
        }
    }

    /** The preference controls check cadence, never bypasses the one-hour pull floor. */
    private suspend fun periodicLoop(appScope: CoroutineScope) {
        while (appScope.isActive) {
            val now = System.currentTimeMillis()
            val last = preferences.getLastPullTs()
            val untilDue = if (automaticPullDue(now, last)) 30_000L
                else (AUTOMATIC_PULL_INTERVAL_MS - (now - last)).coerceAtLeast(30_000L)
            val configured = preferences.getSyncIntervalMinutes().coerceIn(1, 120) * 60_000L
            delay(minOf(configured, untilDue))
            // Do not initiate an Android foreground service from an invisible app.
            // An already accepted operation still survives Home through SyncOperationRunner.
            // الحلقة تُلغى عند الخلفية أصلاً (بند 17)؛ هذا حارس سباق الإلغاء.
            if (!foreground) return
            requestPullCheck(probeWhenFresh = false)
        }
    }

    /**
     * شبكة أمان لرفع outbox — نظير `SyncGuardian._startPendingMonitor`
     * (كل 5 دقائق في Flutter). تلتقط الحالة التي لا يصل فيها حدث تغيّر
     * (فشل تسجيل callback الشبكة) فلا يبقى عمل معلّق بلا رفع.
     */
    private suspend fun pendingPushMonitor(appScope: CoroutineScope) {
        while (appScope.isActive) {
            delay(PENDING_PUSH_MONITOR_MS)
            // تُلغى الحلقة عند الخلفية (بند 17)؛ حارس سباق الإلغاء:
            // لا استعلام ولا جدولة من عملية غير ظاهرة.
            if (!foreground) return
            val pending = recover { outboxRepository.pendingCount().first() } ?: 0
            if (pending <= 0) continue
            if (foreground) {
                schedulePush(0L)
            } else {
                pushDeferredWhileBackgrounded = true
            }
        }
    }

    private fun masterSyncEnabled(): Boolean =
        preferences.getCloudflareSyncEnabled() && preferences.getAutoSyncEnabled()

    private fun networkAllowed(): Boolean {
        val cm = connectivityManager ?: return false
        val network = cm.activeNetwork ?: return false
        val caps = cm.getNetworkCapabilities(network) ?: return false
        // بلا اشتراط VALIDATED (انظر PushNetworkPolicy): تحقق Google
        // قد يُحجب بينما Worker يصل، فلا تبقى الصفوف عالقة بلا محاولة.
        return PushNetworkPolicy.isAllowed(
            hasInternet = caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET),
            wifiOnly = preferences.getWifiOnly(),
            wifiOrEthernet = caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
                caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
        )
    }

    private fun registerNetworkCallback(appScope: CoroutineScope) {
        val cm = connectivityManager ?: return
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) = changed()
            override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) = changed()
            override fun onLost(network: Network) = changed()
            private fun changed() {
                appScope.launch {
                    delay(500L)
                    // Validation may arrive after onAvailable (including captive portal login).
                    requestPullCheck(probeWhenFresh = true)
                    if (masterSyncEnabled() && networkAllowed()) schedulePush(0L, force = true)
                }
            }
        }
        runCatching { cm.registerDefaultNetworkCallback(callback) }.onSuccess { networkCallback = callback }
    }

    private suspend fun <T> recover(block: suspend () -> T): T? = try {
        block()
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (_: Exception) {
        null
    }
}
