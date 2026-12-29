package com.marina.marina.data.repository

import androidx.room.withTransaction
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.dao.DebtsDao
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.data.mapper.toEntity
import com.marina.marina.domain.model.Debt
import com.marina.marina.domain.model.isAutoRemainingDebt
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
                .filter { it.isAutoRemainingDebt && !it.isSettled && it.remainingAmount > 0 }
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
            val id = debtsDao.insert(prepared.toEntity().copy(lastModified = now, lastModifiedEpoch = now))
            outboxRepository.enqueueObject("debts", "insert", prepared.localUuid, prepared)
            id
        }
    }

    override suspend fun update(debt: Debt) {
        db.withTransaction {
            val now = SyncEpochs.nowSeconds()
            val existing = debtsDao.getById(debt.id)
            val localUuid = debt.localUuid.ifBlank { existing?.localUuid.orEmpty() }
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
            debtsDao.updateSettlement(
                id, paidAmount = paidAmount, remainingAmount = 0.0, isSettled = 1,
                paymentDate = today, updatedAt = now, lastModified = now
            )
            val settled = entity.toDomain().copy(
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
