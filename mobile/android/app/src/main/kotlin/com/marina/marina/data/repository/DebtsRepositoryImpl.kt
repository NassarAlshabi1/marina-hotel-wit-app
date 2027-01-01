package com.marina.marina.data.repository

import androidx.room.withTransaction
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.dao.DebtsDao
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.data.mapper.toEntity
import com.marina.marina.domain.model.Debt
import com.marina.marina.domain.model.isBookingRemainingDebt
import com.marina.marina.domain.repository.DebtFromRemainingResult
import com.marina.marina.domain.repository.DebtsRepository
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.data.sync.SyncEpochs
import java.util.UUID
import javax.inject.Inject
import javax.inject.Singleton
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.map

@Singleton
class DebtsRepositoryImpl @Inject constructor(
    private val debtsDao: DebtsDao,
    private val db: AppDatabase,
    private val outboxRepository: OutboxRepository
) : DebtsRepository {

    override fun getUnsettled(): Flow<List<Debt>> =
        debtsDao.getUnsettled().map { entities -> entities.map { it.toDomain() } }

    override fun getAll(): Flow<List<Debt>> =
        debtsDao.getAll().map { entities -> entities.map { it.toDomain() } }

    override fun getByBooking(bookingId: Long): Flow<List<Debt>> =
        debtsDao.getByBooking(bookingId).map { rows -> rows.map { it.toDomain() } }

    override fun watchByBooking(bookingId: Long): Flow<List<Debt>> =
        debtsDao.watchByBooking(bookingId).map { rows -> rows.map { it.toDomain() } }

    override suspend fun getById(id: Long): Debt? =
        debtsDao.getById(id)?.toDomain()

    override suspend fun getByBookingOnce(bookingId: Long, bookingUuid: String?): List<Debt> =
        debtsDao.getByBookingOrUuidOnce(bookingId, bookingUuid?.ifBlank { null })
            .map { it.toDomain() }

    override suspend fun insertFromRemaining(
        template: Debt,
        bookingRemaining: Double
    ): DebtFromRemainingResult {
        if (bookingRemaining <= 0) return DebtFromRemainingResult(0.0, 0.0)
        return db.withTransaction {
            // فحص التغطية والإدراج في معاملة واحدة: دين تلقائي غير مسدد
            // قائم يغطي المتبقي فلا دين ثانٍ (تحصيل مزدوج)، ونمو
            // المتبقي لاحقاً يُنشأ بالفرق فقط.
            val bookingUuid = template.bookingUuidCache?.ifBlank { null }
                ?: template.bookingLocalId?.let { db.bookingsDao().getById(it)?.localUuid }
                    ?.ifBlank { null }
            val covered = debtsDao
                .getByBookingOrUuidOnce(template.bookingLocalId ?: 0L, bookingUuid)
                .map { it.toDomain() }
                .filter { it.isBookingRemainingDebt && !it.isSettled && it.remainingAmount > 0 }
                .sumOf { it.remainingAmount }
            val delta = bookingRemaining - covered
            if (delta <= 0) {
                return@withTransaction DebtFromRemainingResult(0.0, covered)
            }
            insertInTransaction(
                template.copy(
                    totalAmount = delta,
                    paidAmount = 0.0,
                    remainingAmount = delta,
                    isSettled = false,
                    bookingUuidCache = bookingUuid
                )
            )
            DebtFromRemainingResult(delta, covered)
        }
    }

    override suspend fun insert(debt: Debt): Long {
        return db.withTransaction { insertInTransaction(debt) }
    }

    /** جسم الإدراج المشترك — يُستدعى داخل معاملة قائمة. */
    private suspend fun insertInTransaction(debt: Debt): Long {
        return run {
            val now = SyncEpochs.nowSeconds()
            val localUuid = debt.localUuid.ifBlank { UUID.randomUUID().toString() }
            // مفتاحا الربط العابر للأجهزة (هجرة 0005): booking_uuid_cache من الحجز
            // الأب، وdebt_uuid كونّه هوية الدين نفسها — كلاهما يُملأ عند الكتابة
            // حتى يستقبل الـWorker المفتاح العالمي لا رقم الجهاز المحلي.
            val bookingUuid = debt.bookingLocalId?.let { db.bookingsDao().getById(it)?.localUuid }
                ?.trim()?.takeIf { it.isNotEmpty() }
            val prepared = debt.copy(
                localUuid = localUuid,
                debtUuid = debt.debtUuid?.takeIf { it.isNotBlank() } ?: localUuid,
                // الحجز المرقومي هو مصدر الحقيقة لذكراه: حلّ UUID من الحجز
                // نفسه يغلب ذاكرة المستدعي (كما في المدفوعات) فلا يُخزَّن
                // رقمان لحجزين مختلفين على صف واحد.
                bookingUuidCache = bookingUuid ?: debt.bookingUuidCache?.takeIf { it.isNotBlank() },
                createdAt = if (debt.createdAt == 0L) now else debt.createdAt,
                updatedAt = now
            )
            // ✅ (مراجعة 2026-12-30) إعادة المحاولة بهوية ثابتة (من الـViewModel)
            // تعيد الصف القائم بدل SQLiteConstraintException من الفهرس الفريد.
            debtsDao.getByLocalUuid(prepared.localUuid)?.let { existing ->
                check(existing.deletedAt == null) { "الدين محذوف سابقاً بهذه الهوية؛ لا يمكن إعادة إنشائه" }
                return existing.id
            }
            // عقد منع التكرار في المستودع لا الشاشة: دين يدوي من
            // حجز لا يتجاوز مع القائم المفتوح متبقي الحجز الطازج.
            if (prepared.debtReason.startsWith(
                    com.marina.marina.domain.model
                        .MANUAL_BOOKING_DEBT_REASON_PREFIX
                ) && prepared.bookingLocalId != null
            ) {
                val booking = db.bookingsDao()
                    .getById(prepared.bookingLocalId)
                if (booking != null) {
                    val covered = debtsDao.getByBookingOrUuidOnce(
                        prepared.bookingLocalId,
                        prepared.bookingUuidCache
                    ).map { it.toDomain() }
                        .filter {
                            it.isBookingRemainingDebt && !it.isSettled &&
                                it.remainingAmount > 0
                        }.sumOf { it.remainingAmount }
                    require(
                        covered + prepared.remainingAmount <=
                            booking.remainingBalanceCached + 0.5
                    ) {
                        "دين متبقي الحجز القائم يغطي المتبقي؛ " +
                            "لا دين مكرر فوقه"
                    }
                }
            }
            val id = debtsDao.insert(prepared.toEntity().copy(lastModified = now, lastModifiedEpoch = now))
            outboxRepository.enqueueObject("debts", "insert", prepared.localUuid, prepared)
            id
        }
    }

    override suspend fun update(debt: Debt) {
        db.withTransaction {
            val now = SyncEpochs.nowSeconds()
            val existing = debtsDao.getById(debt.id)
            // دين مسدد لا يُفتح بتحديث عام؛ فتحه عكس صريح لدفعة
            // سداد وحده (reverseFromDebt) مع بقاء سجل دفعاته.
            check(
                existing == null || existing.isSettled != 1 ||
                    debt.isSettled
            ) { "الدين مسدد — لا يُفتح إلا بعكس دفعة سداد صريح" }
            val localUuid = debt.localUuid.ifBlank { existing?.localUuid.orEmpty() }
                .ifBlank { UUID.randomUUID().toString() }
            // @Update يكتب الصف كاملاً — أعمدة UUID التي يحملها الصف الموجود (من
            // السحابة أو كتابة سابقة) يجب أن تُعاد إلى الصف الجديد وإلا محاها التعديل.
            val resolvedBookingUuid = debt.bookingLocalId
                ?.let { db.bookingsDao().getById(it)?.localUuid }
                ?.trim()?.takeIf { it.isNotEmpty() }
            // ✅ (مراجعة 2026-12-30) نقل الدين إلى حجز آخر (تغيّر
            // booking_local_id عن الصف القائم) يعيد حلّ ذاكرة UUID من الحجز
            // الجديد: كانت ذاكرة الصف القديم تغلب فيبقى الرقم على الحجز
            // الجديد والـUUID على القديم فتحاسب الأجهزة الأخرى الحجز الخطأ.
            val bookingChanged = debt.bookingLocalId != null &&
                debt.bookingLocalId != existing?.bookingLocalId
            val bookingUuid = if (bookingChanged) {
                resolvedBookingUuid
            } else {
                debt.bookingUuidCache?.takeIf { it.isNotBlank() }
                    ?: existing?.bookingUuidCache?.takeIf { it.isNotBlank() }
                    ?: resolvedBookingUuid
            }
            val prepared = debt.copy(
                localUuid = localUuid,
                debtUuid = debt.debtUuid?.takeIf { it.isNotBlank() }
                    ?: existing?.debtUuid?.takeIf { it.isNotBlank() }
                    ?: localUuid,
                bookingUuidCache = bookingUuid,
                updatedAt = now
            )
            debtsDao.update(
                prepared.toEntity().copy(
                    localUuid = localUuid,
                    createdAt = if (prepared.createdAt == 0L) (existing?.createdAt ?: now) else prepared.createdAt,
                    lastModified = now,
                    lastModifiedEpoch = now,
                    version = (existing?.version ?: prepared.version) + 1
                )
            )
            outboxRepository.enqueueObject("debts", "update", prepared.localUuid, prepared, baseObject = existing)

        }
    }

    /**
     * Dart settle flow (debts_list l.797-846): isSettled=1, paid=total,
     * remaining=0, paymentDate=today — AND the change syncs to the cloud
     * (repo update + outbox).
     */
    override suspend fun markSettled(id: Long, paidAmount: Double) {
        db.withTransaction {
            val entity = debtsDao.getById(id) ?: return@withTransaction
            val today = HotelTimeEngine.currentHotelDayKey()
            val now = SyncEpochs.nowSeconds()
            val settledUuid = entity.localUuid.ifBlank {
                UUID.randomUUID().toString()
            }
            debtsDao.updateSettlement(
                id, paidAmount = paidAmount, remainingAmount = 0.0, isSettled = 1,
                paymentDate = today, updatedAt = now, lastModified = now
            )
            if (settledUuid != entity.localUuid) {
                debtsDao.update(
                    entity.copy(
                        localUuid = settledUuid, paidAmount = paidAmount,
                        remainingAmount = 0.0, isSettled = 1,
                        paymentDate = today, updatedAt = now,
                        lastModified = now
                    )
                )
            }
            val settled = entity.toDomain().copy(
                localUuid = settledUuid,
                paidAmount = paidAmount,
                remainingAmount = 0.0,
                isSettled = true,
                paymentDate = today,
                updatedAt = now
            )
            outboxRepository.enqueueObject("debts", "update", settled.localUuid, settled, baseObject = entity)

        }
    }

    override suspend fun softDelete(id: Long) {
        db.withTransaction {
            // Dart debts_dao l.169-180 — delete is soft AND syncs to the cloud.
            val now = SyncEpochs.nowSeconds()
            val entity = debtsDao.getById(id) ?: return@withTransaction
            // قبر بلا UUID لا يصل الخادم بهوية: ولّد واحفظ في الصف
            // نفسه داخل المعاملة، كما في حذف الحجز.
            val uuid = entity.localUuid.ifBlank { UUID.randomUUID().toString() }
            debtsDao.softDelete(id, deletedAt = now, updatedAt = now, lastModified = now)
            if (uuid != entity.localUuid) {
                debtsDao.update(
                    entity.copy(
                        localUuid = uuid, deletedAt = now,
                        updatedAt = now, lastModified = now
                    )
                )
            }
            val deleted = entity.toDomain().copy(
                localUuid = uuid, deletedAt = now, updatedAt = now
            )
            outboxRepository.enqueueObject("debts", "delete", uuid, deleted)
        }
    }
}

/**
 * مصالحة دين متبقي الحجز مع المتبقي الطازج داخل معاملة المستدعي
 * (تعديل سعر/مغادرة/رد): دين 40,000 ثم تخفيض 15,000 يصير 25,000
 * بتقليص إجماليه ومتبقيه معاً وبقاء مدفوعه وسجل دفعاته كما هو.
 * دين مسدد لا يُفتح هنا أبداً — فتحه عكس صريح وحده
 * (إلغاء دفعة)؛ عجز بلا دين غير مسدد يُعاد للمستدعي ليقرر
 * إنشاء دين فرق جديد بدل إحياء المسدد.
 */
internal object DebtReconciliation {

    /** @return عجز متبقٍّ لا يغطيه دين غير مسدد (0 عند التغطية). */
    suspend fun reconcileBookingRemaining(
        db: AppDatabase,
        outboxRepository: OutboxRepository,
        bookingId: Long,
        bookingUuid: String?,
        bookingRemaining: Double
    ): Double {
        val target = com.marina.marina.domain.util.CurrencyFormatter
            .truncate(bookingRemaining).coerceAtLeast(0.0)
        val entities = db.debtsDao()
            .getByBookingOrUuidOnce(bookingId, bookingUuid?.ifBlank { null })
        val open = entities.filter { entity ->
            val debt = entity.toDomain()
            debt.isBookingRemainingDebt && !debt.isSettled &&
                debt.remainingAmount > 0
        }
        if (open.isEmpty()) return target
        val covered = open.sumOf {
            com.marina.marina.domain.util.CurrencyFormatter
                .truncate(it.remainingAmount)
        }
        val now = SyncEpochs.nowSeconds()
        if (covered > target) {
            var excess = covered - target
            // التقليص من الأحدث: الأقدم يبقى كما سُدّد جزئياً.
            for (entity in open.asReversed()) {
                if (excess <= 0) break
                val debt = entity.toDomain()
                val remaining = com.marina.marina.domain.util
                    .CurrencyFormatter.truncate(debt.remainingAmount)
                val cut = minOf(excess, remaining)
                if (cut <= 0) continue
                val newRemaining = remaining - cut
                val newTotal = (
                    com.marina.marina.domain.util.CurrencyFormatter
                        .truncate(debt.totalAmount) - cut
                    ).coerceAtLeast(
                        com.marina.marina.domain.util.CurrencyFormatter
                            .truncate(debt.paidAmount)
                    )
                writeDebt(
                    db, outboxRepository, entity,
                    totalAmount = newTotal,
                    paidAmount = com.marina.marina.domain.util
                        .CurrencyFormatter.truncate(debt.paidAmount),
                    remainingAmount = newRemaining,
                    isSettled = newRemaining <= 0,
                    now = now
                )
                excess -= cut
            }
            return 0.0
        }
        if (covered < target) {
            val deficit = target - covered
            val entity = open.last()
            val debt = entity.toDomain()
            writeDebt(
                db, outboxRepository, entity,
                totalAmount = com.marina.marina.domain.util
                    .CurrencyFormatter.truncate(debt.totalAmount) + deficit,
                paidAmount = com.marina.marina.domain.util
                    .CurrencyFormatter.truncate(debt.paidAmount),
                remainingAmount = com.marina.marina.domain.util
                    .CurrencyFormatter.truncate(debt.remainingAmount) + deficit,
                isSettled = false,
                now = now
            )
            return 0.0
        }
        return 0.0
    }

    private suspend fun writeDebt(
        db: AppDatabase,
        outboxRepository: OutboxRepository,
        entity: com.marina.marina.data.local.entity.DebtEntity,
        totalAmount: Double,
        paidAmount: Double,
        remainingAmount: Double,
        isSettled: Boolean,
        now: Long
    ) {
        val uuid = entity.localUuid.ifBlank { UUID.randomUUID().toString() }
        val updated = entity.copy(
            localUuid = uuid,
            totalAmount = totalAmount,
            paidAmount = paidAmount,
            remainingAmount = remainingAmount,
            isSettled = if (isSettled) 1 else 0,
            updatedAt = now,
            lastModified = now,
            lastModifiedEpoch = now,
            version = entity.version + 1
        )
        db.debtsDao().update(updated)
        outboxRepository.enqueueObject(
            "debts", "update", uuid, updated.toDomain(), baseObject = entity
        )
    }
}
