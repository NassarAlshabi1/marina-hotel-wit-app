package com.marina.marina.data.repository

import android.util.Log
import androidx.room.withTransaction
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.dao.BookingNightsDao
import com.marina.marina.data.local.dao.BookingsDao
import com.marina.marina.data.local.dao.PaymentsDao
import com.marina.marina.data.local.dao.RoomsDao
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.data.remote.PushWireContract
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
 * **بلا رفع عادةً:** إعادة الاشتقاق بعد السحب/التوليد التلقائي لا
 * تُسجَّل في الـoutbox — وإلا حلقة سحب/رفع لا نهائية (نظير
 * `enqueueOutbox: false` في Dart). الاستثناء بقرار المالك: إنشاء/
 * تعديل/إلغاء تعديل سعر أو تفاوض يرفع الليالي المعاد بناؤها
 * وإجماليات الحجز في حدث التعديل نفسه فقط.
 *
 * **المتأثرون فقط (بند 9):** بعد السحب لا يُمسح كل النشطين؛
 * SyncIngestorRegistry يجمع UUIDs الحجوزات التي لمستها الصفوف المطبَّقة
 * فعلاً لكل مسار (حجوزات/مدفوعات/ليالٍ/تعديلات سعر/تغيّر سعر غرفة
 * لنشطيها/إلغاء دفعات/إعادة ربط بطرفيها) وتعيد [refreshAffectedBookings]
 * حسابها وحدها. [DERIVED_REFRESH_ENTITIES] شبكة الكيانات المؤثرة
 * (ستة Dart + `rooms` لسعر الغرفة)، و[`affectsDerived`] بوابتها الخشنة؛
 * البوابة الدقيقة في SyncManager هي مجموعة المتأثرين غير الفارغة.
 *
 * الحقول المكتوبة هي مجموعة Dart نفسها: `expected_nights` (ينمو مع
 * الزمن للحجز بلا خروج فعلي) و`calculated_nights`/`total_nights_cached`
 * و`stay_duration_iso` و`last_night_epoch` و`is_overdue` و
 * `needs_checkout_review` والإجماليات الأربعة و`hotel_day_checkin/out`.
 * الفروق المقصودة المتبقية: لا يُكتب `updated_at`/`updated_at_iso`
 * (Dart يختمهما؛ هنا الكاش لا يمس بيانات المزامنة أصلاً)، ولا تُدرج
 * عملية `bookings` في الـoutbox من هذه الخدمة (نموذج Dart دمجٌ
 * idempotent، ونموذج Kotlin إلحاقي والمستدعون المحليون يسجّلون
 * عمليتهم بأنفسهم — انظر ملاحظة نهاية [refreshInTransaction]).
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
     * `refreshAllActiveBookings` (Dart l.172). تُستدعى بعد كل سحب
     * (بـenqueueOutbox=false وpromoteProvisional=false من
     * SyncManager) حتى لا يترك سحب فارغ/متخطّى LWW إجماليات قديمة،
     * ثم يعيد [refreshAffectedBookings] حساب المتأثرين وحدهم.
     *
     * المعاملة واحدة لكل الدفعة (فلسفة Dart الصريحة: «معالجة جميع الحجوزات
     * داخل معاملة واحدة لتفادي SQLITE_BUSY»)، وفشل حجز واحد لا يُسقط البقية
     * (يُسجَّل ويُتابع — نفس `try/catch` الداخلي في Dart).
     *
     * الافتراضيات نظير Dart حرفياً (`enqueueOutbox: true`،
     * `promoteProvisional: true`)؛ مسار السحب يمرّر false لكليهما،
     * و[AutoNightProcessingService] لا يستخدمها — خوارزميته
     * بالعلامة الدائمة مستقلة.
     *
     * @param enqueueOutbox true يمرَّر لليالي المعاد بناؤها ولترقية
     *   «مؤقت»؛ false إعادة اشتقاق محلية صامتة بلا outbox.
     * @param promoteProvisional true يرقّي «مؤقت»/provisional إلى
     *   «محجوزة» بعد حدّ 14:01 قبل إعادة الحساب (نظير
     *   `_promoteProvisionalBooking` في Dart).
     * @return عدد الحجوزات التي أُعيد بناؤها فعلاً (نشطة + مجمّدة).
     */
    suspend fun refreshAllActiveBookings(
        enqueueOutbox: Boolean = true,
        promoteProvisional: Boolean = true,
        nowMillis: Long? = null
    ): Int {
        if (!running.compareAndSet(false, true)) return 0
        try {
            // لحظة حساب واحدة للدفعة كلها — نظير Dart `now ?? calculationMoment()`.
            val moment = HotelTimeEngine.calculationMoment(nowMillis)
            val active = bookingsDao.listDerivedRefreshCandidates()
                .filter { StatusUtils.isBookingActive(it.status) }
                .map { it.toDomain() }
            // نظير `isFrozenCompletedStay` (booking_derived_fields_service.dart):
            // حجز أنهى إقامته فعلاً — أسعار لياليه مجمدة ولا تُعاد تسعيرها
            // بسعر الغرفة الحالي، لكن رصيده ما زال يُعاد بناؤه من لياليه
            // المخزنة (مسحوب بلا ليالٍ/إجمالي يبدأ بصفر فيخفي مستحقاً).
            val frozen = bookingsDao.listFrozenCompletedCandidates()
                .map { it.toDomain() }
                .filter { isFrozenCompletedStay(it, moment) }
            val refreshed = refreshBatch(active, frozen, moment, enqueueOutbox, promoteProvisional)
            if (refreshed > 0) {
                Log.d(TAG, "أُعيد بناء الحقول المشتقة لـ$refreshed حجز نشط")
            }
            return refreshed
        } finally {
            running.set(false)
        }
    }

    /**
     * إعادة حساب المتأثرين فقط بعد السحب (بند 9): الحجوزات التي لمستها
     * صفوف الدورة المطبَّقة فعلاً بـUUIDاتها (يجمعها SyncIngestorRegistry
     * لكل مسار، بطرفَي إعادة الربط) — لا مسح لكل النشطين. الأهلية نفس
     * مسار السحب السابق حرفياً: نشط بلا خروج فعلي على المسار النشط،
     * وخروج فعلي ماضٍ على المسار المجمّد (دفعة/ليلة/تعديل/إلغاء لحجز
     * منتهٍ يعيد بناء رصيده من لياليه المخزنة)، وما عداهما (ملغى بلا
     * خروج، خروج مستقبلي، محذوف، غير موجود بعد) يُتخطّى. سعر الغرفة
     * لا يصل إلى هنا إلا بنشطي الغرفة أصلاً (جمع المتأثرين في السجلّ).
     *
     * @param enqueueOutbox سياسة إعادة الاشتقاق القائمة بعد السحب:
     *   false — لا outbox ولا رفع، كل جهاز يعيد اشتقاقه محلياً.
     * @return عدد الحجوزات التي أُعيد بناؤها فعلاً.
     */
    suspend fun refreshAffectedBookings(
        bookingUuids: Set<String>,
        enqueueOutbox: Boolean = false,
        nowMillis: Long? = null
    ): Int {
        if (bookingUuids.isEmpty()) return 0
        if (!running.compareAndSet(false, true)) return 0
        try {
            val moment = HotelTimeEngine.calculationMoment(nowMillis)
            val active = mutableListOf<Booking>()
            val frozen = mutableListOf<Booking>()
            val seenIds = mutableSetOf<Long>()
            for (uuid in bookingUuids) {
                val entity = bookingsDao.getByLocalUuid(uuid) ?: continue
                if (entity.deletedAt != null || !seenIds.add(entity.id)) continue
                val booking = entity.toDomain()
                when {
                    isFrozenCompletedStay(booking, moment) -> frozen += booking
                    // Dart refreshForBookingId يستبعد المحذوف فقط: متأثر
                    // المدفوعات/التعديلات/الإلغاء لحجز ملغى أو خروج
                    // مستقبلي يُعاد حسابه أيضاً (التصفية عند الجمع).
                    else -> active += booking
                }
            }
            val refreshed = refreshBatch(active, frozen, moment, enqueueOutbox)
            if (refreshed > 0) {
                Log.d(TAG, "أُعيد حساب $refreshed حجز متأثر بعد السحب")
            }
            return refreshed
        } finally {
            running.set(false)
        }
    }

    /** دفعة واحدة بمعاملة واحدة ولحظة حساب واحدة؛ فشل حجز لا يُسقط البقية. */
    private suspend fun refreshBatch(
        active: List<Booking>,
        frozen: List<Booking>,
        moment: Long,
        enqueueOutbox: Boolean,
        promoteProvisional: Boolean = false
    ): Int {
        var refreshed = 0
        var promoted = 0
        db.withTransaction {
            for (booking in active) {
                try {
                    // نظير Dart: الترقية قبل إعادة الحساب، وبنفس لحظة الدفعة.
                    if (promoteProvisional &&
                        isProvisionalStatus(booking.status) &&
                        HotelTimeEngine.isAfterCutoff(moment)
                    ) {
                        promoteProvisionalBooking(booking, enqueueOutbox)
                        promoted++
                    }
                    refreshInTransaction(booking, moment, frozen = false, enqueueOutbox)
                    refreshed++
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (error: Exception) {
                    Log.w(TAG, "تعذّر تحديث الحقول المشتقة للحجز ${booking.id}", error)
                }
            }
            for (booking in frozen) {
                try {
                    refreshInTransaction(booking, moment, frozen = true, enqueueOutbox)
                    refreshed++
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (error: Exception) {
                    Log.w(TAG, "تعذّر تحديث حجز منتهٍ ${booking.id}", error)
                }
            }
        }
        if (promoted > 0) {
            Log.d(TAG, "تم تثبيت $promoted حجز مؤقت → محجوزة")
        }
        return refreshed
    }

    /** نظير `StatusUtils.isProvisional` في Dart: «مؤقت»/provisional بعد التطبيع. */
    private fun isProvisionalStatus(status: String): Boolean =
        status.trim().lowercase() in PROVISIONAL_STATUSES

    /**
     * نظير `_promoteProvisionalBooking` في Dart: الحالة تصبح «محجوزة»،
     * وعند [enqueueOutbox] تُدرج عملية `bookings` update بهوية UUID
     * حصراً (الحقول المحسوبة تُشرَط عند الرفع في PushWireContract).
     * إعادة الحساب التالية تستخدم كائن الحجز قبل الترقية كما في Dart.
     */
    private suspend fun promoteProvisionalBooking(booking: Booking, enqueueOutbox: Boolean) {
        bookingsDao.updateBookingStatus(booking.id, PROMOTED_STATUS)
        if (!enqueueOutbox || booking.localUuid.isBlank()) return
        outboxRepository.enqueueObject(
            "bookings", "update", booking.localUuid,
            booking.copy(status = PROMOTED_STATUS)
        )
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
     * @param enqueueOutbox نظير `enqueueOutbox` في Dart: مسار التعديل
     *   المحلي يرفع (الافتراضي، سلوك المستدعين الحاليين)، ومسار العرض
     *   (فتح شاشة المدفوعات/نبضة 14:01) يمرّر false فلا يُنشأ Outbox.
     * @param uploadBookingTotals قرار المالك: عند إنشاء/تعديل/إلغاء
     *   تعديل سعر أو تفاوض فقط تُرفع إجماليات الحجز المعاد بناؤها مع
     *   الليالي؛ التوليد التلقائي والمزامنة العادية يبقيانه false
     *   فتُشطب المحسوبة عند الدفع كالمعتاد.
     * @return true إذا أُعيد البناء فعلاً (الحجز موجود وغير محذوف ناعمياً).
     */
    suspend fun refreshForBookingId(
        id: Long,
        forceRebuild: Boolean = false,
        enqueueOutbox: Boolean = true,
        uploadBookingTotals: Boolean = false,
        nowMillis: Long? = null
    ): Boolean {
        val booking = bookingsDao.getById(id)?.toDomain() ?: return false
        val moment = HotelTimeEngine.calculationMoment(nowMillis)
        // نظير `preserveCompletedStay = !forceRebuild && isFrozenCompletedStay`
        // في Dart: تدفق إنهاء الحجز (أول خروج) يجبر إعادة البناء الكاملة.
        val frozen = !forceRebuild && isFrozenCompletedStay(booking, moment)
        db.withTransaction {
            refreshInTransaction(
                booking, moment, frozen = frozen,
                enqueueOutbox = enqueueOutbox,
                uploadBookingTotals = uploadBookingTotals
            )
        }
        // uploadBookingTotals وحده يسمح برفع الليالي (بوابة outbox)
        return true
    }

    /**
     * إقامة مجمدة: خروج فعلي مضى أو حالة مكتملة صريحة ولو بلا
     * `actual_checkout` — لا إعادة تسعير بسعر الغرفة الحالي.
     */
    private fun isFrozenCompletedStay(booking: Booking, moment: Long): Boolean {
        if (StatusUtils.isBookingCompleted(booking.status)) return true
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
        enqueueOutbox: Boolean = false,
        uploadBookingTotals: Boolean = false
    ) {
        // نظير Dart `totalPaymentsForBooking`: الدفعات المرتبطة بـ
        // (localId | booking_uuid_cache) — دفعة عبر جهاز آخر تحمل UUID فقط
        // قبل حلّ الربط المحلي تُحتسب في الرصيد.
        val payments = paymentsDao
            .getByBookingOrUuidOnce(booking.id, booking.localUuid.ifBlank { null })
            .map { it.toDomain() }
        val nights = nightsDao.getByBookingOrUuid(booking.id, booking.localUuid.ifBlank { null }).map { it.toDomain() }

        // نظير ترتيب `_refreshCompletedStay` في Dart للحجز المجمّد:
        // ليالٍ مخزنة → الإجمالي المحسوب محلياً → تقدير مؤقت بالسعر الحالي
        // **بلا كتابة ليالٍ جديدة** (المسحوبات السحابية تستبدل التقدير لاحقاً).
        if (frozen && nights.isEmpty()) {
            if (booking.totalDueCached > 0) {
                val counted = com.marina.marina.domain.model
                    .CountedPaymentPredicate(listOf(booking))
                val paid = payments.filter { counted(it) }
                    .sumOf { BookingFinancials.wholeAmount(it.amount) }
                bookingsDao.updateFinancialCache(
                    id = booking.id,
                    // Dart: totalNights absent here — stored counts stay.
                    nights = null,
                    due = booking.totalDueCached,
                    paid = paid,
                    // A negative balance is a guest credit/refund, not zero.
                    remaining = booking.totalDueCached - paid,
                    fullyPaid = booking.totalDueCached - paid <= 0,
                    needsCheckoutReview = booking.totalDueCached - paid > 0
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
                    fullyPaid = summary.remainingBalance <= 0,
                    needsCheckoutReview = summary.remainingBalance > 0
                )
            }
            if (uploadBookingTotals) enqueueBookingTotals(booking)
            return
        }

        // ✅ P0-3 (PLAN_SYNC_FIELDS_CALCULATIONS.md §2.3): حجز مجمّد بليالٍ
        // مخزنة — الإجمالي يُعاد بناؤه من الليالي المخزنة فقط عبر
        // EnhancedBookingCalculationService.refreshCompletedStay: لياليه
        // مجمدة ولا تُعاد تسعيرها بسعر الغرفة الحالي (نظير
        // `_refreshCompletedStay` في Dart)، وعدد الليالي يبقى المخزن.
        if (frozen && nights.isNotEmpty() &&
            enhancedCalculation.refreshCompletedStay(
                booking, enqueueOutbox || uploadBookingTotals,
                allowBookingNights = uploadBookingTotals
            )
        ) {
            // Dart يكتب بعدها needsCheckoutReview = remaining > 0؛ المحرك
            // كتب الإجماليات للتوّ فتُقرأ كما هي ويُختم العلم وحده.
            val stored = bookingsDao.getById(booking.id)
            if (stored != null) {
                bookingsDao.updateFinancialCache(
                    id = booking.id,
                    nights = null,
                    due = stored.totalDueCached,
                    paid = stored.totalPaidCached,
                    remaining = stored.remainingBalanceCached,
                    fullyPaid = stored.remainingBalanceCached <= 0,
                    needsCheckoutReview = stored.remainingBalanceCached > 0
                )
            }
            if (uploadBookingTotals) enqueueBookingTotals(booking)
            return
        }

        val calculation = enhancedCalculation.calculateForBooking(booking, moment)
        // إعادة بناء بلا outbox لا يجوز أن تدفن ليلة متزامنة خارج
        // breakdown الحالي: لا رفع للحذف والمؤشر تجاوزها فلن تعود
        // بسحب. تُحفظ الحية غير المشتقة محلياً وتُستعاد إن دُفنت؛
        // مسار التعديل المحلي (enqueueOutbox) يبقى حذفاً صريحاً مرفوعاً.
        val liveSyncedBefore = if (enqueueOutbox) {
            emptyList()
        } else {
            (nightsDao.getAllByBookingIncludingDeleted(booking.id) +
                if (booking.localUuid.isNotBlank()) {
                    nightsDao.getAllByBookingUuidCacheIncludingDeleted(booking.localUuid)
                } else {
                    emptyList()
                }).distinctBy { it.id }
                .filter { it.deletedAt == null && it.origin != "derived" }
        }
        enhancedCalculation.rebuildActiveNights(
            booking = booking,
            breakdown = calculation.breakdown,
            enqueueOutbox = enqueueOutbox || uploadBookingTotals,
            allowBookingNights = uploadBookingTotals
        )
        for (before in liveSyncedBefore) {
            val after = nightsDao.getByLocalUuid(before.localUuid)
            if (after != null && after.deletedAt != null) {
                nightsDao.update(before)
            }
        }
        val summary = calculation.financialSummary
        // نظير Dart (l.105-154): expectedNights ينمو مع الزمن ما دام لا
        // خروج فعلي (نشط أو مخطط مغادرة موجود)، وإلا يبقى المخزّن؛
        // isOverdue/needsCheckoutReview بصيغتيهما الحرفيتين.
        val actualCheckout = HotelTimeEngine.parseDate(booking.actualCheckout)
        val plannedCheckout = HotelTimeEngine.parseDate(booking.checkoutDate)
        // expectedNights مخطط إقامة لا عدّاد منقضٍ: إعادة الحساب
        // لا تمحوه بعدد الليالي المنقضية الأصغر — ينمو فقط إن تجاوز
        // المنقضي المخطط، ويُشتق إن كان المخزّن غير صالح.
        val expectedNightsValue = if (actualCheckout == null &&
            (StatusUtils.isBookingActive(booking.status) || plannedCheckout != null)
        ) {
            if (booking.expectedNights > 0) {
                maxOf(booking.expectedNights, summary.totalNights)
            } else {
                summary.totalNights
            }
        } else {
            booking.expectedNights
        }
        val isOverdue = calculation.bookingActive &&
            plannedCheckout != null && moment > plannedCheckout
        val needsReview = isOverdue || summary.remainingBalance > 0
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
            hotelDayCheckout = calculation.hotelDayCheckout,
            expectedNights = expectedNightsValue,
            isOverdue = isOverdue,
            needsCheckoutReview = needsReview
        )
        // عملية bookings للإجماليات عند تعديلات السعر فقط (قرار
        // المالك)؛ غيرها يسجّل المستدعون عمليتهم بأنفسهم والمحسوبة
        // تُشطب عند الدفع فلا صف مكرراً بلا قيمة.
        if (uploadBookingTotals) enqueueBookingTotals(booking)
    }

    /**
     * يدرج عملية `bookings` update رقيقة بالإجماليات المحسوبة وحدها
     * (بلا لقطة جوهرية قد تطمس تعديلاً متزامناً) مع علامة تعديل السعر
     * التي تسمح لها بالسفر عند الدفع. تُقرأ القيم من الصف بعد كتابة
     * الكاش داخل المعاملة نفسها فهي المعاد بناؤها فعلاً.
     */
    private suspend fun enqueueBookingTotals(booking: Booking) {
        if (booking.localUuid.isBlank()) return
        val stored = bookingsDao.getById(booking.id) ?: return
        val payload = mutableMapOf<String, Any>(
            PushWireContract.UPLOAD_BOOKING_TOTALS_KEY to 1,
            "local_uuid" to booking.localUuid,
            "calculated_nights" to stored.calculatedNights,
            "total_nights_cached" to stored.totalNightsCached,
            "is_overdue" to if (stored.isOverdue) 1 else 0,
            "needs_checkout_review" to if (stored.needsCheckoutReview) 1 else 0,
            "total_due_cached" to stored.totalDueCached,
            "total_paid_cached" to stored.totalPaidCached,
            "remaining_balance_cached" to stored.remainingBalanceCached,
            "is_fully_paid" to if (stored.isFullyPaid) 1 else 0
        )
        stored.stayDurationIso?.let { payload["stay_duration_iso"] = it }
        stored.lastNightEpoch?.let { payload["last_night_epoch"] = it }
        stored.hotelDayCheckin?.let { payload["hotel_day_checkin"] = it }
        stored.hotelDayCheckout?.let { payload["hotel_day_checkout"] = it }
        outboxRepository.enqueue("bookings", "update", booking.localUuid, payload)
    }

    companion object {
        private const val TAG = "BookingDerivedRefresh"

        /** حالة ما بعد الترقية — نظير `'محجوزة'` في Dart. */
        private const val PROMOTED_STATUS = "محجوزة"

        /** نظير `_provisionalStatuses` في Dart (بعد trim + lowercase). */
        private val PROVISIONAL_STATUSES = setOf("مؤقت", "provisional")

        /**
         * الكيانات التي قد يؤثر صفها المسحوب على الحقول المشتقة —
         * ستة `CloudflareSyncManager._derivedRefreshEntities` في Dart
         * مضافاً إليها `rooms`: تغيّر سعر الغرفة يعيد حساب نشطيها فقط
         * (كان غائباً فتبقى إجمالياتهم على السعر القديم حتى تغيير آخر).
         * ليست كل صفوفها مؤثرة: `rooms` بلا تغيّر سعر/رقم لا يجمع
         * متأثراً واحداً في SyncIngestorRegistry.
         */
        val DERIVED_REFRESH_ENTITIES: Set<String> = setOf(
            "bookings",
            "booking_nights",
            "payments",
            "price_adjustments",
            "booking_price_adjustments",
            "payment_voids",
            "rooms"
        )

        /** بوابة خشنة على مستوى الكيان؛ القرار الدقيق بمجموعة المتأثرين. */
        fun affectsDerived(pulledEntities: Set<String>): Boolean =
            pulledEntities.any { it in DERIVED_REFRESH_ENTITIES }
    }
}
