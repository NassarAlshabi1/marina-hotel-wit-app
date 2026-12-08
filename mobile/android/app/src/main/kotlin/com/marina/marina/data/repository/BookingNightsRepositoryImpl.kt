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
import com.marina.marina.domain.model.NightlyBreakdown
import com.marina.marina.domain.model.AppliedAdjustment
import com.marina.marina.domain.repository.BookingNightsRepository
import com.marina.marina.data.local.entity.HotelDayLedgerEntity
import com.marina.marina.data.sync.SyncEpochs
import com.marina.marina.domain.util.HotelTimeEngine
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

    override suspend fun getByBooking(bookingId: Long): List<BookingNight> =
        nightsDao.getByBooking(bookingId).map { it.toDomain() }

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

        db.withTransaction {
            val booking = bookingsDao.getById(bookingId)
                ?: throw IllegalArgumentException("لا يمكن مزامنة الليالي: الحجز $bookingId غير موجود")
            val bookingUuid = booking.localUuid.trim()
            require(bookingUuid.isNotEmpty()) {
                "لا يمكن مزامنة ليالي الحجز $bookingId قبل تثبيت local_uuid للحجز"
            }

            val now = SyncEpochs.nowSeconds()
            val currentRows = nightsDao.getByBooking(bookingId)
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
                outboxRepository.enqueueObject(
                    "booking_nights",
                    "delete",
                    deleted.localUuid,
                    deleted.toDomain()
                )
            }

            normalizedNights.forEachIndexed { index, night ->
                val existing = currentByDay[night.hotelDayKey]?.singleOrNull()
                    ?: nightsDao.getByNaturalKey(bookingId, night.hotelDayKey)
                check(existing?.deletedAt == null) {
                    "الليلة ${night.hotelDayKey} محذوفة سابقاً ولا يمكن إحياؤها ضمن سياسة حذف المزامنة الحالية"
                }

                val stableLocalUuid = existing?.localUuid
                    ?: night.localUuid.takeIf { it.isNotBlank() }
                    ?: UUID.randomUUID().toString()
                val prepared = night.copy(
                    id = existing?.id ?: 0L,
                    bookingLocalId = bookingId,
                    sequence = index,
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

                if (existing == null) {
                    nightsDao.insert(entity)
                } else {
                    nightsDao.update(entity)
                }
                outboxRepository.enqueueObject(
                    "booking_nights",
                    if (existing == null) "insert" else "update",
                    entity.localUuid,
                    entity.toDomain()
                )
            }
        }
    }

    private fun nextVersion(version: Int): Int =
        if (version < Int.MAX_VALUE) version + 1 else Int.MAX_VALUE

    override suspend fun getActiveAdjustments(bookingUuid: String): List<BookingPriceAdjustment> =
        adjustmentsDao.getActiveByBooking(bookingUuid).map { it.toDomain() }

    override suspend fun upsertAdjustment(adjustment: BookingPriceAdjustment): Long {
        // نظير Dart `applyTemporaryAdjustment` (booking_price_adjustment_service.dart
        // l.258-280): create/updated/lastModified = now (ثوانٍ) على الصف الجديد.
        val now = SyncEpochs.nowSeconds()
        val prepared = adjustment.copy(
            localUuid = adjustment.localUuid.ifBlank { UUID.randomUUID().toString() }
        )
        // نموذج المجال لا يحمل createdAt/updatedAt (لا مقابل لهما فيه) فتُختم
        // على الصف نفسه — نظير Companion Dart أعلاه.
        val id = adjustmentsDao.insert(
            prepared.toEntity().copy(
                createdAt = now,
                updatedAt = now,
                lastModified = now,
                lastModifiedEpoch = now
            )
        )
        outboxRepository.enqueueObject("booking_price_adjustments", "insert", prepared.localUuid, prepared)
        return id
    }

    override suspend fun deactivateAdjustment(id: Long) {
        val current = adjustmentsDao.getById(id) ?: return
        val now = SyncEpochs.nowSeconds()
        adjustmentsDao.update(
            current.copy(
                isActive = false,
                updatedAt = now,
                lastModified = now,
                lastModifiedEpoch = now,
                version = current.version + 1
            )
        )
    }

    override fun watchLedger(): Flow<List<HotelDayLedger>> =
        ledgerDao.getAll().map { list -> list.map { it.toDomain() } }

    override suspend fun upsertLedger(entry: HotelDayLedger) {
        val prepared = entry.copy(localUuid = entry.localUuid.ifBlank { UUID.randomUUID().toString() })
        ledgerDao.insert(
            HotelDayLedgerEntity(
                hotelDayKey = prepared.hotelDayKey,
                totalIncome = prepared.totalIncome,
                totalExpenses = prepared.totalExpenses,
                pendingBalances = prepared.pendingBalances,
                occupancyRate = prepared.occupancyRate,
                status = prepared.status
            ).copy(id = prepared.id, localUuid = prepared.localUuid)
        )
    }

    override suspend fun buildNightlyBreakdown(
        booking: Booking,
        roomRate: Double,
        nowMillis: Long? = null
    ): List<NightlyBreakdown> {
        val now = nowMillis ?: System.currentTimeMillis()
        val baseRate = roomRate
        
        // Fetch active price adjustments for this booking
        val adjustments = getActiveAdjustments(booking.localUuid)
        
        // Legacy discount (per-night)
        val legacyDiscount = if (booking.discountType == "total") 0.0 else booking.discount
        val legacyDiscountStart = booking.discountStartDate
        
        // Build night segments (hotel days from check-in to check-out)
        val segments = buildNightSegments(booking, now)
        val breakdown = mutableListOf<NightlyBreakdown>()
        
        for (segment in segments) {
            val nightKey = segment.hotelDayKey
            val nightDate = HotelTimeEngine.parseDate(nightKey)
                ?: continue
            
            // Calculate adjustments for this night
            val (adjustmentTotal, applied) = adjustmentsForNight(
                nightDate = nightDate,
                segments = segments,
                adjustments = adjustments,
                legacyDiscount = legacyDiscount,
                legacyDiscountStart = legacyDiscountStart
            )
            
            // Clamp final rate: [0, baseRate * 100] — mirrors Dart
            val finalRate = (baseRate + adjustmentTotal).coerceIn(0.0, baseRate * 100)
            
            breakdown.add(NightlyBreakdown(
                hotelDayKey = nightKey,
                nightStart = segment.nightStart,
                nightEnd = segment.nightEnd,
                baseRate = baseRate,
                adjustmentAmount = adjustmentTotal,
                finalRate = finalRate,
                appliedAdjustments = applied
            ))
        }
        
        // Minimum one night (same calendar date stay) — parity with Dart
        if (breakdown.isEmpty()) {
            val key = HotelTimeEngine.currentHotelDayKey()
            val checkIn = HotelTimeEngine.parseDate(booking.checkinDate) ?: now
            val checkOut = booking.checkoutDate?.let { HotelTimeEngine.parseDate(it) } ?: now
            val start = HotelTimeEngine.hotelDayStart(checkIn)
            val end = HotelTimeEngine.hotelDayEnd(checkOut)
            breakdown.add(NightlyBreakdown(
                hotelDayKey = key,
                nightStart = HotelTimeEngine.formatIso(start),
                nightEnd = HotelTimeEngine.formatIso(end),
                baseRate = baseRate,
                adjustmentAmount = 0.0,
                finalRate = baseRate.coerceIn(0.0, baseRate * 100),
                appliedAdjustments = emptyList()
            ))
        }
        
        return breakdown
    }

    private data class NightSegment(
        val hotelDayKey: String,
        val nightStart: String,
        val nightEnd: String
    )

    private fun buildNightSegments(booking: Booking, nowMillis: Long): List<NightSegment> {
        val checkIn = HotelTimeEngine.parseDate(booking.checkinDate) ?: nowMillis
        val checkOut = booking.checkoutDate?.let { HotelTimeEngine.parseDate(it) }
            ?: nowMillis
        
        // Use HotelTimeEngine's night counting to get the hotel days
        val nights = HotelTimeEngine.nightsWithCutoff(checkIn, checkOut)
        val segments = mutableListOf<NightSegment>()
        
        for (i in 0 until nights) {
            val dayStart = HotelTimeEngine.hotelDayStart(checkIn + (i * 86_400_000L))
            val dayEnd = HotelTimeEngine.hotelDayEnd(checkIn + (i * 86_400_000L))
            val key = HotelTimeEngine.hotelDayKey(dayStart)
            segments.add(NightSegment(
                hotelDayKey = key,
                nightStart = HotelTimeEngine.formatIso(dayStart),
                nightEnd = HotelTimeEngine.formatIso(dayEnd)
            ))
        }
        
        return segments
    }

    private fun adjustmentsForNight(
        nightDate: Long,
        segments: List<NightSegment>,
        adjustments: List<BookingPriceAdjustment>,
        legacyDiscount: Double,
        legacyDiscountStart: String?
    ): Pair<Double, List<AppliedAdjustment>> {
        var adjustmentTotal = 0.0
        val applied = mutableListOf<AppliedAdjustment>()
        
        // Active price adjustments
        for (adj in adjustments.filter { it.isActive }) {
            val eff = HotelTimeEngine.parseDate(adj.effectiveHotelDay) ?: continue
            val end = adj.endHotelDay?.let { HotelTimeEngine.parseDate(it) }
            
            // Check if this night falls within the adjustment range
            val inRange = nightDate >= eff && (end == null || nightDate <= end)
            if (inRange) {
                adjustmentTotal += adj.amount
                applied.add(AppliedAdjustment(
                    uuid = adj.localUuid,
                    type = "price_adjustment",
                    amount = adj.amount,
                    reason = adj.reason,
                    appliedBy = adj.appliedBy
                ))
            }
        }
        
        // Legacy per-night discount
        if (legacyDiscount > 0) {
            val isApplicable = legacyDiscountStart?.let { start ->
                val startDate = HotelTimeEngine.parseDate(start) ?: return@adjustmentsForNight false
                // Normalize start date to its 14:01 boundary
                val startKey = HotelTimeEngine.hotelDayKey(startDate)
                val nightKey = HotelTimeEngine.hotelDayKey(nightDate)
                nightKey >= startKey
            } ?: true // No start date = applies to all nights
            
            if (isApplicable) {
                val signed = -legacyDiscount
                adjustmentTotal += signed
                applied.add(AppliedAdjustment(
                    uuid = "legacy_discount",
                    type = "legacy_discount",
                    amount = signed,
                    reason = "خصم تراكمي",
                    appliedBy = null
                ))
            }
        }
        
        return Pair(adjustmentTotal, applied)
    }
}
