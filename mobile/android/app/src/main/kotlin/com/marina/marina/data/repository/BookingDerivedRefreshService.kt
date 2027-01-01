package com.marina.marina.data.repository

import android.util.Log
import androidx.room.withTransaction
import com.google.gson.JsonNull
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.dao.BookingNightsDao
import com.marina.marina.data.local.dao.BookingsDao
import com.marina.marina.data.local.dao.PaymentsDao
import com.marina.marina.data.local.dao.RoomsDao
import com.marina.marina.data.local.entity.BookingNightEntity
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.data.remote.PushWireContract
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.util.BookingFinancials
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.IdGen
import com.marina.marina.domain.util.StatusUtils
import java.time.LocalDate
import com.marina.marina.domain.model.BookingNight
import com.marina.marina.domain.model.billableNights
import com.marina.marina.domain.model.cancelledGapDays
import javax.inject.Inject
import javax.inject.Singleton
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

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
     * تسلسل دورات إعادة البناء: دورة تصل أثناء أخرى تنتظر ثم
     * تعمل بقراءة طازجة — إسقاطها (حارس Dart السابق) كان يترك
     * متأثري سحبها بكاش قديم بلا إعادة محاولة أبداً.
     */
    private val cycleMutex = Mutex()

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
    ): Int = cycleMutex.withLock {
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
            refreshed
    }

    /**
     * إعادة حساب المتأثرين فقط بعد السحب (بند 9): الحجوزات التي لمستها
     * صفوف الدورة المطبَّقة فعلاً بـUUIDاتها (يجمعها SyncIngestorRegistry
     * لكل مسار، بطرفَي إعادة الربط) — لا مسح لكل النشطين. الأهلية نفس
     * مسار السحب السابق حرفياً: نشط بلا خروج فعلي على المسار النشط،
     * وخروج فعلي ماضٍ على المسار المجمّد (دفعة/ليلة/تعديل/إلغاء لحجز
     * منتهٍ يعيد بناء رصيده من لياليه المخزنة)، والملغي على المسار
     * المجمّد المقفل بختم إلغائه فلا تنمو لياليه أثناء الإلغاء،
     * والنشط بختم ماضٍ (إعادة تفعيل ملغي وصلت بختمها) على النشط
     * لتحويل فجوة الإلغاء قبوراً موسومة ومسح الختم. سعر الغرفة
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
        return cycleMutex.withLock {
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
                    // المدفوعات/التعديلات/الإلغاء لخروج مستقبلي يُعاد
                    // حسابه أيضاً (التصفية عند الجمع)؛ الملغي مجمّد أعلاه.
                    else -> active += booking
                }
            }
            val refreshed = refreshBatch(active, frozen, moment, enqueueOutbox)
            if (refreshed > 0) {
                Log.d(TAG, "أُعيد حساب $refreshed حجز متأثر بعد السحب")
            }
            refreshed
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
            for (candidate in active) {
                try {
                    // الصف الطازج داخل المعاملة يقرر الترقية: مغادرة
                    // ملتزمة بعد قراءة المرشّحين لا تُدهس بـ«محجوزة».
                    val booking = bookingsDao.getById(candidate.id)
                        ?.toDomain() ?: continue
                    if (booking.deletedAt != null) continue
                    if (promoteProvisional &&
                        isProvisionalStatus(booking.status) &&
                        booking.actualCheckout.isNullOrBlank() &&
                        HotelTimeEngine.isAfterCutoff(moment)
                    ) {
                        promoteProvisionalBooking(booking, enqueueOutbox)
                        promoted++
                    }
                    if (refreshInTransaction(
                            booking, moment, enqueueOutbox = enqueueOutbox
                        )
                    ) {
                        refreshed++
                    }
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (error: Exception) {
                    Log.w(TAG, "تعذّر تحديث الحقول المشتقة للحجز ${candidate.id}", error)
                }
            }
            for (booking in frozen) {
                try {
                    if (refreshInTransaction(
                            booking, moment, enqueueOutbox = enqueueOutbox
                        )
                    ) {
                        refreshed++
                    }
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
        enqueueOutbox: Boolean = false,
        uploadBookingTotals: Boolean = false,
        nowMillis: Long? = null
    ): Boolean {
        val moment = HotelTimeEngine.calculationMoment(nowMillis)
        // القراءة داخل المعاملة: مغادرة ملتزمة بين قراءة خارجية
        // وبدء المعاملة كانت تُبنى فوقها ليلة نشطة. الصف الطازج
        // وحده يقرر التجميد، وforceRebuild وحده يجبر الكاملة.
        return db.withTransaction {
            val booking = bookingsDao.getById(id)?.toDomain()
                ?: return@withTransaction false
            if (booking.deletedAt != null) return@withTransaction false
            refreshInTransaction(
                booking, moment,
                enqueueOutbox = enqueueOutbox,
                uploadBookingTotals = uploadBookingTotals,
                forceRebuild = forceRebuild
            )
        }
    }

    private fun isCancelledStatus(status: String): Boolean =
        StatusUtils.isBookingCancelled(status)

    /**
     * إقامة مجمدة/مقفلة: حالة مكتملة صريحة، أو ملغية (ختم الإلغاء
     * يقفل لياليها عند يومه فلا تنمو أثناء الإلغاء)، أو خروج فعلي
     * مضى لحالة غير نشطة — لا إعادة تسعير بسعر الغرفة الحالي ولا
     * توليد ليالٍ جديدة.
     *
     * نشط بختم ماضٍ ليس مجمّداً: إعادة تفعيل ملغي تُبقي ختم
     * الإلغاء علامة فجوة معلّقة، و[refreshInTransaction] يحوّلها
     * قبوراً موسومة ويمسح الختم ثم يبني ليالي ما بعد الفجوة.
     */
    private fun isFrozenCompletedStay(booking: Booking, moment: Long): Boolean {
        if (StatusUtils.isBookingActive(booking.status)) return false
        if (StatusUtils.isBookingCompleted(booking.status)) return true
        if (isCancelledStatus(booking.status)) return true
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
        candidate: Booking,
        moment: Long,
        enqueueOutbox: Boolean = false,
        uploadBookingTotals: Boolean = false,
        forceRebuild: Boolean = false
    ): Boolean {
        // إعادة قراءة داخل المعاملة القائمة أصلاً: لقطة المرشّحين
        // قد تسبق مغادرة/إلغاء ملتزمين، فلا ليلة فوق مغادرة ولا
        // إجماليات نشطة فوق ختم. التجميد يُحسم من الصف الطازج.
        val inputBooking = bookingsDao.getById(candidate.id)?.toDomain()
            ?: return false
        if (inputBooking.deletedAt != null) return false
        val frozen = if (forceRebuild) {
            false
        } else {
            isFrozenCompletedStay(inputBooking, moment)
        }
        // فجوة إلغاء: قبور موسومة قائمة + فجوة معلّقة من ختم إلغاء
        // أُبقي عند إعادة تفعيل ملغي (نشط بختم ماضٍ). لا تحويل عند
        // forceRebuild: الخروج الأول (وإعادة تسعير الغرفة) يجبرانه
        // والحالة قد تبقى نشطة لحظياً، فتصنيف ختم الخروج فجوةَ إلغاء
        // كان يدفن أياماً حية ويمسح الختم؛ الفجوة الحقيقية تُحوَّل
        // في أول تجديد عادي تالٍ. المعلّقة
        // تُحوَّل هنا داخل معاملة الحفظ/السحب نفسها: أيام ما بعد
        // يوم الختم حتى ما قبل اليوم الفندقي الجاري قبور موسومة
        // تسافر في outbox بسماح صريح، والختم يُمسح ويسافر مسحه،
        // فتتولد ليلة اليوم الجاري فصاعداً دون فوترة فترة الإلغاء
        // على هذا الجهاز أو مستقبِل القبور.
        val allNightsBefore = (
            nightsDao.getAllByBookingIncludingDeleted(inputBooking.id) +
                if (inputBooking.localUuid.isNotBlank()) {
                    nightsDao.getAllByBookingUuidCacheIncludingDeleted(
                        inputBooking.localUuid
                    )
                } else {
                    emptyList()
                }
            ).distinctBy { it.id }
        val cancelledGapDays = allNightsBefore
            .map { it.toDomain() }.cancelledGapDays().toMutableSet()
        var booking = inputBooking
        val pendingStampMillis = HotelTimeEngine
            .parseDate(inputBooking.actualCheckout)
        if (!forceRebuild && !frozen &&
            StatusUtils.isBookingActive(inputBooking.status) &&
            pendingStampMillis != null && pendingStampMillis <= moment
        ) {
            val stampDay = LocalDate.parse(
                HotelTimeEngine.hotelDayKey(pendingStampMillis)
            )
            val today = LocalDate.parse(HotelTimeEngine.hotelDayKey(moment))
            var gapDay = stampDay.plusDays(1)
            while (gapDay.isBefore(today)) {
                val dayKey = gapDay.toString()
                if (dayKey !in cancelledGapDays) {
                    buryCancelledGapDay(inputBooking, dayKey, moment, allNightsBefore)
                    cancelledGapDays += dayKey
                }
                gapDay = gapDay.plusDays(1)
            }
            // مسح الختم بعد تحويل فجوته: الصف الطازج داخل المعاملة
            // يُكتب بلا ختم، ومسحه يسافر تحديثاً رقيقاً null صريحاً
            // (لا لقطة كاملة تطمس تعديلاً متزامناً) فيندمج مع عملية
            // الحفظ المعلّقة إن وجدت.
            bookingsDao.getById(inputBooking.id)?.let { stored ->
                if (!stored.actualCheckout.isNullOrBlank()) {
                    bookingsDao.update(stored.copy(actualCheckout = null))
                }
            }
            if (inputBooking.localUuid.isNotBlank()) {
                outboxRepository.enqueue(
                    "bookings", "update", inputBooking.localUuid,
                    mapOf<String, Any>(
                        "local_uuid" to inputBooking.localUuid,
                        "actual_checkout" to JsonNull.INSTANCE
                    )
                )
            }
            booking = inputBooking.copy(actualCheckout = null)
        }
        // نظير Dart `totalPaymentsForBooking`: الدفعات المرتبطة بـ
        // (localId | booking_uuid_cache) — دفعة عبر جهاز آخر تحمل UUID فقط
        // قبل حلّ الربط المحلي تُحتسب في الرصيد.
        val payments = paymentsDao
            .getByBookingOrUuidOnce(booking.id, booking.localUuid.ifBlank { null })
            .map { it.toDomain() }
        val nights = nightsDao.getAllByBookingOrUuidIncludingDeleted(
            booking.id, booking.localUuid.ifBlank { null }
        ).map { it.toDomain() }
            .filter { it.isBillable || it.isCancelledGap }
        val liveNights = nights.billableNights()
        // فوق سقف الليالي بلا دفتر حي: رفض معلن يحفظ الكاش
        // والدفتر كما هما — لا تقدير صفري يدفن مستحقاً قائماً.
        val checkinMillis = HotelTimeEngine.parseDate(booking.checkinDate)
        val effectiveEndMillis = HotelTimeEngine
            .parseDate(booking.actualCheckout)
            ?.takeIf { it <= moment }
            ?: if (StatusUtils.isBookingActive(booking.status)) {
                moment
            } else {
                HotelTimeEngine.parseDate(booking.checkoutDate)
                    ?.takeIf { it <= moment } ?: moment
            }
        if (checkinMillis != null && liveNights.isEmpty() &&
            HotelTimeEngine.nightCount(checkinMillis, effectiveEndMillis) is
                HotelTimeEngine.NightCountResult.OverCap
        ) {
            Log.w(
                TAG,
                "حجز ${booking.localUuid} فوق سقف الليالي بلا دفتر: " +
                    "تجميد معلن، الكاش والدفتر محفوظان"
            )
            return false
        }

        // نظير ترتيب `_refreshCompletedStay` في Dart للحجز المجمّد:
        // ليالٍ مخزنة → الإجمالي المحسوب محلياً → تقدير مؤقت بالسعر الحالي
        // **بلا كتابة ليالٍ جديدة** (المسحوبات السحابية تستبدل التقدير لاحقاً).
        if (frozen && liveNights.isEmpty()) {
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
                // ملغي بلا ليالٍ: التقدير مقصوص عند ختم الإلغاء، أو
                // آخر تحديث للصف إن غاب الختم (ملغي إرثي/مسحوب)، أو
                // المغادرة المخططة — لا نمو حتى لحظة إعادة الحساب
                // فيُفوتر زمن الإلغاء تقديراً.
                val estimateBooking = if (isCancelledStatus(booking.status) &&
                    booking.actualCheckout.isNullOrBlank()
                ) {
                    val lockMillis = when {
                        booking.updatedAt in 1..(moment / 1000L) ->
                            booking.updatedAt * 1000L
                        else -> HotelTimeEngine.parseDate(booking.checkoutDate)
                    }
                    if (lockMillis != null) {
                        booking.copy(
                            actualCheckout = HotelTimeEngine.formatIso(lockMillis)
                        )
                    } else {
                        booking
                    }
                } else {
                    booking
                }
                val estimate = enhancedCalculation
                    .calculateForBooking(estimateBooking, moment)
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
            return true
        }

        // ✅ P0-3 (PLAN_SYNC_FIELDS_CALCULATIONS.md §2.3): حجز مجمّد بليالٍ
        // مخزنة — الإجمالي يُعاد بناؤه من الليالي المخزنة فقط عبر
        // EnhancedBookingCalculationService.refreshCompletedStay: لياليه
        // مجمدة ولا تُعاد تسعيرها بسعر الغرفة الحالي (نظير
        // `_refreshCompletedStay` في Dart)، وعدد الليالي يبقى المخزن.
        if (frozen && liveNights.isNotEmpty() &&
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
            return true
        }

        // المحرك يستبعد أيام فجوة الإلغاء من عقده أصلاً:
        // breakdown والملخص بلا فجوة، فلا ترقيع تصفية هنا.
        val calculation = enhancedCalculation.calculateForBooking(booking, moment)
        val breakdown = calculation.breakdown
        // إعادة بناء بلا outbox (سحب/عرض) وحماية الليلة المتزامنة:
        // تُستعاد فقط ليلة داخل نطاق الإقامة الحالي [يوم الدخول،
        // يوم النهاية الفعلية] دُفنت رغم ذلك (حافة قصّ/تكرار يوم
        // بلا بديل حي). ليلة خارج النطاق — تقصير نشط وصلت مغادرته
        // المختصرة أو قبره — لا تُستعاد: قبرها يسافر الآن بسماح
        // صريح في OutboxRepository، واستعادتها هنا كانت تُبقيها
        // مفوترة على المستقبِل. مسار التعديل المحلي (enqueueOutbox)
        // حذف صريح مرفوع أصلاً فلا استعادة فيه.
        val checkinDayKey = HotelTimeEngine.parseDate(booking.checkinDate)
            ?.let { HotelTimeEngine.hotelDayKey(it) }
        val effectiveEndDayKey = HotelTimeEngine.hotelDayKey(
            HotelTimeEngine.parseDate(booking.actualCheckout)
                ?: if (StatusUtils.isBookingActive(booking.status)) {
                    moment
                } else {
                    HotelTimeEngine.parseDate(booking.checkoutDate) ?: moment
                }
        )
        val liveSyncedBefore = if (enqueueOutbox) {
            emptyList()
        } else {
            (nightsDao.getAllByBookingIncludingDeleted(booking.id) +
                if (booking.localUuid.isNotBlank()) {
                    nightsDao.getAllByBookingUuidCacheIncludingDeleted(booking.localUuid)
                } else {
                    emptyList()
                }).distinctBy { it.id }
                .filter {
                    it.deletedAt == null && it.origin != "derived" &&
                        it.origin != CANCELLED_GAP_ORIGIN &&
                        it.hotelDayKey !in cancelledGapDays &&
                        checkinDayKey != null &&
                        it.hotelDayKey >= checkinDayKey &&
                        it.hotelDayKey <= effectiveEndDayKey
                }
        }
        enhancedCalculation.rebuildActiveNights(
            booking = booking,
            breakdown = breakdown,
            enqueueOutbox = enqueueOutbox || uploadBookingTotals,
            allowBookingNights = uploadBookingTotals
        )
        for (before in liveSyncedBefore) {
            val after = nightsDao.getByLocalUuid(before.localUuid)
            if (after != null && after.deletedAt != null) {
                // بديل حي لنفس اليوم (مكررة دُفنت لصالح مختارة):
                // لا استعادة تخلق ليلتين حيتين لليوم نفسه.
                val liveSameDay = (
                    nightsDao.getAllByBookingIncludingDeleted(booking.id) +
                        if (booking.localUuid.isNotBlank()) {
                            nightsDao.getAllByBookingUuidCacheIncludingDeleted(
                                booking.localUuid
                            )
                        } else {
                            emptyList()
                        }
                    ).any {
                        it.id != before.id && it.deletedAt == null &&
                            it.hotelDayKey == before.hotelDayKey
                    }
                if (!liveSameDay) nightsDao.update(before)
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
        return true
    }

    /**
     * يدفن يوم فجوة إلغاء واحداً قبراً موسوماً [CANCELLED_GAP_ORIGIN]
     * ويرفعه في outbox بسماح صريح دائماً (حتى في مسار السحب:
     * القبر قرار حذف لا اشتقاق، وكل جهاز يحوّل الفجوة نفسها
     * بالمعرّف الحتمي نفسه فلا ازدواج). صف قائم لليوم يُدفن في
     * مكانه بوسمه؛ غائب يُدرج قبراً صفرياً بهوية حتمية.
     */
    private suspend fun buryCancelledGapDay(
        booking: Booking,
        dayKey: String,
        moment: Long,
        existing: List<BookingNightEntity>
    ) {
        val nowSeconds = moment / 1000L
        // بلا UUID حجز لا هوية حتمية ولا بديل local-<id>: قبر جديد
        // بهوية عشوائية، وصف حتمي قائم لا يُتبنى إلا بملكية مثبتة.
        val deterministicUuid = booking.localUuid.takeIf { it.isNotBlank() }
            ?.let { IdGen.bookingNightUuid(it, dayKey) }
        val deterministicRow = deterministicUuid
            ?.let { nightsDao.getByLocalUuid(it) }
        val ownedDeterministicRow = deterministicRow?.takeIf { row ->
            IdGen.ownsDeterministicRow(
                row.bookingLocalId, row.bookingUuidCache,
                booking.id, booking.localUuid
            )
        }
        // هوية حتمية يملكها حجز آخر: لا تبنٍّ ولا إدراج مصطدم بها.
        val usableDeterministicUuid = deterministicUuid
            ?.takeIf { deterministicRow == null || ownedDeterministicRow != null }
        val current = existing.firstOrNull { it.hotelDayKey == dayKey }
            ?: ownedDeterministicRow
        val buried = if (current != null) {
            current.copy(
                bookingLocalId = booking.id,
                bookingUuidCache = booking.localUuid.ifBlank {
                    current.bookingUuidCache
                },
                origin = CANCELLED_GAP_ORIGIN,
                deletedAt = nowSeconds,
                updatedAt = nowSeconds,
                lastModified = nowSeconds,
                lastModifiedEpoch = nowSeconds,
                version = current.version + 1,
                localUuid = current.localUuid.ifBlank { usableDeterministicUuid ?: java.util.UUID.randomUUID().toString() }
            )
        } else {
            BookingNightEntity(
                bookingLocalId = booking.id,
                hotelDayKey = dayKey,
                nightStart = "${dayKey}T14:01:00",
                nightEnd = "${dayKey}T14:01:00",
                nightlyRate = 0.0,
                sequence = 0,
                baseRate = 0.0,
                adjustment = 0.0,
                finalRate = 0.0,
                bookingUuidCache = booking.localUuid.ifBlank { null },
                localUuid = usableDeterministicUuid
                    ?: java.util.UUID.randomUUID().toString(),
                createdAt = nowSeconds,
                updatedAt = nowSeconds,
                lastModified = nowSeconds,
                lastModifiedEpoch = nowSeconds,
                deletedAt = nowSeconds,
                version = 1,
                origin = CANCELLED_GAP_ORIGIN
            )
        }
        val saved = if (current == null) {
            buried.copy(id = nightsDao.insert(buried))
        } else {
            nightsDao.update(buried)
            buried
        }
        if (saved.localUuid.isNotBlank()) {
            outboxRepository.enqueueObject(
                "booking_nights", "delete", saved.localUuid, saved,
                baseObject = current,
                allowBookingNights = true
            )
        }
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
         * وسم origin لقبور أيام فجوة الإلغاء: يوم كان الحجز فيه
         * ملغياً مقفلاً ثم أُعيد تفعيله، فلا يُحيا ولا يُفوتر في
         * إعادة البناء أو المعالجة الليلية التلقائية، ويسافر
         * القبر بوسمه في outbox فيحترمه المستقبِل كذلك.
         */
        const val CANCELLED_GAP_ORIGIN = BookingNight.CANCELLED_GAP_ORIGIN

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
