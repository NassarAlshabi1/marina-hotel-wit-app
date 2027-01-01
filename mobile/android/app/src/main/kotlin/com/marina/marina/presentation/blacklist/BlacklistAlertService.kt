package com.marina.marina.presentation.blacklist

import android.util.Log
import com.marina.marina.data.blacklist.BlacklistAlertStore
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.domain.model.BlacklistEntry
import com.marina.marina.domain.repository.BlacklistRepository
import com.marina.marina.domain.util.ArabicNameMatcher
import com.marina.marina.domain.util.BlacklistAckPolicy
import com.marina.marina.domain.util.BlacklistNameMatcher
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.firstOrNull
import kotlinx.coroutines.launch
import java.util.concurrent.ConcurrentHashMap
import javax.inject.Inject
import javax.inject.Singleton

/**
 * خدمة تنبيهات Blacklist القائمة — موصّلة فعليًا (فحص #2):
 * تبدأ مع التطبيق (MarinaApp.initialize)، تمسح النزلاء الحاليين
 * بالاسم والهوية والهاتف، وتُعرض تنبيهاتها شارةً في قائمة
 * الحجوزات وقائمةً قابلة للإغلاق في شاشة القائمة السوداء.
 * مسار الحجز يبقى بوابة التأكيد والإقرار قبل الحفظ.
 *
 * عيوب الفحص #11 مصلحة: UUID إلزامي (لا booking-$id)، تمرير
 * UUID/هوية/هاتف الحجز للمسح، استعادة بالUUID لا بالاسم، حفظ
 * أدنى بلا هوية/هاتف/سبب خام، انتهاء بسقوط الحجز الحي أو السجل
 * النشط، وإغلاق موثّق بالمستخدم والوقت في audit_logs. لا تسجيل
 * Log بالاسم أو الغرفة (فحص #7) — أعداد فقط.
 * التشابه ليس إثبات هوية ولا يمنع حجزًا.
 */
@Singleton
class BlacklistAlertService @Inject constructor(
    private val db: AppDatabase,
    private val blacklistRepository: BlacklistRepository,
    private val alertStore: BlacklistAlertStore
) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    private val _alerts = ConcurrentHashMap<String, BlacklistAlert>()
    private val _alertsFlow = MutableStateFlow<List<BlacklistAlert>>(emptyList())

    val alertsFlow: StateFlow<List<BlacklistAlert>> = _alertsFlow

    data class BlacklistAlert(
        val bookingUuid: String,
        val blacklistUuid: String,
        val guestName: String,
        val roomNumber: String,
        val blacklistEntry: BlacklistEntry,
        val level: BlacklistNameMatcher.Level,
        val matchSummary: String,
        val detectedAt: Long = System.currentTimeMillis()
    ) {
        /** مفتاح منع التكرار: حجز واحد × سجل واحد، بالUUID حصرًا. */
        val dedupeKey: String
            get() = BlacklistNameMatcher.dedupeKey(bookingUuid, blacklistUuid)
    }

    @Volatile
    private var initialized = false

    /** بدء التطبيق: استعادة المحفوظ بالUUID ثم مسح النزلاء الحاليين. */
    fun initialize() {
        if (initialized) return
        initialized = true
        scope.launch {
            loadPersistedAlerts()
            scanCurrentGuests()
        }
    }

    /** إعادة مسح يدوية/دورية عند الحاجة (بعد مزامنة مثلًا). */
    fun rescan() {
        scope.launch { scanCurrentGuests() }
    }

    /**
     * فحص نزيل حي واحد وإضافة تنبيهاته القائمة. UUID الحجز إلزامي:
     * بدونه لا تنبيه قائم (مبدأ المالك: لا ربط بـid الرقمي).
     * الإقرارات الموثّقة تكتم التنبيه لنفس الحجز والسجل والمستوى.
     */
    suspend fun checkGuest(
        guestName: String,
        roomNumber: String,
        bookingUuid: String,
        nationalId: String? = null,
        phone: String? = null
    ): List<BlacklistAlert> {
        if (bookingUuid.isBlank()) return emptyList()
        val matches = blacklistRepository
            .findBlacklistMatches(guestName, nationalId, phone)
            .filter { it.second.shouldAlert }
        if (matches.isEmpty()) return emptyList()
        val acknowledgements =
            blacklistRepository.findAcknowledgements(bookingUuid)
        val unacknowledged = BlacklistAckPolicy.unacknowledgedAlerts(
            matches,
            ArabicNameMatcher.normalize(guestName),
            acknowledgements
        )
        val raised = mutableListOf<BlacklistAlert>()
        for ((entry, result) in unacknowledged) {
            if (entry.localUuid.isBlank()) continue
            val key = BlacklistNameMatcher.dedupeKey(bookingUuid, entry.localUuid)
            val alert = BlacklistAlert(
                bookingUuid = bookingUuid,
                blacklistUuid = entry.localUuid,
                guestName = guestName,
                roomNumber = roomNumber,
                blacklistEntry = entry,
                level = result.level,
                matchSummary = result.summary()
            )
            // تحديث القائم إن ارتفع مستواه، وإلا إبقاء الأقدم رصدًا.
            val existing = _alerts[key]
            if (existing == null || result.level > existing.level) {
                _alerts[key] = alert.copy(
                    detectedAt = existing?.detectedAt ?: alert.detectedAt
                )
            }
            raised += _alerts[key] ?: alert
        }
        if (raised.isNotEmpty()) {
            publish()
            persistAlerts()
        }
        return raised
    }

    /** مسح كل النزلاء الحاليين (حالات حية) بالاسم والهوية والهاتف. */
    private suspend fun scanCurrentGuests() {
        try {
            val liveGuests = db.bookingsDao().getCheckedInGuests()
            val liveBookingUuids = liveGuests.map { it.local_uuid }.toSet()
            // انتهاء: تنبيه حجز لم يعد حيًّا يسقط.
            val before = _alerts.size
            _alerts.entries.removeIf { it.value.bookingUuid !in liveBookingUuids }
            var newAlerts = 0
            for (guest in liveGuests) {
                val sizeBefore = _alerts.size
                checkGuest(
                    guestName = guest.guest_name,
                    roomNumber = guest.room_number,
                    bookingUuid = guest.local_uuid,
                    nationalId = guest.guest_id_number,
                    phone = guest.guest_phone
                )
                if (_alerts.size > sizeBefore) newAlerts++
            }
            if (_alerts.size != before || newAlerts > 0) {
                publish()
                persistAlerts()
            }
            if (newAlerts > 0) {
                Log.w("BlacklistAlert", "Blacklist scan: $newAlerts new alert(s)")
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Log.e("BlacklistAlert", "Blacklist scan failed: ${e.javaClass.simpleName}")
        }
    }

    /**
     * إغلاق تنبيه قائم واحد بالمستخدم والوقت (تدقيق audit_logs).
     * الإغلاق لا يمنع إعادة الرصد إن بقي التطابق في مسح لاحق بلا
     * إقرار حجز — الإقرار الموثّق في مسار الحجز هو الكتم الدائم.
     */
    fun dismissAlert(alert: BlacklistAlert, performedBy: String) {
        _alerts.remove(alert.dedupeKey)
        publish()
        scope.launch {
            runCatching {
                blacklistRepository.recordAlertDismissal(
                    bookingUuid = alert.bookingUuid,
                    blacklistUuid = alert.blacklistUuid,
                    performedBy = performedBy
                )
            }
            persistAlerts()
        }
    }

    /** إغلاق كل تنبيهات حجز (عند مغادرته مثلًا) بتوثيق كل إغلاق. */
    fun dismissForBooking(bookingUuid: String, performedBy: String) {
        val mine = _alerts.values.filter { it.bookingUuid == bookingUuid }
        mine.forEach { dismissAlert(it, performedBy) }
    }

    /**
     * استعادة المحفوظ الأدنى: مطابقة بالUUID حصرًا، وتحقق أن الحجز
     * ما زال حيًّا والسجل نشطًا، وإلا سقط التنبيه (انتهاء).
     */
    private suspend fun loadPersistedAlerts() {
        try {
            val saved = alertStore.loadAlerts()
            if (saved.isEmpty()) return
            val activeEntries = (blacklistRepository.getActive().firstOrNull()
                ?: emptyList())
                .filter { it.active && it.localUuid.isNotBlank() }
                .associateBy { it.localUuid }
            for (persisted in saved) {
                if (persisted.bookingUuid.isBlank() ||
                    persisted.blacklistUuid.isBlank()
                ) {
                    continue
                }
                val entry = activeEntries[persisted.blacklistUuid] ?: continue
                val booking = db.bookingsDao()
                    .getByLocalUuid(persisted.bookingUuid) ?: continue
                if (booking.deletedAt != null ||
                    !booking.actualCheckout.isNullOrEmpty() ||
                    booking.status !in LIVE_STATUSES
                ) {
                    continue
                }
                val level = try {
                    BlacklistNameMatcher.Level.valueOf(persisted.level)
                } catch (_: IllegalArgumentException) {
                    BlacklistNameMatcher.Level.REVIEW
                }
                val alert = BlacklistAlert(
                    bookingUuid = persisted.bookingUuid,
                    blacklistUuid = persisted.blacklistUuid,
                    guestName = booking.guestName,
                    roomNumber = booking.roomNumber,
                    blacklistEntry = entry,
                    level = level,
                    matchSummary = "",
                    detectedAt = if (persisted.detectedAt > 0) {
                        persisted.detectedAt
                    } else {
                        System.currentTimeMillis()
                    }
                )
                _alerts[alert.dedupeKey] = alert
            }
            publish()
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Log.e(
                "BlacklistAlert",
                "Failed to load blacklist alerts: ${e.javaClass.simpleName}"
            )
        }
    }

    private fun publish() {
        _alertsFlow.value = _alerts.values.sortedWith(
            compareByDescending<BlacklistAlert> { it.level.ordinal }
                .thenBy { it.detectedAt }
        )
    }

    private fun persistAlerts() {
        scope.launch {
            runCatching {
                alertStore.saveAlerts(
                    _alerts.values.map {
                        BlacklistAlertStore.PersistedAlert(
                            bookingUuid = it.bookingUuid,
                            blacklistUuid = it.blacklistUuid,
                            level = it.level.name,
                            detectedAt = it.detectedAt
                        )
                    }
                )
            }
        }
    }

    companion object {
        /** الحالات الحية — نفس اتحاد استعلام getCheckedInGuests. */
        val LIVE_STATUSES: Set<String> = setOf(
            "محجوزة", "محجوز", "نشط", "active", "confirmed", "قيد الحجز",
            "in_progress", "مؤقت", "provisional", "مؤكد", "مسجل دخول",
            "checked_in", "checked-in"
        )
    }
}
