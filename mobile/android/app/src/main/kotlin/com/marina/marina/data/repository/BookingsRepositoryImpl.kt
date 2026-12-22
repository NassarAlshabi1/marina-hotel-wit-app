package com.marina.marina.data.repository

import androidx.room.withTransaction
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.dao.BookingsDao
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.data.mapper.toEntity
import com.marina.marina.data.sync.SyncEpochs
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.repository.BookingsRepository
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.StatusUtils
import java.util.UUID
import javax.inject.Inject
import javax.inject.Singleton
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.map

@Singleton
class BookingsRepositoryImpl @Inject constructor(
    private val db: AppDatabase,
    private val bookingsDao: BookingsDao,
    private val outboxRepository: OutboxRepository,
    private val derivedRefresh: BookingDerivedRefreshService
) : BookingsRepository {

    override fun getAll(): Flow<List<Booking>> =
        bookingsDao.getAll().map { entities -> entities.map { it.toDomain() } }

    override fun watchActive(): Flow<List<Booking>> =
        bookingsDao.watchActiveCandidates().map { entities ->
            entities.map { it.toDomain() }
                .filter { StatusUtils.isBookingActive(it.status) }
        }

    override fun watchById(id: Long): Flow<Booking?> =
        bookingsDao.watchById(id).map { it?.toDomain() }

    override suspend fun getById(id: Long): Booking? =
        bookingsDao.getById(id)?.toDomain()

    override suspend fun insert(booking: Booking): Long {
        // إعادة إدراج بنفس UUID (نقرة مزدوجة/إعادة محاولة): إعادة آمنة
        // تعيد الصف القائم بلا كتابة ثانية ولا محو (ABORT لا REPLACE).
        val suppliedUuid = booking.localUuid.trim()
        if (suppliedUuid.isNotEmpty()) {
            bookingsDao.getByLocalUuid(suppliedUuid)?.let { existing ->
                check(existing.deletedAt == null) { "حجز بنفس الهوية محذوف سابقاً" }
                return existing.id
            }
        }
        // ✅ (2026-10-06) الطوابع بالثواني — نظير `bookings_dao.dart:insertOne`
        // (`createdAt/updatedAt/lastModified = Time.nowEpoch()`)، ونموذج
        // المجال لا يحمل `last_modified` أصلاً فكان يُكتب صفراً ⇒ يفوز صف
        // الخادم الأقدم على تعديلنا في «آخر كتابة تفوز».
        val now = SyncEpochs.nowSeconds()
        val prepared = booking.copy(
            localUuid = booking.localUuid.ifBlank { UUID.randomUUID().toString() },
            createdAt = if (booking.createdAt == 0L) now else booking.createdAt,
            updatedAt = now
        )
        // معاملة واحدة: الصف + outbox + الحقول المشتقة. Dart يفعل الثلاثة داخل
        // `db.transaction` (bookings_repository.dart create l.78-99) — والتجزئة
        // إلى كتابتين منفصلتين تُظهر للمراقبين (Flow) لحظةً تكون فيها الحقول
        // المشتقة قديمة قبل تحديثها.
        return db.withTransaction {
            // حارس ازدواج الغرفة داخل معاملة الكتابة نفسها: فحص خارجها
            // كان يترك نافذة سباق بين الفحص والإدراج.
            assertNoConflictingActiveBooking(prepared)
            val id = bookingsDao.insert(
                prepared.toEntity().copy(lastModified = now, lastModifiedEpoch = now)
            )
            outboxRepository.enqueueObject("bookings", "insert", prepared.localUuid, stripComputed(prepared))
            // نفس خدمة إعادة البناء التي يستدعيها السحب بعد الدورة — مصدر وحيد
            // للحقيقة في الحساب (لا نسخة ثانية قابلة للانحراف).
            derivedRefresh.refreshForBookingId(id)
            id
        }
    }

    override suspend fun update(booking: Booking) {
        // الحارس داخل المعاملة أدناه (نفس عقد الإدراج).
        // ✅ نظير `bookings_dao.dart:updateById`: updatedAt/lastModified = ثوانٍ
        // و`version = existing.version + 1` (كاسر التعادل في الـ Worker عند
        // تساوي updated_at). هذا هو مسار «إنهاء الحجز (مكتمل)» في التطبيق.
        val now = SyncEpochs.nowSeconds()
        val prepared = booking.copy(updatedAt = now)
        // نفس عقد create: كتابة + outbox + إعادة بناء المشتقات في معاملة واحدة
        // (bookings_repository.dart update l.205-227). قراءة الصف القائم داخل
        // المعاملة نفسها كي يكون كشف تغيّر الغرفة (النقل) ذرياً مع الكتابة.
        db.withTransaction {
            val existing = bookingsDao.getById(booking.id)
            // هوية المزامنة UUID حصراً ولا تُترك فارغة أبداً (تدقيق
            // 2026-12-20 بند 10): من النموذج، فالصف القائم، فتوليد
            // يُحفظ في الصف نفسه أدناه — outbox بهوية فارغة لا يُجمَّع
            // ولا يُطابَق ولا يحميه حارس السحب.
            val bookingUuid = prepared.localUuid.ifBlank { existing?.localUuid.orEmpty() }
                .ifBlank { UUID.randomUUID().toString() }
            assertNoConflictingActiveBooking(
                prepared.copy(localUuid = bookingUuid)
            )
            // نقل بلا دفتر ليالٍ: تجميد الليالي المنقضية بسعر الغرفة
            // القديمة قبل تغيير الرقم (إعادة اشتقاق محلية بلا outbox
            // ليالٍ) وإلا أعاد البناء تسعير الماضي بسعر الجديدة.
            val roomChanging = existing != null &&
                prepared.roomNumber.trim().isNotEmpty() &&
                existing.roomNumber.trim() != prepared.roomNumber.trim()
            if (roomChanging && existing != null) {
                derivedRefresh.refreshForBookingId(existing.id, enqueueOutbox = false)
            }
            bookingsDao.update(
                prepared.toEntity().copy(
                    localUuid = bookingUuid,
                    createdAt = if (prepared.createdAt == 0L) (existing?.createdAt ?: now) else prepared.createdAt,
                    lastModified = now,
                    lastModifiedEpoch = now,
                    version = (existing?.version ?: prepared.version) + 1
                )
            )
            outboxRepository.enqueueObject(
                "bookings", "update", bookingUuid,
                stripComputed(prepared.copy(localUuid = bookingUuid)), baseObject = existing
            )
            // نقل الغرفة (قرار المالك): تعديلات السعر النشطة تنتقل مع
            // الحجز داخل المعاملة نفسها وقبل إعادة بناء المشتقات، وإلا
            // أسقطها المحرك لاختلاف room_number. المدفوعات القائمة لا
            // تُعاد كتابة غرفتها أبداً: نسبة إيرادها التاريخية تبقى
            // للغرفة التي قُبضت فيها، والدفعات الجديدة تأخذ الجديدة.
            // تسعير الماضي عند النقل (قرار المالك: تقسيم الإقامة) في محرك
            // التفكيك الليلي: الليالي المنقضية بسعر غرفتها المخزن والجارية
            // والقادمة بسعر الغرفة الجديدة — إعادة البناء أدناه تطبّقه.
            val oldRoomNumber = existing?.roomNumber?.trim().orEmpty()
            val newRoomNumber = prepared.roomNumber.trim()
            if (existing != null && newRoomNumber.isNotEmpty() && oldRoomNumber != newRoomNumber) {
                transferRoomNumberToLinkedRows(
                    bookingId = prepared.id,
                    bookingUuid = bookingUuid.ifBlank { null },
                    newRoomNumber = newRoomNumber,
                    now = now
                )
            }
            // نظير Dart bookings_repository.dart update l.269-273:
            // forceRebuild عند أول خروج فعلي (إنهاء الحجز) — كي تُسعَّر
            // الإقامة كاملة ولا يُعتمد الإجمالي المحلي المخزن القديم.
            val isFirstCheckout = existing?.actualCheckout.isNullOrBlank() &&
                !prepared.actualCheckout.isNullOrBlank()
            // الخصم الإداري تعديل سعر: إجمالياته تُرفع مع الليالي عند
            // تغيّره وحده، لا مع كل تحديث حجز/مزامنة.
            val discountChanged = existing != null &&
                (existing.discount != prepared.discount ||
                    existing.discountType != prepared.discountType ||
                    existing.discountStartDate != prepared.discountStartDate)
            derivedRefresh.refreshForBookingId(
                prepared.id, forceRebuild = isFirstCheckout,
                uploadBookingTotals = discountChanged
            )
        }
    }

    /**
     * Dart derived-fields refresh with `enqueueOutbox: false`
     * (booking_payment_screen.dart l.210-219): opening a payment screen must
     * refresh the cached financials WITHOUT enqueueing a cloud change.
     */
    override suspend fun updateComputedFields(booking: Booking) {
        // نظير Dart `BookingDerivedFieldsService` (booking_derived_fields_service.dart
        // l.132-149): يُكتب `updated_at` (ثوانٍ) + الحقول المشتقة، و**لا تُلمس
        // `last_modified`/`version`** — بنصّ تعليق المرجع: «لا نحدّث lastModified
        // للحقول المشتقة لأنها تُحسب محلياً وليست تغييراً من المستخدم، وتحديثه
        // يجعل البيانات المحلية تبدو أحدث فيمنع السحب من تحديثها».
        //
        // العطل الذي أُصلح هنا (2026-10-07): كان `update(prepared.toEntity())`
        // يكتب **كل** الصف، و`Booking.toEntity()` لا يحمل `last_modified`
        // (نموذج المجال بلا الحقل) ⇒ يُكتب صفراً في كل فتح لشاشة الدفع ⇒ الصف
        // يخسر «آخر كتابة تفوز» دائماً أمام أي صف خادمي ولو أقدم. الآن تُحفظ
        // حقول المزامنة من الصف القائم كما هي، وتتغيّر الحقول المشتقة وحدها.
        val existing = bookingsDao.getById(booking.id) ?: return
        val now = SyncEpochs.nowSeconds()
        bookingsDao.update(
            booking.toEntity().copy(
                localUuid = booking.localUuid.ifBlank { existing.localUuid },
                serverId = existing.serverId,
                createdAt = if (booking.createdAt == 0L) existing.createdAt else booking.createdAt,
                deletedAt = existing.deletedAt,
                lastModified = existing.lastModified,
                lastModifiedEpoch = existing.lastModifiedEpoch,
                createdAtIso = existing.createdAtIso,
                updatedAtIso = existing.updatedAtIso,
                deletedAtIso = existing.deletedAtIso,
                createdAtEpoch = existing.createdAtEpoch,
                version = existing.version,
                origin = existing.origin,
                vectorClock = existing.vectorClock,
                deviceId = existing.deviceId,
                syncTimestamp = existing.syncTimestamp,
                idempotencyKey = existing.idempotencyKey,
                updatedAt = now
            )
        )
    }

    override suspend fun checkout(id: Long, status: String, actualCheckout: String?) {
        // فخ كامن (#5): بلا مستدعٍ حالياً (المسار الحي update)، لكن الخروج
        // بلا enqueue كان سيبقى محلياً لو استُدعي — يُغلق بمعاملة ذرّية:
        // كتابة الخروج + enqueue بهوية UUID حصراً.
        val now = SyncEpochs.nowSeconds()
        db.withTransaction {
            val entity = bookingsDao.getById(id) ?: return@withTransaction
            val uuid = entity.localUuid.ifBlank { UUID.randomUUID().toString() }
            bookingsDao.checkout(id, status, actualCheckout, updatedAt = now, lastModified = now)
            if (uuid != entity.localUuid) {
                bookingsDao.update(
                    entity.copy(
                        localUuid = uuid, status = status, actualCheckout = actualCheckout,
                        updatedAt = now, lastModified = now
                    )
                )
            }
            val checkedOut = entity.toDomain().copy(
                localUuid = uuid, status = status,
                actualCheckout = actualCheckout, updatedAt = now
            )
            outboxRepository.enqueueObject("bookings", "update", uuid, stripComputed(checkedOut), baseObject = entity)
        }
    }

    override suspend fun softDelete(id: Long) {
        db.withTransaction {
            val now = SyncEpochs.nowSeconds()
            val entity = bookingsDao.getById(id) ?: return@withTransaction
            // قبر بلا UUID لا يصل الخادم بهوية (بند 10): ولّد واحفظ
            // في الصف نفسه داخل المعاملة، كما في checkout.
            val uuid = entity.localUuid.ifBlank { UUID.randomUUID().toString() }
            bookingsDao.softDelete(id, deletedAt = now, updatedAt = now, lastModified = now)
            if (uuid != entity.localUuid) {
                bookingsDao.update(
                    entity.copy(
                        localUuid = uuid, deletedAt = now,
                        updatedAt = now, lastModified = now
                    )
                )
            }
            val deleted = entity.toDomain().copy(
                localUuid = uuid, deletedAt = now, updatedAt = now
            )
            outboxRepository.enqueueObject("bookings", "delete", uuid, deleted)
        }
    }

    override suspend fun getActiveBookingForRoom(roomNumber: String): Booking? =
        bookingsDao.getActiveBookingForRoom(roomNumber)?.toDomain()

    /**
     * نقل `room_number` إلى تعديلات السعر النشطة المرتبطة بالحجز عند
     * تغيّر غرفته، بالربط الاتحادي (UUID الحجز أو معرّفه المحلي).
     * المدفوعات لا تُلمس: غرفتها نسبة إيراد تاريخية لا تُنقل.
     *
     * كل تعديل يُكتب ويُدرج له outbox update مستقل داخل معاملة تحديث
     * الحجز القائمة — إما ينتقل الحجز وتعديلاته معاً أو لا شيء.
     */
    private suspend fun transferRoomNumberToLinkedRows(
        bookingId: Long,
        bookingUuid: String?,
        newRoomNumber: String,
        now: Long
    ) {
        val adjustments = db.bookingPriceAdjustmentsDao()
            .getActiveByBookingOrId(bookingId, bookingUuid)
        for (adjustment in adjustments) {
            if (adjustment.roomNumber?.trim() == newRoomNumber) continue
            val updated = adjustment.copy(
                roomNumber = newRoomNumber,
                // إكمال روابط الأب الناقصة من الحجز نفسه: صف مرتبط بـUUID
                // فقط يأخذ الظل المحلي، وصف مرتبط بالرقمي فقط يأخذ UUID
                // العابر للأجهزة، فلا يضيع الربط على جهاز آخر.
                bookingLocalId = adjustment.bookingLocalId ?: bookingId,
                bookingLocalUuid = adjustment.bookingLocalUuid.ifBlank { bookingUuid.orEmpty() },
                bookingUuid = adjustment.bookingUuid?.ifBlank { bookingUuid } ?: bookingUuid,
                localUuid = adjustment.localUuid.ifBlank { UUID.randomUUID().toString() },
                updatedAt = now,
                lastModified = now,
                lastModifiedEpoch = now,
                version = nextVersion(adjustment.version),
                origin = "local"
            )
            db.bookingPriceAdjustmentsDao().update(updated)
            outboxRepository.enqueueObject(
                "booking_price_adjustments", "update", updated.localUuid, updated,
                baseObject = adjustment
            )
        }
    }

    private fun nextVersion(version: Int): Int =
        if (version < Int.MAX_VALUE) version + 1 else Int.MAX_VALUE

    // ---------------------------------------------------------------------------
    // Dart behavioural contracts
    // ---------------------------------------------------------------------------

    /**
     * Dart StateError text: `يوجد حجز نشط بالفعل للغرفة N (الضيف: X)` — surfaces
     * as a red snackbar in the booking editor.
     */
    /**
     * حارس ازدواج الغرفة — يُستدعى داخل معاملة الكتابة:
     * - حالات نشطة كاملة (اتحاد الإشغال والإقامة السارية، checked_in
     *   ومؤكد داخلة) في استعلام DAO، والمغادر فعلياً مستثنى هناك.
     * - تعديل/إدراج تاريخي (حالة غير نشطة أو مغادرة فعلية مضت) لا
     *   يُمنع لمجرد أن الغرفة مشغولة الآن.
     * - الاستثناء بالـUUID أولاً والرقمي إرثي.
     */
    private suspend fun assertNoConflictingActiveBooking(candidate: Booking) {
        if (candidate.roomNumber.isBlank()) return
        if (!isLiveStay(candidate)) return
        val active = bookingsDao.getConflictingActiveBookingForRoom(
            roomNumber = candidate.roomNumber,
            excludeUuid = candidate.localUuid.trim().ifBlank { null },
            excludeId = candidate.id.takeIf { it > 0 }
        ) ?: return
        val guest = active.guestName.ifBlank { "غير معروف" }
        error("يوجد حجز نشط بالفعل للغرفة ${candidate.roomNumber} (الضيف: $guest)")
    }

    /** إقامة سارية: حالة نشطة (بالاتحاد) وبلا مغادرة فعلية ماضية. */
    private fun isLiveStay(booking: Booking): Boolean {
        val checkout = HotelTimeEngine.parseDate(booking.actualCheckout)
        if (checkout != null && checkout <= System.currentTimeMillis()) return false
        if (!booking.actualCheckout.isNullOrBlank() && checkout == null) return false
        return StatusUtils.isBookingActive(booking.status) ||
            booking.status.trim().lowercase() in EXTRA_LIVE_STATUSES
    }

    private companion object {
        /** حالات إقامة سارية خارج قائمة StatusUtils الدارتية. */
        val EXTRA_LIVE_STATUSES = setOf("مؤكد", "مسجل دخول", "checked_in", "checked-in")
    }

    /**
     * إعادة بناء الحقول المشتقة لحجز واحد — مُفوَّض إلى
     * [BookingDerivedRefreshService] (نفس ما ينفّذه السحب بعد الدورة،
     * ونفس ما ينفّذه `BookingDerivedFieldsService.refreshForBookingId` في Dart).
     *
     * كان حساباً داخلياً هنا؛ نُقل ليكون مصدراً وحيداً يمنع انحراف نسختين
     * (فخ يعرفه المشروع: نفس المنطق في مكانين).
     */
    internal suspend fun refreshFinancialCache(id: Long) {
        derivedRefresh.refreshForBookingId(id)
    }

    /**
     * Dart `HotelTimeEngine.stripComputedFields` (hotel_time_engine.dart
     * l.319-346): the 12 cached/computed booking fields are LOCAL caches and
     * must never be pushed to the cloud (each device recomputes its own).
     */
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
}
