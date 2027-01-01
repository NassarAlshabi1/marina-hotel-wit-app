package com.marina.marina.data.repository

import androidx.room.withTransaction
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.dao.BookingNightsDao
import com.marina.marina.data.local.dao.BookingPriceAdjustmentsDao
import com.marina.marina.data.local.dao.BookingsDao
import com.marina.marina.data.local.dao.HotelDayLedgerDao
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.data.mapper.toEntity
import com.marina.marina.domain.model.BookingNight
import com.marina.marina.domain.model.BookingPriceAdjustment
import com.marina.marina.domain.model.HotelDayLedger
import com.marina.marina.domain.repository.BookingNightsRepository
import com.marina.marina.data.local.entity.HotelDayLedgerEntity
import com.marina.marina.data.sync.SyncEpochs
import com.marina.marina.domain.util.IdGen
import java.time.LocalDate
import java.util.UUID
import javax.inject.Inject
import javax.inject.Singleton
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.map

@Singleton
class BookingNightsRepositoryImpl @Inject constructor(
    private val db: AppDatabase,
    private val bookingsDao: BookingsDao,
    private val nightsDao: BookingNightsDao,
    private val adjustmentsDao: BookingPriceAdjustmentsDao,
    private val ledgerDao: HotelDayLedgerDao,
    private val outboxRepository: OutboxRepository
) : BookingNightsRepository {

    override suspend fun getByBooking(bookingId: Long): List<BookingNight> {
        // اتحاد الربطين: UUID الحجز يُحل من صف الحجز نفسه فتصل الليالي
        // المسحوبة بـUUID فقط لكل قارئ (دفع/مغادرة/تفاوض) لا الرقمية فقط.
        val bookingUuid = bookingsDao.getById(bookingId)?.localUuid?.ifBlank { null }
        return nightsDao.getAllByBookingOrUuidIncludingDeleted(bookingId, bookingUuid)
            .map { it.toDomain() }
            .filter { it.isBillable || it.isCancelledGap }
    }

    /**
     * Replace a booking's nights as a sync-safe diff rather than deleting and
     * recreating every row. The parent UUID is part of every wire payload so
     * the Worker can translate the device-local booking id into its D1 id.
     */
    override suspend fun replaceNights(bookingId: Long, nights: List<BookingNight>) {
        val normalizedNights = nights.map { it.copy(hotelDayKey = it.hotelDayKey.trim()) }
        val dayKeys = normalizedNights.map { it.hotelDayKey }
        require(dayKeys.all { it.isNotEmpty() }) { "كل ليلة تحتاج مفتاح يوم فندقي صالحاً" }
        require(dayKeys.size == dayKeys.toSet().size) { "يوجد أكثر من سجل لليلة الحجز نفسها" }
        require(normalizedNights.none { it.isCancelledGap }) {
            "يوم فجوة إلغاء مستبعد لا يُستبدل بليلة مفوترة"
        }

        db.withTransaction {
            val booking = bookingsDao.getById(bookingId)
                ?: throw IllegalArgumentException("لا يمكن مزامنة الليالي: الحجز $bookingId غير موجود")
            val bookingUuid = booking.localUuid.trim()
            require(bookingUuid.isNotEmpty()) {
                "لا يمكن مزامنة ليالي الحجز $bookingId قبل تثبيت local_uuid للحجز"
            }

            val now = SyncEpochs.nowSeconds()
            val currentRows = nightsDao.getByBookingOrUuid(bookingId, bookingUuid)
            val currentByDay = currentRows.groupBy { it.hotelDayKey }
            require(currentByDay.values.none { it.size > 1 }) {
                "توجد ليالٍ مكررة محلياً لهذا الحجز؛ أوقف الاستبدال إلى حين مراجعتها"
            }
            val desiredDays = dayKeys.toSet()

            // Deletions must be tombstones in the Outbox; a physical local
            // delete would leave the old D1 nights alive on other devices.
            currentRows.filter { it.hotelDayKey !in desiredDays }.forEach { current ->
                val deleted = current.copy(
                    deletedAt = now,
                    updatedAt = now,
                    lastModified = now,
                    version = nextVersion(current.version),
                    origin = "local"
                )
                nightsDao.update(deleted)
                // الحمولة الكيان المحفوظ كاملاً (id/version/last_modified...) لا نموذج المجال الناقصها.
                outboxRepository.enqueueObject(
                    "booking_nights",
                    "delete",
                    deleted.localUuid,
                    deleted,
                    baseObject = current,
                    // استبدال التفاوض: لياليه تُرفع مع إجمالياته.
                    allowBookingNights = true
                )
            }

            normalizedNights.forEachIndexed { index, night ->
                // البحث بذاكرة UUID (مفتاح القيد الفريد الجزئي) قبل
                // الرقمي: صف حي بنفس (ذاكرة، يوم) لكن برقمي محلي آخر
                // يُحدَّث في مكانه ويُعاد ربطه، وإلا اصطدم الإدراج
                // بالقيد. وبالمعرّف الحتمي/المقدم أخيراً حتى لا يصطدم
                // الإدراج بفهرس local_uuid الفريد.
                val candidateUuid = night.localUuid.takeIf { it.isNotBlank() }
                    ?: IdGen.bookingNightUuid(bookingUuid, night.hotelDayKey)
                val candidateRow = nightsDao.getByLocalUuid(candidateUuid)
                val ownedCandidateRow = candidateRow?.takeIf { row ->
                    IdGen.ownsDeterministicRow(
                        row.bookingLocalId, row.bookingUuidCache, bookingId, bookingUuid
                    )
                }
                val existing = currentByDay[night.hotelDayKey]?.singleOrNull()
                    ?: nightsDao.getByBookingUuidDay(bookingUuid, night.hotelDayKey)
                    ?: nightsDao.getByNaturalKey(bookingId, night.hotelDayKey)
                    ?: ownedCandidateRow
                check(existing?.deletedAt == null) {
                    "الليلة ${night.hotelDayKey} محذوفة سابقاً ولا يمكن إحياؤها ضمن سياسة حذف المزامنة الحالية"
                }

                // معرّف حتمي v5 (نظير `IdGen.bookingNightUuid` في Dart) —
                // الجهازان يولّدان نفس `localUuid` لنفس الليلة فلا تكرار.
                // هوية مرشحة يملكها حجز آخر لا تُتبنى ولا يُصطدم بها.
                val stableLocalUuid = existing?.localUuid?.takeIf { it.isNotBlank() }
                    ?: night.localUuid.takeIf { it.isNotBlank() }
                        ?.takeIf { candidateRow == null || ownedCandidateRow != null }
                    ?: if (candidateRow != null && ownedCandidateRow == null) {
                        java.util.UUID.randomUUID().toString()
                    } else {
                        IdGen.bookingNightUuid(bookingUuid, night.hotelDayKey)
                    }
                val prepared = night.copy(
                    id = existing?.id ?: 0L,
                    bookingLocalId = bookingId,
                    sequence = index + 1,
                    bookingUuidCache = bookingUuid,
                    serverBookingId = booking.serverBookingId ?: night.serverBookingId,
                    localUuid = stableLocalUuid
                )
                val baseEntity = prepared.toEntity()
                val entity = if (existing == null) {
                    baseEntity.copy(
                        id = 0,
                        createdAt = now,
                        updatedAt = now,
                        deletedAt = null,
                        lastModified = now,
                        version = 1,
                        origin = "local"
                    )
                } else {
                    baseEntity.copy(
                        id = existing.id,
                        serverId = existing.serverId,
                        createdAt = existing.createdAt,
                        updatedAt = now,
                        deletedAt = null,
                        lastModified = now,
                        createdAtIso = existing.createdAtIso,
                        updatedAtIso = null,
                        deletedAtIso = null,
                        createdAtEpoch = existing.createdAtEpoch,
                        lastModifiedEpoch = existing.lastModifiedEpoch,
                        version = nextVersion(existing.version),
                        origin = "local",
                        vectorClock = existing.vectorClock,
                        deviceId = existing.deviceId,
                        syncTimestamp = existing.syncTimestamp,
                        idempotencyKey = existing.idempotencyKey
                    )
                }

                val saved = if (existing == null) {
                    entity.copy(id = nightsDao.insert(entity))
                } else {
                    nightsDao.update(entity)
                    entity
                }
                // الحمولة الكيان المحفوظ كاملاً (id/version/last_modified...) لا نموذج المجال الناقصها.
                outboxRepository.enqueueObject(
                    "booking_nights",
                    if (existing == null) "insert" else "update",
                    saved.localUuid,
                    saved,
                    baseObject = existing,
                    allowBookingNights = true
                )
            }
        }
    }

    private fun nextVersion(version: Int): Int =
        if (version < Int.MAX_VALUE) version + 1 else Int.MAX_VALUE

    override suspend fun getActiveAdjustments(bookingUuid: String): List<BookingPriceAdjustment> {
        // جلب موحّد باتحاد الروابط (رقمي/booking_local_uuid/
        // booking_uuid) كما المحرك وإدارة الضيوف: صف مرتبط بالرقمي
        // فقط أو بـlocal_uuid فقط لا يسقط من الدفع/المغادرة/التفاوض.
        val uuid = bookingUuid.trim().ifBlank { return emptyList() }
        val bookingId = bookingsDao.getByLocalUuid(uuid)?.id ?: 0L
        return adjustmentsDao.getActiveByBookingOrId(bookingId, uuid)
            .filter { it.reason != "legacy_discount" }
            .map { it.toDomain() }
    }

    override suspend fun upsertAdjustment(adjustment: BookingPriceAdjustment): Long {
        return db.withTransaction {
            // نظير Dart `applyTemporaryAdjustment` (booking_price_adjustment_service.dart
            // l.258-280): create/updated/lastModified = now (ثوانٍ) على الصف الجديد.
            val now = SyncEpochs.nowSeconds()
            // عمود booking_uuid على السلك (هجرة 0005) مفتاح الربط العابر للأجهزة —
            // يُحلّ من الحجز الأب قبل الكتابة، وbooking_local_uuid يبقى المفتاح
            // الطبيعي المحلي كما في replaceNights أعلاه.
            val parent = adjustment.bookingLocalId?.let { bookingsDao.getById(it) }
                ?: bookingsDao.getByLocalUuid(adjustment.bookingLocalUuid.trim())
                ?: throw IllegalArgumentException("لا يمكن تطبيق تعديل السعر قبل تثبيت الحجز الأب محلياً")
            val parentUuid = parent.localUuid.trim()
            require(parentUuid.isNotEmpty()) {
                "لا يمكن مزامنة تعديل السعر قبل تثبيت local_uuid للحجز"
            }
            val prepared = adjustment.copy(
                bookingLocalUuid = parentUuid,
                bookingLocalId = adjustment.bookingLocalId ?: parent.id,
                bookingUuid = parentUuid,
                // عقد applied_at ثوانٍ (#22): قيمة ميلي من أي منادٍ
                // تُطبَّع هنا قبل الحفظ والرفع، نظير الـWorker.
                appliedAt = adjustment.appliedAt?.let { value ->
                    if (value > 4_102_444_800L) value / 1_000L else value
                },
                localUuid = adjustment.localUuid.ifBlank { UUID.randomUUID().toString() }
            )
            // نموذج المجال لا يحمل createdAt/updatedAt (لا مقابل لهما فيه) فتُختم
            // على الصف نفسه — نظير Companion Dart أعلاه.
            val entity = prepared.toEntity().copy(
                createdAt = now,
                updatedAt = now,
                lastModified = now,
                lastModifiedEpoch = now
            )
            val id = adjustmentsDao.insert(entity)
            // الحمولة الكيان المحفوظ كاملاً (id/version/last_modified...) لا نموذج المجال الناقصها.
            outboxRepository.enqueueObject(
                "booking_price_adjustments", "insert", entity.localUuid, entity.copy(id = id)
            )
            return@withTransaction id

        }
    }

    override suspend fun deactivateAdjustment(id: Long) {
        db.withTransaction {
            val current = adjustmentsDao.getById(id) ?: return@withTransaction
            val now = SyncEpochs.nowSeconds()
            val updated = current.copy(
                isActive = false,
                updatedAt = now,
                lastModified = now,
                lastModifiedEpoch = now,
                version = current.version + 1
            )
            adjustmentsDao.update(updated)
            // الحمولة الكيان المحفوظ كاملاً (id/version/last_modified...) لا نموذج المجال الناقصها.
            outboxRepository.enqueueObject(
                "booking_price_adjustments", "update", updated.localUuid, updated,
                baseObject = current
            )

        }
    }

    override suspend fun updateAdjustmentAmount(localUuid: String, amount: Double): Long {
        val whole = com.marina.marina.domain.util.CurrencyFormatter.truncate(amount)
        require(whole > 0) { "مبلغ تعديل السعر يجب أن يكون أكبر من صفر" }
        return db.withTransaction {
            val current = adjustmentsDao.getByLocalUuid(localUuid.trim())
                ?: throw IllegalStateException("تعديل السعر غير موجود")
            check(current.isActive && current.deletedAt == null) {
                "تعديل السعر غير نشط"
            }
            val now = SyncEpochs.nowSeconds()
            val updated = current.copy(
                amount = whole,
                updatedAt = now,
                lastModified = now,
                lastModifiedEpoch = now,
                version = nextVersion(current.version),
                origin = "local"
            )
            adjustmentsDao.update(updated)
            // الحمولة الكيان المحفوظ كاملاً (id/version/last_modified...) لا نموذج المجال الناقصها.
            outboxRepository.enqueueObject(
                "booking_price_adjustments", "update", updated.localUuid,
                updated, baseObject = current
            )
            updated.bookingLocalId ?: bookingsDao.getByLocalUuid(
                updated.bookingUuid ?: updated.bookingLocalUuid
            )?.id ?: throw IllegalStateException("حجز تعديل السعر غير موجود")
        }
    }

    override suspend fun deactivateAdjustmentByUuid(
        localUuid: String,
        cancelledBy: String?
    ): Long {
        return db.withTransaction {
            val current = adjustmentsDao.getByLocalUuid(localUuid.trim())
                ?: throw IllegalStateException("تعديل السعر غير موجود")
            check(current.isActive && current.deletedAt == null) {
                "تعديل السعر غير نشط"
            }
            val now = SyncEpochs.nowSeconds()
            val updated = current.copy(
                isActive = false,
                cancelledAt = com.marina.marina.domain.util.HotelTimeEngine
                    .formatIso(now * 1000),
                cancelledBy = cancelledBy,
                updatedAt = now,
                lastModified = now,
                lastModifiedEpoch = now,
                version = nextVersion(current.version),
                origin = "local"
            )
            adjustmentsDao.update(updated)
            // الحمولة الكيان المحفوظ كاملاً (id/version/last_modified...) لا نموذج المجال الناقصها.
            outboxRepository.enqueueObject(
                "booking_price_adjustments", "update", updated.localUuid,
                updated, baseObject = current
            )
            updated.bookingLocalId ?: bookingsDao.getByLocalUuid(
                updated.bookingUuid ?: updated.bookingLocalUuid
            )?.id ?: throw IllegalStateException("حجز تعديل السعر غير موجود")
        }
    }

    override suspend fun updateAdjustment(
        localUuid: String,
        amount: Double,
        effectiveHotelDay: String,
        endHotelDay: String?,
        adjustmentType: Int,
        adjustmentMode: String,
        reason: String?
    ): Long {
        val whole = com.marina.marina.domain.util.CurrencyFormatter.truncate(amount)
        require(whole > 0) { "مبلغ تعديل السعر يجب أن يكون أكبر من صفر" }
        require(adjustmentType == 0 || adjustmentType == 1) {
            "نوع تعديل السعر يجب أن يكون خصماً أو زيادة"
        }
        require(adjustmentMode == "per_night" || adjustmentMode == "total") {
            "نمط تعديل السعر يجب أن يكون لكل ليلة أو على الإجمالي"
        }
        val start = runCatching { LocalDate.parse(effectiveHotelDay.trim().take(10)) }
            .getOrNull() ?: throw IllegalArgumentException("تاريخ بداية تعديل السعر غير صالح")
        val endText = endHotelDay?.trim()?.takeIf { it.isNotEmpty() }
        val end = endText?.let {
            runCatching { LocalDate.parse(it.take(10)) }.getOrNull()
                ?: throw IllegalArgumentException("تاريخ نهاية تعديل السعر غير صالح")
        }
        require(end == null || !end.isBefore(start)) {
            "تاريخ نهاية تعديل السعر قبل بدايته"
        }
        return db.withTransaction {
            val current = adjustmentsDao.getByLocalUuid(localUuid.trim())
                ?: throw IllegalStateException("تعديل السعر غير موجود")
            check(current.isActive && current.deletedAt == null) {
                "تعديل السعر غير نشط"
            }
            val now = SyncEpochs.nowSeconds()
            val updated = current.copy(
                amount = whole,
                effectiveHotelDay = start.toString(),
                endHotelDay = end?.toString(),
                adjustmentType = adjustmentType,
                adjustmentMode = adjustmentMode,
                reason = reason?.trim()?.takeIf { it.isNotEmpty() },
                updatedAt = now,
                lastModified = now,
                lastModifiedEpoch = now,
                version = nextVersion(current.version),
                origin = "local"
            )
            adjustmentsDao.update(updated)
            // الحمولة الكيان المحفوظ كاملاً (id/version/last_modified...) لا نموذج المجال الناقصها.
            outboxRepository.enqueueObject(
                "booking_price_adjustments", "update", updated.localUuid,
                updated, baseObject = current
            )
            updated.bookingLocalId ?: bookingsDao.getByLocalUuid(
                updated.bookingUuid ?: updated.bookingLocalUuid
            )?.id ?: throw IllegalStateException("حجز تعديل السعر غير موجود")
        }
    }

    override suspend fun softDeleteAdjustmentsAndNightsForBooking(
        bookingId: Long,
        bookingUuid: String?
    ) {
        db.withTransaction {
            val now = SyncEpochs.nowSeconds()
            val uuid = bookingUuid?.trim()?.takeIf { it.isNotEmpty() }
            // التعديلات أولاً ثم الليالي، داخل معاملة حذف الحجز نفسها
            // (المعاملة المتداخلة تنضم للخارجية): إما يُحذف الكل أو لا شيء.
            for (current in adjustmentsDao.getAllByBookingOrId(bookingId, uuid)) {
                val rowUuid = current.localUuid.ifBlank { UUID.randomUUID().toString() }
                val deleted = current.copy(
                    localUuid = rowUuid,
                    isActive = false,
                    deletedAt = now,
                    deletedAtIso = com.marina.marina.domain.util.HotelTimeEngine
                        .formatIso(now * 1000),
                    updatedAt = now,
                    lastModified = now,
                    lastModifiedEpoch = now,
                    version = nextVersion(current.version),
                    origin = "local"
                )
                adjustmentsDao.update(deleted)
                // الحمولة الكيان المحفوظ كاملاً (id/version/last_modified...) لا نموذج المجال الناقصها.
                outboxRepository.enqueueObject(
                    "booking_price_adjustments", "delete", rowUuid,
                    deleted, baseObject = current
                )
            }
            val nights = nightsDao.getAllByBookingOrUuidIncludingDeleted(bookingId, uuid)
                .filter { it.deletedAt == null }
            for (current in nights) {
                val rowUuid = current.localUuid.ifBlank {
                    if (uuid != null) {
                        IdGen.bookingNightUuid(uuid, current.hotelDayKey)
                    } else {
                        UUID.randomUUID().toString()
                    }
                }
                val deleted = current.copy(
                    localUuid = rowUuid,
                    bookingUuidCache = current.bookingUuidCache?.ifBlank { uuid } ?: uuid,
                    deletedAt = now,
                    deletedAtIso = com.marina.marina.domain.util.HotelTimeEngine
                        .formatIso(now * 1000),
                    updatedAt = now,
                    lastModified = now,
                    lastModifiedEpoch = now,
                    version = nextVersion(current.version),
                    origin = "local"
                )
                nightsDao.update(deleted)
                // الحمولة الكيان المحفوظ كاملاً (id/version/last_modified...) لا نموذج المجال الناقصها.
                outboxRepository.enqueueObject(
                    "booking_nights", "delete", rowUuid,
                    deleted, baseObject = current,
                    // حذف الحجز: قبور لياليه تُرفع حتى لا تبقى حية خادمياً.
                    allowBookingNights = true
                )
            }
        }
    }

    override fun watchLedger(): Flow<List<HotelDayLedger>> =
        ledgerDao.getAll().map { list -> list.map { it.toDomain() } }

    /**
     * ✅ (2026-12-13) سجل اليوم الفندقي يدخل نطاق المزامنة (توجيه المالك —
     * إلغاء «محلي-فقط» في خطة D8): كل upsert يختم حقول المزامنة الكاملة ويسجل
     * عملية في الـOutbox بكيان `hotel_day_ledger` فترفع إلى D1 وتُسحب على بقية
     * الأجهزة. الهوية حتمية ([IdGen.hotelDayLedgerUuid] من مفتاح اليوم) فتتقارب
     * الأجهزة على صفّ واحد لكل يوم؛ والدمج بالمفتاح الطبيعي `hotel_day_key`
     * (فريد محلياً بـidx_ledger_day وخادمياً بقيود UNIQUE) يحيّد الصفوف القديمة
     * ذات المعرّف العشوائي بدل إنشاء نسخة ثانية (Room REPLACE كان سيمحوا الصف
     * القديم مع `server_id` المتعلَّم من الخادم).
     */
    override suspend fun upsertLedger(entry: HotelDayLedger) {
        db.withTransaction {
            val dayKey = entry.hotelDayKey.trim()
            require(dayKey.isNotEmpty()) { "سجل اليوم الفندقي يحتاج مفتاح يوم صالحاً" }

            val existing = entry.localUuid.takeIf { it.isNotBlank() }
                ?.let { ledgerDao.getByLocalUuid(it) }
                ?: ledgerDao.getByHotelDayKeyIncludingDeleted(dayKey)
            val stableLocalUuid = existing?.localUuid?.takeIf { it.isNotBlank() }
                ?: entry.localUuid.ifBlank { IdGen.hotelDayLedgerUuid(dayKey) }

            val now = SyncEpochs.nowSeconds()
            val entity = HotelDayLedgerEntity(
                hotelDayKey = dayKey,
                totalIncome = entry.totalIncome,
                totalExpenses = entry.totalExpenses,
                pendingBalances = entry.pendingBalances,
                occupancyRate = entry.occupancyRate,
                status = entry.status
            ).copy(
                id = existing?.id ?: 0L,
                localUuid = stableLocalUuid,
                serverId = existing?.serverId,
                createdAt = existing?.createdAt ?: now,
                updatedAt = now,
                deletedAt = null,
                lastModified = now,
                createdAtIso = existing?.createdAtIso,
                createdAtEpoch = existing?.createdAtEpoch ?: now,
                lastModifiedEpoch = now,
                version = existing?.version?.takeIf { v -> v < Int.MAX_VALUE }?.inc() ?: 1,
                origin = "local",
                vectorClock = existing?.vectorClock ?: "{}",
                deviceId = existing?.deviceId ?: "",
                syncTimestamp = existing?.syncTimestamp ?: 0L,
                syncOrigin = existing?.syncOrigin,
                idempotencyKey = existing?.idempotencyKey
            )

            if (existing == null) {
                ledgerDao.insert(entity)
            } else {
                ledgerDao.update(entity)
            }
            outboxRepository.enqueueObject(
                "hotel_day_ledger",
                if (existing == null) "insert" else "update",
                entity.localUuid,
                entity
            )

        }
    }
}
