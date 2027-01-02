package com.marina.marina.data.repository

import android.util.Log
import androidx.room.withTransaction
import com.google.gson.Gson
import com.google.gson.reflect.TypeToken
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.dao.BookingNightsDao
import com.marina.marina.data.local.dao.BookingPriceAdjustmentsDao
import com.marina.marina.data.local.dao.BookingsDao
import com.marina.marina.data.local.dao.PaymentsDao
import com.marina.marina.data.local.dao.PriceAdjustmentsDao
import com.marina.marina.data.local.dao.RoomsDao
import com.marina.marina.data.local.entity.BookingNightEntity
import com.marina.marina.data.local.entity.BookingPriceAdjustmentEntity
import com.marina.marina.data.local.entity.PriceAdjustmentEntity
import com.marina.marina.data.local.entity.RoomEntity
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.domain.model.AppliedAdjustment
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.BookingCalculationResult
import com.marina.marina.domain.model.BookingNight
import com.marina.marina.domain.model.FinancialSummary
import com.marina.marina.domain.model.NightlyBreakdown
import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.model.billableNights
import com.marina.marina.domain.model.cancelledGapDays
import com.marina.marina.domain.model.normalizedHotelDayKey
import com.marina.marina.domain.util.BookingFinancials
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.GuestSettlementEngine
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.IdGen
import com.marina.marina.domain.util.StatusUtils
import javax.inject.Inject
import javax.inject.Singleton
import kotlin.math.abs

/**
 * محرك الحساب التفصيلي للحجز — P0-2 من `PLAN_SYNC_FIELDS_CALCULATIONS.md`
 * §2.2، نظير `enhanced_booking_calculation_service.dart` في الفرع المرجعي
 * `refactor/performance-fixes-v2` (مسار التنفيذ في data/repository لا
 * domain/util لأنه يحقن DAOs — نفس قاعدة الطبقات §1: التنفيذات تعيش في
 * data وتُغلف عبر domain).
 *
 * ما يضيفه فوق [BookingFinancials.calculate]:
 *  • تفكيك ليلي [NightlyBreakdown] — لكل ليلة مفتاح يومها الفندقي وسعرها
 *    الأساسي وتعديلاتها وسعرها النهائي، من دفتر الليالي المخزن أو بإعادة
 *    البناء لصف بلا ليالٍ (سحبٌ أب متأخر).
 *  • [FinancialSummary] القابلة للقراءة المباشرة في الشاشات والتقارير.
 *  • [recalculateAfterSync] — إعادة بناء الحقول المخزنة بعد كل سحب مؤثر
 *    (الشبكة نفسها في BookingDerivedRefreshService.DERIVED_REFRESH_ENTITIES).
 *  • [refreshCompletedStay] — الإجمالي من الليالي المخزنة فقط لحجز مكتمل:
 *    لياليه مجمدة ولا تُعاد تسعيرها بسعر الغرفة الحالي (نظير
 *    `isFrozenCompletedStay` + `_refreshCompletedStay` في Dart).
 *
 * توافق الفرع المرجعي `refactor/performance-fixes-v2` (تدقيق 2026-12):
 *  • نطاق التعديل بنهاية `null/فارغة` مفتوح على كل الليالي القادمة
 *    (نظير `_isWithinRange` — لا قص لليلة واحدة).
 *  • تعديل `total` يُوزَّع بالحصة الصحيحة والباقي **أول `remainder` ليالٍ**
 *    تأخذ +1 (نظير توزيع Dart الصحيح: 10 على 4 = 3/3/2/2).
 *  • الخصم القديم (legacy) يسري على كل نوع غير `total` وكل ليلة يوماها
 *    الفندقي >= يوم بداية الخصم (نظير `_isLegacyDiscountApplicable`)،
 *    والخصم الكلي (`total`) يُطرح مرة واحدة في الملخص مع قيد `[0, المستحق]`
 *    (نظير `_buildFinancialSummary`).
 *  • جلب التعديلات باتحاد روابط الحجز بلا فلتر غرفة (النقل مقاطع)
 *    وبلا إسقاط صامت، عدا استبعاد `legacy_discount` المزدوج.
 *  • المدفوعات الفعلية تُجلب بـ (localId | booking_uuid_cache) — نظير
 *    `totalPaymentsForBooking` (كل أنواع الإيراد تُحتسب، الاستثناءات:
 *    ملغاة/معلّقة/محذوفة).
 *  • معرّف الليلة الحتمي = UUID v5 بنفس خوارزمية Dart
 *    (`IdGen.bookingNightUuid`) فتتطابق هوية الليلة بين المنصتين.
 *  • عمليات الـoutbox لليالي إعادة البناء عند `enqueueOutbox=true`
 *    (نظير دمج outbox في `_replaceBookingNights`).
 *
 * قرار LWW لا يتأثر: التحديث عبر [BookingsDao.updateFinancialCache] الذي
 * لا يمس طوابع المزامنة ولا يدرج في الـoutbox — نفس عقد DerivedRefresh.
 */
@Singleton
class EnhancedBookingCalculationService @Inject constructor(
    private val bookingsDao: BookingsDao,
    private val nightsDao: BookingNightsDao,
    private val roomsDao: RoomsDao,
    private val paymentsDao: PaymentsDao,
    private val bookingPriceAdjustmentsDao: BookingPriceAdjustmentsDao,
    private val outboxRepository: OutboxRepository,
    // فجوة #11: معاملة داخل الخدمة نفسها لإعادة بناء الليالي — Hilt يحقنها
    // إنتاجياً؛ اختيارية أخيرة كي لا تنكسر منشئات الاختبارات القائمة،
    // وغيابها يعني تنفيذاً مباشراً (المستدعي قد يلفّ بمعاملته أصلاً،
    // والمعاملة المتداخلة في Room تنضم للخارجية فلا كسر لدوران اليوم).
    private val db: AppDatabase? = null,
    // سجل تغيير سعر الغرفة: سعر مستقبلي السريان يبقي السابق قبله.
    // اختياري أخير كي لا تنكسر منشئات الاختبارات؛ Hilt يحقنه إنتاجياً.
    private val priceAdjustmentsDao: PriceAdjustmentsDao? = null,
    // تشخيص مرئي فقط (تحذير ليالٍ مجانية مدموجة من أجهزة متعددة) —
    // اختياري أخير كي لا تنكسر منشئات الاختبارات؛ Hilt يحقنه إنتاجياً.
    private val preferences: com.marina.marina.data.remote.SyncPreferences? = null
) {

    private suspend fun <T> inTransaction(block: suspend () -> T): T =
        db?.withTransaction { block() } ?: block()

    private val gson = Gson()
    private val adjustmentsTokenType = object : TypeToken<List<AppliedAdjustment>>() {}.type

    // ─── الحساب الموحّد ──────────────────────────────────────────

    /**
     * الحساب الكامل لحجز واحد: تفكيك ليلي + ملخص مالي + حقول الاشتقاق.
     * لحظة الحساب موحدة عبر [nowMillis] (توقيت آسيا/أدن داخلياً عبر
     * [HotelTimeEngine]) لتطابق Dart `EnhancedBookingCalculationService(now)`.
     */
    suspend fun calculateForBooking(
        booking: Booking,
        nowMillis: Long = HotelTimeEngine.calculationMoment()
    ): BookingCalculationResult =
        calculateInternal(booking, nowMillis, preloaded = null)

    /** مدخلات حجز مُجمّعة سلفاً دفعة واحدة لمسار التقارير الجماعي. */
    private data class PreloadedInputs(
        val storedEntities: List<BookingNightEntity>,
        val roomEntity: RoomEntity?,
        val pendingPriceChange: Pair<String, Double>?,
        val adjustments: List<BookingPriceAdjustmentEntity>,
        val payments: List<Payment>
    )

    private suspend fun calculateInternal(
        booking: Booking,
        nowMillis: Long,
        preloaded: PreloadedInputs?
    ): BookingCalculationResult {
        val context = resolveDateRange(booking, nowMillis)
        val breakdownResult = buildNightlyBreakdownInternal(
            booking, nowMillis, preloaded
        )
        val breakdown = breakdownResult.breakdown
        val summary = buildFinancialSummary(
            booking, breakdown,
            preloaded?.payments ?: loadPayments(booking)
        )
        return BookingCalculationResult(
            breakdown = breakdown,
            financialSummary = summary,
            checkin = context.checkin,
            checkout = context.checkout,
            bookingActive = context.bookingActive,
            stayDurationIso =
                "${HotelTimeEngine.formatIso(context.checkin)}/${HotelTimeEngine.formatIso(context.checkout)}",
            lastNightEpoch = resolveLastNightEpoch(breakdown, context.checkout),
            hotelDayCheckin = HotelTimeEngine.hotelDayKey(context.checkin),
            hotelDayCheckout = HotelTimeEngine.hotelDayKey(context.checkout),
            nightCountResult = breakdownResult.nightCountResult,
            excludedHotelDays = breakdownResult.excludedHotelDays
        )
    }

    /**
     * نسخ حجوزات بأرصدة معاد حسابها من المحرك الموحد على أفق
     * الليالي المنقضية نفسه في الدفع/المغادرة/التسوية، للتقارير
     * وPDF وTelegram بدل كاش قد يتقادم. قراءة فقط: لا كتابة ولا
     * outbox لمجرد بناء تقرير. فشل حجز واحد يبقي كاشه معلناً في
     * موضعه ولا يسقط التقرير كله.
     *
     * الأداء: تجميع مسبق بخمسة استعلامات لكل 200 حجز (ليالٍ/
     * دفعات/تعديلات/غرف/آخر تغيير سعر) وفهرسة في الذاكرة، بدل
     * خمسة استعلامات لكل حجز (N+1) وإعادة تحويل التعديلات لكل
     * ليلة. لحظة حساب واحدة للتقرير كله. النتائج مطابقة لمسار
     * [calculateForBooking] حجزاً حجزاً (اختبار تكافؤ).
     */
    suspend fun withRecomputedBalances(
        bookings: List<Booking>,
        nowMillis: Long = HotelTimeEngine.calculationMoment()
    ): List<Booking> {
        if (bookings.isEmpty()) return bookings
        val result = ArrayList<Booking>(bookings.size)
        for (chunk in bookings.chunked(REPORT_BATCH_SIZE)) {
            val preloadedByBooking = runCatching {
                preloadChunk(chunk)
            }.onFailure { err ->
                android.util.Log.w(
                    "EnhancedBookingCalc",
                    "preloadChunk failed for chunk size=${chunk.size}; falling back per-booking",
                    err
                )
            }.getOrNull()
            for (booking in chunk) {
                result += runCatching {
                    val summary = calculateInternal(
                        booking, nowMillis,
                        preloadedByBooking?.get(booking.id)
                    ).financialSummary
                    booking.copy(
                        totalDueCached = summary.totalDue,
                        remainingBalanceCached = summary.remainingBalance,
                        totalNightsCached = summary.totalNights
                    )
                }.onFailure { err ->
                    android.util.Log.w(
                        "EnhancedBookingCalc",
                        "withRecomputedBalances fell back to cache for bookingId=${booking.id} uuid=${booking.localUuid}",
                        err
                    )
                }.getOrDefault(booking)
            }
        }
        return result
    }

    /** تجميع مدخلات دفعة حجوزات وفهرستها بالرقمي وUUID معاً. */
    private suspend fun preloadChunk(
        chunk: List<Booking>
    ): Map<Long, PreloadedInputs> {
        val ids = chunk.map { it.id }
        val uuids = chunk.map { it.localUuid }
            .filter { it.isNotBlank() }.distinct()
            .ifEmpty { listOf("") }
        val roomNumbers = chunk.map { it.roomNumber }
            .filter { it.isNotBlank() }.distinct()
            .ifEmpty { listOf("") }
        val nights = nightsDao.getByBookingsOrUuidsIncludingDeleted(ids, uuids)
        val payments = paymentsDao.getByBookingsOrUuidsOnce(ids, uuids)
        val adjustments = bookingPriceAdjustmentsDao
            .getActiveByBookingsOrIds(ids, uuids)
            .filter { it.reason != "legacy_discount" }
        val rooms = roomsDao.getByNumbers(roomNumbers)
        val roomUuids = rooms.map { it.localUuid }
            .filter { it.isNotBlank() }.distinct()
            .ifEmpty { listOf("") }
        val latestPriceByRoom = priceAdjustmentsDao
            ?.latestForRooms(roomUuids)
            ?.groupBy { it.targetUuid }
            ?.mapValues { (_, rows) -> rows.first() }
            .orEmpty()

        val nightsById = nights.groupBy { it.bookingLocalId }
        val nightsByUuid = nights
            .filter { !it.bookingUuidCache.isNullOrBlank() }
            .groupBy { it.bookingUuidCache!! }
        val paymentsById = payments
            .filter { it.bookingLocalId != null }
            .groupBy { it.bookingLocalId!! }
        val paymentsByUuid = payments
            .filter { !it.bookingUuidCache.isNullOrBlank() }
            .groupBy { it.bookingUuidCache!! }
        val adjustmentsById = adjustments
            .filter { it.bookingLocalId != null }
            .groupBy { it.bookingLocalId!! }
        val adjustmentsByUuid = adjustments.flatMap { adj ->
            listOfNotNull(
                adj.bookingLocalUuid.takeIf { it.isNotBlank() },
                adj.bookingUuid?.takeIf { it.isNotBlank() }
            ).distinct().map { it to adj }
        }.groupBy({ it.first }, { it.second })
        val roomsByNumber = rooms.associateBy { it.roomNumber }

        return chunk.associate { booking ->
            val room = roomsByNumber[booking.roomNumber]
            val roomRate = wholeRiyals(room?.price ?: 0.0)
            booking.id to PreloadedInputs(
                storedEntities = (
                    nightsById[booking.id].orEmpty() +
                        nightsByUuid[booking.localUuid].orEmpty()
                    ).distinctBy { it.id },
                roomEntity = room,
                pendingPriceChange = room?.let {
                    pendingFrom(latestPriceByRoom[it.localUuid], roomRate)
                },
                adjustments = (
                    adjustmentsById[booking.id].orEmpty() +
                        adjustmentsByUuid[booking.localUuid].orEmpty()
                    ).distinctBy { it.id }
                    .sortedByDescending { it.id },
                payments = (
                    paymentsById[booking.id].orEmpty() +
                        paymentsByUuid[booking.localUuid].orEmpty()
                    ).distinctBy { it.id }
                    .map { it.toDomain() }
            )
        }
    }

    // ─── التفكيك الليلي ──────────────────────────────────────────

    /**
     * تفكيك كل ليلة: دفتر الليالي المخزن هو المصدر لحجز مكتمل فعلاً
     * (أسعار مجمدة فعلها، لا تُعاد تسعيرها بسعر الغرفة الحالي)، وصف بلا
     * دفتر أو إقامة سارية يُعاد بناؤه من سعر الغرفة الحالي وخصم الحجز
     * وتعديلات booking_price_adjustments النشطة (نظير `_buildNightlyBreakdown`).
     */
    suspend fun buildNightlyBreakdown(
        booking: Booking,
        nowMillis: Long = HotelTimeEngine.calculationMoment()
    ): List<NightlyBreakdown> =
        buildNightlyBreakdownInternal(booking, nowMillis, preloaded = null)
            .breakdown

    /** تفكيك + عقد الفجوة/السقف الذي بُني عليه — لا ترقيع عند مستدعٍ. */
    private data class BreakdownResult(
        val breakdown: List<NightlyBreakdown>,
        val excludedHotelDays: Set<String>,
        val nightCountResult: HotelTimeEngine.NightCountResult
    )

    private suspend fun buildNightlyBreakdownInternal(
        booking: Booking,
        nowMillis: Long,
        preloaded: PreloadedInputs?
    ): BreakdownResult {
        // الدفتر شاملاً قبور فجوة الإلغاء: أيامها المستبعدة جزء
        // من عقد الحساب هنا، فلا يصفّي مستدعٍ breakdown بعده.
        val storedEntities = preloaded?.storedEntities
            ?: nightsDao.getAllByBookingOrUuidIncludingDeleted(
                booking.id, booking.localUuid.ifBlank { null }
            )
        val stored = storedEntities.map { it.toDomain() }
            .sortedBy { CurrencyFormatter.normalizeDigits(it.hotelDayKey) }
        val excludedHotelDays = stored.cancelledGapDays()
        val liveStored = stored.billableNights()
        val context = resolveDateRange(booking, nowMillis)
        // نظير Dart: دخول غير قابل للتحليل يسقط إلى لحظة الحساب في
        // _resolveDateRange (l.924) فتُبنى ليلة واحدة — لا قائمة فارغة.
        val checkinMillis = context.checkin
        val effectiveCheckout = context.checkout
        val nightCountResult = HotelTimeEngine.nightCount(
            checkinMillis, effectiveCheckout
        )
        val nightsCount =
            (nightCountResult as? HotelTimeEngine.NightCountResult.Valid)
                ?.nights ?: 0
        fun result(breakdown: List<NightlyBreakdown>) = BreakdownResult(
            breakdown, excludedHotelDays, nightCountResult
        )
        // إقامة مكتملة بدفتر: محرك التسعير الواحد في BookingFinancials
        // يعيد بناء الدفتر بحدّي الوصول/الخروج وسعر كل ليلة الأصلي —
        // تقصير/تمديد/تقديم وصول لا يُسعَّر بسعر الغرفة الحالي ولا
        // يبقي ليالٍ خارج النطاق، والمستحق هنا يساوي BookingFinancials
        // حرفياً. مجال معكوس/مستقبلي يعيد قائمة فارغة صريحة.
        // دفتر مكتملة مرفوض بوصول قابل للتحليل: توليف المقاطع
        // بسعر الغرفة وحده، بلا أساسات دفتر متسخ/قبور.
        var rejectedCompletedLedger = false
        if (stored.isNotEmpty() &&
            BookingFinancials.isCompletedStay(booking, nowMillis)
        ) {
            val adjustmentEntities = preloaded?.adjustments
                ?: activeAdjustments(booking)
            completedBreakdown(booking, stored, adjustmentEntities, nowMillis)
                ?.let { return result(it.second) }
            // وصول غير قابل للتحليل وحده يسقط للدفتر المجمّد كما كان:
            // لا نطاق يُبنى عليه، وليالٍ بعد يوم الخروج لا تدخل،
            // وقبور الفجوة لا تدخل أبداً. وصول قابل للتحليل مع دفتر
            // مرفوض (كل قبور/متسخ) لا يُسعَّر من المجمّد المتسخ ولا
            // صفراً: يتابع توليف المقاطع أدناه بسعر الغرفة.
            if (HotelTimeEngine.parseDate(booking.checkinDate) == null) {
                val checkoutDay =
                    HotelTimeEngine.hotelDayKey(effectiveCheckout)
                val frozen = liveStored.filter {
                    CurrencyFormatter.normalizeDigits(it.hotelDayKey) <=
                        checkoutDay
                }
                return result(
                    (frozen.ifEmpty { liveStored }).map { it.toBreakdown() }
                )
            }
            rejectedCompletedLedger = true
        }
        // فوق سقف الليالي: تجميد معلن على الدفتر الحي المخزن —
        // إقامة 2026-01-01 عند 2027-01-02 تبقي 366×100=36,600،
        // لا تفكيك فارغ يدفن الليالي ويصفّر الكاش عند إعادة البناء.
        if (nightCountResult is HotelTimeEngine.NightCountResult.OverCap) {
            return result(liveStored.map { it.toBreakdown() })
        }
        // وصول مستقبلي/مجال معكوس: صفر صريح مصنّف، لا ليلة وهمية.
        if (nightsCount <= 0) return result(emptyList())

        // تقسيم الإقامة عند نقل الغرفة (قرار المالك 2026-12-18): الليالي
        // المنقضية قبل اليوم الفندقي الجاري تحتفظ بسعر أساسها المخزن في
        // دفتر الليالي (سعر الغرفة التي قضاها النزيل فعلاً مع تعديلاتها)،
        // والليلة الجارية والقادمة بسعر الغرفة الحالية. لا إعادة تسعير
        // للماضي عند النقل، والنقل المتكرر يجمّد كل مقطع بسعره، والتمديد
        // بعد النقل بالسعر الجديد، والمغادرة تجمّد الكل من الدفتر.
        // ليلة منقضية بلا صف مخزن (حجز مسحوب بلا ليالٍ) تسقط لسعر الغرفة
        // الحالية لعدم وجود مصدر تاريخي. أثر جانبي مقصود ومتسق: تعديل
        // سعر الغرفة نفسه لا يعيد تسعير الليالي المنقضية أيضاً.
        val roomEntity = if (preloaded != null) {
            preloaded.roomEntity
        } else {
            roomsDao.getByNumber(booking.roomNumber)
        }
        val roomRate = wholeRiyals(roomEntity?.price ?: 0.0)
        val pendingPriceChange = if (preloaded != null) {
            preloaded.pendingPriceChange
        } else {
            roomEntity?.let { pendingRoomPriceChange(it.localUuid, roomRate) }
        }
        val currentHotelDay = HotelTimeEngine.hotelDayKey(nowMillis)
        val storedLiveByDay = storedEntities
            .filter {
                it.deletedAt == null &&
                    normalizedHotelDayKey(it.hotelDayKey) !in excludedHotelDays
            }
            .groupBy { CurrencyFormatter.normalizeDigits(it.hotelDayKey) }
            .mapValues { (_, rows) ->
                rows.maxWithOrNull(
                    compareBy({ it.updatedAt }, { it.version }, { it.localUuid })
                )
            }
        val firstDayStart = HotelTimeEngine.hotelDayStart(checkinMillis)
        // مقاطع تقويمية ثم استبعاد أيام فجوة الإلغاء من العقد:
        // Jan1..Jan3 + Jan6 مفوترة وJan4..Jan5 خارجة أصلاً.
        val segments = (0 until nightsCount).map { index ->
            val start = if (index == 0) checkinMillis else firstDayStart + index * DAY_MILLIS
            // نظير _buildNightSegments (l.1105-1113): أرضية +دقيقة للشريحة
            // الأخيرة فقط؛ البينية تنتهي عند بداية اليوم الفندقي التالي
            // حرفياً حتى لو دخل النزيل قبلها بأقل من دقيقة.
            val end = if (index == nightsCount - 1) {
                if (effectiveCheckout > start) effectiveCheckout else start + 60_000L
            } else firstDayStart + (index + 1) * DAY_MILLIS
            NightSegment(
                key = HotelTimeEngine.hotelDayKey(firstDayStart + index * DAY_MILLIS),
                start = start,
                end = end
            )
        }.filter { it.key !in excludedHotelDays }
        val nightKeys = segments.map { it.key }
        val adjustments = preloaded?.adjustments
            ?: activeAdjustments(booking)
        // تحويل التعديلات للمجال مرة واحدة لا لكل ليلة.
        val domainAdjustments = adjustments.map { it.toDomain() }

        return result(segments.map { segment ->
            val key = segment.key
            val (rawAdjustment, applied) =
                adjustmentsForNight(
                    key, nightKeys, adjustments, domainAdjustments, booking
                )
            // كل المبالغ ريالات صحيحة بلا كسور (قرار المالك): الأساس
            // والتعديل والنهائي تُقتطع قبل أي جمع أو تخزين.
            val rawAdjustmentWhole = wholeRiyals(rawAdjustment)
            val storedBase = if (!rejectedCompletedLedger &&
                key < currentHotelDay
            ) {
                storedLiveByDay[key]?.let { wholeRiyals(storedBaseRate(it)) }
                    ?.takeIf { it > 0 }
            } else {
                null
            }
            val baseRate = storedBase ?: if (
                !rejectedCompletedLedger &&
                pendingPriceChange != null && key < pendingPriceChange.first
            ) {
                pendingPriceChange.second
            } else {
                roomRate
            }
            // ليلة ماضية بلا أساس مخزن لا تُقدَّم بسعر الغرفة الحالية
            // كحقيقة: baseKnown=false حتى ترفض التسوية إعادة تسعيرها
            // أو تعلّمها في المعاينة.
            val baseKnown = storedBase != null || key >= currentHotelDay
            // التعديل الموجب نفسه مقصوص عند 99× الأساس فلا يتضخم
            // مجموع الملخص فوق سقف النهائي 100×؛ السالب كامل.
            val adjustmentAmount =
                cappedAdjustmentAmount(baseRate, rawAdjustmentWhole)
            // النهائي المعروض/المخزن لا سالب، والتعديل السالب يبقى
            // كاملاً فلا يضيع فائض خصم قائم بقصّه عند -base.
            val finalRate = wholeRiyals(
                (baseRate + adjustmentAmount).coerceIn(0.0, baseRate * 100.0)
            )
            NightlyBreakdown(
                hotelDayKey = key,
                nightStart = HotelTimeEngine.formatIso(segment.start),
                nightEnd = HotelTimeEngine.formatIso(segment.end),
                baseRate = baseRate,
                adjustmentAmount = adjustmentAmount,
                finalRate = finalRate,
                appliedAdjustments = applied,
                baseKnown = baseKnown
            )
        })
    }

    /**
     * آخر تغيير سعر مسجل لم يسرِ بعد وسعر الغرفة الحالي هو قيمته
     * الجديدة: (يوم السريان الفندقي، السعر السابق) — قبله يبقى
     * السابق ومنه يسري الجديد، لا من لحظة إدخاله (نظير Dart).
     */
    private suspend fun pendingRoomPriceChange(
        roomUuid: String,
        currentRoomRate: Double
    ): Pair<String, Double>? {
        if (roomUuid.isBlank()) return null
        val latest = priceAdjustmentsDao?.latestForRoom(roomUuid)
        return pendingFrom(latest, currentRoomRate)
    }

    private fun pendingFrom(
        latest: PriceAdjustmentEntity?,
        currentRoomRate: Double
    ): Pair<String, Double>? {
        if (latest == null) return null
        if (latest.hotelDayKey.isBlank()) return null
        if (wholeRiyals(latest.newValue) != currentRoomRate) return null
        val previous = wholeRiyals(latest.previousValue)
        if (previous <= 0) return null
        return latest.hotelDayKey to previous
    }

    // ─── الملخص المالي ───────────────────────────────────────────

    /**
     * الملخص من التفكيك: المستحق = Σ السعر النهائي، والخصم الكلي
     * (`total`) يُطرح مرة واحدة هنا مع قيد `[0, المستحق]` — لا يُوزَّع
     * على الليالي (نظير `_buildFinancialSummary` l.575-581)، والمدفوع
     * يستثني الملغاة والأرصدة المعلقة والمحذوفة بلا فلتر نوع إيراد —
     * كل مبلغ استُلم فعلاً يُحتسب (نظير `totalPaymentsForBooking`)،
     * والمتبقي يُحفظ سالباً (رصيد دائن للضيف).
     */
    fun buildFinancialSummary(
        booking: Booking,
        breakdown: List<NightlyBreakdown>,
        payments: List<Payment>
    ): FinancialSummary {
        val subtotal = wholeRiyals(breakdown.sumOf { wholeRiyals(it.baseRate) })
        // صافي موقّع مقصوص موجباً عند 100× أساس كل ليلة في المجموع
        // نفسه لا النهائي وحده، وفائض خصم ليلة يقاصّ ليالٍ أخرى
        // ولا يُقصّ بجمع النهائيات المقصوصة عند صفر وحدها.
        val signedDue = wholeRiyals(
            breakdown.sumOf {
                cappedNightNet(
                    it.baseRate,
                    wholeRiyals(it.baseRate) +
                        wholeRiyals(it.adjustmentAmount)
                )
            }
        )
        var totalAdjustments = wholeRiyals(signedDue - subtotal)
        var totalDue = signedDue.coerceAtLeast(0.0)
        val totalDiscount =
            if (booking.discount > 0 && booking.discountType == "total") {
                wholeRiyals(booking.discount)
            } else {
                0.0
            }
        if (totalDiscount > 0) {
            // لا ليالٍ مجانية من خصم كلي مخزّن: حدّ ريال لكل ليلة موجبة.
            val floor = BookingFinancials.minNetTotal(breakdown.map { it.finalRate })
                .coerceAtMost(totalDue)
            val discountedDue = (signedDue - totalDiscount)
                .coerceIn(floor, totalDue)
            totalAdjustments -= (totalDue - discountedDue)
            totalDue = discountedDue
        }
        val excessDiscount = wholeRiyals(
            (totalDue - (signedDue - totalDiscount)).coerceAtLeast(0.0)
        )
        val totalPaid = wholeRiyals(validPayments(booking, payments).sumOf { wholeRiyals(it.amount) })
        val remaining = wholeRiyals(totalDue - totalPaid)
        return FinancialSummary(
            subtotal = subtotal,
            totalAdjustments = totalAdjustments,
            totalDue = totalDue,
            totalPaid = totalPaid,
            remainingBalance = remaining,
            totalNights = breakdown.size,
            isFullyPaid = remaining <= 0,
            excessDiscount = excessDiscount
        )
    }

    // ─── إعادة الحساب بعد السحب ──────────────────────────────────

    /**
     * إعادة بناء الإجماليات المخزنة لحجز واحد بعد دورة سحب مؤثرة — يُستدعى
     * لكل كيان في BookingDerivedRefreshService.DERIVED_REFRESH_ENTITIES
     * (bookings/booking_nights/payments/price_adjustments/
     * booking_price_adjustments/payment_voids) عبر بوابة affectsDerived.
     *
     * @return true إذا أُعيد البناء فعلاً.
     */
    suspend fun recalculateAfterSync(
        bookingId: Long,
        nowMillis: Long = HotelTimeEngine.calculationMoment()
    ): Boolean {
        val booking = bookingsDao.getById(bookingId)?.toDomain() ?: return false
        val result = calculateForBooking(booking, nowMillis)
        // فوق السقف بلا دفتر حي: تجميد معلن يحفظ الكاش القائم،
        // لا صفر يكتب فوق مستحق معروف بعد سحب.
        if (result.nightCountResult is
                HotelTimeEngine.NightCountResult.OverCap &&
            result.breakdown.isEmpty()
        ) {
            return false
        }
        bookingsDao.updateFinancialCache(
            id = bookingId,
            nights = result.financialSummary.totalNights,
            due = result.financialSummary.totalDue,
            paid = result.financialSummary.totalPaid,
            remaining = result.financialSummary.remainingBalance,
            fullyPaid = result.financialSummary.isFullyPaid,
            stayDurationIso = result.stayDurationIso,
            lastNightEpoch = result.lastNightEpoch,
            hotelDayCheckin = result.hotelDayCheckin,
            hotelDayCheckout = result.hotelDayCheckout
        )
        return true
    }

    /**
     * Materialize an active calculation without replacing rows blindly:
     * ليلة موجودة بنفس اليوم تُحدّث في مكانها مع الحفاظ على `localUuid`
     * (وإحياؤها إن كانت محذوفة ناعمياً)، وليلة جديدة تحصل على معرّف حتمي
     * `IdGen.bookingNightUuid`، وليلة خارج الحساب الجديد تُحذف حذفاً ناعماً
     * مع tombstone `delete` في الـoutbox عند `enqueueOutbox=true` (نظير
     * outbox `_replaceBookingNights` في Dart)، والصف غير المتغير يُتخطى
     * بلا كتابة أو عملية outbox.
     */
    suspend fun rebuildActiveNights(
        booking: Booking,
        breakdown: List<NightlyBreakdown>,
        enqueueOutbox: Boolean,
        allowBookingNights: Boolean = false
    ) {
        warnIfMergedFreeNights(booking, breakdown)
        rebuildActiveNightsInternal(booking, breakdown, enqueueOutbox, allowBookingNights)
    }

    /**
     * كشف مرئي (P1 من تدقيق المزامنة متعددة الأجهزة): `guardFreeNights`
     * في [GuestPriceAdjustmentService] يمنع "لا ليالٍ مجانية" فقط ضمن
     * معاملة الكتابة المحلية على جهاز واحد — تعديلان مبرَّران من
     * جهازين غير متصلين يجتازان الحارس كلٌ منفرداً ثم يصلان عبر
     * السحب فيُدمجان هنا بلا أي حارس يراهما معاً. هذا لا يغيّر حساب
     * المال (المقاصة عبر ليالٍ أخرى سياسة موثقة ومتعمدة في
     * [GuestSettlementEngine]) بل يسجّل تحذيراً غير قاتل يراه المشغل
     * في شاشة تشخيص المزامنة بدل أن يُحسم صامتاً بلا أثر — أي قرار
     * تصحيحي (رفض/تعديل تلقائي) يحتاج سياسة محاسبية صريحة من المالك
     * أولاً، فهذا تعمداً كشف لا تصحيح.
     */
    private fun warnIfMergedFreeNights(booking: Booking, breakdown: List<NightlyBreakdown>) {
        val violations = breakdown.filter { it.baseRate > 0 && it.finalRate < 1.0 }
        if (violations.isEmpty()) return
        val message = "تعديلات مدموجة من أكثر من جهاز أنتجت ليلة صافيها أقل من ريال " +
            "للحجز #${booking.id} (${booking.localUuid.take(8)}) — الأيام: " +
            violations.take(5).joinToString(", ") { it.hotelDayKey }
        Log.w("EnhancedBookingCalc", message)
        val prefs = preferences ?: return
        runCatching {
            prefs.recordSyncError(
                operation = "merged_free_night_violation",
                message = message,
                pullCursor = prefs.getLastPullCursor(),
                deviceId = prefs.getDeviceId()
            )
        }
    }

    private suspend fun rebuildActiveNightsInternal(
        booking: Booking,
        breakdown: List<NightlyBreakdown>,
        enqueueOutbox: Boolean,
        allowBookingNights: Boolean
    ) = inTransaction {
        // ذرّية #11: حذف القبور + كتابة الليالي + enqueue في معاملة واحدة —
        // فشل منتصف إعادة البناء لا يترك دفتراً نصف مكتوب بلا رفع.
        val now = System.currentTimeMillis() / 1000L
        val nowIso = java.time.Instant.ofEpochSecond(now).toString()
        val desired = breakdown.map { it.hotelDayKey }.toSet()
        // نظير مطابقة Dart (l.746-758): كل الصفوف بما فيها المحذوفة،
        // والمختار لكل يوم هو الحي إن وُجد وإلا القبر (للإحياء) — لا
        // getByNaturalKey بلا ترتيب قد يعيد القبر رغم وجود نسخة حية.
        // صفوف الحجز بالرقمي المحلي وصفوفه بذاكرة UUID معاً: ليلة حية
        // بنفس (booking_uuid_cache, hotel_day_key) لكن booking_local_id
        // يشير لحجز آخر (رابط قديم) يجب أن تُرى هنا، وإلا اصطدم
        // الإدراج/الإحياء بالقيد الفريد الجزئي أو بقي مكرر حي خارج
        // دفتر الحجز. الذاكرة هي الرابط الحاكم (مبدأ المالك).
        val allExisting = (
            nightsDao.getAllByBookingIncludingDeleted(booking.id) +
                if (booking.localUuid.isNotBlank()) {
                    nightsDao.getAllByBookingUuidCacheIncludingDeleted(booking.localUuid)
                } else {
                    emptyList()
                }
            ).distinctBy { it.id }
        val existingByDay = mutableMapOf<String, com.marina.marina.data.local.entity.BookingNightEntity>()
        for (row in allExisting) {
            val prev = existingByDay[row.hotelDayKey]
            // المختار لكل يوم: الحي قبل القبر، وبين الأحياء/القبور
            // قاعدة dedupe الحتمية (updated_at ثم version ثم
            // local_uuid) بلا id — نفس فائز ترحيل 81→82 وD1 0019.
            val rowWins = prev == null ||
                (prev.deletedAt != null && row.deletedAt == null) ||
                ((prev.deletedAt == null) == (row.deletedAt == null) &&
                    (row.updatedAt > prev.updatedAt ||
                        (row.updatedAt == prev.updatedAt &&
                            (row.version > prev.version ||
                                (row.version == prev.version &&
                                    row.localUuid < prev.localUuid)))))
            if (rowWins) existingByDay[row.hotelDayKey] = row
        }
        // ③ الزائدة والمكررة الحية غير المختارة → حذف ناعم + tombstone
        // عند enqueueOutbox فقط (نظير Dart l.762-799).
        for (current in allExisting) {
            if (current.deletedAt != null) continue
            val chosen = existingByDay[current.hotelDayKey]
            if (current.hotelDayKey in desired && chosen?.id == current.id) continue
            val deleted = current.copy(
                localUuid = current.localUuid.ifBlank {
                    IdGen.bookingNightUuidOrRandom(booking.localUuid, current.hotelDayKey)
                },
                deletedAt = now,
                updatedAt = now,
                lastModified = if (enqueueOutbox) now else current.lastModified,
                lastModifiedEpoch = if (enqueueOutbox) now else current.lastModifiedEpoch,
                // كتابة مشتقة لا ترفع version إلا على مسار التعديل المحلي —
                // نظير حراسة lastModified في Dart وrefreshCompletedStay.
                version = if (enqueueOutbox) current.version + 1 else current.version
            )
            nightsDao.update(deleted)
            if (enqueueOutbox) {
                // الحمولة الكيان المحفوظ كاملاً (id/version/last_modified...) لا نموذج المجال الناقصها.
                outboxRepository.enqueueObject(
                    "booking_nights", "delete", deleted.localUuid, deleted,
                    baseObject = current,
                    allowBookingNights = allowBookingNights
                )
            }
        }
        breakdown.forEachIndexed { index, night ->
            // نظير Dart l.801-804: sequence يبدأ من 1 لا 0.
            val sequence = index + 1
            // صف بالمعرّف الحتمي لهذا (حجز، يوم) خارج مجموعتي البحث
            // (ذاكرة/رقمي قديمان) يُحدَّث في مكانه بدل إدراج يصطدم
            // بفهرس local_uuid الفريد.
            val deterministicRow = booking.localUuid.takeIf { it.isNotBlank() }
                ?.let { uuid ->
                    nightsDao.getByLocalUuid(
                        IdGen.bookingNightUuid(uuid, night.hotelDayKey)
                    )
                }
            val ownedDeterministicRow = deterministicRow?.takeIf { row ->
                IdGen.ownsDeterministicRow(
                    row.bookingLocalId, row.bookingUuidCache,
                    booking.id, booking.localUuid
                )
            }
            val current = existingByDay[night.hotelDayKey]
                ?: ownedDeterministicRow
            val appliedJson = night.appliedAdjustments.takeIf { it.isNotEmpty() }
                ?.let { gson.toJson(it) }
            val appliedUuid = night.appliedAdjustments.singleOrNull()?.uuid
            val stableUuid = current?.localUuid?.takeIf { it.isNotBlank() }
                ?: if (deterministicRow != null && ownedDeterministicRow == null) {
                    java.util.UUID.randomUUID().toString()
                } else {
                    IdGen.bookingNightUuidOrRandom(booking.localUuid, night.hotelDayKey)
                }
            val base = current ?: com.marina.marina.data.local.entity.BookingNightEntity(
                bookingLocalId = booking.id,
                hotelDayKey = night.hotelDayKey,
                nightStart = night.nightStart,
                nightEnd = night.nightEnd,
                localUuid = stableUuid,
                createdAt = now,
                origin = "derived",
                bookingUuidCache = booking.localUuid
            )
            // نظير فحص `unchanged` في Dart (l.816-828): صف حي بقيم مطابقة
            // بلا كتابة ولا outbox. nightStart/nightEnd لا يدخلان الفحص.
            if (current != null && current.deletedAt == null &&
                current.nightlyRate == night.finalRate &&
                current.baseRate == night.baseRate &&
                current.adjustment == night.adjustmentAmount &&
                current.finalRate == night.finalRate &&
                current.appliedAdjustmentUuid == appliedUuid &&
                current.appliedAdjustmentsJson == appliedJson &&
                current.sequence == sequence &&
                current.bookingUuidCache == booking.localUuid &&
                current.bookingLocalId == booking.id
            ) {
                return@forEachIndexed
            }
            val updated = base.copy(
                id = base.id,
                bookingLocalId = booking.id,
                bookingUuidCache = booking.localUuid,
                hotelDayKey = night.hotelDayKey,
                // نظير Dart l.831-854: تحديث الصف القائم لا يمس
                // nightStart/nightEnd (تُكتب عند الإدراج فقط، l.877-878).
                nightStart = base.nightStart,
                nightEnd = base.nightEnd,
                nightlyRate = night.finalRate,
                baseRate = night.baseRate,
                adjustment = night.adjustmentAmount,
                finalRate = night.finalRate,
                appliedAdjustmentUuid = appliedUuid,
                appliedAdjustmentsJson = appliedJson,
                sequence = sequence,
                // إحياء القبر: مسح deletedAt وdeletedAtIso معاً (Dart l.835-836).
                deletedAt = null,
                deletedAtIso = null,
                createdAtIso = if (current == null) nowIso else base.createdAtIso,
                updatedAt = now,
                updatedAtIso = nowIso,
                createdAtEpoch = if (current == null) now else base.createdAtEpoch,
                lastModified = if (enqueueOutbox) now else base.lastModified,
                lastModifiedEpoch = when {
                    enqueueOutbox -> now
                    current == null -> 0L
                    else -> base.lastModifiedEpoch
                },
                version = when {
                    current == null -> 1
                    enqueueOutbox -> current.version + 1
                    else -> current.version
                },
                localUuid = stableUuid,
                origin = if (current == null) "derived" else base.origin
            )
            // تحديث في المكان للصف القائم (حي أو قبر يُحيا) وإدراج
            // للجديد فقط: insert الآن ABORT لا REPLACE، فالإدراج فوق
            // قائم كان سيحذف المتعارض صامتاً أو يرمي تعارضاً.
            val writtenId = if (current == null) {
                nightsDao.insert(updated)
            } else {
                nightsDao.update(updated)
                updated.id
            }
            // يوم مكرر داخل breakdown نفسه: الكتابة الثانية تحدّث الصف
            // المكتوب تواً في مكانه فلا يبقى صفان حيان لليوم نفسه.
            existingByDay[night.hotelDayKey] = updated.copy(id = writtenId)
            if (enqueueOutbox) {
                // الحمولة الكيان المحفوظ كاملاً (id/version/last_modified...) لا نموذج المجال الناقصها.
                outboxRepository.enqueueObject(
                    "booking_nights",
                    if (current == null) "insert" else "update",
                    updated.localUuid,
                    updated.copy(id = writtenId),
                    baseObject = current,
                    allowBookingNights = allowBookingNights
                )
            }
        }
    }

    // ─── الإقامة المكتملة (مجمّدة) ───────────────────────────────

    /**
     * حجز مكتمل بليالٍ مخزنة: يُعاد بناء دفتره مادياً بمحرك
     * [BookingFinancials.rebuildCompletedNights] الواحد — حدّا
     * الوصول/الخروج يقصّان الليالي خارجهما (حذف ناعم + tombstone
     * عند الرفع)، والتمديد يُدرج ليالي بسعر الليلة الأصلية الأقرب،
     * والتسلسل يُرقَّم من 1، والهويات القائمة تُحفظ. لا إعادة
     * تسعير بسعر الغرفة الحالي أبداً. تعديلات مجدولة نشطة تُعاد
     * على الأساس التاريخي؛ وبلاها يبقى نهائي كل ليلة مخزنة كما
     * ورد (خصمها الإرثي منعكس فيه) وتُحفظ JSON/هوية تعديلها.
     * وصول غير قابل للتحليل وحده يسقط للمسار المجمّد القديم.
     * صف مكتمل بلا ليالٍ يتولاه مسار التقدير في BookingDerivedRefreshService.
     *
     * @return true إذا أُعيد البناء من ليالٍ مخزنة فعلاً.
     */
    suspend fun refreshCompletedStay(
        booking: Booking,
        enqueueOutbox: Boolean = false,
        allowBookingNights: Boolean = false
    ): Boolean = inTransaction {
        // شاملاً قبور الفجوة لعقد الاستبعاد، والحية وحدها دفتر.
        val storedAll = nightsDao.getAllByBookingOrUuidIncludingDeleted(
            booking.id, booking.localUuid.ifBlank { null }
        )
        val stored = storedAll.filter {
            it.deletedAt == null &&
                it.origin != BookingNight.CANCELLED_GAP_ORIGIN
        }
        if (stored.isEmpty()) return@inTransaction false
        val adjustmentEntities = activeAdjustments(booking)
        val completed = completedBreakdown(
            booking, storedAll.map { it.toDomain() }, adjustmentEntities,
            System.currentTimeMillis()
        )
        if (completed != null) {
            val (rebuild, breakdown) = completed
            val nowSec = System.currentTimeMillis() / 1000L
            val nowIso = java.time.Instant.ofEpochSecond(nowSec).toString()
            val entityById = stored.associateBy { it.id }
            val keptIds = mutableSetOf<Long>()
            rebuild.forEachIndexed { index, night ->
                val breakdownNight = breakdown[index]
                val sourceEntity = night.storedNight?.id
                    ?.let { entityById[it] }
                // JSON/هوية التعديل: مصدر مجدول حالي أو ليلة مولّدة
                // يكتبانه؛ ليلة مخزنة بلا مصدر مجدول تحفظ تاريخها.
                val writeApplied = adjustmentEntities.isNotEmpty() ||
                    sourceEntity == null
                // فرع الحفظ يشترط الصف القائم صراحة فيثبت عدم
                // فراغه للمترجم، بدل الاعتماد على استنتاج writeApplied
                // عبر متغير وسيط لا يراه فحص الفراغ.
                val json = when {
                    writeApplied -> breakdownNight.appliedAdjustments
                        .takeIf { it.isNotEmpty() }
                        ?.let { gson.toJson(it) }
                    sourceEntity != null -> sourceEntity.appliedAdjustmentsJson
                    else -> null
                }
                val appliedUuid = when {
                    writeApplied ->
                        breakdownNight.appliedAdjustments.singleOrNull()?.uuid
                    sourceEntity != null -> sourceEntity.appliedAdjustmentUuid
                    else -> null
                }
                if (sourceEntity != null) {
                    keptIds += sourceEntity.id
                    val stableUuid = sourceEntity.localUuid.ifBlank {
                        IdGen.bookingNightUuidOrRandom(
                            booking.localUuid, night.hotelDayKey
                        )
                    }
                    val changed = sourceEntity.localUuid != stableUuid ||
                        sourceEntity.bookingLocalId != booking.id ||
                        (booking.localUuid.isNotBlank() &&
                            sourceEntity.bookingUuidCache != booking.localUuid) ||
                        sourceEntity.hotelDayKey != night.hotelDayKey ||
                        sourceEntity.baseRate != night.baseRate ||
                        sourceEntity.adjustment != night.adjustmentAmount ||
                        sourceEntity.finalRate != night.finalRate ||
                        sourceEntity.nightlyRate != night.finalRate ||
                        sourceEntity.sequence != index + 1 ||
                        sourceEntity.appliedAdjustmentsJson != json ||
                        sourceEntity.appliedAdjustmentUuid != appliedUuid
                    if (changed) {
                        val written = sourceEntity.copy(
                            localUuid = stableUuid,
                            bookingLocalId = booking.id,
                            bookingUuidCache = booking.localUuid
                                .ifBlank { sourceEntity.bookingUuidCache },
                            hotelDayKey = night.hotelDayKey,
                            baseRate = night.baseRate,
                            adjustment = night.adjustmentAmount,
                            finalRate = night.finalRate,
                            nightlyRate = night.finalRate,
                            sequence = index + 1,
                            appliedAdjustmentsJson = json,
                            appliedAdjustmentUuid = appliedUuid,
                            updatedAt = nowSec,
                            updatedAtIso = nowIso,
                            // كتابة مشتقة لا ترفع version/lastModified
                            // إلا على مسار تعديل المستخدم المرفوع.
                            lastModified = if (enqueueOutbox) nowSec
                            else sourceEntity.lastModified,
                            lastModifiedEpoch = if (enqueueOutbox) nowSec
                            else sourceEntity.lastModifiedEpoch,
                            version = if (enqueueOutbox) {
                                sourceEntity.version + 1
                            } else {
                                sourceEntity.version
                            }
                        )
                        nightsDao.update(written)
                        if (enqueueOutbox) {
                            outboxRepository.enqueueObject(
                                "booking_nights", "update",
                                written.localUuid, written,
                                baseObject = sourceEntity,
                                allowBookingNights = allowBookingNights
                            )
                        }
                    }
                } else {
                    // ليلة تمديد: هوية حتمية (حجز، يوم)؛ قبر قائم بها
                    // يُحيا في مكانه بدل إدراج يصطدم بالفهرس الفريد.
                    val deterministicUuid = booking.localUuid
                        .takeIf { it.isNotBlank() }
                        ?.let { IdGen.bookingNightUuid(it, night.hotelDayKey) }
                    val deterministicRow = deterministicUuid
                        ?.let { nightsDao.getByLocalUuid(it) }
                    val existing = deterministicRow?.takeIf { row ->
                        IdGen.ownsDeterministicRow(
                            row.bookingLocalId, row.bookingUuidCache,
                            booking.id, booking.localUuid
                        )
                    }
                    val stableUuid = existing?.localUuid?.takeIf { it.isNotBlank() }
                        ?: deterministicUuid
                            ?.takeIf { deterministicRow == null }
                        ?: java.util.UUID.randomUUID().toString()
                    if (existing != null) keptIds += existing.id
                    val base = existing ?: BookingNightEntity(
                        bookingLocalId = booking.id,
                        hotelDayKey = night.hotelDayKey,
                        nightStart = breakdownNight.nightStart,
                        nightEnd = breakdownNight.nightEnd,
                        localUuid = stableUuid,
                        createdAt = nowSec,
                        createdAtIso = nowIso,
                        createdAtEpoch = nowSec,
                        origin = "derived",
                        bookingUuidCache = booking.localUuid
                    )
                    val written = base.copy(
                        bookingLocalId = booking.id,
                        bookingUuidCache = booking.localUuid
                            .ifBlank { base.bookingUuidCache },
                        hotelDayKey = night.hotelDayKey,
                        nightlyRate = night.finalRate,
                        baseRate = night.baseRate,
                        adjustment = night.adjustmentAmount,
                        finalRate = night.finalRate,
                        sequence = index + 1,
                        appliedAdjustmentsJson = json,
                        appliedAdjustmentUuid = appliedUuid,
                        deletedAt = null,
                        deletedAtIso = null,
                        updatedAt = nowSec,
                        updatedAtIso = nowIso,
                        lastModified = if (enqueueOutbox) nowSec
                        else base.lastModified,
                        lastModifiedEpoch = when {
                            enqueueOutbox -> nowSec
                            existing == null -> 0L
                            else -> base.lastModifiedEpoch
                        },
                        version = when {
                            existing == null -> 1
                            enqueueOutbox -> existing.version + 1
                            else -> existing.version
                        },
                        localUuid = stableUuid
                    )
                    val writtenId = if (existing == null) {
                        nightsDao.insert(written)
                    } else {
                        nightsDao.update(written)
                        written.id
                    }
                    if (enqueueOutbox) {
                        outboxRepository.enqueueObject(
                            "booking_nights",
                            if (existing == null) "insert" else "update",
                            stableUuid, written.copy(id = writtenId),
                            baseObject = existing,
                            allowBookingNights = allowBookingNights
                        )
                    }
                }
            }
            // خارج الحدّين (تقصير/تقديم وصول) أو مكررة: حذف ناعم
            // فلا تقرأها التسوية/التقارير من الدفتر الخام بعد اليوم.
            for (entity in stored) {
                if (entity.id in keptIds || entity.deletedAt != null) continue
                val deleted = entity.copy(
                    localUuid = entity.localUuid.ifBlank {
                        IdGen.bookingNightUuidOrRandom(
                            booking.localUuid,
                            CurrencyFormatter.normalizeDigits(entity.hotelDayKey)
                        )
                    },
                    deletedAt = nowSec,
                    deletedAtIso = nowIso,
                    updatedAt = nowSec,
                    updatedAtIso = nowIso,
                    lastModified = if (enqueueOutbox) nowSec
                    else entity.lastModified,
                    lastModifiedEpoch = if (enqueueOutbox) nowSec
                    else entity.lastModifiedEpoch,
                    version = if (enqueueOutbox) entity.version + 1
                    else entity.version
                )
                nightsDao.update(deleted)
                if (enqueueOutbox) {
                    outboxRepository.enqueueObject(
                        "booking_nights", "delete",
                        deleted.localUuid, deleted,
                        baseObject = entity,
                        allowBookingNights = allowBookingNights
                    )
                }
            }
            val summary = buildFinancialSummary(
                booking, breakdown, loadPayments(booking)
            )
            bookingsDao.updateFinancialCache(
                id = booking.id,
                nights = rebuild.size,
                due = summary.totalDue,
                paid = summary.totalPaid,
                remaining = summary.remainingBalance,
                fullyPaid = summary.isFullyPaid
            )
            return@inTransaction true
        }
        // وصول قابل للتحليل ودفتر مرفوض (كل قبور/متسخ) أو ليست
        // مكتملة: لا إعادة بناء من المجمّد المتسخ — false صريحة
        // فيتولى المستدعي توليف المقاطع/مساره القائم.
        if (HotelTimeEngine.parseDate(booking.checkinDate) != null) {
            return@inTransaction false
        }
        // وصول غير قابل للتحليل وحده: المسار المجمّد القديم بلا نطاق.
        val checkoutDayKey = HotelTimeEngine.computeHotelDayKey(booking.actualCheckout)
        val clipped = if (!checkoutDayKey.isNullOrBlank()) {
            stored.filter { it.hotelDayKey <= checkoutDayKey }
        } else {
            stored
        }
        if (clipped.isEmpty()) return@inTransaction false
        // نظير ترتيب Dart: `ORDER BY hotel_day_key ASC`.
        val ordered = clipped.sortedBy { it.hotelDayKey }
        val nightKeys = ordered.map { it.hotelDayKey }
        val adjustments = activeAdjustments(booking)
        val domainAdjustments = adjustments.map { it.toDomain() }
        val legacyDiscount =
            if (booking.discount > 0 && booking.discountType != "total") {
                wholeRiyals(booking.discount)
            } else {
                0.0
            }
        val hasCurrentSource = adjustments.isNotEmpty() || legacyDiscount > 0
        val now = System.currentTimeMillis() / 1000L
        val breakdown = ordered.map { entity ->
            val historicalBase = storedBaseRate(entity)
            val outcome = if (hasCurrentSource) {
                adjustmentsForNight(
                    entity.hotelDayKey, nightKeys, adjustments,
                    domainAdjustments, booking
                )
            } else {
                entity.adjustment to emptyList()
            }
            val rawAdjustment = wholeRiyals(outcome.first)
            val applied = outcome.second
            val final = wholeRiyals(
                (historicalBase + rawAdjustment).coerceIn(0.0, historicalBase * 100.0)
            )
            // التعديل السالب كاملاً ولو تجاوز الأساس: فائضه محفوظ
            // مرئي في الملخص. الموجب مقصوص عند 99× الأساس فلا
            // يتضخم المجموع فوق سقف النهائي 100×.
            val adjustment =
                cappedAdjustmentAmount(historicalBase, rawAdjustment)
            // بلا مصدر حالي: JSON وهوية التعديل المخزّنة هما بيانات تاريخية
            // مسحوبة — لا تُمحى لأن سجل المصدر لم يصل بعد (نظير
            // `Value.absent` في Dart).
            val json = if (hasCurrentSource) {
                applied.takeIf { it.isNotEmpty() }?.let { gson.toJson(it) }
            } else entity.appliedAdjustmentsJson
            val jsonChanged = json != entity.appliedAdjustmentsJson
            val uuidChanged = hasCurrentSource &&
                applied.singleOrNull()?.uuid != entity.appliedAdjustmentUuid
            if (entity.baseRate != historicalBase || entity.adjustment != adjustment ||
                entity.finalRate != final || entity.nightlyRate != final ||
                jsonChanged || uuidChanged
            ) {
                val written = entity.copy(
                    localUuid = entity.localUuid.ifBlank {
                        IdGen.bookingNightUuidOrRandom(booking.localUuid, entity.hotelDayKey)
                    },
                    baseRate = historicalBase,
                    adjustment = adjustment,
                    finalRate = final,
                    nightlyRate = final,
                    appliedAdjustmentsJson = json,
                    appliedAdjustmentUuid =
                        if (hasCurrentSource) applied.singleOrNull()?.uuid
                        else entity.appliedAdjustmentUuid,
                    updatedAt = now,
                    // كتابة مشتقة: الصف لا يبدو أحدث محلياً إلا على مسار
                    // تعديل المستخدم (نظير `lastModified` المشرط في Dart).
                    lastModified = if (enqueueOutbox) now else entity.lastModified,
                    version = if (enqueueOutbox) entity.version + 1 else entity.version
                )
                nightsDao.update(written)
                if (enqueueOutbox) {
                    // الحمولة هي الصف المكتوب نفسه كاملاً — لا قيم ما قبل إعادة التسعير.
                    outboxRepository.enqueueObject(
                        "booking_nights", "update", written.localUuid, written,
                        baseObject = entity,
                        allowBookingNights = allowBookingNights
                    )
                }
            }
            NightlyBreakdown(
                hotelDayKey = entity.hotelDayKey,
                nightStart = entity.nightStart,
                nightEnd = entity.nightEnd,
                baseRate = historicalBase,
                adjustmentAmount = adjustment,
                finalRate = final,
                appliedAdjustments = if (hasCurrentSource) applied
                else parseAppliedAdjustments(entity.appliedAdjustmentsJson)
            )
        }
        val summary = buildFinancialSummary(booking, breakdown, loadPayments(booking))
        bookingsDao.updateFinancialCache(
            id = booking.id,
            nights = ordered.size,
            due = summary.totalDue,
            paid = summary.totalPaid,
            remaining = summary.remainingBalance,
            fullyPaid = summary.isFullyPaid
        )
        true
    }

    // ─── مساعدات ─────────────────────────────────────────────────

    private suspend fun loadPayments(booking: Booking): List<Payment> =
        paymentsDao.getByBookingOrUuidOnce(booking.id, booking.localUuid).map { it.toDomain() }

    private fun validPayments(
        booking: Booking,
        payments: List<Payment>
    ): List<Payment> {
        // مسند محسوب موحّد: ملغاة بأي علامة ولو لم يصل علمها،
        // ومعلقة، ورد مغادرة حجز أُعيد تفعيله — خارج المدفوع هنا
        // كما في الدفع والمغادرة والتقارير تماماً.
        val predicate = com.marina.marina.domain.model.CountedPaymentPredicate(
            listOf(booking)
        )
        return payments.filter { predicate(it) }
    }

    /**
     * تفكيك مكتملة من محرك إعادة البناء الواحد في [BookingFinancials]:
     * الأساس/التعديل/النهائي منه حرفياً، وهنا تُركَّب أوقات الليلة
     * وقائمة التعديلات المطبقة للعرض/التخزين فقط. `null` حين لا
     * ينطبق المحرك (وصول غير قابل للتحليل) فيسقط المستدعي لمساره.
     */
    private fun completedBreakdown(
        booking: Booking,
        stored: List<BookingNight>,
        adjustmentEntities: List<BookingPriceAdjustmentEntity>,
        nowMillis: Long
    ): Pair<List<BookingFinancials.CompletedNight>, List<NightlyBreakdown>>? {
        val domainAdjustments = adjustmentEntities.map { it.toDomain() }
        val rebuild = BookingFinancials.rebuildCompletedNights(
            booking, stored, nowMillis, domainAdjustments
        ) ?: return null
        val nightKeys = rebuild.map { it.hotelDayKey }
        val breakdown = rebuild.map { night ->
            val storedNight = night.storedNight
            val applied = when {
                adjustmentEntities.isNotEmpty() -> adjustmentsForNight(
                    night.hotelDayKey, nightKeys, adjustmentEntities,
                    domainAdjustments, booking
                ).second
                storedNight != null ->
                    parseAppliedAdjustments(storedNight.appliedAdjustmentsJson)
                booking.discount > 0 && booking.discountType != "total" &&
                    isLegacyDiscountApplicable(
                        night.hotelDayKey, booking.discountStartDate
                    ) -> listOf(
                    AppliedAdjustment(
                        uuid = "legacy_discount",
                        type = "legacy_discount",
                        amount = night.adjustmentAmount
                    )
                )
                else -> emptyList()
            }
            // ليلة مولّدة بالتمديد: تبدأ 14:01 يومها وتنتهي 14:00:59
            // التالي (تاريخ بلا وقت عند 14:01 بدلالة المحرك الواحدة).
            val dayStart = HotelTimeEngine.parseDate(
                "${night.hotelDayKey} 14:01:00"
            ) ?: nowMillis
            NightlyBreakdown(
                hotelDayKey = night.hotelDayKey,
                nightStart = storedNight?.nightStart
                    ?.takeIf { it.isNotBlank() }
                    ?: HotelTimeEngine.formatIso(dayStart),
                nightEnd = storedNight?.nightEnd
                    ?.takeIf { it.isNotBlank() }
                    ?: HotelTimeEngine.formatIso(dayStart + DAY_MILLIS - 1_000L),
                baseRate = night.baseRate,
                adjustmentAmount = night.adjustmentAmount,
                finalRate = night.finalRate,
                appliedAdjustments = applied,
                baseKnown = true
            )
        }
        return rebuild to breakdown
    }

    private fun BookingNight.toBreakdown(): NightlyBreakdown {
        // صفر حقيقي (خصم 100%) يبقى صفراً هنا كما في BookingFinancials
        // — لا يعود سعراً كاملاً من nightlyRate في مسار و صفراً في آخر.
        val base = wholeRiyals(if (baseRate > 0) baseRate else nightlyRate)
        val rawFinal = when {
            wholeRiyals(finalRate) > 0 -> wholeRiyals(finalRate)
            BookingFinancials.isGenuineZeroRate(this) -> 0.0
            else -> wholeRiyals(nightlyRate)
        }
        val final = rawFinal.coerceIn(0.0, base * 100.0)
        return NightlyBreakdown(
            hotelDayKey = hotelDayKey,
            nightStart = nightStart,
            nightEnd = nightEnd,
            baseRate = base,
            adjustmentAmount = wholeRiyals(final - base),
            finalRate = final,
            appliedAdjustments = parseAppliedAdjustments(appliedAdjustmentsJson)
        )
    }

    private fun parseAppliedAdjustments(json: String?): List<AppliedAdjustment> {
        if (json.isNullOrBlank()) return emptyList()
        return try {
            gson.fromJson(json, adjustmentsTokenType) ?: emptyList()
        } catch (e: Exception) {
            Log.w("EnhancedCalc", "تعذر قراءة تعديلات السعر المطبقة المخزنة؛ تُعامل فارغة", e)
            emptyList()
        }
    }

    /**
     * جلب التعديلات النشطة باتحاد روابط الحجز (UUID/رقمي) — نفس
     * الجلب في إدارة الضيوف والدفع والمغادرة. لا فلتر `room_number`:
     * الغرفة تتغير بالنقل وفترة الغرفة القديمة تاريخ يجب أن يبقى
     * محسوباً بمقطعه (خطة التسوية مرحلة 1/3)، والربط الصحيح
     * بالحجز والفترة. ولا إسقاط صامت لتخفيض بلا سبب. الاستثناء
     * الوحيد سجلات `legacy_discount` (مسارها خصم الحجز نفسه،
     * تمريرها هنا تخفيض مزدوج).
     */
    private suspend fun activeAdjustments(booking: Booking): List<BookingPriceAdjustmentEntity> =
        bookingPriceAdjustmentsDao
            .getActiveByBookingOrId(booking.id, booking.localUuid.ifBlank { null })
            .filter { it.reason != "legacy_discount" }

    /**
     * مدخلات تسوية موحدة لأي شاشة: دفتر شامل قبور فجوة الإلغاء
     * (عقد الاستبعاد يسافر مع الليالي نفسها) + تعديلات نشطة.
     * قبور غير الفجوة لا تصل: حذف عادي ليس يوماً مستبعداً معلناً.
     */
    suspend fun settlementInputs(
        booking: Booking
    ): Pair<List<BookingNight>, List<com.marina.marina.domain.model.BookingPriceAdjustment>> {
        val nights = nightsDao
            .getAllByBookingOrUuidIncludingDeleted(
                booking.id, booking.localUuid.ifBlank { null }
            )
            .map { it.toDomain() }
            .filter { it.isBillable || it.isCancelledGap }
        val adjustments = activeAdjustments(booking).map { it.toDomain() }
        return nights to adjustments
    }

    /** أيام فجوة إلغاء حجز من دفتره — لتوقّع التسوية المتسلسل. */
    suspend fun cancelledGapDays(booking: Booking): Set<String> =
        nightsDao.getAllByBookingOrUuidIncludingDeleted(
            booking.id, booking.localUuid.ifBlank { null }
        ).map { it.toDomain() }.cancelledGapDays()

    /**
     * تعديلات ليلة واحدة: تعديلات الجدول النشطة داخل نطاقها + الخصم القديم
     * (أي نوع غير `total`) لكل ليلة يوماها الفندقي >= يوم بداية الخصم.
     * يعيد (المجموع الموقَّع، قائمة المطبَّق) — نظير `_adjustmentsForNight`.
     */
    private fun adjustmentsForNight(
        nightKey: String,
        nightKeys: List<String>,
        adjustments: List<BookingPriceAdjustmentEntity>,
        domainAdjustments: List<
            com.marina.marina.domain.model.BookingPriceAdjustment>,
        booking: Booking
    ): Pair<Double, List<AppliedAdjustment>> {
        var total = 0.0
        val applied = mutableListOf<AppliedAdjustment>()
        // نصيب فعلي واحد مع محرك التسوية: متداخل جهازين بلا إقرار
        // جمع لا يتضاعف هنا أيضاً. التحويل للمجال مرة واحدة عند
        // المستدعي لا لكل ليلة (أداء التقارير).
        val day = GuestSettlementEngine.parseDay(nightKey)
        for ((adj, domain) in adjustments.zip(domainAdjustments)) {
            if (!nightKey.coversHotelDayKey(adj)) continue
            val amount = if (day != null) {
                GuestSettlementEngine.effectiveShareForDay(
                    domain, day, domainAdjustments
                ).toDouble()
            } else {
                adj.nightAmount(nightKey, nightKeys)
            }
            if (amount == 0.0) continue
            total += amount
            applied.add(
                AppliedAdjustment(
                    uuid = adj.localUuid.ifBlank { adj.effectiveHotelDay },
                    type = if (adj.adjustmentType == 0) "discount" else "surcharge",
                    amount = amount,
                    reason = adj.reason,
                    appliedBy = adj.appliedBy
                )
            )
        }
        if (booking.discount > 0 && booking.discountType != "total" &&
            isLegacyDiscountApplicable(nightKey, booking.discountStartDate)
        ) {
            val signed = -abs(wholeRiyals(booking.discount))
            total += signed
            applied.add(
                AppliedAdjustment(
                    uuid = "legacy_discount",
                    type = "legacy_discount",
                    amount = signed
                )
            )
        }
        return total to applied
    }

    /**
     * هل تسري لعبة الخصم القديم على هذا اليوم الفندقي؟ بلا تاريخ بداية تسري
     * على الكل، وإلا يقارَن يوم التقويم (نظير `_isLegacyDiscountApplicable`
     * في Dart: `!nightDay.isBefore(discountDay)`).
     */
    private fun isLegacyDiscountApplicable(nightKey: String, discountStartDate: String?): Boolean {
        if (discountStartDate.isNullOrBlank()) return true
        val startDay = discountStartDate.trim().take(10)
        if (startDay.length < 10) return true
        return nightKey.take(10) >= startDay
    }

    /**
     * سعر الأساس التاريخي لليلة المخزنة — الصفوف القديمة قد تحمل السعر
     * النهائي فقط فيُستخرج الأساسي بطرح التعديل المخزن منه مع قيد `>= 0`
     * (نظير `_storedBaseRate` في Dart).
     */
    private fun storedBaseRate(entity: com.marina.marina.data.local.entity.BookingNightEntity): Double {
        if (entity.baseRate > 0) return wholeRiyals(entity.baseRate)
        val recordedFinal =
            if (entity.finalRate > 0) entity.finalRate else entity.nightlyRate
        val derived = wholeRiyals(recordedFinal) - wholeRiyals(entity.adjustment)
        return if (derived < 0) 0.0 else wholeRiyals(derived)
    }

    /**
     * حل نطاق الإقامة — نظير `_resolveDateRange` في Dart:
     *  1. خروج فعلي موجود ⇒ استخدامه إن كان في الماضي، وإلا لحظة الحساب.
     *  2. حجز نشط (بلا خروج فعلي) ⇒ لحظة الحساب دائماً (عبور 14:01 يضيف ليلة).
     *  3. غير ذلك (ملغى/مبدئي) ⇒ الخروج المخطط إن كان في الماضي، وإلا اللحظة.
     * مجال معكوس أو وصول مستقبلي يبقى كما هو فيعطي عدّاد الليالي
     * صفراً صريحاً — لا +دقيقة مصطنعة تصنع ليلة مستحقة.
     */
    private fun resolveDateRange(booking: Booking, moment: Long): DateRange {
        val checkin = HotelTimeEngine.parseDate(booking.checkinDate) ?: moment
        val plannedCheckout = HotelTimeEngine.parseDate(booking.checkoutDate)
        val actualCheckout = HotelTimeEngine.parseDate(booking.actualCheckout)
        val bookingActive = actualCheckout == null && StatusUtils.isBookingActive(booking.status)
        val checkout = when {
            actualCheckout != null -> if (actualCheckout < moment) actualCheckout else moment
            bookingActive -> moment
            plannedCheckout != null && plannedCheckout < moment -> plannedCheckout
            else -> moment
        }
        return DateRange(checkin, checkout, bookingActive)
    }

    private data class DateRange(
        val checkin: Long,
        val checkout: Long,
        val bookingActive: Boolean
    )

    /** هل هذا اليوم الفندقي داخل نطاق التعديل؟ [effectiveHotelDay .. endHotelDay] شامل، ونهاية غائبة = مفتوح على الليالي القادمة (نظير `_isWithinRange`). */
    private fun String.coversHotelDayKey(adjustment: BookingPriceAdjustmentEntity): Boolean =
        when {
            this < adjustment.effectiveHotelDay -> false
            adjustment.endHotelDay.isNullOrBlank() -> true
            else -> this <= adjustment.endHotelDay
        }

    /**
     * نصيب ليلة من التعديل: `per_night` المبلغ كاملاً لكل ليلة في النطاق،
     * و`total` يُوزَّع بالحصة الصحيحة (تقريب المبلغ أولاً كي يتطابق مع
     * `_asInt` في Dart) والباقي +1 على **أول `remainder` ليالٍ متأثرة**
     * — تقسيم 10 على 4 ليالٍ = 3/3/2/2 وتقسيم 10 على 3 = 4/3/3. المجموع
     * مثبت بلا كسور فلسية، والإشارة تُطبَّق بعد التوزيع من adjustmentType
     * (سالب = خصم).
     */
    private fun BookingPriceAdjustmentEntity.nightAmount(
        key: String,
        nightKeys: List<String>
    ): Double {
        val inRange = nightKeys.filter { it.coversHotelDayKey(this) }
        if (inRange.isEmpty() || amount == 0.0) return 0.0
        val mode = adjustmentMode.ifBlank { "per_night" }
        val raw = if (mode == "total") {
            // التوزيع على كامل مدة النطاق المعلنة لا الليالي المنقضية
            // فقط: نهاية مستقبلية لا تركّز الخصم في الماضي فتصنع
            // ليلة صفرية. total بلا نهاية مرة واحدة في يوم سريانه.
            val startDay = runCatching {
                java.time.LocalDate.parse(effectiveHotelDay.take(10))
            }.getOrNull()
            val endDay = endHotelDay?.takeIf { it.isNotBlank() }?.let {
                runCatching { java.time.LocalDate.parse(it.take(10)) }.getOrNull()
            }
            val keyDay = runCatching { java.time.LocalDate.parse(key.take(10)) }.getOrNull()
            if (startDay == null || keyDay == null) {
                amount
            } else if (endDay == null) {
                if (keyDay == startDay) amount else 0.0
            } else {
                val span = (endDay.toEpochDay() - startDay.toEpochDay() + 1)
                    .coerceAtLeast(1)
                val indexInRange = keyDay.toEpochDay() - startDay.toEpochDay()
                val roundedTotal = abs(amount).toLong()
                val basePart = roundedTotal / span
                val remainder = roundedTotal % span
                val distributed = basePart + if (indexInRange in 0 until remainder) 1L else 0L
                distributed.toDouble()
            }
        } else {
            amount
        }
        // The reference stores adjustment amounts as positive values and uses
        // adjustmentType=0 for discounts, 1 for surcharges.
        return if (adjustmentType == 0) -abs(raw) else abs(raw)
    }

    /** ريال صحيح بلا كسور: NaN/∞ صفر، والاقتطاع نحو الصفر كـDart. */
    private fun wholeRiyals(value: Double): Double =
        if (value.isFinite()) CurrencyFormatter.truncate(value) else 0.0

    /** تعديل موجب مقصوص عند 99× الأساس (الصافي ≤100×)؛ السالب كامل. */
    private fun cappedAdjustmentAmount(
        baseRate: Double,
        adjustment: Double
    ): Double {
        val wholeAdjustment = wholeRiyals(adjustment)
        return if (wholeAdjustment > 0) {
            minOf(
                wholeAdjustment,
                wholeRiyals(baseRate).coerceAtLeast(0.0) * 99.0
            )
        } else {
            wholeAdjustment
        }
    }

    /** صافي ليلة موجب مقصوص عند 100× الأساس في المجموع؛ السالب كامل. */
    private fun cappedNightNet(baseRate: Double, net: Double): Double {
        val wholeNet = wholeRiyals(net)
        return if (wholeNet > 0) {
            minOf(
                wholeNet,
                wholeRiyals(baseRate).coerceAtLeast(0.0) * 100.0
            )
        } else {
            wholeNet
        }
    }

    private data class NightSegment(val key: String, val start: Long, val end: Long)

    private companion object {
        const val DAY_MILLIS = 86_400_000L
        /** دفعة تجميع تقارير: خمسة استعلامات لكل دفعة لا لكل حجز. */
        const val REPORT_BATCH_SIZE = 200
    }

    /**
     * نهاية الليلة الأخيرة كـ epoch **بالثواني** — من حقل نهايتها أو لحظة
     * الخروج. العمود `last_night_epoch` ثوانٍ (`Int?`) بينما parseDate
     * والخروج بالميلي؛ إرجاع الميلي كان يُخزَّن ثم يُقرأ مقصوصاً 32بت.
     */
    private fun resolveLastNightEpoch(breakdown: List<NightlyBreakdown>, checkoutMillis: Long): Long? {
        val last = breakdown.lastOrNull() ?: return null
        val endMillis = last.nightEnd.takeIf { it.isNotBlank() }
            ?.let { HotelTimeEngine.parseDate(it) }
            ?: checkoutMillis
        return endMillis / 1_000L
    }
}
