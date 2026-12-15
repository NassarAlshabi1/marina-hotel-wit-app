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
 *    لنفس اليوم تُحيا (deleted_at=NULL)، وغائبة تُدرج بمعرّف حتمي
 *    مع outbox(booking_nights/update).
 * ⑥ تحديث totals/amounts/balances في bookings (+ outbox للحجز) وربط
 *    payments/debts من booking_uuid_cache إلى booking_local_id المحلي
 *    المشتق من UUID الحجز فقط.
 * ⑦ العلامة تُكتب عند نجاح كل الحجوزات فقط؛ فشل حجز لا يُسقط البقية
 *    لكن يمنع كتابة العلامة فتُعاد المحاولة، وإعادة التشغيل idempotent
 *    (لا ليالٍ ناقصة بعد النجاح، والمعرّف الحتمي يمنع التكرار).
 *
 * ذرّي لكل حجز (معاملة واحدة: ليالٍ + إجماليات + ربط + outbox)، وقفل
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
    private val outboxRepository: OutboxRepository,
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
        enhancedCalculation: EnhancedBookingCalculationService,
        outboxRepository: OutboxRepository
    ) : this(
        db, bookingsDao, nightsDao, paymentsDao, debtsDao,
        enhancedCalculation, outboxRepository,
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
        when {
            lastProcessed == currentHotelDayKey ->
                return@withLock AutoNightResult.SKIPPED_SAME_DAY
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
        var failures = 0
        for (booking in active) {
            try {
                processBooking(booking, now)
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
        Log.d(TAG, "اكتملت المعالجة الليلية لليوم $currentHotelDayKey (${active.size} حجز نشط)")
        AutoNightResult.COMPLETED
    }

    /** حجز واحد ذرّياً: ④ breakdown ثم ⑤ الناقص ثم ⑥ الإجماليات والربط. */
    private suspend fun processBooking(booking: Booking, now: Long) {
        // ④ المحرك القائم وحده يحسب الليالي والأسعار والملخص.
        val calculation = enhancedCalculation.calculateForBooking(booking, now)
        val nowSeconds = now / 1000L
        db.withTransaction {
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
            val liveByDay = existing.filter { it.deletedAt == null }
                .groupBy { it.hotelDayKey }
            calculation.breakdown.forEachIndexed { index, night ->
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
                } ?: nightsDao.getByLocalUuid(
                    IdGen.bookingNightUuid(booking.localUuid, night.hotelDayKey)
                )
                val appliedJson = night.appliedAdjustments
                    .takeIf { it.isNotEmpty() }?.let { gson.toJson(it) }
                val appliedUuid = night.appliedAdjustments.singleOrNull()?.uuid
                if (buried != null) {
                    // إحياء المدفونة في مكانها بقيم breakdown الحالية —
                    // هويتها القائمة تُحفَظ فلا صف ثانٍ لنفس اليوم،
                    // وoutbox(booking_nights/update) كالإدراج تماماً
                    // (خوارزمية المالك ⑤: الإحياء والإدراج كلاهما بعملية
                    // رفع، وإلا بقيت tombstone على بقية الأجهزة).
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
                            IdGen.bookingNightUuid(booking.localUuid, night.hotelDayKey)
                        }
                    )
                    nightsDao.update(revived)
                    outboxRepository.enqueueObject(
                        "booking_nights", "update", revived.localUuid, revived.toDomain()
                    )
                } else {
                    // إدراج الغائبة بمعرّف حتمي + outbox(booking_nights/update)
                    // كما حدد المالك حرفياً (update لا insert).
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
                        localUuid = IdGen.bookingNightUuid(
                            booking.localUuid, night.hotelDayKey
                        ),
                        createdAt = nowSeconds,
                        updatedAt = nowSeconds,
                        lastModified = nowSeconds,
                        version = 1,
                        origin = "derived"
                    )
                    nightsDao.insert(inserted)
                    outboxRepository.enqueueObject(
                        "booking_nights", "update", inserted.localUuid, inserted.toDomain()
                    )
                }
            }
            // ⑥ الإجماليات والأرصدة في bookings + outbox للحجز (الحقول
            // المحسوبة تُشرَط من حمولة الرفع كما في BookingsRepositoryImpl).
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
            val refreshed = bookingsDao.getById(booking.id)?.toDomain() ?: booking
            outboxRepository.enqueueObject(
                "bookings", "update", refreshed.localUuid, stripComputed(refreshed)
            )
            // ربط payments/debts: booking_uuid_cache ⇒ booking_local_id
            // المحلي المشتق من UUID الحجز فقط، لا اعتماد على أرقام واردة.
            if (booking.localUuid.isNotBlank()) {
                paymentsDao.relinkBookingLocalId(booking.localUuid, booking.id)
                debtsDao.relinkBookingLocalId(booking.localUuid, booking.id)
            }
        }
    }

    /** نظير `stripComputed` في BookingsRepositoryImpl: لا رفع للمحسوب. */
    private fun stripComputed(booking: Booking): Booking = booking.copy(
        calculatedNights = 1,
        totalNightsCached = 0,
        isOverdue = false,
        needsCheckoutReview = false,
        totalDueCached = 0.0,
        totalPaidCached = 0.0,
        remainingBalanceCached = 0.0,
        isFullyPaid = false,
        hotelDayCheckin = null,
        hotelDayCheckout = null
    )

    private class SharedPreferencesMarkerStore(context: Context) : AutoNightMarkerStore {
        private val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

        override fun lastProcessedHotelDay(): String? =
            prefs.getString(MARKER_KEY, null)?.takeIf { it.isNotBlank() }

        override fun markProcessed(hotelDayKey: String) {
            // commit لا apply: العلامة يجب أن تنجو من قتل العملية فوراً
            // بعد نجاح الدورة، وإلا أُعيدت المعالجة (idempotent لكن عبثية).
            prefs.edit().putString(MARKER_KEY, hotelDayKey).commit()
        }
    }

    companion object {
        private const val TAG = "AutoNightProcessing"
        private const val PREFS_NAME = "marina_auto_night_prefs"

        /** مفتاح علامة آخر يوم فندقي عولج — كما حدده المالك حرفياً. */
        const val MARKER_KEY = "auto_night_processing_last_hotel_day_v1"
    }
}
