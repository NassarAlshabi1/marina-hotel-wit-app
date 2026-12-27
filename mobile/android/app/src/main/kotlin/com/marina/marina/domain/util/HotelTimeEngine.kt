package com.marina.marina.domain.util

import java.text.ParseException
import java.text.SimpleDateFormat
import java.time.LocalDate
import java.time.LocalDateTime
import java.time.OffsetDateTime
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Calendar
import java.util.Date
import java.util.Locale
import java.util.TimeZone

/**
 * Single source of truth for all hotel day calculations.
 * Ported 1:1 from the Flutter app's `lib/services/hotel_time_engine.dart`.
 *
 * ## Business Rules
 *
 * The hotel day boundary is at **14:01** (2:01 PM).
 *
 * | Time             | Classification      |
 * |------------------|---------------------|
 * | Before 14:01:00  | Previous hotel day  |
 * | Exactly 14:01:00 | Current hotel day   |
 * | After 14:01:00   | Current hotel day   |
 *
 * 14:00:59 marks the **end** of the current hotel day.
 * Times at 14:01:00 or later belong to the next hotel day.
 */
object HotelTimeEngine {

    /** The hour at which the hotel day boundary occurs (14 = 2:00 PM). */
    const val BOUNDARY_HOUR = 14

    /** The minute at which the hotel day boundary occurs (01). The hotel day starts at 14:01, not 14:00. */
    const val BOUNDARY_MINUTE = 1

    /**
     * Hotel business timezone, independent of the device's configured zone.
     * Mirrors Flutter `HotelTimezone.locationId` (lib/utils/hotel_timezone.dart:9).
     */
    const val HOTEL_TIME_ZONE_ID = "Asia/Aden"

    /** Zone used by every calendar and formatter in this object. */
    val zone: ZoneId = ZoneId.of(HOTEL_TIME_ZONE_ID)

    private val hotelZone: TimeZone = TimeZone.getTimeZone(zone)

    /** Calendar pinned to the hotel zone (never the device zone). */
    private fun newCalendar(): Calendar = Calendar.getInstance(hotelZone, Locale.US)

    private fun formatter(pattern: String): SimpleDateFormat =
        SimpleDateFormat(pattern, Locale.US).apply { timeZone = hotelZone }

    /**
     * Epoch millis for a hotel wall-clock value, independent of the device zone.
     * Mirrors Flutter `HotelTimezone.atHotelTime`.
     */
    fun atHotelTime(
        year: Int,
        month: Int,
        day: Int,
        hour: Int = 0,
        minute: Int = 0,
        second: Int = 0,
        millisecond: Int = 0,
    ): Long = LocalDateTime.of(year, month, day, hour, minute, second, millisecond * 1_000_000)
        .atZone(zone)
        .toInstant()
        .toEpochMilli()

    // SimpleDateFormat is mutable: shared instances must be protected when
    // background row preparation and UI formatting run concurrently.
    private val hotelDayFormat = formatter("yyyy-MM-dd")

    /**
     * لحظة الحساب الموحدة — نظير Dart `HotelTimeEngine.calculationMoment`
     * (hotel_time_engine.dart:56-57): لحظة ملتقطة مسبقاً [asOf] تُعاد كما
     * هي، وإلا الآن. تُلتقط مرة واحدة لكل دورة وتُمرر صراحة، حتى لا تعبر
     * خطوات الدورة حدّ 14:01 بلحظات مختلفة.
     */
    fun calculationMoment(asOf: Long? = null): Long = asOf ?: System.currentTimeMillis()

    // ---------------------------------------------------------------------------
    // Core day resolution
    // ---------------------------------------------------------------------------

    /**
     * Determines the hotel day (date-only `yyyy-MM-dd` key) for a given [time].
     *
     * - **Before** 14:01:00 -> previous hotel day
     * - **At or after** 14:01:00 -> current hotel day
     */
    fun hotelDayKey(time: Long): String {
        val cal = newCalendar()
        cal.timeInMillis = time
        if (!isAfterCutoff(cal)) {
            cal.add(Calendar.DAY_OF_YEAR, -1)
        }
        return synchronized(hotelDayFormat) { hotelDayFormat.format(cal.time) }
    }

    /** Hotel day key for the current instant. */
    fun currentHotelDayKey(): String = hotelDayKey(System.currentTimeMillis())

    /**
     * إضافة أيام تقويمية بتوقيت الفندق `Asia/Aden` حصراً: ساعة
     * الحائط الفندقية تبقى كما هي مهما كانت منطقة الجهاز أو
     * توقيته الصيفي (انزياح تعديل/تمديد الحجز بمنطقة الجهاز).
     */
    fun addHotelDays(timeMillis: Long, days: Int): Long =
        java.time.Instant.ofEpochMilli(timeMillis)
            .atZone(zone)
            .plusDays(days.toLong())
            .toInstant()
            .toEpochMilli()

    /** مفتاح يوم فندقي مزاحاً بعدد أيام — بتوقيت عدن حصراً. */
    fun shiftHotelDayKey(hotelDayKey: String, days: Int): String? =
        parseDate("$hotelDayKey 14:01:00")?.let {
            hotelDayKey(addHotelDays(it, days))
        }

    /**
     * ساعة الحائط الفندقية (Asia/Aden) للحظة [time] — نوافذ التأخر
     * 22:00/23:00 والحالة الافتراضية تُحسب بها لا بتوقيت الجهاز،
     * فجهاز بمنطقة أخرى لا يبدّل ألوان الحالة ولا توقيتها.
     */
    fun hotelHour(time: Long = System.currentTimeMillis()): Int {
        val cal = newCalendar()
        cal.timeInMillis = time
        return cal.get(Calendar.HOUR_OF_DAY)
    }

    /** Hotel day key for a [Date]. */
    fun hotelDayKey(date: Date): String = hotelDayKey(date.time)

    // ---------------------------------------------------------------------------
    // Cutoff helpers
    // ---------------------------------------------------------------------------

    /**
     * Returns `true` if the calendar's time-of-day is at or after 14:01:00.
     *
     * Examples: `14:00:59` -> false, `14:01:00` -> true, `13:59:59` -> false, `15:00:00` -> true.
     */
    fun isAfterCutoff(cal: Calendar): Boolean {
        val hour = cal.get(Calendar.HOUR_OF_DAY)
        val minute = cal.get(Calendar.MINUTE)
        return hour > BOUNDARY_HOUR || (hour == BOUNDARY_HOUR && minute >= BOUNDARY_MINUTE)
    }

    /** Convenience overload for a raw epoch-millis instant. */
    fun isAfterCutoff(time: Long): Boolean {
        val cal = newCalendar()
        cal.timeInMillis = time
        return isAfterCutoff(cal)
    }

    // ---------------------------------------------------------------------------
    // Day count calculation
    // ---------------------------------------------------------------------------

    /**
     * Calculates the number of hotel days between [checkIn] and [checkOut].
     *
     * نظير Dart `HotelTimeEngine.calculateDays` (hotel_time_engine.dart:274-276)
     * حرفياً: تفويض مباشر إلى [nightsWithCutoff] — لا خوارزمية تقويمية
     * منفصلة. (النسخة السابقة: فرق أيام تقويمية +1 عند خروج بعد 14:01،
     * فكانت إقامة اليوم نفسه بعد القطع تُحسب ليلتين بدل ليلة، والدخول
     * الصباحي يفقد ليلة اليوم الفندقي السابق.)
     *
     * Verification:
     * | Check-in   | Check-out   | Result |
     * |------------|-------------|--------|
     * | 01/01 14:01| 02/01 14:00 | 1 day  |
     * | 01/01 14:01| 02/01 14:01 | 2 days |
     * | 01/01 15:00| 01/01 20:00 | 1 day  |
     */
    fun calculateDays(checkIn: Long, checkOut: Long? = null): Int =
        nightsWithCutoff(checkIn, checkOut)

    // ---------------------------------------------------------------------------
    // Night counting — Dart `Time.nightsWithCutoff` (lib/utils/time.dart)
    // ---------------------------------------------------------------------------

    /**
     * The night counter used by ALL payment-processing screens in the Flutter
     * app (`booking_payment_screen`, `booking_checkout_screen`,
     * `EnhancedBookingCalculationService`, guest detail report, invoices).
     *
     * Ported 1:1 from Dart:
     * ```
     * startOfCheckinHotelDay = DateTime(y, m, d, 14, 1);
     * if (checkin.isBefore(startOfCheckinHotelDay)) startOfCheckinHotelDay -= 1 day;
     * totalSeconds = (end - startOfCheckinHotelDay).inSeconds;
     * if (totalSeconds <= 0) return 1;
     * nights = totalSeconds ~/ 86400 + 1;   // reaching 14:01 exactly adds a full night
     * return max(nights, 1);
     * ```
     *
     * - A check-in **before 14:01** belongs to the *previous* hotel day.
     * - A same-day stay with both check-in and check-out after 14:01 counts
     *   as **1** night. [calculateDays] delegates here, as in Dart.
     */
    fun nightsWithCutoff(checkIn: Long, checkOut: Long? = null): Int {
        val end = checkOut ?: System.currentTimeMillis()

        val checkInCal = newCalendar().apply { timeInMillis = checkIn }
        // Start of the check-in hotel day at 14:01 on the same calendar date.
        val startCal = newCalendar().apply {
            set(
                checkInCal.get(Calendar.YEAR), checkInCal.get(Calendar.MONTH),
                checkInCal.get(Calendar.DAY_OF_MONTH), BOUNDARY_HOUR, BOUNDARY_MINUTE, 0
            )
            set(Calendar.MILLISECOND, 0)
        }
        // A check-in before 14:01 belongs to the previous hotel day.
        if (checkInCal.timeInMillis < startCal.timeInMillis) {
            startCal.add(Calendar.DAY_OF_YEAR, -1)
        }

        // Long arithmetic like Dart's 64-bit int: an Int cast here overflowed
        // (and could go negative) for spans beyond ~68 years.
        val totalSeconds = (end - startCal.timeInMillis) / 1000L
        if (totalSeconds <= 0) return 1
        val nights = totalSeconds / (24L * 3600L) + 1L
        return if (nights > 0) nights.toInt() else 1
    }

    /**
     * Ported from Dart `_countNightsWithDiscount` (booking_payment_screen.dart):
     * number of nights affected by a per-night discount whose start date is
     * [discountStartDateIso]. The discount start day is normalized to the
     * 14:01 boundary; the effective start is `max(discountDayStart, checkin)`.
     */
    fun countNightsWithDiscount(checkIn: Long, checkOut: Long?, discountStartDateIso: String?): Int {
        // Dart (booking_payment_screen.dart l.223-230): a null discount start
        // date means the per-night discount applies to ALL nights of the stay.
        if (discountStartDateIso.isNullOrBlank()) {
            return nightsWithCutoff(checkIn, checkOut)
        }
        val discountStart = parseDate(discountStartDateIso)
            // Unparseable start falls back to the same all-nights rule.
            ?: return nightsWithCutoff(checkIn, checkOut)
        // Normalize the discount day to its 14:01 hotel-day start.
        val dayStart = newCalendar().apply { timeInMillis = discountStart }
        val normalized = newCalendar().apply {
            set(
                dayStart.get(Calendar.YEAR), dayStart.get(Calendar.MONTH),
                dayStart.get(Calendar.DAY_OF_MONTH), BOUNDARY_HOUR, BOUNDARY_MINUTE, 0
            )
            set(Calendar.MILLISECOND, 0)
        }
        val effectiveStart = maxOf(normalized.timeInMillis, checkIn)
        if (checkOut != null && checkOut <= effectiveStart) return 0
        return nightsWithCutoff(effectiveStart, checkOut)
    }

    // ---------------------------------------------------------------------------
    // Hotel day interval helpers
    // ---------------------------------------------------------------------------

    /** Returns the start instant (14:01:00) of the hotel day that [time] falls within. */
    fun hotelDayStart(time: Long): Long {
        val cal = newCalendar().apply { timeInMillis = time }
        if (!isAfterCutoff(cal)) cal.add(Calendar.DAY_OF_YEAR, -1)
        cal.set(Calendar.HOUR_OF_DAY, BOUNDARY_HOUR)
        cal.set(Calendar.MINUTE, BOUNDARY_MINUTE)
        cal.set(Calendar.SECOND, 0)
        cal.set(Calendar.MILLISECOND, 0)
        return cal.timeInMillis
    }

    /** Returns the end instant (14:01:00 of the following day) of the hotel day that [time] falls within. */
    fun hotelDayEnd(time: Long): Long {
        val cal = newCalendar().apply { timeInMillis = hotelDayStart(time) }
        cal.add(Calendar.DAY_OF_YEAR, 1)
        return cal.timeInMillis
    }

    /**
     * المدة بالميلي ثانية من [nowMillis] حتى حدّ اليوم الفندقي التالي
     * (14:01:00 بتوقيت `Asia/Aden` حصراً): عند 14:00:59 تكون 1000ms،
     * وعند 14:01:00 نفسها تكون يوماً كاملاً حتى حدّ الغد — لأن اللحظة
     * عند الحدّ تنتمي أصلاً إلى اليوم الجديد. تُستخدم لجدولة تحديث
     * حالة اليوم التفاعلية عند الحدّ بدل `delay(24.hours)` الأعمى،
     * وتُعاد قراءتها عند كل استئناف للتطبيق.
     */
    fun millisUntilNextHotelDayBoundary(nowMillis: Long): Long =
        hotelDayEnd(nowMillis) - nowMillis

    /**
     * نطاق اليوم الفندقي الذي تقع فيه [time] — نظير Dart
     * `HotelTimeEngine.getHotelDayRange` (hotel_time_engine.dart:67-118):
     * البداية 14:01:00 والنهاية **شاملة** 14:00:59.999 من اليوم التالي
     * (لا 14:01 الحصرية التي يعيدها [hotelDayEnd]).
     */
    fun hotelDayRange(time: Long): Pair<Long, Long> {
        val start = hotelDayStart(time)
        return start to (hotelDayEnd(time) - 1L)
    }

    /** Calendar-date offset for SQL candidate windows, pinned to the hotel zone. */
    fun shiftCalendarDateKey(dateKey: String?, days: Int): String? {
        val date = dateKey?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        val instant = parseDate("$date 00:00:00") ?: return null
        val calendar = newCalendar().apply {
            timeInMillis = instant
            add(Calendar.DAY_OF_YEAR, days)
        }
        return synchronized(hotelDayFormat) { hotelDayFormat.format(calendar.time) }
    }

    // ---------------------------------------------------------------------------
    // Pricing
    // ---------------------------------------------------------------------------

    /**
     * Calculates the total amount for a hotel stay (clamped to zero).
     *
     * - [pricePerNight] – cost per hotel day (must be non-negative).
     * - [checkIn] / [checkOut] – stay bounds (checkout defaults to now).
     * - [discount] – amount to subtract from the total.
     */
    fun calculateTotalAmount(pricePerNight: Double, checkIn: Long, checkOut: Long? = null, discount: Double = 0.0): Double {
        val days = calculateDays(checkIn, checkOut)
        val total = days * pricePerNight - discount
        return if (total < 0) 0.0 else total
    }

    // ---------------------------------------------------------------------------
    // Formatting / parsing
    // ---------------------------------------------------------------------------

    private val displayFormat = formatter("dd/MM/yyyy HH:mm")
    private val displayDateOnlyFormat = formatter("dd/MM/yyyy")
    private val isoFormat = formatter("yyyy-MM-dd'T'HH:mm:ss")

    /** Formats an epoch instant as `dd/MM/yyyy HH:mm`. */
    fun formatDisplay(time: Long): String =
        synchronized(displayFormat) { displayFormat.format(Date(time)) }

    /** Formats an epoch instant as `dd/MM/yyyy`. */
    fun formatDisplayDateOnly(time: Long): String =
        synchronized(displayDateOnlyFormat) { displayDateOnlyFormat.format(Date(time)) }

    /** Formats an epoch instant as ISO `yyyy-MM-ddTHH:mm:ss`. */
    fun formatIso(time: Long): String =
        synchronized(isoFormat) { isoFormat.format(Date(time)) }

    /** Best-effort parse of the app's stored date strings (ISO or `yyyy-MM-dd HH:mm`).
     *
     * Zone-less values are hotel wall-clock time (Asia/Aden), never device time.
     * Values carrying `Z` or an explicit `+hh:mm` offset are absolute instants.
     */
    fun parseDate(raw: String?): Long? {
        val trimmed = raw?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        parseHotelDateTime(trimmed)?.let { return it }
        for (pattern in LEGACY_DATE_PATTERNS) {
            try {
                val fmt = formatter(pattern)
                fmt.isLenient = false
                val parsed = fmt.parse(trimmed) ?: continue
                return parsed.time
            } catch (_: ParseException) {
                // try next pattern
            }
        }
        return null
    }

    /**
     * Parses an ISO value without losing an explicit UTC offset.
     *
     * Zone-less legacy values are interpreted as hotel wall-clock time, while
     * values ending in `Z` or a numeric offset are treated as absolute instants.
     * Mirrors Flutter `HotelTimezone.parseHotelDateTime`.
     */
    fun parseHotelDateTime(raw: String?): Long? {
        val trimmed = raw?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        val normalized = if (trimmed.contains('T')) trimmed else trimmed.replaceFirst(' ', 'T')
        return try {
            if (EXPLICIT_ZONE_REGEX.containsMatchIn(normalized)) {
                OffsetDateTime.parse(normalized).toInstant().toEpochMilli()
            } else {
                LocalDateTime.parse(normalized).atZone(zone).toInstant().toEpochMilli()
            }
        } catch (_: Exception) {
            null
        }
    }

    /**
     * Hotel day key for a stored date string.
     *
     * A date-only value denotes that calendar day and is pinned to the 14:01
     * boundary, so `2026-05-19` resolves to `2026-05-19` and never to the
     * previous day. Mirrors Flutter `HotelDayKeyFixService.computeCorrectHotelDayKey`.
     */
    fun computeHotelDayKey(raw: String?): String? {
        val trimmed = raw?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        if (DATE_ONLY_REGEX.matches(trimmed)) {
            val date = try {
                LocalDate.parse(trimmed, DateTimeFormatter.ISO_LOCAL_DATE)
            } catch (_: Exception) {
                return null
            }
            return hotelDayKey(
                atHotelTime(date.year, date.monthValue, date.dayOfMonth, BOUNDARY_HOUR, BOUNDARY_MINUTE)
            )
        }
        val instant = parseHotelDateTime(trimmed) ?: return null
        return hotelDayKey(instant)
    }

    /**
     * Stored `hotelDayKey` wins; otherwise the payment date decides.
     * Mirrors Flutter `HotelTimeEngine.resolvePaymentHotelDayKey`.
     */
    fun resolvePaymentHotelDayKey(storedHotelDayKey: String?, paymentDate: String?): String? {
        storedHotelDayKey?.trim()?.takeIf { it.isNotEmpty() }?.let { return it }
        return computeHotelDayKey(paymentDate)
    }

    /**
     * لحظة سحب راتب بالميلي ثانية: الصفوف المحلية ميلي ثانية، وصفوف
     * مسحوبة قديمة قد تحمل ثوانٍ — تُرفع للميلي بدل تصنيفها في 1970.
     */
    fun withdrawalMillis(raw: Long): Long = when {
        raw <= 0L -> 0L
        raw < 100_000_000_000L -> raw * 1000L
        else -> raw
    }

    /**
     * اليوم الفندقي لسحب راتب: المفتاح المخزّن يغلب، وبدونه (NULL أو
     * فارغ) يُشتق من لحظة السحب بحدّ 14:01 — لا من تاريخها التقويمي.
     */
    fun resolveWithdrawalHotelDayKey(storedHotelDayKey: String?, withdrawDate: Long): String? {
        storedHotelDayKey?.trim()?.takeIf { it.isNotEmpty() }?.let { return it }
        val millis = withdrawalMillis(withdrawDate)
        return if (millis > 0) hotelDayKey(millis) else null
    }

    /** Hotel-day calendar date plus the hotel-local time at which [time] happened. */
    fun paymentHotelDateTime(storedHotelDayKey: String?, paymentDate: String?, time: Long): String? {
        val key = resolvePaymentHotelDayKey(storedHotelDayKey, paymentDate) ?: return null
        return "$key ${formatDisplay(time).substringAfter(' ')}"
    }

    // -------------------------------------------------------------------------
    // الحقول المحسوبة للحجز — نظير `bookingComputedFields` في
    // `hotel_time_engine.dart` (l.427-457): 12 حقلاً تُشتق محلياً ولا تُرفع
    // إلى Cloudflare D1، حتى لا تتنافس القيم المحسوبة على كل جهاز مع قرار
    // LWW على الخادم وتُدخل تبايناً بين الأجهزة. تُستخدم في:
    //  • Cloudflare Delta Sync: حذفها من حمولة الدفع (PushWireContract).
    //  • المحرك الموحد عند إعادة الاشتقاق: تجاهلها.
    // -------------------------------------------------------------------------

    /** الحقول المحسوبة التي يجب عدم مزامنتها إلى Cloudflare D1. */
    val bookingComputedFields: Set<String> = setOf(
        "calculatedNights",
        "totalNightsCached",
        "stayDurationIso",
        "lastNightEpoch",
        "isOverdue",
        "needsCheckoutReview",
        "totalDueCached",
        "totalPaidCached",
        "remainingBalanceCached",
        "isFullyPaid",
        "hotelDayCheckin",
        "hotelDayCheckout"
    )

    /** فحص هل حقل معين هو حقل محسوب لا يُرفع. */
    fun isBookingComputedField(fieldName: String): Boolean =
        fieldName in bookingComputedFields

    /**
     * تصفية بيانات الحجز من الحقول المحسوبة قبل الرفع — تزيل التمثيلين
     * camelCase (أسماء Dart المرجعية) وsnake_case (أسماء أعمدة السلك بعد
     * تطبيع PushWireContract للحمولة).
     */
    fun stripComputedFields(payload: Map<String, Any>): Map<String, Any> {
        val hasComputed = payload.keys.any { key ->
            key in bookingComputedFields || key in BOOKING_COMPUTED_WIRE_NAMES
        }
        if (!hasComputed) return payload
        val result = payload.toMutableMap()
        bookingComputedFields.forEach { computed ->
            result.remove(computed)
            result.remove(computedBookingWireName(computed))
        }
        return result
    }

    /**
     * اسم العمود على السلك لكل حقل محسوب — نفس قاعدة camelCase → snake_case
     * في PushWireContract.toSnakeCase (الحد بين صغير/رقم وكبير فقط)؛ تنفيذ
     * محلي لأن طبقة domain لا تستورد data.
     */
    private fun computedBookingWireName(field: String): String = buildString {
        field.forEachIndexed { index, ch ->
            val prev = if (index > 0) field[index - 1] else null
            if (ch.isUpperCase() && prev != null && (prev.isLowerCase() || prev.isDigit())) append('_')
            append(ch.lowercaseChar())
        }
    }

    private val BOOKING_COMPUTED_WIRE_NAMES: Set<String> =
        bookingComputedFields.map { computedBookingWireName(it) }.toSet()

    private val LEGACY_DATE_PATTERNS = listOf(
        "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd",
        "dd/MM/yyyy HH:mm", "dd/MM/yyyy"
    )

    private val DATE_ONLY_REGEX = Regex("^\\d{4}-\\d{2}-\\d{2}$")

    private val EXPLICIT_ZONE_REGEX = Regex("(?:[zZ]|[+-]\\d{2}:?\\d{2})$")
}
