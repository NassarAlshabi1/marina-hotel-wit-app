package com.marina.marina.data.repository

import androidx.room.withTransaction
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.dao.PaymentVoidsDao
import com.marina.marina.data.local.dao.PaymentsDao
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.data.mapper.toEntity
import com.marina.marina.domain.model.Debt
import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.model.PaymentUserHotelDaySummary
import com.marina.marina.domain.model.PaymentVoid
import com.marina.marina.domain.model.isBookingRemainingDebt
import com.marina.marina.domain.model.isVoidedOrMarked
import com.marina.marina.domain.model.paymentUserHotelDaySummaries
import com.marina.marina.domain.repository.PaymentsRepository
import com.marina.marina.domain.session.PaymentSessionContext
import com.marina.marina.domain.session.UserSessionManager
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.data.sync.SyncEpochs
import java.util.UUID
import javax.inject.Inject
import javax.inject.Singleton
import kotlinx.coroutines.flow.Flow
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

    override fun watchByHotelDay(hotelDayKey: String): Flow<List<Payment>> =
        paymentsDao.watchByHotelDayCandidates(hotelDayKey).map { entities ->
            entities.map { it.toDomain() }.filter {
                !it.isVoidedOrMarked && !it.isPendingBalance &&
                    HotelTimeEngine.resolvePaymentHotelDayKey(it.hotelDayKey, it.paymentDate) == hotelDayKey
            }
        }

    override fun getByBooking(bookingId: Long): Flow<List<Payment>> =
        paymentsDao.getByBooking(bookingId).map { entities -> entities.map { it.toDomain() } }

    override fun getByBookingOrUuid(bookingId: Long, bookingUuid: String?): Flow<List<Payment>> =
        paymentsDao.getByBookingOrUuid(bookingId, bookingUuid)
            .map { entities -> entities.map { it.toDomain() } }

    override suspend fun insert(payment: Payment): Long {
        val prepared = preparePayment(payment)
        // إعادة إدراج بنفس UUID (نقرة مزدوجة/إعادة محاولة): إعادة
        // آمنة تعيد الصف القائم بلا دفعة ثانية ولا توزيع سداد مكرر —
        // مع ABORT لا محو صامت للأصلية.
        // ✅ (مراجعة 2026-12-30) الفحص داخل المعاملة وعلى الهوية المحلولة
        // (prepared.localUuid): خارجه كان سباقاً — إدراجان متزامنان بنفس
        // الهوية يجتازان الفحص معاً فيرمي الخاسر SQLiteConstraintException
        // بدل إعادة الصف القائم.
        return db.withTransaction {
            prepared.localUuid.trim().takeIf { it.isNotEmpty() }?.let { uuid ->
                paymentsDao.getByLocalUuid(uuid)?.let { existing ->
                    check(existing.deletedAt == null) { "دفعة بنفس الهوية محذوفة سابقاً" }
                    return@withTransaction existing.id
                }
            }
            insertPreparedInTransaction(prepared)
        }
    }

    /**
     * سداد دين من شاشة الديون ذرياً: إنشاء دفعة مرتبطة بالدين
     * ([Payment.linkedDebtUuid]) وتحديث الدين وكاش الحجز في معاملة
     * واحدة — فلا ينقطع السداد عن الحجز والصندوق، ولا يبقى دين مسدد
     * بلا دفعة (أو دفعة بلا سداد) عند أي فشل. يُعاد قراءة الدين داخل
     * المعاملة ويُتحقق من المبلغ مقابل متبقيه الحالي لا نسخة الواجهة.
     */
    suspend fun settleDebtWithPayment(
        debt: Debt,
        amount: Double,
        paymentDate: String,
        debtNote: String?,
        paymentNotes: String?,
        // ✅ (مراجعة 2026-12-30) هوية ثابتة من الـViewModel عبر إعادات المحاولة:
        // بلاها كانت كل إعادة محاولة بعد ضياع حدث النجاح تُنشئ دفعة سداد
        // ثانية (الطريق هذا كان يستدعي insertPreparedInTransaction مباشرة
        // فلا يمرّ بفحص التكرار في insert).
        paymentLocalUuid: String = ""
    ): Long {
        val wholeAmount = wholeRiyals(amount)
        require(wholeAmount > 0) { "مبلغ سداد الدين غير صالح" }
        val payment = preparePayment(
            Payment(
                bookingLocalId = debt.bookingLocalId,
                bookingUuidCache = debt.bookingUuidCache,
                amount = wholeAmount,
                paymentDate = paymentDate,
                paymentMethod = "نقدي",
                revenueType = "room",
                notes = paymentNotes,
                linkedDebtUuid = debt.localUuid.ifBlank { debt.debtUuid },
                localUuid = paymentLocalUuid
            )
        )
        return db.withTransaction {
            payment.localUuid.trim().takeIf { it.isNotEmpty() }?.let { uuid ->
                paymentsDao.getByLocalUuid(uuid)?.let { settled -> return@withTransaction settled.id }
            }
            val entity = findDebtEntity(debt.id, payment.linkedDebtUuid)
                ?: throw IllegalStateException("الدين غير موجود")
            check(entity.deletedAt == null) { "الدين محذوف" }
            val fresh = entity.toDomain()
            require(wholeAmount <= wholeRiyals(fresh.remainingAmount)) {
                "المبلغ يتجاوز متبقي الدين (${wholeRiyals(fresh.remainingAmount).toLong()})"
            }
            insertPreparedInTransaction(
                payment,
                linkedDebt = entity,
                linkedAppliedAmount = wholeAmount,
                debtNote = debtNote,
                debtPaymentDate = payment.hotelDayKey?.trim()?.takeIf { it.isNotEmpty() }
                    ?: HotelTimeEngine.computeHotelDayKey(paymentDate)
                    ?: HotelTimeEngine.currentHotelDayKey()
            )
        }
    }

    /** ريالات كاملة فقط (قيد المالك: لا كسور عشرية) — قصّ نحو الصفر. */
    private fun wholeRiyals(value: Double): Double = CurrencyFormatter.truncate(value)

    /** ختم جلسة/هوية/يوم فندقي — عقد Dart `PaymentsRepository.create`. */
    private fun preparePayment(payment: Payment): Payment {
        val nowMillis = System.currentTimeMillis()
        val now = SyncEpochs.nowSeconds()
        // Session stamping — ported from the Flutter `PaymentsRepository.create`
        // contract: a payment requires an active user session and is attributed
        // to it (received_by_user_id / received_by_name / received_session_uuid /
        // received_by_cloud_id). This attribution is what feeds the Dashboard
        // "My shift receipts" and "Other users' receipts" cards.
        return payment.copy(
            amount = wholeRiyals(payment.amount),
            localUuid = payment.localUuid.ifBlank { UUID.randomUUID().toString() },
            paymentDate = payment.paymentDate.ifBlank { HotelTimeEngine.formatIso(nowMillis) },
            // computeHotelDayKey لا parseDate+hotelDayKey: التاريخ بلا وقت
            // يدل على يومه نفسه (يُثبَّت عند حدّ 14:01)، بينما تحليله
            // منتصفَ ليلٍ كان يرمي الدفعة لليوم الفندقي السابق.
            hotelDayKey = payment.hotelDayKey?.trim()?.takeIf { it.isNotEmpty() }
                ?: HotelTimeEngine.computeHotelDayKey(payment.paymentDate)
                ?: HotelTimeEngine.currentHotelDayKey(),
            receivedByUserId = payment.receivedByUserId ?: PaymentSessionContext.userId,
            receivedByName = payment.receivedByName ?: PaymentSessionContext.userName,
            receivedByUserUuid = payment.receivedByUserUuid ?: PaymentSessionContext.cloudUserId,
            receivedSessionUuid = payment.receivedSessionUuid ?: PaymentSessionContext.sessionUuid,
            receivedByCloudId = payment.receivedByCloudId ?: PaymentSessionContext.cloudUserId,
            createdAt = if (payment.createdAt == 0L) now else payment.createdAt,
            updatedAt = now
        )
    }

    /**
     * جسم الإدراج داخل معاملة قائمة: ربط الحجز (محلي أو UUID أو عبر
     * الدين المرتبط)، إدراج + outbox، توزيع السداد، ثم تحديث كاش
     * الحجز — كان الإدراج يترك الكاش قديماً حتى إعادة حساب لاحقة.
     *
     * دفعة مرتبطة بدين ([Payment.linkedDebtUuid]) تُطبَّق على دينها
     * فقط وتُستثنى من التوزيع التلقائي على الديون التلقائية، وإلا
     * سُدّد المبلغ مرتين (مرة يدوياً ومرة بالتوزيع).
     */
    private suspend fun insertPreparedInTransaction(
        prepared: Payment,
        linkedDebt: com.marina.marina.data.local.entity.DebtEntity? = null,
        linkedAppliedAmount: Double? = null,
        debtNote: String? = null,
        debtPaymentDate: String? = null
    ): Long {
        val now = prepared.updatedAt
        val debtEntity = linkedDebt ?: prepared.linkedDebtUuid
            ?.takeIf { it.isNotBlank() }
            ?.let { findDebtEntity(0L, it) }
        val booking = prepared.bookingLocalId?.let { db.bookingsDao().getById(it) }
            ?: prepared.bookingUuidCache?.takeIf { it.isNotBlank() }
                ?.let { db.bookingsDao().getByLocalUuid(it) }
            ?: debtEntity?.bookingLocalId?.let { db.bookingsDao().getById(it) }
            ?: debtEntity?.bookingUuidCache?.takeIf { it.isNotBlank() }
                ?.let { db.bookingsDao().getByLocalUuid(it) }
        val entity = prepared.toEntity().copy(
            lastModified = now,
            lastModifiedEpoch = now,
            bookingLocalId = booking?.id ?: prepared.bookingLocalId,
            bookingUuidCache = booking?.localUuid?.takeIf { it.isNotBlank() }
                ?: prepared.bookingUuidCache?.takeIf { it.isNotBlank() }
                ?: debtEntity?.bookingUuidCache,
            serverBookingId = booking?.serverBookingId,
            roomNumber = prepared.roomNumber?.takeIf { it.isNotBlank() } ?: booking?.roomNumber
        )
        val id = paymentsDao.insert(entity)
        outboxRepository.enqueueObject("payments", "insert", entity.localUuid, entity)
        if (prepared.amount > 0 && !prepared.isPendingBalance) {
            when {
                debtEntity != null -> applyToLinkedDebt(
                    entity = debtEntity,
                    applied = linkedAppliedAmount
                        ?: minOf(prepared.amount, debtEntity.toDomain().remainingAmount),
                    debtNote = debtNote,
                    paymentDate = debtPaymentDate ?: HotelTimeEngine.currentHotelDayKey(),
                    now = now
                )
                // ربط السداد: دفعة موجبة على حجز له دين تلقائي من متبقٍّ
                // تُوزَّع على الدين (الأقدم أولاً) داخل المعاملة نفسها —
                // يُغلق الدين عند اكتمال السداد فلا تحصيل مزدوج لاحقاً.
                // مرتبطة بدين غير موجود محلياً: لا توزيع تلقائي أيضاً.
                prepared.linkedDebtUuid.isNullOrBlank() && booking != null ->
                    allocateToAutoRemainingDebts(
                        bookingId = booking.id,
                        bookingUuid = booking.localUuid.ifBlank { null },
                        amount = prepared.amount,
                        now = now
                    )
            }
        }
        // تحديث كاش الحجز بعد الإدراج والتوزيع داخل المعاملة نفسها.
        booking?.let { bookingsRepository.refreshFinancialCache(it.id) }
        // رد نقدي (دفعة سالبة) يعيد متبقياً: مصالحة الدين داخل
        // المعاملة نفسها بالمتبقي الطازج من الكاش المعاد حسابه،
        // بلا فتح دين مسدد (العكس الصريح وحده يفتحه).
        if (prepared.amount < 0 && booking != null) {
            val freshBooking = db.bookingsDao().getById(booking.id)
            if (freshBooking != null) {
                DebtReconciliation.reconcileBookingRemaining(
                    db = db,
                    outboxRepository = outboxRepository,
                    bookingId = booking.id,
                    bookingUuid = booking.localUuid.ifBlank { null },
                    bookingRemaining = freshBooking.remainingBalanceCached
                )
            }
        }
        return id
    }

    /** دين بهويته العابرة: local_uuid أولاً، وإلا debt_uuid بين ديون الحجز/الكل. */
    private suspend fun findDebtEntity(
        debtId: Long,
        linkedDebtUuid: String?
    ): com.marina.marina.data.local.entity.DebtEntity? {
        if (debtId > 0) db.debtsDao().getById(debtId)?.let { return it }
        val uuid = linkedDebtUuid?.takeIf { it.isNotBlank() } ?: return null
        db.debtsDao().getByLocalUuid(uuid)?.let { return it }
        return db.debtsDao().getByDebtUuid(uuid)
    }

    /** تطبيق مبلغ سداد على دينه المرتبط وحده (لا توزيع تلقائي). */
    private suspend fun applyToLinkedDebt(
        entity: com.marina.marina.data.local.entity.DebtEntity,
        applied: Double,
        debtNote: String?,
        paymentDate: String,
        now: Long
    ) {
        val wholeApplied = wholeRiyals(applied)
        if (wholeApplied <= 0) return
        val debt = entity.toDomain()
        val newPaid = wholeRiyals(debt.paidAmount) + wholeApplied
        val newRemaining = wholeRiyals(debt.remainingAmount - wholeApplied).coerceAtLeast(0.0)
        val settled = newRemaining <= 0
        val updatedEntity = entity.copy(
            paidAmount = newPaid,
            remainingAmount = newRemaining,
            isSettled = if (settled) 1 else 0,
            paymentDate = paymentDate,
            note = debtNote ?: entity.note,
            updatedAt = now,
            lastModified = now,
            lastModifiedEpoch = now,
            version = entity.version + 1
        )
        db.debtsDao().update(updatedEntity)
        outboxRepository.enqueueObject(
            "debts", "update", updatedEntity.localUuid, updatedEntity.toDomain(),
            baseObject = entity
        )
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
            if (!debt.isBookingRemainingDebt || debt.isSettled || debt.remainingAmount <= 0) continue
            val applied = wholeRiyals(minOf(left, debt.remainingAmount))
            if (applied <= 0) continue
            val newRemaining = wholeRiyals(debt.remainingAmount - applied)
            val newPaid = wholeRiyals(debt.paidAmount) + applied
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
     * عكس سداد دفعة عند إلغائها — الجزء المطبق منها فقط:
     * يُعاد بناء التوزيع FIFO من الدفعات الفعّالة وحدها (الملغاة/
     * المحذوفة/المعلقة مستبعدة، عدا الدفعة الهدف نفسها) بترتيب
     * الإدراج: المرتبطة تستهلك سعة دينها، وغير المرتبطة توزَّع
     * على ديون متبقي الحجز الأقدم فالأقدم. سعة كل دين هي مدفوعه
     * الحالي ([Debt.paidAmount] بريالات كاملة لا يقل عن صفر) لا
     * إجماليه: دينان 10,000+10,000 سدّدتهما دفعتان غير مرتبطتين
     * بالترتيب، إلغاء الأولى يفتح الأول (مدفوعه صفر) وإلغاء
     * الثانية بعدها يجب أن يعكس من الثاني وحده — بسعة الإجمالي
     * كانت إعادة البناء تنسب الثانية للأول المفتوح فيُحصر العكس
     * بمدفوعه الصفري ويبقى الثاني مسدداً خطأً. ودين 10,000 أُلغيت
     * دفعته ثم سُدّد بثانية وأُلغيت الثانية يُعاد فتحه كاملاً،
     * وسدادان 6,000+6,000 على 10,000 (مدفوعه 10,000) إلغاء
     * الثاني يعكس 4,000 المطبقة فقط فيبقى المتبقي 4,000 لا 6,000.
     */
    private suspend fun reverseDebtAllocation(
        payment: com.marina.marina.data.local.entity.PaymentEntity,
        now: Long
    ) {
        val linkedUuid = payment.linkedDebtUuid?.takeIf { it.isNotBlank() }
        val linkedEntity = linkedUuid?.let { findDebtEntity(0L, it) }
        val booking = payment.bookingLocalId?.let { db.bookingsDao().getById(it) }
            ?: payment.bookingUuidCache?.takeIf { it.isNotBlank() }
                ?.let { db.bookingsDao().getByLocalUuid(it) }
            ?: linkedEntity?.bookingLocalId?.let { db.bookingsDao().getById(it) }
            ?: linkedEntity?.bookingUuidCache?.takeIf { it.isNotBlank() }
                ?.let { db.bookingsDao().getByLocalUuid(it) }
        val debtEntities = when {
            booking != null -> db.debtsDao().getByBookingOrUuidOnce(
                booking.id, booking.localUuid.ifBlank { null }
            )
            linkedEntity != null -> listOf(linkedEntity)
            else -> return
        }
        val debts = debtEntities.map { it.toDomain() }.filter { debt ->
            debt.isBookingRemainingDebt || debt.id == linkedEntity?.id
        }
        if (debts.isEmpty()) return
        val capacity = debts.associate {
            it.id to wholeRiyals(it.paidAmount).coerceAtLeast(0.0)
        }.toMutableMap()
        val targetShares = mutableMapOf<Long, Double>()
        val rows = when {
            booking != null -> paymentsDao.getByBookingOrUuidOnce(
                booking.id, booking.localUuid.ifBlank { null }
            )
            else -> paymentsDao.getAllIncludingVoided()
                .filter { it.linkedDebtUuid == linkedUuid }
        }
        val payments = rows
            .filter { row ->
                row.amount > 0 && !row.isPendingBalance &&
                    (row.id == payment.id ||
                        (!row.toDomain().isVoidedOrMarked &&
                            row.deletedAt == null))
            }
            .sortedWith(compareBy({ it.createdAt }, { it.paymentDate }, { it.localUuid }, { it.id }))
        for (row in payments) {
            var left = wholeRiyals(row.amount)
            val rowLinked = row.linkedDebtUuid?.takeIf { it.isNotBlank() }
            if (rowLinked != null) {
                val target = debts.firstOrNull {
                    it.localUuid == rowLinked || it.debtUuid == rowLinked
                } ?: continue
                val applied = minOf(left, capacity[target.id] ?: 0.0)
                capacity[target.id] = (capacity[target.id] ?: 0.0) - applied
                if (row.id == payment.id && applied > 0) {
                    targetShares[target.id] =
                        (targetShares[target.id] ?: 0.0) + applied
                }
                continue
            }
            for (debt in debts) {
                if (left <= 0) break
                if (!debt.isBookingRemainingDebt) continue
                // دين أُنشئ بعد إدراج الدفعة لم يكن موجوداً عند توزيعها.
                if (debt.createdAt > 0 && row.createdAt > 0 &&
                    debt.createdAt > row.createdAt
                ) continue
                val applied = minOf(left, capacity[debt.id] ?: 0.0)
                if (applied <= 0) continue
                capacity[debt.id] = (capacity[debt.id] ?: 0.0) - applied
                if (row.id == payment.id) {
                    targetShares[debt.id] =
                        (targetShares[debt.id] ?: 0.0) + applied
                }
                left -= applied
            }
        }
        val byId = debtEntities.associateBy { it.id }
        for ((debtId, share) in targetShares) {
            byId[debtId]?.let { reverseFromDebt(it, share, now) }
        }
    }

    /** إعادة فتح دين صراحة بعكس دفعة، بسقف مدفوعه وإجماليه. */
    private suspend fun reverseFromDebt(
        entity: com.marina.marina.data.local.entity.DebtEntity,
        amount: Double,
        now: Long
    ) {
        val debt = entity.toDomain()
        val reversed = wholeRiyals(minOf(amount, debt.paidAmount))
        if (reversed <= 0) return
        val newPaid = wholeRiyals(debt.paidAmount) - reversed
        val total = wholeRiyals(debt.totalAmount)
        val newRemaining = (wholeRiyals(debt.remainingAmount) + reversed)
            .let { if (total > 0) minOf(it, total - newPaid) else it }
            .coerceAtLeast(0.0)
        val today = HotelTimeEngine.currentHotelDayKey()
        val uuid = entity.localUuid.ifBlank { UUID.randomUUID().toString() }
        db.debtsDao().updateSettlement(
            id = debt.id,
            paidAmount = newPaid,
            remainingAmount = newRemaining,
            isSettled = 0,
            paymentDate = today,
            updatedAt = now,
            lastModified = now
        )
        if (uuid != entity.localUuid) {
            db.debtsDao().update(
                entity.copy(
                    localUuid = uuid, paidAmount = newPaid,
                    remainingAmount = newRemaining, isSettled = 0,
                    paymentDate = today, updatedAt = now,
                    lastModified = now
                )
            )
        }
        val updated = debt.copy(
            localUuid = uuid,
            paidAmount = newPaid,
            remainingAmount = newRemaining,
            isSettled = false,
            paymentDate = today,
            updatedAt = now
        )
        outboxRepository.enqueueObject("debts", "update", uuid, updated, baseObject = entity)
    }

    override suspend fun update(payment: Payment) {
        db.withTransaction {
            val old = requireNotNull(paymentsDao.getById(payment.id)) { "الدفعة غير موجودة" }
            val incomingUuid = payment.bookingUuidCache?.trim()?.takeIf { it.isNotEmpty() }
            val oldUuid = old.bookingUuidCache?.trim()?.takeIf { it.isNotEmpty() }
            val moved = when {
                payment.bookingLocalId != null -> old.bookingLocalId != payment.bookingLocalId
                incomingUuid != null -> oldUuid == null ||
                    oldUuid.replace("-", "").lowercase() != incomingUuid.replace("-", "").lowercase()
                else -> false
            }
            val newBooking = if (moved) {
                when {
                    payment.bookingLocalId != null ->
                        requireNotNull(db.bookingsDao().getById(payment.bookingLocalId)) { "الحجز غير موجود" }
                    incomingUuid != null ->
                        requireNotNull(db.bookingsDao().getByLocalUuid(incomingUuid)) { "الحجز غير موجود" }
                    else -> null
                }
            } else null
            val linkedBooking = if (moved) newBooking else {
                payment.bookingLocalId?.let { db.bookingsDao().getById(it) }
                    ?: old.bookingLocalId?.let { db.bookingsDao().getById(it) }
                    ?: (incomingUuid ?: oldUuid)?.let { db.bookingsDao().getByLocalUuid(it) }
            }
            val resolvedBookingLocalId = when {
                moved -> newBooking?.id
                else -> payment.bookingLocalId ?: old.bookingLocalId ?: linkedBooking?.id
            }
            val nowSeconds = SyncEpochs.nowSeconds()
            val prepared = payment.copy(amount = wholeRiyals(payment.amount),
                localUuid = old.localUuid, serverId = old.serverId,
                createdAt = old.createdAt, updatedAt = nowSeconds)
            if (old.isVoided) check(prepared.isVoided) { "لا يمكن فك إبطال دفعة ملغاة" }
            // Keep fields absent from the domain model (UUID caches, audit and sync metadata).
            val incomingKey = prepared.hotelDayKey?.trim()?.takeIf { it.isNotEmpty() }
            val dateChanged = prepared.paymentDate.trim() != old.paymentDate.trim()
            val resolvedHotelDayKey = when {
                incomingKey != null && (!dateChanged || incomingKey != old.hotelDayKey?.trim()) -> incomingKey
                else -> HotelTimeEngine.computeHotelDayKey(prepared.paymentDate)
                    ?: old.hotelDayKey?.trim()?.takeIf { it.isNotEmpty() }
                    ?: HotelTimeEngine.currentHotelDayKey()
            }
            val updated = old.copy(
                lastModified = nowSeconds,
                lastModifiedEpoch = nowSeconds,
                bookingLocalId = resolvedBookingLocalId, roomNumber = prepared.roomNumber,
                bookingUuidCache = if (moved) newBooking?.localUuid
                    else old.bookingUuidCache?.takeIf { it.isNotBlank() } ?: linkedBooking?.localUuid,
                serverBookingId = if (moved) newBooking?.serverBookingId
                    else old.serverBookingId ?: linkedBooking?.serverBookingId,
                amount = prepared.amount, paymentDate = prepared.paymentDate,
                paymentMethod = prepared.paymentMethod, revenueType = prepared.revenueType,
                notes = prepared.notes, referenceNumber = prepared.referenceNumber,
                hotelDayKey = resolvedHotelDayKey, isPendingBalance = prepared.isPendingBalance,
                isVoided = prepared.isVoided, voidedAt = prepared.voidedAt,
                voidedBy = prepared.voidedBy, voidReason = prepared.voidReason,
                receivedByName = prepared.receivedByName, receivedByUserId = prepared.receivedByUserId,
                receivedSessionUuid = prepared.receivedSessionUuid, receivedByCloudId = prepared.receivedByCloudId,
                updatedAt = prepared.updatedAt, deletedAt = prepared.deletedAt, version = old.version + 1
            )
            paymentsDao.update(updated)
            outboxRepository.enqueueObject("payments", "update", updated.localUuid, updated, baseObject = old)
            // Refresh both sides if the payment was moved; never add a second payment.
            setOfNotNull(old.bookingLocalId, updated.bookingLocalId, newBooking?.id, linkedBooking?.id).forEach {
                bookingsRepository.refreshFinancialCache(it)
            }
        }
    }

    override suspend fun void(id: Long, voidedBy: String, voidReason: String) =
        voidInternal(id, voidedBy, voidReason, allowPendingResolution = false)

    private suspend fun voidInternal(
        id: Long, voidedBy: String, voidReason: String,
        allowPendingResolution: Boolean,
        // نظير Dart payment_void_service.dart l.76: حذف حجز/ضيف
        // كاملاً يلغي دفعاته مهما كان يومها الفندقي.
        allowOutsideCurrentHotelDayForBookingDeletion: Boolean = false
    ) {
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
            // المعلقة الإرثية مستبعدة حتى تُحسم يدوياً (قرار المالك
            // 2026-12-18) — لا تُلغى كدفعة محتسبة ولا تدخل الرصيد.
            // حذف الحجز الكامل حسمٌ نهائي لها مع حجزها، فلا تبقى
            // معلّقة على حجز محذوف بلا سبيل لحسمها.
            if (originalEntity.isPendingBalance && !allowPendingResolution &&
                !allowOutsideCurrentHotelDayForBookingDeletion
            ) {
                throw IllegalStateException("الدفعة المعلقة لا تُلغى — احسمها يدوياً أولاً")
            }
            if (originalEntity.deletedAt != null) return@withTransaction
            // قرار المالك الأحدث 2026-12-18: إلغاء الدفعات لليوم
            // الفندقي الحالي فقط (حدّ 14:01 Asia/Aden)، حتى بصلاحية
            // payments.void. الاستثناءان المسمّيان: حسم المعلّقة
            // الإرثية اليدوي الصريح، وحذف حجز/ضيف كاملاً (نظير Dart).
            val isExplicitPendingResolution =
                originalEntity.isPendingBalance && allowPendingResolution
            if (!isExplicitPendingResolution &&
                !allowOutsideCurrentHotelDayForBookingDeletion
            ) {
                val paymentHotelDay = HotelTimeEngine.resolvePaymentHotelDayKey(
                    originalEntity.hotelDayKey, originalEntity.paymentDate
                )
                if (paymentHotelDay != HotelTimeEngine.currentHotelDayKey()) {
                    throw IllegalStateException(
                        "إلغاء الدفعات مسموح لليوم الفندقي الحالي فقط"
                    )
                }
            }
            val entity = withBookingUuid(originalEntity)
            if (entity != originalEntity) paymentsDao.update(entity)
            val domain = entity.toDomain()
            val voidRecord = PaymentVoid(
                originalPaymentUuid = domain.localUuid,
                originalPaymentId = domain.id,
                bookingUuid = entity.bookingUuidCache ?: "",
                voidedAmount = wholeRiyals(domain.amount).toLong(),
                // أعمدة العقد على السلك (D1 payment_voids): payment_uuid مفتاح
                // الدفعة الأصلية العابر للأجهزة، وoriginal_amount قيمتها لحظة
                // الإلغاء — بلا هما يفقد تدقيق الإلغاء مرجعيه المستقرين.
                paymentUuid = domain.localUuid,
                originalAmount = wholeRiyals(domain.amount),
                voidReason = voidReason,
                voidedBy = voidedBy,
                voidedAt = now,
                voidedAtIso = HotelTimeEngine.formatIso(nowMillis),
                hotelDayKey = domain.hotelDayKey?.trim()?.takeIf { it.isNotEmpty() }
                    ?: HotelTimeEngine.resolvePaymentHotelDayKey(null, domain.paymentDate)
                    ?: HotelTimeEngine.currentHotelDayKey(),
                localUuid = UUID.randomUUID().toString()
            )
            // نظير Dart (`payment_void_service.dart` l.132-152): سجل الإلغاء نفسه
            // يُختم `createdAt/updatedAt/lastModified = nowEpoch` — كان `toEntity()`
            // يكتبها أصفاراً (نموذج المجال بلا حقول مزامنة).
            val voidEntity = voidRecord.toEntity().copy(
                createdAt = now,
                updatedAt = now,
                lastModified = now,
                lastModifiedEpoch = now
            )
            val voidId = paymentVoidsDao.insert(voidEntity)
            // الحمولة الكيان المحفوظ كاملاً (id/version/last_modified...) لا نموذج المجال الناقصها.
            outboxRepository.enqueueObject(
                "payment_voids", "insert", voidEntity.localUuid, voidEntity.copy(id = voidId)
            )
            paymentsDao.voidPayment(id, voidedAt = now, voidedBy = voidedBy, voidReason = voidReason, updatedAt = now, lastModified = now)
            val voidedEntity = requireNotNull(paymentsDao.getById(id))
            val linkedEntity = withBookingUuid(voidedEntity)
            if (linkedEntity != voidedEntity) paymentsDao.update(linkedEntity)
            outboxRepository.enqueueObject("payments", "update", linkedEntity.localUuid, linkedEntity)
            if (domain.amount > 0 && !domain.isPendingBalance) {
                // مرتبطة بدين بلا حجز أيضاً تُعكَس على دينها وحده.
                reverseDebtAllocation(entity, now)
            }
            val bookingId = entity.bookingLocalId
                ?: entity.bookingUuidCache?.takeIf { it.isNotBlank() }
                    ?.let { db.bookingsDao().getByLocalUuid(it)?.id }
            bookingId?.let { bookingsRepository.refreshFinancialCache(it) }

        }
    }

    override suspend fun getByBookingOnce(bookingId: Long): List<Payment> =
        paymentsDao.getByBookingOnce(bookingId).map { it.toDomain() }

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

    override suspend fun confirmPendingBalance(id: Long) {
        // حسم يدوي فقط (قرار المالك 2026-12-18): المعلّقة مستبعدة من
        // كل احتساب حتى يؤكدها مخوّل هنا أو يلغيها بـsoftDelete.
        val user = userSessionManager.currentUser.value
        if (user?.canVoidPayments != true) {
            throw IllegalStateException("ليست لديك صلاحية حسم دفعة معلّقة — راجع مدير النظام")
        }
        db.withTransaction {
            val old = paymentsDao.getById(id) ?: return@withTransaction
            // لا-عمل: ليست معلّقة، أو ملغاة/محذوفة — لا بعث ولا احتساب مزدوج.
            if (!old.isPendingBalance || old.isVoided || old.deletedAt != null) {
                return@withTransaction
            }
            val now = SyncEpochs.nowSeconds()
            val confirmed = old.copy(
                isPendingBalance = false,
                amount = wholeRiyals(old.amount),
                version = old.version + 1,
                updatedAt = now,
                lastModified = now,
                lastModifiedEpoch = now
            )
            paymentsDao.update(confirmed)
            outboxRepository.enqueueObject(
                "payments", "update", confirmed.localUuid, confirmed, baseObject = old
            )
            // من لحظة الحسم تصبح مقبوضاً: توزيع الدين كما عند الإدراج
            // الفعلي، وتحديث كاش الحجز، داخل المعاملة نفسها.
            val booking = confirmed.bookingLocalId?.let { db.bookingsDao().getById(it) }
                ?: confirmed.bookingUuidCache?.takeIf { it.isNotBlank() }
                    ?.let { db.bookingsDao().getByLocalUuid(it) }
            if (confirmed.amount > 0) {
                val debtEntity = confirmed.linkedDebtUuid
                    ?.takeIf { it.isNotBlank() }
                    ?.let { findDebtEntity(0L, it) }
                when {
                    debtEntity != null -> applyToLinkedDebt(
                        entity = debtEntity,
                        applied = minOf(
                            confirmed.amount, debtEntity.toDomain().remainingAmount
                        ),
                        debtNote = null,
                        paymentDate = HotelTimeEngine.currentHotelDayKey(),
                        now = now
                    )
                    confirmed.linkedDebtUuid.isNullOrBlank() && booking != null ->
                        allocateToAutoRemainingDebts(
                            bookingId = booking.id,
                            bookingUuid = booking.localUuid.ifBlank { null },
                            amount = confirmed.amount,
                            now = now
                        )
                }
            }
            booking?.let { bookingsRepository.refreshFinancialCache(it.id) }
        }
    }

    override suspend fun softDelete(
        id: Long,
        voidReason: String,
        allowPendingResolution: Boolean,
        allowOutsideCurrentHotelDayForBookingDeletion: Boolean
    ) {
        // Dart `paymentsRepo.delete(id, voidReason)` — لا حذف نهائياً:
        // «الحذف» هو إلغاء (void) يختم voidedBy/voidReason ويبقي الأثر
        // قابلاً للتدقيق، وببوابة canVoidPayments (مفتاح payments.void
        // الصريح أو الدور الإداري القديم أو المدير/all)، ولليوم الفندقي
        // الحالي فقط عدا الاستثناءين المسمّيين (حارس voidInternal).
        val user = userSessionManager.currentUser.value
        if (user?.canVoidPayments != true) {
            throw IllegalStateException("ليست لديك صلاحية إلغاء دفعة — راجع مدير النظام")
        }
        if (paymentsDao.getById(id) == null) return
        // void owns one transaction for the payment, audit row, cache rebuild,
        // and both outbox events.
        voidInternal(
            id, voidedBy = user.name, voidReason = voidReason,
            allowPendingResolution = allowPendingResolution,
            allowOutsideCurrentHotelDayForBookingDeletion =
                allowOutsideCurrentHotelDayForBookingDeletion
        )
    }

    override fun watchTotalByHotelDayKey(hotelDayKey: String): Flow<Double> =
        // مرشحو اليوم ثم حسم 14:01 حرفياً: مجموع SQL ببادئة التاريخ
        // التقويمي كان يحسب دفعة 09:00 بلا مفتاح في يومها التقويمي
        // ويفقد دفعة صباح اليوم التالي المنتمية لهذا اليوم الفندقي.
        paymentsDao.watchByHotelDayCandidates(hotelDayKey).map { entities ->
            entities.map { it.toDomain() }
                .filter {
                    !it.isVoidedOrMarked && !it.isPendingBalance &&
                        HotelTimeEngine.resolvePaymentHotelDayKey(
                            it.hotelDayKey, it.paymentDate
                        ) == hotelDayKey
                }
                .sumOf { it.amount }
        }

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
        // مرشحو اليوم الفندقي ثم حسم 14:01 حرفياً والتجميع بالـUUID
        // أولاً — الاستعلام القديم اشترط معرفاً رقمياً محلياً فاختفت
        // استلامات مستخدم متزامن معروف بالـUUID/الاسم فقط، وقسّم نفس
        // المستخدم بين الأجهزة، وحسب صفاً إرثياً بتاريخه التقويمي.
        paymentsDao.watchByHotelDayCandidates(hotelDayKey).map { entities ->
            paymentUserHotelDaySummaries(
                payments = entities.map { it.toDomain() },
                hotelDayKey = hotelDayKey,
                excludedUserId = excludedUserId,
                excludedUserName = excludedUserName,
                excludedUserCloudId = excludedUserCloudId
            )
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
