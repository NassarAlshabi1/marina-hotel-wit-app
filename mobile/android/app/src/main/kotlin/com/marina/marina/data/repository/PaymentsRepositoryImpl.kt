package com.marina.marina.data.repository

import androidx.room.withTransaction
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.dao.PaymentUserHotelDaySummaryRow
import com.marina.marina.data.local.dao.PaymentVoidsDao
import com.marina.marina.data.local.dao.PaymentsDao
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.data.mapper.toEntity
import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.model.PaymentUserHotelDaySummary
import com.marina.marina.domain.model.PaymentVoid
import com.marina.marina.domain.model.isAutoRemainingDebt
import com.marina.marina.domain.repository.PaymentsRepository
import com.marina.marina.domain.session.PaymentSessionContext
import com.marina.marina.domain.session.UserSessionManager
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.data.sync.SyncEpochs
import java.util.UUID
import javax.inject.Inject
import javax.inject.Singleton
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.firstOrNull
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.flow.map

@Singleton
class PaymentsRepositoryImpl @Inject constructor(
    private val paymentsDao: PaymentsDao,
    private val paymentVoidsDao: PaymentVoidsDao,
    private val outboxRepository: OutboxRepository,
    private val db: AppDatabase,
    private val bookingsRepository: BookingsRepositoryImpl,
    private val userSessionManager: UserSessionManager
) : PaymentsRepository {

    override fun getAll(): Flow<List<Payment>> =
        paymentsDao.getAll().map { entities -> entities.map { it.toDomain() } }

    override fun getByBooking(bookingId: Long): Flow<List<Payment>> =
        paymentsDao.getByBooking(bookingId).map { entities -> entities.map { it.toDomain() } }

    override fun getByBookingOrUuid(bookingId: Long, bookingUuid: String?): Flow<List<Payment>> =
        paymentsDao.getByBookingOrUuid(bookingId, bookingUuid)
            .map { entities -> entities.map { it.toDomain() } }

    override suspend fun insert(payment: Payment): Long {
        val nowMillis = System.currentTimeMillis()
        val now = SyncEpochs.nowSeconds()
        // Session stamping — ported from the Flutter `PaymentsRepository.create`
        // contract: a payment requires an active user session and is attributed
        // to it (received_by_user_id / received_by_name / received_session_uuid /
        // received_by_cloud_id). This attribution is what feeds the Dashboard
        // "My shift receipts" and "Other users' receipts" cards.
        val sessionUserId = PaymentSessionContext.userId
        val sessionUserName = PaymentSessionContext.userName
        val sessionUuid = PaymentSessionContext.sessionUuid
        val prepared = payment.copy(
            localUuid = payment.localUuid.ifBlank { UUID.randomUUID().toString() },
            paymentDate = payment.paymentDate.ifBlank { HotelTimeEngine.formatIso(nowMillis) },
            // computeHotelDayKey لا parseDate+hotelDayKey: التاريخ بلا وقت
            // يدل على يومه نفسه (يُثبَّت عند حدّ 14:01)، بينما تحليله
            // منتصفَ ليلٍ كان يرمي الدفعة لليوم الفندقي السابق.
            hotelDayKey = payment.hotelDayKey
                ?: HotelTimeEngine.computeHotelDayKey(payment.paymentDate)
                ?: HotelTimeEngine.currentHotelDayKey(),
            receivedByUserId = payment.receivedByUserId ?: sessionUserId,
            receivedByName = payment.receivedByName ?: sessionUserName,
            receivedSessionUuid = payment.receivedSessionUuid ?: sessionUuid,
            receivedByCloudId = payment.receivedByCloudId ?: PaymentSessionContext.cloudUserId,
            createdAt = if (payment.createdAt == 0L) now else payment.createdAt,
            updatedAt = now
        )
        // إعادة إدراج بنفس UUID (نقرة مزدوجة/إعادة محاولة): إعادة
        // آمنة تعيد الصف القائم بلا دفعة ثانية ولا توزيع سداد مكرر —
        // مع ABORT لا محو صامت للأصلية.
        if (payment.localUuid.isNotBlank()) {
            paymentsDao.getByLocalUuid(payment.localUuid.trim())?.let { existing ->
                check(existing.deletedAt == null) { "دفعة بنفس الهوية محذوفة سابقاً" }
                return existing.id
            }
        }
        return db.withTransaction {
            val booking = prepared.bookingLocalId?.let { db.bookingsDao().getById(it) }
            val entity = prepared.toEntity().copy(
                lastModified = now,
                lastModifiedEpoch = now,
                bookingUuidCache = booking?.localUuid,
                serverBookingId = booking?.serverBookingId
            )
            val id = paymentsDao.insert(entity)
            outboxRepository.enqueueObject("payments", "insert", entity.localUuid, entity)
            // ربط السداد: دفعة موجبة على حجز له دين تلقائي من متبقٍّ
            // تُوزَّع على الدين (الأقدم أولاً) داخل المعاملة نفسها —
            // يُغلق الدين عند اكتمال السداد فلا تحصيل مزدوج لاحقاً.
            if (prepared.amount > 0 && !prepared.isPendingBalance && booking != null) {
                allocateToAutoRemainingDebts(
                    bookingId = booking.id,
                    bookingUuid = booking.localUuid.ifBlank { null },
                    amount = prepared.amount,
                    now = now
                )
            }
            id
        }
    }

    /** توزيع مبلغ سداد على الديون التلقائية غير المسددة لحجز. */
    private suspend fun allocateToAutoRemainingDebts(
        bookingId: Long,
        bookingUuid: String?,
        amount: Double,
        now: Long
    ) {
        var left = amount
        val debts = db.debtsDao().getByBookingOrUuidOnce(bookingId, bookingUuid)
        for (entity in debts) {
            if (left <= 0) break
            val debt = entity.toDomain()
            if (!debt.isAutoRemainingDebt || debt.isSettled || debt.remainingAmount <= 0) continue
            val applied = minOf(left, debt.remainingAmount)
            val newRemaining = debt.remainingAmount - applied
            val newPaid = debt.paidAmount + applied
            val settled = newRemaining <= 0
            val today = HotelTimeEngine.currentHotelDayKey()
            db.debtsDao().updateSettlement(
                id = debt.id,
                paidAmount = newPaid,
                remainingAmount = newRemaining.coerceAtLeast(0.0),
                isSettled = if (settled) 1 else 0,
                paymentDate = today,
                updatedAt = now,
                lastModified = now
            )
            val updated = debt.copy(
                paidAmount = newPaid,
                remainingAmount = newRemaining.coerceAtLeast(0.0),
                isSettled = settled,
                paymentDate = today,
                updatedAt = now
            )
            outboxRepository.enqueueObject("debts", "update", updated.localUuid, updated, baseObject = entity)
            left -= applied
        }
    }

    /**
     * عكس توزيع السداد عند إلغاء دفعة: يُعاد فتح الدين التلقائي
     * بمقدار ما كان قد سُدّد منه (بسقف paidAmount) حتى لا يبقى دين
     * «مسدد» بينما الدفعة التي سددته أُلغيت.
     */
    private suspend fun reverseAutoRemainingDebtAllocation(
        bookingId: Long,
        bookingUuid: String?,
        amount: Double,
        now: Long
    ) {
        var left = amount
        val debts = db.debtsDao().getByBookingOrUuidOnce(bookingId, bookingUuid)
            .asReversed()
        for (entity in debts) {
            if (left <= 0) break
            val debt = entity.toDomain()
            if (!debt.isAutoRemainingDebt || debt.paidAmount <= 0) continue
            val reversed = minOf(left, debt.paidAmount)
            val newPaid = debt.paidAmount - reversed
            val newRemaining = debt.remainingAmount + reversed
            val today = HotelTimeEngine.currentHotelDayKey()
            db.debtsDao().updateSettlement(
                id = debt.id,
                paidAmount = newPaid,
                remainingAmount = newRemaining,
                isSettled = 0,
                paymentDate = today,
                updatedAt = now,
                lastModified = now
            )
            val updated = debt.copy(
                paidAmount = newPaid,
                remainingAmount = newRemaining,
                isSettled = false,
                paymentDate = today,
                updatedAt = now
            )
            outboxRepository.enqueueObject("debts", "update", updated.localUuid, updated, baseObject = entity)
            left -= reversed
        }
    }

    override suspend fun update(payment: Payment) {
        db.withTransaction {
            val old = requireNotNull(paymentsDao.getById(payment.id)) { "الدفعة غير موجودة" }
            val moved = old.bookingLocalId != payment.bookingLocalId
            val newBooking = if (moved && payment.bookingLocalId != null) {
                requireNotNull(db.bookingsDao().getById(payment.bookingLocalId)) { "الحجز غير موجود" }
            } else null
            val linkedBooking = if (moved) newBooking else payment.bookingLocalId?.let {
                db.bookingsDao().getById(it)
            }
            val nowSeconds = SyncEpochs.nowSeconds()
            val prepared = payment.copy(localUuid = old.localUuid, serverId = old.serverId,
                createdAt = old.createdAt, updatedAt = nowSeconds)
            // Keep fields absent from the domain model (UUID caches, audit and sync metadata).
            val updated = old.copy(
                lastModified = nowSeconds,
                lastModifiedEpoch = nowSeconds,
                bookingLocalId = prepared.bookingLocalId, roomNumber = prepared.roomNumber,
                bookingUuidCache = if (moved) newBooking?.localUuid
                    else old.bookingUuidCache?.takeIf { it.isNotBlank() } ?: linkedBooking?.localUuid,
                serverBookingId = if (moved) newBooking?.serverBookingId
                    else old.serverBookingId ?: linkedBooking?.serverBookingId,
                amount = prepared.amount, paymentDate = prepared.paymentDate,
                paymentMethod = prepared.paymentMethod, revenueType = prepared.revenueType,
                notes = prepared.notes, referenceNumber = prepared.referenceNumber,
                hotelDayKey = prepared.hotelDayKey, isPendingBalance = prepared.isPendingBalance,
                isVoided = prepared.isVoided, voidedAt = prepared.voidedAt,
                voidedBy = prepared.voidedBy, voidReason = prepared.voidReason,
                receivedByName = prepared.receivedByName, receivedByUserId = prepared.receivedByUserId,
                receivedSessionUuid = prepared.receivedSessionUuid, receivedByCloudId = prepared.receivedByCloudId,
                updatedAt = prepared.updatedAt, deletedAt = prepared.deletedAt, version = old.version + 1
            )
            paymentsDao.update(updated)
            outboxRepository.enqueueObject("payments", "update", updated.localUuid, updated, baseObject = old)
            // Refresh both sides if the payment was moved; never add a second payment.
            setOfNotNull(old.bookingLocalId, prepared.bookingLocalId).forEach {
                bookingsRepository.refreshFinancialCache(it)
            }
        }
    }

    override suspend fun void(id: Long, voidedBy: String, voidReason: String) {
        // Dart payment_void_service.dart l.64-223 — the full void contract:
        // 1) a payment_voids audit record, 2) the payment row flip
        // (isVoided + version+1 + isImmutable), 3) outbox entries for both so
        // the void propagates to the cloud and other devices.
        //
        // ✅ تدقيق المزامنة (2026-12-13): كانت هذه الكتابات الست (قراءة/تحديث
        // bookingUuid، إدراج سجل الإلغاء، enqueue الإلغاء، قلب حالة الدفعة،
        // تحديث bookingUuid الثاني، enqueue التحديث) متسلسلة بلا معاملة واحدة
        // — انهيار التطبيق بين أي خطوتين (مثلاً بعد voidPayment وقبل الـ
        // enqueue الثاني) يترك الدفعة ملغاة محلياً بلا أي أثر في outbox، فلا
        // يصل الإلغاء إلى D1 أبداً وتتباعد الأجهزة صامتاً. الآن كل الكتابات
        // داخل db.withTransaction واحدة: إما تكتمل جميعاً أو لا شيء منها.
        db.withTransaction {
            val nowMillis = System.currentTimeMillis()
            val now = SyncEpochs.nowSeconds()
            val originalEntity = paymentsDao.getById(id) ?: return@withTransaction
            // Idempotency: repeated cancellation requests must not create
            // duplicate audit rows or duplicate outbox operations.
            if (originalEntity.isVoided) return@withTransaction
            val entity = withBookingUuid(originalEntity)
            if (entity != originalEntity) paymentsDao.update(entity)
            val domain = entity.toDomain()
            val voidRecord = PaymentVoid(
                originalPaymentUuid = domain.localUuid,
                originalPaymentId = domain.id,
                bookingUuid = entity.bookingUuidCache ?: "",
                voidedAmount = kotlin.math.round(domain.amount).toLong(),
                // أعمدة العقد على السلك (D1 payment_voids): payment_uuid مفتاح
                // الدفعة الأصلية العابر للأجهزة، وoriginal_amount قيمتها لحظة
                // الإلغاء — بلا هما يفقد تدقيق الإلغاء مرجعيه المستقرين.
                paymentUuid = domain.localUuid,
                originalAmount = domain.amount,
                voidReason = voidReason,
                voidedBy = voidedBy,
                voidedAt = now,
                voidedAtIso = HotelTimeEngine.formatIso(nowMillis),
                hotelDayKey = domain.hotelDayKey ?: HotelTimeEngine.currentHotelDayKey(),
                localUuid = UUID.randomUUID().toString()
            )
            // نظير Dart (`payment_void_service.dart` l.132-152): سجل الإلغاء نفسه
            // يُختم `createdAt/updatedAt/lastModified = nowEpoch` — كان `toEntity()`
            // يكتبها أصفاراً (نموذج المجال بلا حقول مزامنة).
            paymentVoidsDao.insert(
                voidRecord.toEntity().copy(
                    createdAt = now,
                    updatedAt = now,
                    lastModified = now,
                    lastModifiedEpoch = now
                )
            )
            outboxRepository.enqueueObject("payment_voids", "insert", voidRecord.localUuid, voidRecord)
            paymentsDao.voidPayment(id, voidedAt = now, voidedBy = voidedBy, voidReason = voidReason, updatedAt = now, lastModified = now)
            val voidedEntity = requireNotNull(paymentsDao.getById(id))
            val linkedEntity = withBookingUuid(voidedEntity)
            if (linkedEntity != voidedEntity) paymentsDao.update(linkedEntity)
            outboxRepository.enqueueObject("payments", "update", linkedEntity.localUuid, linkedEntity)
            if (domain.amount > 0 && !domain.isPendingBalance && entity.bookingLocalId != null) {
                reverseAutoRemainingDebtAllocation(
                    bookingId = entity.bookingLocalId,
                    bookingUuid = entity.bookingUuidCache?.ifBlank { null },
                    amount = domain.amount,
                    now = now
                )
            }
            entity.bookingLocalId?.let { bookingsRepository.refreshFinancialCache(it) }

        }
    }

    override suspend fun getByBookingOnce(bookingId: Long): List<Payment> =
        paymentsDao.getByBooking(bookingId).firstOrNull()?.map { it.toDomain() } ?: emptyList()

    override suspend fun getAllIncludingVoidedOnce(): List<Payment> =
        paymentsDao.getAllIncludingVoided().map { it.toDomain() }

    override fun getAllIncludingVoided(): Flow<List<Payment>> =
        paymentsDao.watchAllIncludingVoided().map { entities -> entities.map { it.toDomain() } }

    override suspend fun listFilteredByHotelDay(
        fromHotelDay: String?,
        toHotelDay: String?,
        roomNumber: String?,
        excludeVoided: Boolean,
        excludePendingBalance: Boolean
    ): List<Payment> {
        // Legacy payment_date can belong to the requested hotel day from the
        // prior date at 14:01 through the following date before 14:01. Fetch
        // a bounded superset, then resolve exact hotel-day keys below.
        val toExclusive = HotelTimeEngine.shiftCalendarDateKey(toHotelDay, 2)
        val candidates = paymentsDao.listFilteredByHotelDay(
            fromHotelDay = fromHotelDay,
            toHotelDay = toHotelDay,
            toHotelDayExclusive = toExclusive,
            roomNumber = roomNumber,
            excludeVoided = excludeVoided,
            excludePendingBalance = excludePendingBalance
        ).map { it.toDomain() }
        return candidates.filter { payment ->
            val key = HotelTimeEngine.resolvePaymentHotelDayKey(payment.hotelDayKey, payment.paymentDate)
                ?: return@filter false
            (fromHotelDay == null || key >= fromHotelDay) &&
                (toHotelDay == null || key <= toHotelDay)
        }
    }

    override suspend fun softDelete(id: Long, voidReason: String) {
        // Dart `paymentsRepo.delete(id, voidReason)` — لا حذف نهائياً:
        // «الحذف» هو إلغاء (void) يختم voidedBy/voidReason ويبقي الأثر
        // قابلاً للتدقيق، وببوابة canVoidPayments (مفتاح payments.void
        // الصريح أو الدور الإداري القديم أو المدير/all).
        val user = userSessionManager.currentUser.value
        if (user?.canVoidPayments != true) {
            throw IllegalStateException("ليست لديك صلاحية إلغاء دفعة — راجع مدير النظام")
        }
        if (paymentsDao.getById(id) == null) return
        // void owns one transaction for the payment, audit row, cache rebuild,
        // and both outbox events.
        void(id, voidedBy = user.name, voidReason = voidReason)
    }

    override fun watchTotalByHotelDayKey(hotelDayKey: String): Flow<Double> =
        paymentsDao.watchTotalByHotelDayKey(hotelDayKey, "$hotelDayKey%")

    override fun watchTotalByCurrentPaymentSession(): Flow<Double> {
        val userId = PaymentSessionContext.userId ?: return flowOf(0.0)
        val sessionUuid = PaymentSessionContext.sessionUuid ?: return flowOf(0.0)
        return paymentsDao.watchTotalByCurrentPaymentSession(userId, sessionUuid)
    }

    override fun watchPaymentUserHotelDaySummaries(
        hotelDayKey: String,
        excludedUserId: Long?,
        excludedUserName: String?,
        excludedUserCloudId: String?
    ): Flow<List<PaymentUserHotelDaySummary>> =
        paymentsDao
            .watchPaymentUserHotelDaySummaries(
                hotelDayKey = hotelDayKey,
                hotelDayKeyPrefix = "$hotelDayKey%",
                excludedUserId = excludedUserId,
                excludedUserName = excludedUserName,
                excludedCloudId = excludedUserCloudId
            )
            .map { rows ->
                rows.map { row ->
                    PaymentUserHotelDaySummary(
                        userId = row.userId,
                        userName = row.userName ?: "مستخدم غير معروف",
                        totalAmount = row.totalAmount ?: 0.0,
                        paymentCount = row.paymentCount
                    )
                }
            }

    private suspend fun withBookingUuid(
        entity: com.marina.marina.data.local.entity.PaymentEntity
    ): com.marina.marina.data.local.entity.PaymentEntity {
        if (!entity.bookingUuidCache.isNullOrBlank() || entity.bookingLocalId == null) return entity
        val booking = db.bookingsDao().getById(entity.bookingLocalId) ?: return entity
        return entity.copy(
            bookingUuidCache = booking.localUuid,
            serverBookingId = entity.serverBookingId ?: booking.serverBookingId
        )
    }
}
