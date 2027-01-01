package com.marina.marina.data.repository

import android.content.Context
import android.util.Log
import androidx.room.withTransaction
import com.google.gson.Gson
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.dao.BookingNightsDao
import com.marina.marina.data.local.dao.BookingsDao
import com.marina.marina.data.local.dao.DebtsDao
import com.marina.marina.data.local.dao.PaymentsDao
import com.marina.marina.data.local.entity.BookingNightEntity
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.IdGen
import com.marina.marina.domain.util.StatusUtils
import dagger.hilt.android.qualifiers.ApplicationContext
import javax.inject.Inject
import javax.inject.Singleton
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/** نتيجة دورة معالجة ليلية واحدة — للاختبار والتشخيص. */
enum class AutoNightResult {
    /** العلامة تساوي اليوم الحالي: لا تكرار. */
    SKIPPED_SAME_DAY,

    /** العلامة أكبر من اليوم الحالي (رجوع ساعة الجهاز): تخطٍّ مع تحذير. */
    SKIPPED_CLOCK_REGRESSION,

    /** عولجت كل الحجوزات النشطة وكُتبت العلامة. */
    COMPLETED,

    /** فشل حجز واحد على الأقل: لا تُكتب العلامة وتُعاد المحاولة لاحقاً. */
    PARTIAL_FAILURE
}

/** مخزن علامة آخر يوم فندقي عولج — SharedPreferences إنتاجياً. */
interface AutoNightMarkerStore {
    fun lastProcessedHotelDay(): String?
    fun markProcessed(hotelDayKey: String)

    /** حجوزات عولجت فعلاً في يوم فندقي — علامة اليوم وحدها كانت
     * توقف حجزاً ظهر (أُنشئ/سُحب/استُعيد) بعد كتابتها. */
    fun processedBookingUuids(hotelDayKey: String): Set<String> = emptySet()
    fun markBookingProcessed(hotelDayKey: String, bookingUuid: String) {}
}

/**
 * معالجة الليالي التلقائية بخوارزمية المالك حرفياً:
 *
 * ① اليوم الفندقي الحالي بتوقيت الفندق ([HotelTimeEngine.hotelDayKey]).
 * ② علامة SharedPreferences بمفتاح [MARKER_KEY]: مساواة ⇒ تخطٍّ،
 *    أكبر (رجوع ساعة) ⇒ تخطٍّ مع تحذير، يوم جديد ⇒ متابعة.
 * ③ الحجوزات النشطة: غير محذوفة ∧ بلا actualCheckout ∧ isBookingActive.
 * ④ breakdown من [EnhancedBookingCalculationService.calculateForBooking]
 *    (لا نسخ تسعير هنا).
 * ⑤ الأيام الناقصة = مفاتيح breakdown \ مفاتيح الليالي الحية: مدفونة
 *    لنفس اليوم تُحيا (deleted_at=NULL)، وغائبة تُدرج بمعرّف حتمي.
 *    بلا outbox: اشتقاق محلي مثل Dart (`_autoRenewActiveBookings`
 *    يستدعي `refreshAllActiveBookings(enqueueOutbox: false)`) — طلب
 *    المالك 2026-12-17 «بالامكان بدون رفع مثل dart» يعدّل خطوتي
 *    ⑤⑥ من مواصفته السابقة اللتين كانتا تُدرجان outbox. كل جهاز
 *    يشتق الليلة نفسها بالمعرّف الحتمي نفسه، فلا حاجة لرفعها.
 * ⑥ تحديث totals/amounts/balances في bookings (بلا outbox، محسوبة)
 *    وربط
 *    payments/debts من booking_uuid_cache إلى booking_local_id المحلي
 *    المشتق من UUID الحجز فقط.
 * ⑦ العلامة تُكتب عند نجاح كل الحجوزات فقط؛ فشل حجز لا يُسقط البقية
 *    لكن يمنع كتابة العلامة فتُعاد المحاولة، وإعادة التشغيل idempotent
 *    (لا ليالٍ ناقصة بعد النجاح، والمعرّف الحتمي يمنع التكرار).
 *
 * ذرّي لكل حجز (معاملة واحدة: ليالٍ + إجماليات + ربط)، وقفل
 * [Mutex] داخل العملية ضد تزامن محفّزات الإقلاع/الواجهة/النبضة — الثاني
 * ينتظر ثم يرى العلامة مساوية فيتخطّى.
 *
 * الربط: AutoSyncEngine يستدعيها عند بدئه وعودة الواجهة وعند نبضة
 * HotelDayTicker، بلا Alarm/WorkManager. استبدلت حارس الذاكرة
 * `_lastRenewedHotelDay` ومسار `_autoRenewActiveBookings` في SyncManager
 * (حُذفا) حتى لا يتضاعف مسارا التجديد؛ العلامة الدائمة هنا أعمّ:
 * تنجو من قتل العملية وتغطي كل المحفّزات لا دورة السحب وحدها.
 */
@Singleton
class AutoNightProcessingService internal constructor(
    private val db: AppDatabase,
    private val bookingsDao: BookingsDao,
    private val nightsDao: BookingNightsDao,
    private val paymentsDao: PaymentsDao,
    private val debtsDao: DebtsDao,
    private val enhancedCalculation: EnhancedBookingCalculationService,
    private val markerStore: AutoNightMarkerStore,
    private val clock: () -> Long
) {

    @Inject
    constructor(
        @ApplicationContext context: Context,
        db: AppDatabase,
        bookingsDao: BookingsDao,
        nightsDao: BookingNightsDao,
        paymentsDao: PaymentsDao,
        debtsDao: DebtsDao,
        enhancedCalculation: EnhancedBookingCalculationService
    ) : this(
        db, bookingsDao, nightsDao, paymentsDao, debtsDao,
        enhancedCalculation,
        SharedPreferencesMarkerStore(context),
        System::currentTimeMillis
    )

    private val mutex = Mutex()
    private val gson = Gson()

    /** دورة واحدة وفق الخوارزمية؛ آمنة للاستدعاء من أي محفّز. */
    suspend fun processIfNeeded(): AutoNightResult = mutex.withLock {
        val now = clock()
        // ① اليوم الفندقي الحالي بتوقيت الفندق.
        val currentHotelDayKey = HotelTimeEngine.hotelDayKey(now)
        // ② بوابة العلامة الدائمة.
        val lastProcessed = markerStore.lastProcessedHotelDay()
        val sameDay = lastProcessed == currentHotelDayKey
        when {
            lastProcessed != null && lastProcessed > currentHotelDayKey -> {
                Log.w(
                    TAG,
                    "علامة المعالجة الليلية $lastProcessed أكبر من اليوم الفندقي " +
                        "الحالي $currentHotelDayKey — رجوع ساعة محتمل، تخطٍّ"
                )
                return@withLock AutoNightResult.SKIPPED_CLOCK_REGRESSION
            }
        }
        // ③ الحجوزات النشطة فقط.
        val active = bookingsDao.listDerivedRefreshCandidates()
            .filter { StatusUtils.isBookingActive(it.status) }
            .map { it.toDomain() }
        // نفس اليوم: من عولج يُعاد حساب كاشه محلياً فقط (فتح التطبيق
        // يصحح إجماليات قديمة بلا outbox لليالٍ)، ومن ظهر بعد العلامة
        // يُعالج كاملاً — العلامة لم تعد بوابة جماعية عمياء.
        val alreadyProcessed = if (sameDay) {
            markerStore.processedBookingUuids(currentHotelDayKey)
        } else {
            emptySet()
        }
        var failures = 0
        var newlyProcessed = 0
        for (booking in active) {
            val isNewToday = booking.localUuid.isBlank() ||
                booking.localUuid !in alreadyProcessed
            try {
                val processed = processBooking(
                    booking, now, writeNights = !sameDay || isNewToday
                )
                if (processed && (!sameDay || isNewToday)) {
                    newlyProcessed++
                    if (booking.localUuid.isNotBlank()) {
                        markerStore.markBookingProcessed(
                            currentHotelDayKey, booking.localUuid
                        )
                    }
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                failures++
                Log.w(TAG, "تعذّرت المعالجة الليلية للحجز ${booking.localUuid}", error)
            }
        }
        // ⑦ العلامة عند نجاح الكل فقط.
        if (failures > 0) {
            Log.w(TAG, "معالجة ليلية جزئية لليوم $currentHotelDayKey: $failures فشل، العلامة لم تُكتب")
            return@withLock AutoNightResult.PARTIAL_FAILURE
        }
        markerStore.markProcessed(currentHotelDayKey)
        if (sameDay && newlyProcessed == 0) {
            return@withLock AutoNightResult.SKIPPED_SAME_DAY
        }
        Log.d(TAG, "اكتملت المعالجة الليلية لليوم $currentHotelDayKey (${active.size} حجز نشط)")
        AutoNightResult.COMPLETED
    }

    /**
     * حجز واحد ذرّياً: إعادة قراءة داخل المعاملة ثم ④ breakdown
     * ثم ⑤ الناقص ثم ⑥ الإجماليات والربط.
     *
     * إعادة القراءة داخل المعاملة لا لقطة المرشّحين: مغادرة/إلغاء
     * وقعا بعد قراءة المرشّحين وقبل هذه المعاملة كانا يُدهسان
     * بليلة مولّدة/محياة فوق حجز مكتمل وإجماليات نشطة فوق ختمه.
     * الآن الصف الطازج وحده يقرر: محذوف/غير نشط/مختوم
     * actual_checkout ⇒ تخطٍّ بلا أي كتابة وبلا علامة معالجة
     * (إعادة تفعيله لاحقاً في اليوم نفسه تعيد معالجته).
     *
     * @return true إن عولج فعلاً، false إن تُخطّي لزوال الأهلية.
     */
    private suspend fun processBooking(
        candidate: Booking,
        now: Long,
        writeNights: Boolean = true
    ): Boolean {
        val nowSeconds = now / 1000L
        var processed = false
        db.withTransaction {
            val fresh = bookingsDao.getById(candidate.id)?.toDomain()
            if (fresh == null || fresh.deletedAt != null ||
                !StatusUtils.isBookingActive(fresh.status) ||
                !fresh.actualCheckout.isNullOrBlank()
            ) {
                return@withTransaction
            }
            val booking = fresh
            // ④ المحرك القائم وحده يحسب الليالي والأسعار والملخص،
            // من الصف الطازج داخل المعاملة لا من لقطة المرشّحين.
            val calculation = enhancedCalculation.calculateForBooking(booking, now)
            // ⑤ الناقص = مفاتيح breakdown بلا ليلة حية بنفس اليوم.
            // البحث بالرقمي المحلي وبذاكرة UUID معاً: ليلة حية بنفس
            // (booking_uuid_cache, hotel_day_key) لكن برقمي محلي آخر
            // ليست ناقصة، وإدراج نسخة ثانية يصطدم بالقيد الفريد
            // الجزئي فيفشل الحجز وتُحجب العلامة كل دورة. تُعاد ربط
            // ظلها الرقمي محلياً فقط (لا طوابع ولا outbox).
            val existing = (
                nightsDao.getAllByBookingIncludingDeleted(booking.id) +
                    if (booking.localUuid.isNotBlank()) {
                        nightsDao.getAllByBookingUuidCacheIncludingDeleted(booking.localUuid)
                    } else {
                        emptyList()
                    }
                ).distinctBy { it.id }
            // المحرك يستبعد أيام فجوة الإلغاء من عقده أصلاً:
            // breakdown والملخص بلا فجوة، فلا تصفية ترقيعية هنا.
            // الأيام المستبعدة تُقرأ من نتيجة المحرك لدفن أي قبر
            // فجوة وصل حياً شاذاً في مكانه بوسمه.
            val cancelledGapDays = calculation.excludedHotelDays
            val breakdown = calculation.breakdown
            // فوق سقف الليالي بلا دفتر حي: تجميد معلن — لا كتابة
            // كاش صفري يدفن مستحقاً، ولا علامة معالجة فتُعاد
            // المحاولة بعد تصحيح التاريخ/وصول الدفتر.
            if (calculation.nightCountResult is
                    HotelTimeEngine.NightCountResult.OverCap &&
                breakdown.isEmpty()
            ) {
                Log.w(
                    TAG,
                    "حجز ${booking.localUuid} فوق سقف الليالي بلا دفتر: " +
                        "تجميد معلن، الكاش محفوظ"
                )
                return@withTransaction
            }
            // قبر فجوة حيّ شاذاً (وصل حياً بمزامنة): يُدفن في مكانه
            // بوسمه فلا يبقى مفوتراً في دفتر الليالي.
            for (row in existing) {
                if (row.deletedAt == null &&
                    row.hotelDayKey in cancelledGapDays
                ) {
                    nightsDao.update(
                        row.copy(
                            deletedAt = nowSeconds,
                            updatedAt = nowSeconds,
                            lastModified = nowSeconds,
                            version = row.version + 1
                        )
                    )
                }
            }
            val liveByDay = existing.filter {
                it.deletedAt == null && it.hotelDayKey !in cancelledGapDays
            }
                .groupBy { it.hotelDayKey }
                .mapValues { (_, rows) -> rows.toMutableList() }
                .toMutableMap()
            if (writeNights) breakdown.forEachIndexed { index, night ->
                val live = liveByDay[night.hotelDayKey]?.firstOrNull()
                if (live != null) {
                    if (live.bookingLocalId != booking.id) {
                        nightsDao.relinkBookingLocalId(live.id, booking.id)
                    }
                    return@forEachIndexed
                }
                // مدفونة لنفس اليوم — أو صف بالمعرّف الحتمي لهذا
                // (حجز، يوم) برابط قديم — تُحيا/تُحدَّث في مكانها بدل
                // إدراج يصطدم بفهرس local_uuid الفريد.
                val buried = existing.firstOrNull {
                    it.hotelDayKey == night.hotelDayKey && it.deletedAt != null
                } ?: booking.localUuid.takeIf { it.isNotBlank() }?.let { uuid ->
                    nightsDao.getByLocalUuid(
                        IdGen.bookingNightUuid(uuid, night.hotelDayKey)
                    )?.takeIf { row ->
                        IdGen.ownsDeterministicRow(
                            row.bookingLocalId, row.bookingUuidCache,
                            booking.id, booking.localUuid
                        )
                    }
                }
                val appliedJson = night.appliedAdjustments
                    .takeIf { it.isNotEmpty() }?.let { gson.toJson(it) }
                val appliedUuid = night.appliedAdjustments.singleOrNull()?.uuid
                if (buried != null) {
                    // إحياء المدفونة في مكانها بقيم breakdown الحالية —
                    // هويتها القائمة تُحفَظ فلا صف ثانٍ لنفس اليوم.
                    // بلا outbox مثل Dart: الطوابع الجديدة وversion+1
                    // يجعلان الإحياء المحلي يصمد أمام سحب tombstone
                    // أقدم (LWW)، وبقية الأجهزة تحيي/تشتق محلياً.
                    val revived = buried.copy(
                        bookingLocalId = booking.id,
                        bookingUuidCache = booking.localUuid,
                        nightStart = night.nightStart,
                        nightEnd = night.nightEnd,
                        nightlyRate = night.finalRate,
                        baseRate = night.baseRate,
                        adjustment = night.adjustmentAmount,
                        finalRate = night.finalRate,
                        appliedAdjustmentUuid = appliedUuid,
                        appliedAdjustmentsJson = appliedJson,
                        sequence = index + 1,
                        deletedAt = null,
                        deletedAtIso = null,
                        updatedAt = nowSeconds,
                        lastModified = nowSeconds,
                        version = buried.version + 1,
                        localUuid = buried.localUuid.ifBlank {
                            IdGen.bookingNightUuidOrRandom(booking.localUuid, night.hotelDayKey)
                        }
                    )
                    nightsDao.update(revived)
                    liveByDay.getOrPut(night.hotelDayKey) { mutableListOf() }.add(revived)
                } else {
                    // إدراج الغائبة بمعرّف حتمي، بلا outbox مثل Dart.
                    val inserted = BookingNightEntity(
                        bookingLocalId = booking.id,
                        hotelDayKey = night.hotelDayKey,
                        nightStart = night.nightStart,
                        nightEnd = night.nightEnd,
                        nightlyRate = night.finalRate,
                        sequence = index + 1,
                        baseRate = night.baseRate,
                        adjustment = night.adjustmentAmount,
                        finalRate = night.finalRate,
                        appliedAdjustmentUuid = appliedUuid,
                        appliedAdjustmentsJson = appliedJson,
                        bookingUuidCache = booking.localUuid,
                        localUuid = IdGen.bookingNightUuidOrRandom(
                            booking.localUuid, night.hotelDayKey
                        ),
                        createdAt = nowSeconds,
                        updatedAt = nowSeconds,
                        lastModified = nowSeconds,
                        version = 1,
                        origin = "derived"
                    )
                    val insertedId = nightsDao.insert(inserted)
                    liveByDay.getOrPut(night.hotelDayKey) { mutableListOf() }
                        .add(inserted.copy(id = insertedId))
                }
            }
            // ⑥ الإجماليات والأرصدة في bookings — محسوبة محلياً،
            // بلا outbox (كانت تُرفع مجرّدة من المحسوب فلا تحمل
            // أي تغيير جوهري، مجرد ضجيج رفع عند كل فتح). ملخص
            // المحرك نفسه مستبعِد للفجوة أصلاً.
            val summary = calculation.financialSummary
            bookingsDao.updateFinancialCache(
                id = booking.id,
                nights = summary.totalNights,
                due = summary.totalDue,
                paid = summary.totalPaid,
                remaining = summary.remainingBalance,
                fullyPaid = summary.isFullyPaid,
                stayDurationIso = calculation.stayDurationIso,
                lastNightEpoch = calculation.lastNightEpoch,
                hotelDayCheckin = calculation.hotelDayCheckin,
                hotelDayCheckout = calculation.hotelDayCheckout
            )
            // ربط payments/debts: booking_uuid_cache ⇒ booking_local_id
            // المحلي المشتق من UUID الحجز فقط، لا اعتماد على أرقام واردة.
            if (booking.localUuid.isNotBlank()) {
                paymentsDao.relinkBookingLocalId(booking.localUuid, booking.id)
                debtsDao.relinkBookingLocalId(booking.localUuid, booking.id)
            }
            processed = true
        }
        return processed
    }

    private class SharedPreferencesMarkerStore(context: Context) : AutoNightMarkerStore {
        private val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

        override fun lastProcessedHotelDay(): String? =
            prefs.getString(MARKER_KEY, null)?.takeIf { it.isNotBlank() }

        override fun markProcessed(hotelDayKey: String) {
            // commit لا apply: العلامة يجب أن تنجو من قتل العملية فوراً
            // بعد نجاح الدورة، وإلا أُعيدت المعالجة (idempotent لكن عبثية).
            // تقليم أيام سابقة: مجموعة اليوم الحالي وحدها تبقى.
            val editor = prefs.edit().putString(MARKER_KEY, hotelDayKey)
            prefs.all.keys
                .filter { it.startsWith(PROCESSED_PREFIX) && it != processedKey(hotelDayKey) }
                .forEach { editor.remove(it) }
            editor.commit()
        }

        override fun processedBookingUuids(hotelDayKey: String): Set<String> =
            prefs.getStringSet(processedKey(hotelDayKey), emptySet())?.toSet().orEmpty()

        override fun markBookingProcessed(hotelDayKey: String, bookingUuid: String) {
            val updated = processedBookingUuids(hotelDayKey) + bookingUuid
            prefs.edit().putStringSet(processedKey(hotelDayKey), updated).commit()
        }

        private fun processedKey(hotelDayKey: String) = PROCESSED_PREFIX + hotelDayKey
    }

    companion object {
        private const val TAG = "AutoNightProcessing"
        private const val PREFS_NAME = "marina_auto_night_prefs"

        /** مفتاح علامة آخر يوم فندقي عولج — كما حدده المالك حرفياً. */
        const val MARKER_KEY = "auto_night_processing_last_hotel_day_v1"
        private const val PROCESSED_PREFIX = "auto_night_processed_bookings_v1_"
    }
}
