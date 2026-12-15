package com.marina.marina.data.repository

import android.util.Log
import androidx.room.withTransaction
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.dao.BookingNightsDao
import com.marina.marina.data.local.dao.BookingsDao
import com.marina.marina.data.local.dao.PaymentsDao
import com.marina.marina.data.local.dao.RoomsDao
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.util.BookingFinancials
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.StatusUtils
import java.util.concurrent.atomic.AtomicBoolean
import javax.inject.Inject
import javax.inject.Singleton
import kotlinx.coroutines.CancellationException

/**
 * إعادة بناء الحقول المشتقة للحجوزات («الإجماليات المخزَّنة») بعد السحب —
 * نظير `BookingDerivedFieldsService` في Flutter عند استدعائه من
 * `CloudflareSyncManager._refreshDerivedAfterPull`
 * (`booking_derived_fields_service.dart` + `cloudflare_sync_manager.dart`
 * l.3780 في فرع `feat/cloudflare-sync-execution`).
 *
 * **لماذا بعد كل سحب:** الليالي (`booking_nights`) والإجماليات المخزَّنة
 * (`calculated_nights` / `total_due_cached` / `total_paid_cached` /
 * `remaining_balance_cached` / `is_fully_paid`) تُحسب محلياً على كل جهاز.
 * فسحب `payments` أو `booking_nights` أو `booking_price_adjustments` من جهاز
 * آخر دون إعادة حساب يترك هذا الجهاز بأرقام قديمة (شاشة الدفعات وقائمة
 * الحجوزات والبحث الشامل تقرأ المخزَّن).
 *
 * **بلا رفع:** الحقول المشتقة لا تُرفع ولا تُسجَّل في الـoutbox —
 * وإلا حلقة سحب/رفع لا نهائية (نظير `enqueueOutbox: false` في Dart). الكتابة
 * هنا عبر [BookingsDao.updateFinancialCache] التي لا تمس بيانات المزامنة
 * (`last_modified` / `updated_at`) ولا تدرج في الـoutbox.
 *
 * **شبكة الكيانات المؤثرة** [DERIVED_REFRESH_ENTITIES] منقولة حرفياً من
 * `_derivedRefreshEntities` في Dart، والبوابة [`affectsDerived`] تناظر شرط
 * `pulledDerivedEntities.isNotEmpty && totalPulled > 0`.
 *
 * الفرق المقصود الوحيد: Dart يعيد الحساب لكل **الحقول المشتقة** الاثني عشر
 * (منها `isOverdue` و`needsCheckoutReview` و`hotel_day_checkin/out`)، وأندرويد
 * يعيد الحساب للأعمدة المخزَّنة الخمسة التي تقرأها واجهاته فعلاً (تحقّق بحثاً
 * في طبقة `presentation`: لا قارئ لـ`isOverdue`/`needsCheckoutReview` في الحجز).
 * التوسيع لاحقاً لا يغيّر هذا العقد — يُضاف عمود لاستعلام [BookingsDao.updateFinancialCache].
 */
@Singleton
class BookingDerivedRefreshService @Inject constructor(
    private val db: AppDatabase,
    private val bookingsDao: BookingsDao,
    private val roomsDao: RoomsDao,
    private val paymentsDao: PaymentsDao,
    private val nightsDao: BookingNightsDao,
    private val enhancedCalculation: EnhancedBookingCalculationService,
    private val outboxRepository: OutboxRepository
) {

    /**
     * حارس إعادة الدخول — نظير `_derivedRefreshRunning` في Dart: دورة سحب لا
     * تنتظر أخرى في إعادة البناء (لا طابور تراكمي عند دورات متلاحقة).
     */
    private val running = AtomicBoolean(false)

    /**
     * إعادة بناء الحقول المشتقة لكل الحجوزات النشطة — نظير
     * `refreshAllActiveBookings` (Dart l.172).
     *
     * المعاملة واحدة لكل الدفعة (فلسفة Dart الصريحة: «معالجة جميع الحجوزات
     * داخل معاملة واحدة لتفادي SQLITE_BUSY»)، وفشل حجز واحد لا يُسقط البقية
     * (يُسجَّل ويُتابع — نفس `try/catch` الداخلي في Dart).
     *
     * @return عدد الحجوزات التي أُعيد بناؤها فعلاً.
     */
    suspend fun refreshAllActiveBookings(): Int {
        if (!running.compareAndSet(false, true)) return 0
        try {
            val moment = System.currentTimeMillis()
            val active = bookingsDao.listDerivedRefreshCandidates()
                .filter { StatusUtils.isBookingActive(it.status) }
                .map { it.toDomain() }
            // نظير `isFrozenCompletedStay` (booking_derived_fields_service.dart):
            // حجز أنهى إقامته فعلاً — أسعار لياليه مجمدة ولا تُعاد تسعيرها
            // بسعر الغرفة الحالي، لكن رصيده ما زال يُعاد بناؤه من لياليه
            // المخزنة (مسحوب بلا ليالٍ/إجمالي يبدأ بصفر فيخفي مستحقاً).
            val frozen = bookingsDao.listFrozenCompletedCandidates()
                .map { it.toDomain() }
                .filter { booking ->
                    val checkout = HotelTimeEngine.parseDate(booking.actualCheckout)
                    checkout != null && checkout <= moment
                }
            var refreshed = 0
            db.withTransaction {
                for (booking in active) {
                    try {
                        refreshInTransaction(booking, moment, frozen = false, enqueueOutbox = false)
                        refreshed++
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (error: Exception) {
                        Log.w(TAG, "تعذّر تحديث الحقول المشتقة للحجز ${booking.id}", error)
                    }
                }
                for (booking in frozen) {
                    try {
                        refreshInTransaction(booking, moment, frozen = true, enqueueOutbox = false)
                        refreshed++
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (error: Exception) {
                        Log.w(TAG, "تعذّر تحديث حجز منتهٍ ${booking.id}", error)
                    }
                }
            }
            if (refreshed > 0) {
                Log.d(TAG, "أُعيد بناء الحقول المشتقة لـ$refreshed حجز نشط بعد السحب")
            }
            return refreshed
        } finally {
            running.set(false)
        }
    }

    /**
     * دوران اليوم الفندقي (توجيه المالك 2026-12-14، بنفس طريقة الفرع
     * المرجعي `refactor/performance-fixes-v2`): عند انتهاء اليوم الفندقي
     * (عبور 14:01) تُولَّد ليلة جديدة تلقائياً لكل حجز نشط مستحق ويُضاف
     * مبلغها (سعر الليلة الساري مع تعديلات السعر) على مستحق النزيل.
     *
     * آلية المرجع نفسها: الحجز النشط بلا خروج فعلي يُحسب حتى لحظة الحساب
     * (`_resolveDateRange`: نشط ⇒ الآن، وعبور 14:01 يضيف ليلة — حتى بعد
     * تاريخ المغادرة المخطط، فالمتأخر يستمر في توليد الليالي حتى المغادرة
     * الفعلية)، و`rebuildActiveNights` يُجسّد الليالي في الدفتر. الفجوة
     * التي يسدّها هذا المسار: لم يكن يوجد مشغّل عند الإقلاع أو عبور الحدّ،
     * فلا تتولد الليلة إلا بتعديل حجز/دفع/سحب مؤثر.
     *
     * Idempotent تماماً: المفتاح الطبيعي (booking_uuid, hotel_day_key)
     * والمعرّف الحتمي `IdGen.bookingNightUuid` وفحص «unchanged» يجعلون
     * إعادة التشغيل وفتح التطبيق مراراً بلا تكرار ليلة أو مبلغ، وعبور
     * أيام متعددة دون فتح يُولّد الليالي الفائتة كلها دفعة واحدة
     * (catch-up لأن الحساب من الدخول حتى اللحظة). تصادم جهازين على
     * الليلة نفسها يُحسم بالمفتاح الطبيعي والمعرّف الحتمي نفسه فلا
     * مضاعفة مبلغ. الربط بالـUUID حصراً — `id` الرقمي لا يدخل هوية
     * الليلة ولا قرارها.
     *
     * ذرّي: توليد الليالي + تحديث إجماليات الحجز + enqueue في معاملة
     * واحدة لكل الدفعة، وفشل حجز واحد لا يُسقط البقية. الليلة المولّدة
     * تُدرج في outbox كأي ليلة (`enqueueOutbox=true` خلاف مسار ما بعد
     * السحب) حتى تصل بقية الأجهزة ولو لم تولّدها بعد.
     *
     * @return عدد الليالي الجديدة المولّدة فعلاً، أو ‎-1‎ إن كانت إعادة
     * بناء أخرى جارية (يُعاد المحاولة لاحقاً).
     */
    suspend fun rolloverActiveBookings(
        nowMillis: Long = System.currentTimeMillis()
    ): Int {
        if (!running.compareAndSet(false, true)) return -1
        try {
            val active = bookingsDao.listDerivedRefreshCandidates()
                .filter { StatusUtils.isBookingActive(it.status) }
                .map { it.toDomain() }
            var generated = 0
            db.withTransaction {
                for (booking in active) {
                    try {
                        val before = nightsDao.getByBooking(booking.id)
                            .filter { it.deletedAt == null }
                            .map { it.hotelDayKey }
                            .toSet()
                        refreshInTransaction(
                            booking, nowMillis, frozen = false, enqueueOutbox = true
                        )
                        val after = nightsDao.getByBooking(booking.id)
                            .filter { it.deletedAt == null }
                            .map { it.hotelDayKey }
                            .toSet()
                        generated += (after - before).size
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (error: Exception) {
                        Log.w(TAG, "تعذّر دوران اليوم الفندقي للحجز ${booking.localUuid}", error)
                    }
                }
            }
            if (generated > 0) {
                Log.d(TAG, "دوران اليوم الفندقي: وُلّدت $generated ليلة جديدة")
            }
            return generated
        } finally {
            running.set(false)
        }
    }

    /**
     * إعادة بناء حجز واحد بمعرّفه المحلي — نظير `refreshForBookingId`
     * (Dart l.18). يُستدعى بعد تغييرات محلية على الدفعات (نظير
     * `PaymentsRepositoryImpl` الحالي).
     *
     * توافق Dart (`preserveCompletedStay`): الإقامة المكتملة المجمّدة تبقى
     * على مسارها المجمّد حتى في مسار التعديل المحلي — أسعارها التاريخية لا
     * تُعاد تسعيرها بسعر الغرفة الحالي، والفرق أن مسار المستخدم يرفع
     * الـoutbox.
     *
     * @return true إذا أُعيد البناء فعلاً (الحجز موجود وغير محذوف ناعمياً).
     */
    suspend fun refreshForBookingId(id: Long, forceRebuild: Boolean = false): Boolean {
        val booking = bookingsDao.getById(id)?.toDomain() ?: return false
        val moment = System.currentTimeMillis()
        // نظير `preserveCompletedStay = !forceRebuild && isFrozenCompletedStay`
        // في Dart: تدفق إنهاء الحجز (أول خروج) يجبر إعادة البناء الكاملة.
        val frozen = !forceRebuild && isFrozenCompletedStay(booking, moment)
        db.withTransaction {
            refreshInTransaction(booking, moment, frozen = frozen, enqueueOutbox = true)
        }
        return true
    }

    /** نظير `isFrozenCompletedStay` في Dart: خروج فعلي مضى ⇒ إقامة مجمدة. */
    private fun isFrozenCompletedStay(booking: Booking, moment: Long): Boolean {
        val checkout = HotelTimeEngine.parseDate(booking.actualCheckout)
        return checkout != null && checkout <= moment
    }

    /**
     * الحساب داخل معاملة قائمة: إجماليات الليالي والإجماليات المخزَّنة من
     * الدفعات والليالي وسعر الغرفة الحاليين.
     *
     * ملاحظة حجز نشط بلا `actual_checkout`: عدد الليالي ينمو مع الزمن
     * («الليلة الجارية تُحسب») — `nightsWithCutoff(checkin, null)` يستخدم
     * `moment` نفسه لتطابق `EnhancedBookingCalculationService(now: moment)` في Dart.
     */
    private suspend fun refreshInTransaction(
        booking: Booking,
        moment: Long,
        frozen: Boolean = false,
        enqueueOutbox: Boolean = false
    ) {
        // نظير Dart `totalPaymentsForBooking`: الدفعات المرتبطة بـ
        // (localId | booking_uuid_cache) — دفعة عبر جهاز آخر تحمل UUID فقط
        // قبل حلّ الربط المحلي تُحتسب في الرصيد.
        val payments = paymentsDao
            .getByBookingOrUuidOnce(booking.id, booking.localUuid.ifBlank { null })
            .map { it.toDomain() }
        val nights = nightsDao.getByBooking(booking.id).map { it.toDomain() }

        // نظير ترتيب `_refreshCompletedStay` في Dart للحجز المجمّد:
        // ليالٍ مخزنة → الإجمالي المحسوب محلياً → تقدير مؤقت بالسعر الحالي
        // **بلا كتابة ليالٍ جديدة** (المسحوبات السحابية تستبدل التقدير لاحقاً).
        if (frozen && nights.isEmpty()) {
            if (booking.totalDueCached > 0) {
                val paid = payments
                    .filter { !it.isVoided && !it.isPendingBalance }
                    .sumOf { it.amount }
                bookingsDao.updateFinancialCache(
                    id = booking.id,
                    nights = booking.calculatedNights,
                    due = booking.totalDueCached,
                    paid = paid,
                    // A negative balance is a guest credit/refund, not zero.
                    remaining = booking.totalDueCached - paid,
                    fullyPaid = booking.totalDueCached - paid <= 0
                )
            } else {
                Log.w(
                    TAG,
                    "حجز مكتمل ${booking.localUuid} بلا ليالٍ محلية: " +
                        "تقدير المستحق مؤقتاً بسعر الغرفة الحالي بلا كتابة ليالٍ"
                )
                val estimate = enhancedCalculation.calculateForBooking(booking, moment)
                val summary = estimate.financialSummary
                bookingsDao.updateFinancialCache(
                    id = booking.id,
                    nights = summary.totalNights,
                    due = summary.totalDue,
                    paid = summary.totalPaid,
                    remaining = summary.remainingBalance,
                    fullyPaid = summary.isFullyPaid
                )
            }
            return
        }

        // ✅ P0-3 (PLAN_SYNC_FIELDS_CALCULATIONS.md §2.3): حجز مجمّد بليالٍ
        // مخزنة — الإجمالي يُعاد بناؤه من الليالي المخزنة فقط عبر
        // EnhancedBookingCalculationService.refreshCompletedStay: لياليه
        // مجمدة ولا تُعاد تسعيرها بسعر الغرفة الحالي (نظير
        // `_refreshCompletedStay` في Dart)، وعدد الليالي يبقى المخزن.
        if (frozen && nights.isNotEmpty() &&
            enhancedCalculation.refreshCompletedStay(booking, enqueueOutbox)
        ) {
            return
        }

        val calculation = enhancedCalculation.calculateForBooking(booking, moment)
        enhancedCalculation.rebuildActiveNights(
            booking = booking,
            breakdown = calculation.breakdown,
            enqueueOutbox = enqueueOutbox
        )
        val summary = calculation.financialSummary
        // checkin/checkout المحليّان في النسخ القديمة كانا بلا قارئ بعد أن
        // صار تحديث الكاش يستهلك hotelDayCheckin/hotelDayCheckout مباشرة —
        // حُذفا ككود ميت يكشفه المترجم (لا أثر على السلوك).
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
        // ملاحظة توافق Dart: `refreshForBookingId` في Dart يدمج outbox
        // `bookings` بعد كتابة الحقول المشتقة — دمج Dart idempotent (صف واحد
        // لكل entity+localUuid). نموذج الـoutbox في Kotlin هو append لكل
        // عملية، والمستدعون (BookingsRepositoryImpl.update/insert) يسجّلون
        // عملية bookings بأنفسهم في المعاملة نفسها قبل الاستدعاء — فالدمج
        // هنا سيضيف صفاً مكرراً بلا قيمة (الحقول المحسوبة تُشرَط على الدفع
        // أصلاً عبر stripComputed). التحوّل موثّق ومقصود.
    }

    companion object {
        private const val TAG = "BookingDerivedRefresh"

        /**
         * الكيانات التي يؤثر صفها المسحوب على الحقول المشتقة للحجوزات —
         * منقولة حرفياً من `CloudflareSyncManager._derivedRefreshEntities`.
         */
        val DERIVED_REFRESH_ENTITIES: Set<String> = setOf(
            "bookings",
            "booking_nights",
            "payments",
            "price_adjustments",
            "booking_price_adjustments",
            "payment_voids"
        )

        /** بوابة القرار: هل يستدعي ما سُحب إعادة بناء؟ (Dart l.2591). */
        fun affectsDerived(pulledEntities: Set<String>): Boolean =
            pulledEntities.any { it in DERIVED_REFRESH_ENTITIES }
    }
}
