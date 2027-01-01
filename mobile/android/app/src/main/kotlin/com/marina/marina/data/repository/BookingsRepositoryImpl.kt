package com.marina.marina.data.repository

import androidx.room.withTransaction
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.dao.BookingsDao
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.data.mapper.toEntity
import com.marina.marina.data.sync.SyncEpochs
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.repository.BookingsRepository
import com.google.gson.Gson
import com.marina.marina.data.local.entity.AuditLogEntity
import com.marina.marina.data.mapper.toDomain as adjustmentToDomain
import com.marina.marina.domain.util.BookingCreationStamp
import com.marina.marina.domain.util.GuestSettlementEngine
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
        val suppliedUuid = booking.localUuid.trim()
        // ✅ (2026-10-06) الطوابع بالثواني — نظير `bookings_dao.dart:insertOne`
        // (`createdAt/updatedAt/lastModified = Time.nowEpoch()`)، ونموذج
        // المجال لا يحمل `last_modified` أصلاً فكان يُكتب صفراً ⇒ يفوز صف
        // الخادم الأقدم على تعديلنا في «آخر كتابة تفوز».
        val now = SyncEpochs.nowSeconds()
        // ختم إنشاء مباشر مكتمل/ملغي عند حد المستودع: بلا ختم
        // كانت الليالي تنمو بعد الإنشاء كأنه نشط، والختم في فرع
        // تعديل الشاشة وحده لا يحمي أي منشئ آخر.
        val stamped = BookingCreationStamp.stampDirectCreation(
            booking, System.currentTimeMillis()
        )
        val prepared = stamped.copy(
            localUuid = suppliedUuid.ifBlank { UUID.randomUUID().toString() },
            createdAt = if (stamped.createdAt == 0L) now else stamped.createdAt,
            updatedAt = now
        )
        // معاملة واحدة: فحص الهوية + الصف + outbox + الحقول المشتقة. Dart يفعل
        // الثلاثة داخل `db.transaction` (bookings_repository.dart create l.78-99)
        // — والتجزئة إلى كتابتين منفصلتين تُظهر للمراقبين (Flow) لحظةً تكون فيها
        // الحقول المشتقة قديمة قبل تحديثها.
        return db.withTransaction {
            // إعادة إدراج بنفس UUID (نقرة مزدوجة/إعادة محاولة): إعادة آمنة
            // تعيد الصف القائم بلا كتابة ثانية ولا محو (ABORT لا REPLACE).
            if (suppliedUuid.isNotEmpty()) {
                bookingsDao.getByLocalUuid(suppliedUuid)?.let { existing ->
                    check(existing.deletedAt == null) { "حجز بنفس الهوية محذوف سابقاً" }
                    return@withTransaction existing.id
                }
            }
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

    override suspend fun update(booking: Booking) =
        update(booking, transferDecision = null, actorName = null)

    override suspend fun update(
        booking: Booking,
        transferDecision: GuestSettlementEngine.TransferDecision?,
        actorName: String?
    ) {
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
            // الخصم الإرثي محتوى لا يُنشأ/يُعدَّل جديداً من أي مسار
            // تحديث: القائم يبقى محسوباً، والجديد تعديل مؤرخ بمعاينة
            // وتدقيق. المزامنة/الاستعادة تكتب DAO مباشرة لا من هنا.
            check(
                existing == null ||
                    (existing.discount == prepared.discount &&
                        existing.discountType == prepared.discountType &&
                        existing.discountStartDate ==
                        prepared.discountStartDate)
            ) {
                "الخصم الإرثي للعرض والحساب فقط — استخدم تعديلاً " +
                    "مؤرخاً بمعاينة وتدقيق"
            }
            assertNoConflictingActiveBooking(
                prepared.copy(localUuid = bookingUuid)
            )
            // نقل بلا دفتر ليالٍ: تجميد الليالي المنقضية بسعر الغرفة
            // القديمة قبل تغيير الرقم (إعادة اشتقاق محلية بلا outbox
            // ليالٍ) وإلا أعاد البناء تسعير الماضي بسعر الجديدة.
            val roomChanging = existing != null &&
                prepared.roomNumber.trim().isNotEmpty() &&
                existing.roomNumber.trim() != prepared.roomNumber.trim()
            val transferDay = java.time.LocalDate.parse(
                HotelTimeEngine.currentHotelDayKey()
            )
            val actualCheckoutMillis =
                HotelTimeEngine.parseDate(existing?.actualCheckout)
            val completedStay = StatusUtils.isBookingCompleted(
                existing?.status.orEmpty()
            ) || (actualCheckoutMillis != null &&
                actualCheckoutMillis <= System.currentTimeMillis())
            val activeAdjustments = if (roomChanging && existing != null) {
                db.bookingPriceAdjustmentsDao().getActiveByBookingOrId(
                    existing.id, bookingUuid.ifBlank { null }
                )
            } else {
                emptyList()
            }
            // لا افتراضي صامت عند النقل (قرار الخطة): تعديلات سارية
            // على مقطع الغرفة الجديدة تحتاج سؤال استمرار/إيقاف صريحاً
            // قبل أي كتابة، فلا يُغلق/يُفتح شيء بلا قرار المستخدم.
            check(
                !roomChanging || completedStay || transferDecision != null ||
                    !GuestSettlementEngine.transferNeedsDecision(
                        activeAdjustments.map { it.adjustmentToDomain() },
                        transferDay
                    )
            ) {
                "نقل الغرفة مع تعديلات سعر نشطة يحتاج قراراً صريحاً: " +
                    "استمرار التعديل على الغرفة الجديدة أو إيقافه عند النقل"
            }
            if (roomChanging && existing != null && !completedStay) {
                // تجميد الماضي بسعر الغرفة القديمة وتعديلاتها ورفعه
                // (ليالٍ معدلة + إجماليات) قبل تغيير الرقم، وإلا وصل
                // جهاز آخر أساس الغرفة الجديدة وحده فأعاد تسعير الماضي.
                derivedRefresh.refreshForBookingId(
                    existing.id, enqueueOutbox = true, uploadBookingTotals = true
                )
            }
            // انتقال لمكتمل/ملغي بلا ختم من أي مستدعٍ يُختم عند
            // حد المستودع أيضاً لا في فرع تعديل الشاشة وحده؛
            // إعادة تفعيل ملغي بختم قائم تبقيه علامة فجوة كما هو.
            val stampedTransition = BookingCreationStamp.stampTransition(
                existingStatus = existing?.status,
                booking = prepared.copy(localUuid = bookingUuid),
                nowMillis = System.currentTimeMillis()
            )
            // خروج أول من حالة نشطة: ختم خروج جديد مع بقاء الحالة
            // نشطة شكلٌ غير قانوني (نشط + ختم ماضٍ يعني إعادة تفعيل
            // ملغي بفجوة معلّقة) — يُطبَّع إلى «مكتمل» قبل الكتابة
            // كمسار checkout القائم (مكتمل + خروج فعلي). إعادة تفعيل
            // الملغي لا تُمس: ختمها قائم أصلاً وحالتها السابقة ملغية
            // لا نشطة، والإلغاء الجديد حالته ملغية لا نشطة.
            val isFirstExitFromActive = existing != null &&
                existing.actualCheckout.isNullOrBlank() &&
                !stampedTransition.actualCheckout.isNullOrBlank() &&
                StatusUtils.isBookingActive(existing.status) &&
                StatusUtils.isBookingActive(stampedTransition.status)
            val stampedPrepared = if (isFirstExitFromActive) {
                stampedTransition.copy(status = "مكتمل")
            } else {
                stampedTransition
            }
            // الكتابة على الكيان القائم: vectorClock وختم التجميد
            // المالي وstayDurationIso لا يحملها المجال فلا تُصفَّر.
            bookingsDao.update(
                stampedPrepared.toEntity(existing).copy(
                    localUuid = bookingUuid,
                    createdAt = if (stampedPrepared.createdAt == 0L) {
                        existing?.createdAt ?: now
                    } else {
                        stampedPrepared.createdAt
                    },
                    lastModified = now,
                    lastModifiedEpoch = now,
                    version = (existing?.version ?: stampedPrepared.version) + 1
                )
            )
            outboxRepository.enqueueObject(
                "bookings", "update", bookingUuid,
                stripComputed(stampedPrepared), baseObject = existing
            )
            // نقل الغرفة بالمقاطع (خطة التسوية مرحلة 3): الماضي بسعر
            // غرفته وتعديلاته، وليلة النقل وما بعدها بالغرفة الجديدة،
            // ولا إعادة كتابة room_number في سجل تاريخي. المدفوعات
            // القائمة لا تُعاد كتابة غرفتها أبداً: نسبة إيرادها
            // التاريخية تبقى للغرفة التي قُبضت فيها.
            val oldRoomNumber = existing?.roomNumber?.trim().orEmpty()
            val newRoomNumber = prepared.roomNumber.trim()
            if (existing != null && newRoomNumber.isNotEmpty() && oldRoomNumber != newRoomNumber) {
                applyRoomTransferSegments(
                    bookingId = prepared.id,
                    bookingUuid = bookingUuid.ifBlank { null },
                    oldRoomNumber = oldRoomNumber,
                    newRoomNumber = newRoomNumber,
                    transferDay = transferDay,
                    decision = transferDecision,
                    completedStay = completedStay,
                    actorName = actorName,
                    now = now
                )
                // تصحيح رقم غرفة حجز مكتمل لا يشغل الغرفة الجديدة.
                if (!completedStay) {
                    updateTransferOccupancy(oldRoomNumber, newRoomNumber, now)
                }
            }
            // نظير Dart bookings_repository.dart update l.269-273:
            // forceRebuild عند أول خروج فعلي (إنهاء الحجز) — كي تُسعَّر
            // الإقامة كاملة ولا يُعتمد الإجمالي المحلي المخزن القديم.
            val isFirstCheckout = existing?.actualCheckout.isNullOrBlank() &&
                !stampedPrepared.actualCheckout.isNullOrBlank()
            // الخصم الإداري تعديل سعر: إجمالياته تُرفع مع الليالي عند
            // تغيّره وحده، لا مع كل تحديث حجز/مزامنة.
            val discountChanged = existing != null &&
                (existing.discount != prepared.discount ||
                    existing.discountType != prepared.discountType ||
                    existing.discountStartDate != prepared.discountStartDate)
            derivedRefresh.refreshForBookingId(
                prepared.id, forceRebuild = isFirstCheckout,
                // النقل تعديل سعري: الليالي المعدلة والإجماليات تُرفع
                // معه؛ التوليد العادي والمزامنة العادية بلا رفع ليالٍ.
                uploadBookingTotals = discountChanged || roomChanging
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
            booking.toEntity(existing).copy(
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
            // خروج أول من نشط بحالة نشطة واردة يُطبَّع «مكتمل» كما
            // في update أعلاه — لا شكل نشط + ختم يخرج من المستودع.
            val effectiveStatus = if (
                entity.actualCheckout.isNullOrBlank() &&
                !actualCheckout.isNullOrBlank() &&
                StatusUtils.isBookingActive(entity.status) &&
                StatusUtils.isBookingActive(status)
            ) {
                "مكتمل"
            } else {
                status
            }
            bookingsDao.checkout(id, effectiveStatus, actualCheckout, updatedAt = now, lastModified = now)
            if (uuid != entity.localUuid) {
                bookingsDao.update(
                    entity.copy(
                        localUuid = uuid, status = effectiveStatus, actualCheckout = actualCheckout,
                        updatedAt = now, lastModified = now
                    )
                )
            }
            val checkedOut = entity.toDomain().copy(
                localUuid = uuid, status = effectiveStatus,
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
     * مقاطع نقل الغرفة داخل معاملة تحديث الحجز نفسها: إغلاق فترة
     * الغرفة القديمة عند اليوم السابق للنقل وفتح فترة جديدة من
     * يوم النقل عند الاستمرار، أو الإغلاق وحده عند الإيقاف —
     * بهويات UUID مستقلة وoutbox لكل صف وتدقيق واحد للنقل.
     * حجز مكتمل مجمّد: تصحيح رقم غرفته لا يمسّ فتراته التاريخية،
     * تُكمل روابط الأب الناقصة فقط حتى تصل بهوية عابرة للأجهزة.
     */
    private suspend fun applyRoomTransferSegments(
        bookingId: Long,
        bookingUuid: String?,
        oldRoomNumber: String,
        newRoomNumber: String,
        transferDay: java.time.LocalDate,
        decision: GuestSettlementEngine.TransferDecision?,
        completedStay: Boolean,
        actorName: String?,
        now: Long
    ) {
        val dao = db.bookingPriceAdjustmentsDao()
        val adjustments = dao.getActiveByBookingOrId(bookingId, bookingUuid)
        val byUuid = adjustments.associateBy { it.localUuid }
        fun completeLinks(
            entity: com.marina.marina.data.local.entity.BookingPriceAdjustmentEntity
        ) = entity.copy(
            bookingLocalId = entity.bookingLocalId ?: bookingId,
            bookingLocalUuid = entity.bookingLocalUuid.ifBlank { bookingUuid.orEmpty() },
            bookingUuid = entity.bookingUuid?.ifBlank { bookingUuid } ?: bookingUuid,
            localUuid = entity.localUuid.ifBlank { UUID.randomUUID().toString() }
        )
        if (completedStay) {
            for (adjustment in adjustments) {
                val updated = completeLinks(adjustment).copy(
                    updatedAt = now, lastModified = now, lastModifiedEpoch = now,
                    version = nextVersion(adjustment.version), origin = "local"
                )
                if (updated == adjustment) continue
                dao.update(updated)
                outboxRepository.enqueueObject(
                    "booking_price_adjustments", "update", updated.localUuid, updated,
                    baseObject = adjustment
                )
            }
            return
        }
        val actions = GuestSettlementEngine.transferPlan(
            adjustments = adjustments.map { it.adjustmentToDomain() },
            transferDay = transferDay,
            decision = decision ?: GuestSettlementEngine.TransferDecision.STOP,
            newRoomNumber = newRoomNumber,
            appliedBy = actorName,
            newUuid = { UUID.randomUUID().toString() }
        )
        for (action in actions) {
            when (action) {
                is GuestSettlementEngine.TransferAction.Close -> {
                    val current = byUuid[action.closed.localUuid] ?: continue
                    val updated = completeLinks(current).copy(
                        // حصة total المنقضية عند النقل، لا كامل المبلغ.
                        amount = action.closed.amount,
                        endHotelDay = action.closed.endHotelDay,
                        updatedAt = now, lastModified = now,
                        lastModifiedEpoch = now,
                        version = nextVersion(current.version), origin = "local"
                    )
                    dao.update(updated)
                    outboxRepository.enqueueObject(
                        "booking_price_adjustments", "update", updated.localUuid,
                        updated, baseObject = current
                    )
                }
                is GuestSettlementEngine.TransferAction.Open -> {
                    val opened = action.opened
                    val entity = completeLinks(
                        com.marina.marina.data.local.entity.BookingPriceAdjustmentEntity(
                            bookingLocalUuid = bookingUuid.orEmpty(),
                            bookingLocalId = bookingId,
                            bookingUuid = bookingUuid,
                            roomNumber = newRoomNumber,
                            amount = opened.amount,
                            effectiveHotelDay = opened.effectiveHotelDay,
                            endHotelDay = opened.endHotelDay,
                            isActive = true,
                            reason = opened.reason,
                            appliedBy = opened.appliedBy,
                            adjustmentType = opened.adjustmentType ?: 0,
                            adjustmentMode = opened.adjustmentMode ?: "per_night",
                            appliedAt = now,
                            localUuid = opened.localUuid
                        )
                    ).copy(
                        createdAt = now, updatedAt = now, lastModified = now,
                        lastModifiedEpoch = now, version = 1, origin = "local"
                    )
                    val id = dao.insert(entity)
                    outboxRepository.enqueueObject(
                        "booking_price_adjustments", "insert", entity.localUuid,
                        entity.copy(id = id)
                    )
                }
                is GuestSettlementEngine.TransferAction.RetagRoom -> {
                    val current = byUuid[action.updated.localUuid] ?: continue
                    val updated = completeLinks(current).copy(
                        roomNumber = newRoomNumber,
                        updatedAt = now, lastModified = now,
                        lastModifiedEpoch = now,
                        version = nextVersion(current.version), origin = "local"
                    )
                    dao.update(updated)
                    outboxRepository.enqueueObject(
                        "booking_price_adjustments", "update", updated.localUuid,
                        updated, baseObject = current
                    )
                }
                is GuestSettlementEngine.TransferAction.Deactivate -> {
                    val current = byUuid[action.adjustment.localUuid] ?: continue
                    val updated = completeLinks(current).copy(
                        isActive = false,
                        cancelledAt = HotelTimeEngine.formatIso(now * 1000),
                        cancelledBy = actorName,
                        updatedAt = now, lastModified = now,
                        lastModifiedEpoch = now,
                        version = nextVersion(current.version), origin = "local"
                    )
                    dao.update(updated)
                    outboxRepository.enqueueObject(
                        "booking_price_adjustments", "update", updated.localUuid,
                        updated, baseObject = current
                    )
                }
            }
        }
        // فرق مستحق فعلي على أفق الليالي المنقضية نفسه قبل/بعد:
        // أساس الماضي من الدفتر المخزن، وليلة النقل بسعر الغرفة
        // الجديدة، والتعديلات بعد خطة المقاطع في الذاكرة.
        val bookingEntity = bookingsDao.getById(bookingId)
        val ledger = db.bookingNightsDao()
            .getByBookingOrUuid(bookingId, bookingUuid)
            .filter {
                it.deletedAt == null &&
                    it.origin !=
                        com.marina.marina.domain.model.BookingNight
                            .CANCELLED_GAP_ORIGIN
            }
        val newRoomPrice = db.roomsDao().getByNumber(newRoomNumber)
            ?.price?.let { kotlin.math.round(it).toLong() }
        fun elapsedNights(newBaseFromTransfer: Boolean) = ledger
            .mapNotNull { night ->
                val day = GuestSettlementEngine.parseDay(night.hotelDayKey)
                    ?: return@mapNotNull null
                if (day.isAfter(transferDay)) return@mapNotNull null
                val storedBase = kotlin.math.round(
                    if (night.baseRate > 0) night.baseRate
                    else night.nightlyRate
                ).toLong()
                GuestSettlementEngine.NightInput(
                    day = day,
                    roomNumber = if (day.isBefore(transferDay)) {
                        oldRoomNumber
                    } else {
                        newRoomNumber
                    },
                    baseRate = if (
                        newBaseFromTransfer && !day.isBefore(transferDay) &&
                        newRoomPrice != null
                    ) {
                        newRoomPrice
                    } else {
                        storedBase
                    },
                    baseKnown = storedBase > 0,
                    roomKnown = true
                )
            }
            .distinctBy { it.day }
            .sortedBy { it.day }
        val legacy = GuestSettlementEngine.LegacyDiscount(
            amount = bookingEntity?.discount
                ?.let { kotlin.math.round(it).toLong() } ?: 0L,
            type = bookingEntity?.discountType ?: "per_night",
            startDay = GuestSettlementEngine.parseDay(
                bookingEntity?.discountStartDate
            )
        )
        val beforeAdjustments =
            adjustments.map { it.adjustmentToDomain() }
        var afterAdjustments = beforeAdjustments
        for (action in actions) {
            afterAdjustments = when (action) {
                is GuestSettlementEngine.TransferAction.Close ->
                    afterAdjustments.map {
                        if (it.localUuid == action.closed.localUuid) {
                            action.closed
                        } else {
                            it
                        }
                    }
                is GuestSettlementEngine.TransferAction.Open ->
                    afterAdjustments + action.opened
                is GuestSettlementEngine.TransferAction.RetagRoom ->
                    afterAdjustments.map {
                        if (it.localUuid == action.updated.localUuid) {
                            action.updated
                        } else {
                            it
                        }
                    }
                is GuestSettlementEngine.TransferAction.Deactivate ->
                    afterAdjustments.map {
                        if (it.localUuid == action.adjustment.localUuid) {
                            it.copy(isActive = false)
                        } else {
                            it
                        }
                    }
            }
        }
        val dueBefore = GuestSettlementEngine.settle(
            elapsedNights(false), beforeAdjustments, legacy, 0L
        ).totalDue
        val dueAfter = GuestSettlementEngine.settle(
            elapsedNights(true), afterAdjustments, legacy, 0L
        ).totalDue
        // تدقيق النقل مزامَن داخل المعاملة: غرفتان ويوم فندقي وقرار
        // الاستمرار/الإيقاف والمنفذ — بلا أي سر أو مبلغ دفعات.
        val auditUuid = UUID.randomUUID().toString()
        val audit = AuditLogEntity(
            operationType = "room_transfer",
            action = "room_transfer",
            entityType = "bookings",
            entityUuid = bookingUuid.orEmpty(),
            entityId = null,
            previousState = Gson().toJson(
                mapOf(
                    "room_number" to oldRoomNumber,
                    "segment_room_number" to oldRoomNumber,
                    "segment_to_hotel_day" to
                        transferDay.minusDays(1).toString(),
                    "due_elapsed" to dueBefore
                )
            ),
            newState = Gson().toJson(
                mapOf(
                    "room_number" to newRoomNumber,
                    "segment_room_number" to newRoomNumber,
                    "segment_from_hotel_day" to transferDay.toString(),
                    "transfer_hotel_day" to transferDay.toString(),
                    "adjustment_decision" to (decision?.name ?: "NONE"),
                    // لا سبب نقل يُجمع في الواجهة — يُسجَّل غيابه
                    // صراحة لا يُخترع.
                    "reason" to null,
                    "performed_by" to
                        (actorName?.takeIf { it.isNotBlank() } ?: "unknown"),
                    "affected_adjustment_uuids" to actions.map { action ->
                        when (action) {
                            is GuestSettlementEngine.TransferAction.Close ->
                                action.closed.localUuid
                            is GuestSettlementEngine.TransferAction.Open ->
                                action.opened.localUuid
                            is GuestSettlementEngine.TransferAction.RetagRoom ->
                                action.updated.localUuid
                            is GuestSettlementEngine.TransferAction.Deactivate ->
                                action.adjustment.localUuid
                        }
                    },
                    "due_elapsed" to dueAfter,
                    "due_difference" to (dueAfter - dueBefore)
                )
            ),
            changedFields = Gson().toJson(listOf("room_number")),
            performedBy = actorName?.takeIf { it.isNotBlank() } ?: "unknown",
            hotelDayKey = transferDay.toString(),
            timestamp = now,
            timestampIso = HotelTimeEngine.formatIso(now * 1000),
            isFinancial = true,
            amountImpact = dueAfter - dueBefore,
            localUuid = auditUuid,
            createdAt = now, updatedAt = now, lastModified = now,
            lastModifiedEpoch = now
        )
        db.auditLogsDao().insert(audit)
        outboxRepository.enqueueObject("audit_logs", "insert", auditUuid, audit)
    }

    /**
     * إشغال الغرفتين داخل معاملة النقل: القديمة تُحرَّر متى لم يبقَ
     * عليها حجز نشط آخر ولم تكن صيانة، والجديدة تُشغل متى لم تكن
     * مشغولة — مع outbox لكل تغيير حالة فعلي.
     */
    private suspend fun updateTransferOccupancy(
        oldRoomNumber: String,
        newRoomNumber: String,
        now: Long
    ) {
        val roomsDao = db.roomsDao()
        if (bookingsDao.getActiveBookingForRoom(oldRoomNumber) == null) {
            roomsDao.getByNumber(oldRoomNumber)?.let { room ->
                if (!StatusUtils.isRoomAvailable(room.status) &&
                    !StatusUtils.isRoomUnderMaintenance(room.status)
                ) {
                    val saved = room.copy(
                        status = "شاغرة", updatedAt = now, lastModified = now,
                        lastModifiedEpoch = now,
                        version = nextVersion(room.version),
                        localUuid = room.localUuid.ifBlank { UUID.randomUUID().toString() }
                    )
                    roomsDao.update(saved)
                    outboxRepository.enqueueObject(
                        "rooms", "update", saved.localUuid, saved, baseObject = room
                    )
                }
            }
        }
        roomsDao.getByNumber(newRoomNumber)?.let { room ->
            if (!StatusUtils.isRoomOccupied(room.status)) {
                val saved = room.copy(
                    status = "محجوزة", updatedAt = now, lastModified = now,
                    lastModifiedEpoch = now,
                    version = nextVersion(room.version),
                    localUuid = room.localUuid.ifBlank { UUID.randomUUID().toString() }
                )
                roomsDao.update(saved)
                outboxRepository.enqueueObject(
                    "rooms", "update", saved.localUuid, saved, baseObject = room
                )
            }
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
