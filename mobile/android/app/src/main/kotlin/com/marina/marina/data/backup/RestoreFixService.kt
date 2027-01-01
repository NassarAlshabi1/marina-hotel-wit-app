package com.marina.marina.data.backup

import android.database.sqlite.SQLiteException
import androidx.room.withTransaction
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.entity.AutoFixRunEntity
import com.marina.marina.data.sync.SyncEpochs
import com.marina.marina.domain.model.BookingNight
import com.marina.marina.domain.model.BookingPriceAdjustment
import com.marina.marina.domain.util.BookingFinancials
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.HotelTimeEngine
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.UUID
import javax.inject.Inject
import javax.inject.Singleton

/**
 * خدمة الإصلاح التلقائي بعد الاستعادة — نقل RestoreFixService من فرع
 * Flutter (mobile/lib/services/restore_fix_service.dart) بنفس العقد:
 *
 *  1. الحجوزات النشطة (بلا مغادرة فعلية) → إعادة حساب الليالي بقاعدة
 *     الساعة 14:00 وتحديث calculated_nights/expected_nights عند التغيير.
 *  2. إعادة حساب الماليات: مجموع المدفوع الفعلي مقابل المتوقع من ليل الحجز
 *     (أو سعر الغرفة × الليالي مع الخصم) وتحديث paid/remaining عند التغيير.
 *  3. تحديث حالات الغرف من الحجوزات النشطة.
 *  4. تسجيل كل تغيير في restore_fix_log + سجل تشغيل في auto_fix_runs.
 */
@Singleton
class RestoreFixService @Inject constructor(
    private val db: AppDatabase
) {
    suspend fun runAutoFixAfterRestore(): RestoreFixReport {
        val startTime = System.currentTimeMillis()
        val fixId = UUID.randomUUID().toString()
        return try {
            db.withTransaction { repairWithinTransaction(fixId, startTime) }
        } catch (failure: SQLiteException) {
            // withTransaction has already rolled back all repairs and their detail logs.
            currentCoroutineContext().ensureActive()
            recordFailure(fixId, startTime, failure)
            RestoreFixReport(
                success = false, bookingsFixed = 0, roomsUpdated = 0, paymentsRecalculated = 0,
                error = (listOf(failure.toString()) + failure.suppressed.map { it.toString() }).joinToString("\n")
            )
        }
    }

    private suspend fun recordFailure(fixId: String, startTime: Long, failure: SQLiteException) {
        try {
            insertAutoFixRun(
                fixId, startTime, System.currentTimeMillis() - startTime,
                success = false, fixes = 0, error = failure.toString()
            )
        } catch (logFailure: SQLiteException) {
            // A broken audit table must not hide the original repair failure.
            failure.addSuppressed(logFailure)
        }
    }

    private suspend fun repairWithinTransaction(fixId: String, startTime: Long): RestoreFixReport {
        var bookingsFixed = 0
        var paymentsChecked = 0
        val logDao = db.restoreFixLogDao()
        val sq = db.openHelper.writableDatabase

        // ── 1) الحجوزات النشطة (نظير _getBookingsNeedingFix) ──
        data class BookingRow(
            val id: Long,
            val localUuid: String,
            val roomNumber: String,
            val status: String,
            val checkinDate: String,
            val checkoutDate: String?,
            val actualCheckout: String?,
            val calculatedNights: Int,
            val expectedNights: Int,
            val discount: Double,
            val discountType: String,
            val discountStartDate: String?
        )
        val bookings = mutableListOf<BookingRow>()
        sq.query(
            "SELECT id, local_uuid, room_number, status, checkin_date, checkout_date, " +
                "actual_checkout, calculated_nights, expected_nights, discount, discount_type, " +
                "discount_start_date " +
                "FROM bookings WHERE deleted_at IS NULL AND actual_checkout IS NULL " +
                "AND checkin_date IS NOT NULL AND checkin_date != ''"
        ).use { c ->
            while (c.moveToNext()) {
                val status = c.getString(3) ?: ""
                if (!isActiveBooking(status)) continue
                bookings.add(
                    BookingRow(
                        id = c.getLong(0),
                        localUuid = c.getString(1) ?: "",
                        roomNumber = c.getString(2) ?: "",
                        status = status,
                        checkinDate = c.getString(4),
                        checkoutDate = c.getString(5),
                        actualCheckout = c.getString(6),
                        calculatedNights = c.getInt(7),
                        expectedNights = c.getInt(8),
                        discount = c.getDouble(9),
                        discountType = c.getString(10) ?: "per_night",
                        discountStartDate = c.getString(11)
                    )
                )
            }
        }

        val nowMillis = System.currentTimeMillis()
        val nowSeconds = SyncEpochs.nowSeconds()
        for (b in bookings) {
            currentCoroutineContext().ensureActive()
            // ── إعادة حساب الليالي بقاعدة 14:00 ──
            val checkin = HotelTimeEngine.parseDate(b.checkinDate) ?: continue
            val checkout = when {
                !b.actualCheckout.isNullOrEmpty() ->
                    HotelTimeEngine.parseDate(b.actualCheckout)
                !b.checkoutDate.isNullOrEmpty() ->
                    HotelTimeEngine.parseDate(b.checkoutDate)
                else -> nowMillis
            } ?: nowMillis
            val nights = HotelTimeEngine.nightsWithCutoff(checkin, checkout)
            if (nights != b.calculatedNights || nights != b.expectedNights) {
                logChange(
                    logDao, fixId, startTime, "bookings", b.id,
                    "calculated_nights", b.calculatedNights.toString(), nights.toString(),
                    "إعادة حساب الليالي بناءً على تاريخ الدخول والخروج مع قاعدة 14:00",
                    "nights_recalc"
                )
                // طوابع المزامنة بالثواني (SyncEpochs): كتابة الميلي
                // هنا كانت تختم الحجز بطابع مستقبلي مسموم يفوز في
                // LWW على كل تعديل لاحق ويتجاوز عتبة الـWorker.
                val nowIso = java.time.Instant.ofEpochSecond(nowSeconds).toString()
                sq.execSQL(
                    "UPDATE bookings SET calculated_nights = ?, expected_nights = ?, " +
                        "updated_at = ?, updated_at_iso = ?, last_modified = ?, " +
                        "last_modified_epoch = ? WHERE id = ?",
                    arrayOf(nights, nights, nowSeconds, nowIso, nowSeconds, nowSeconds, b.id)
                )
                bookingsFixed++
            }

            // ── إعادة حساب الماليات (نظير _recalculateBookingFinancials) ──
            var totalPaid = 0.0
            // الملغاة والمعلقة ليست مالاً مقبوضاً: احتسابها كان يمحو
            // متبقياً حقيقياً. وUUID فارغ لا يطابق دفعات بلا ربط.
            sq.query(
                "SELECT COALESCE(SUM(amount), 0) FROM payments WHERE deleted_at IS NULL " +
                    "AND is_voided = 0 AND is_pending_balance = 0 " +
                    "AND (booking_local_id = ? OR (? <> '' AND booking_uuid_cache = ?))",
                arrayOf(b.id, b.localUuid, b.localUuid)
            ).use { c -> if (c.moveToFirst()) totalPaid = CurrencyFormatter.truncate(c.getDouble(0)) }

            // أسعار الليالي الفعلية من الدفتر (final_rate مع صفر
            // حقيقي لخصم 100%) باتحاد الربطين؛ وبلا دفتر تُبنى
            // الليالي من سعر الغرفة + تعديلات السعر المجدولة النشطة
            // + الخصم القديم لكل ليلة — نظير EnhancedBooking-
            // CalculationService، لا سعر غرفة خام يتجاهل التعديلات.
            val nightRates: List<Double>? = queryNightRates(b.id, b.localUuid)
                ?: fallbackNightRates(
                    bookingId = b.id, bookingUuid = b.localUuid,
                    roomNumber = b.roomNumber, discount = b.discount,
                    discountType = b.discountType,
                    discountStartDate = b.discountStartDate,
                    checkinMillis = checkin, nights = nights
                )
            val expectedTotal: Double? = nightRates?.let { rates ->
                val subtotal = CurrencyFormatter.truncate(rates.sum())
                if (b.discount > 0 && b.discountType == "total") {
                    // الخصم الكلي يُطرح مرة واحدة في المسارين (كان
                    // يُتجاهل مع وجود دفتر) ولا يصنع ليالٍ مجانية:
                    // حدّ ريال لكل ليلة موجبة كما في الحساب الكنوني.
                    val floor = BookingFinancials.minNetTotal(rates)
                        .coerceAtMost(subtotal)
                    (subtotal - CurrencyFormatter.truncate(b.discount))
                        .coerceIn(floor, subtotal)
                } else {
                    subtotal
                }
            }
            if (expectedTotal != null) {
                val expectedWhole = CurrencyFormatter.truncate(expectedTotal)
                // بلا قصّ للسالب: الفائض رصيد دائن للنزيل يبقى ظاهراً
                // (متبقي سالب) ولا يُمحى إلى صفر.
                val remaining = expectedWhole - totalPaid
                sq.execSQL(
                    "UPDATE bookings SET total_due_cached = ?, total_paid_cached = ?, " +
                        "remaining_balance_cached = ? WHERE id = ? AND (" +
                        "ABS(total_due_cached - ?) > 0.01 OR ABS(total_paid_cached - ?) > 0.01 " +
                        "OR ABS(remaining_balance_cached - ?) > 0.01)",
                    arrayOf(expectedWhole, totalPaid, remaining, b.id, expectedWhole, totalPaid, remaining)
                )
                paymentsChecked++
            }
        }

        // ── تحديث حالات الغرف من الحجوزات النشطة باليوم الفندقي (14:01 Asia/Aden) ──
        val todayHotelDay = HotelTimeEngine.hotelDayKey(nowMillis)
        val checkinDayExpr = "COALESCE(NULLIF(TRIM(hotel_day_checkin), ''), CASE " +
            "WHEN length(checkin_date) >= 16 AND substr(checkin_date, 11, 1) IN (' ', 'T') " +
            "AND substr(checkin_date, 12, 5) < '14:01' " +
            "AND instr(checkin_date, 'Z') = 0 " +
            "AND instr(substr(checkin_date, 11), '+') = 0 " +
            "AND instr(substr(checkin_date, 11), '-') = 0 " +
            "THEN date(substr(checkin_date, 1, 10), '-1 day') " +
            "ELSE substr(checkin_date, 1, 10) END)"
        val checkoutDayExpr = "COALESCE(NULLIF(TRIM(hotel_day_checkout), ''), CASE " +
            "WHEN length(checkout_date) >= 16 AND substr(checkout_date, 11, 1) IN (' ', 'T') " +
            "AND substr(checkout_date, 12, 5) < '14:01' " +
            "AND instr(checkout_date, 'Z') = 0 " +
            "AND instr(substr(checkout_date, 11), '+') = 0 " +
            "AND instr(substr(checkout_date, 11), '-') = 0 " +
            "THEN date(substr(checkout_date, 1, 10), '-1 day') " +
            "ELSE substr(checkout_date, 1, 10) END)"
        val activeCondition = "SELECT room_number FROM bookings WHERE deleted_at IS NULL " +
            "AND (actual_checkout IS NULL OR TRIM(actual_checkout) = '') AND $checkinDayExpr <= ? " +
            "AND (checkout_date IS NULL OR TRIM(checkout_date) = '' " +
            "OR $checkoutDayExpr > ?) " +
            "AND status IN ('محجوزة','محجوز','نشط','active','confirmed','قيد الحجز','in_progress','مؤقت','provisional')"
        val updated = updateCount(
            "UPDATE rooms SET status = 'محجوزة' WHERE status NOT IN ('صيانة','maintenance','under_maintenance','under maintenance') " +
                "AND room_number IN (" + activeCondition + ")",
            listOf(todayHotelDay, todayHotelDay)
        )
        val freed = updateCount(
            "UPDATE rooms SET status = 'شاغرة' WHERE status NOT IN ('صيانة','maintenance','under_maintenance','under maintenance') " +
                "AND room_number NOT IN (" + activeCondition + ")",
            listOf(todayHotelDay, todayHotelDay)
        )
        val roomsUpdated = updated + freed

        currentCoroutineContext().ensureActive()
        val duration = System.currentTimeMillis() - startTime
        insertAutoFixRun(fixId, startTime, duration, success = true,
            fixes = bookingsFixed + roomsUpdated, error = null)
        return RestoreFixReport(
            success = true,
            bookingsFixed = bookingsFixed,
            roomsUpdated = roomsUpdated,
            paymentsRecalculated = paymentsChecked
        )
    }

    /** تسجيل تشغيل الإصلاح في auto_fix_runs (نظير سجل Dart). */
    private suspend fun insertAutoFixRun(
        fixId: String,
        startedAt: Long,
        durationMs: Long,
        success: Boolean,
        fixes: Int,
        error: String?
    ) {
        val iso = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS", Locale.US).apply { timeZone = java.util.TimeZone.getTimeZone("Asia/Aden") }
        db.autoFixRunsDao().insert(
            AutoFixRunEntity(
                runUuid = fixId,
                source = "after_restore",
                status = if (success) "completed" else "failed",
                startedAtEpoch = startedAt,
                startedAtIso = iso.format(Date(startedAt)),
                completedAtEpoch = startedAt + durationMs,
                completedAtIso = iso.format(Date(startedAt + durationMs)),
                fixesApplied = fixes.toLong(),
                errorMessage = error
            )
        )
    }

    /** نظير StatusUtils.isActiveBooking — الحجوزات غير المنتهية/الملغاة. */
    private fun isActiveBooking(status: String): Boolean =
        com.marina.marina.domain.util.StatusUtils.isBookingActive(status)

    /**
     * أسعار ليالي الدفتر الفعلية، أو null بلا دفتر حي. الربط باتحاد
     * (booking_local_id | booking_uuid_cache) كنظيره في
     * BookingNightsDao.getByBookingOrUuid: ليلة مستعادة/مسحوبة قد
     * تحمل UUID الحجز فقط ورقماً محلياً آخر/صفراً، فالقراءة بالرقمي
     * وحده كانت تُسقطها وتعيد التسعير بسعر الغرفة. والسعر هو
     * الفعّال (final_rate، وصفر حقيقي لخصم 100% يُجمع صفراً) لا
     * nightly_rate الخام الذي يتجاهل تعديلات السعر المنعكسة في
     * النهائي؛ ودفتر كله أصفار حقيقية مجموعُه صفر مشروع لا غياب
     * دفتر يسقط للاحتياطي.
     */
    private fun queryNightRates(bookingId: Long, bookingUuid: String): List<Double>? {
        val rates = mutableListOf<Double>()
        db.openHelper.writableDatabase.query(
            "SELECT nightly_rate, base_rate, adjustment, final_rate " +
                "FROM booking_nights WHERE deleted_at IS NULL AND " +
                "(booking_local_id = ? OR (? <> '' AND booking_uuid_cache = ?))",
            arrayOf(bookingId, bookingUuid, bookingUuid)
        ).use { c ->
            while (c.moveToNext()) {
                val night = BookingNight(
                    nightlyRate = c.getDouble(0),
                    baseRate = c.getDouble(1),
                    adjustment = c.getDouble(2),
                    finalRate = c.getDouble(3)
                )
                val rate = BookingFinancials.effectiveNightRate(night)
                // سقف 100× الأساس المخزن في مجموع الاستعادة كما
                // في الحساب الكنوني، لا النهائي الخام وحده.
                rates.add(
                    if (rate > 0) {
                        minOf(
                            rate,
                            BookingFinancials.storedBaseRate(night) * 100.0
                        )
                    } else {
                        rate
                    }
                )
            }
        }
        return rates.ifEmpty { null }
    }

    /**
     * ليالي بلا دفتر: سعر الغرفة لكل يوم فندقي + نصيبه من تعديلات
     * السعر المجدولة النشطة + الخصم القديم لكل ليلة من يوم بدايته،
     * مقيداً [0, الأساس×100] كما في التفكيك الكنوني. غرفة مجهولة
     * السعر ← null فلا يُكتب مستحق مخترع.
     */
    private fun fallbackNightRates(
        bookingId: Long,
        bookingUuid: String,
        roomNumber: String,
        discount: Double,
        discountType: String,
        discountStartDate: String?,
        checkinMillis: Long,
        nights: Int
    ): List<Double>? {
        val roomPrice = queryRoomPrice(roomNumber) ?: return null
        val base = CurrencyFormatter.truncate(roomPrice).coerceAtLeast(0.0)
        val adjustments = queryActiveAdjustments(
            bookingId, bookingUuid, roomNumber, discount
        )
        val firstDay = java.time.LocalDate.parse(
            HotelTimeEngine.hotelDayKey(checkinMillis)
        )
        val discountStartDay = discountStartDate?.trim()?.take(10)
            ?.takeIf { it.length == 10 }
        val legacyPerNight = if (discount > 0 && discountType != "total") {
            CurrencyFormatter.truncate(discount)
        } else {
            0.0
        }
        return (0 until nights.coerceAtLeast(0)).map { index ->
            val day = firstDay.plusDays(index.toLong())
            var adjustment = BookingFinancials.scheduledAdjustmentForDay(
                adjustments, day
            )
            if (legacyPerNight > 0 &&
                (discountStartDay == null || day.toString() >= discountStartDay)
            ) {
                adjustment -= legacyPerNight
            }
            CurrencyFormatter.truncate(base + adjustment)
                .coerceIn(0.0, base * 100.0)
        }
    }

    /**
     * تعديلات السعر النشطة باتحاد روابط الأب (نظير
     * getActiveByBookingOrId) وبحمايات التفكيك الكنوني: مطابقة
     * رقم الغرفة غير الفارغ، واستبعاد legacy_discount (مساره خصم
     * الحجز نفسه)، وحارس التخفيض اليتيم بلا سبب وحجز بلا خصم.
     */
    private fun queryActiveAdjustments(
        bookingId: Long,
        bookingUuid: String,
        roomNumber: String,
        bookingDiscount: Double
    ): List<BookingPriceAdjustment> {
        val result = mutableListOf<BookingPriceAdjustment>()
        db.openHelper.writableDatabase.query(
            "SELECT amount, effective_hotel_day, end_hotel_day, reason, " +
                "adjustment_type, adjustment_mode, room_number " +
                "FROM booking_price_adjustments WHERE deleted_at IS NULL " +
                "AND is_active = 1 AND (booking_local_id = ? OR " +
                "(? <> '' AND (booking_local_uuid = ? OR booking_uuid = ?)))",
            arrayOf(bookingId, bookingUuid, bookingUuid, bookingUuid)
        ).use { c ->
            while (c.moveToNext()) {
                val reason = c.getString(3)
                val type = c.getInt(4)
                val adjRoom = c.getString(6)?.trim().orEmpty()
                if (reason == "legacy_discount") continue
                if (adjRoom.isEmpty() || adjRoom != roomNumber.trim()) continue
                if (bookingDiscount <= 0.0 && type == 0 && reason.isNullOrBlank()) {
                    continue
                }
                result.add(
                    BookingPriceAdjustment(
                        amount = c.getDouble(0),
                        effectiveHotelDay = c.getString(1) ?: "",
                        endHotelDay = c.getString(2),
                        isActive = true,
                        reason = reason,
                        adjustmentType = type,
                        adjustmentMode = c.getString(5)
                    )
                )
            }
        }
        return result
    }

    private fun queryRoomPrice(roomNumber: String): Double? {
        db.openHelper.writableDatabase.query(
            "SELECT price FROM rooms WHERE room_number = ? LIMIT 1",
            arrayOf(roomNumber)
        ).use { c -> if (c.moveToFirst()) return c.getDouble(0) }
        return null
    }

    private suspend fun logChange(
        logDao: com.marina.marina.data.local.dao.RestoreFixLogDao,
        fixId: String,
        executedAt: Long,
        table: String,
        recordId: Long,
        field: String,
        oldValue: String,
        newValue: String,
        reason: String,
        fixType: String
    ) {
        logDao.insert(
            com.marina.marina.data.local.entity.RestoreFixLogEntity(
                fixId = fixId,
                executedAt = executedAt,
                targetTable = table,
                targetRecordId = recordId,
                fieldName = field,
                oldValue = oldValue,
                newValue = newValue,
                reason = reason,
                fixType = fixType
            )
        )
    }

    /** عدّ الصفوف المتأثرة بعبارة UPDATE عبر executeUpdateDelete. */
    private fun updateCount(
        sql: String,
        args: List<Any?>
    ): Int {
        val sq = db.openHelper.writableDatabase
        val stmt = sq.compileStatement(sql)
        try {
            args.forEachIndexed { i, v ->
                when (v) {
                    null -> stmt.bindNull(i + 1)
                    is Long -> stmt.bindLong(i + 1, v)
                    is Int -> stmt.bindLong(i + 1, v.toLong())
                    is Double -> stmt.bindDouble(i + 1, v)
                    is Boolean -> stmt.bindLong(i + 1, if (v) 1L else 0L)
                    else -> stmt.bindString(i + 1, v.toString())
                }
            }
            return stmt.executeUpdateDelete()
        } finally {
            stmt.close()
        }
    }
}
