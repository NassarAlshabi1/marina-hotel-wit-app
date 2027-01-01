package com.marina.marina.data.repository

import androidx.room.withTransaction
import com.google.gson.GsonBuilder
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.dao.AuditLogsDao
import com.marina.marina.data.local.entity.AuditLogEntity
import com.marina.marina.data.mapper.toDomain
import com.marina.marina.data.sync.SyncEpochs
import com.marina.marina.domain.model.AuthUser
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.BookingPriceAdjustment
import com.marina.marina.domain.model.CountedPaymentPredicate
import com.marina.marina.domain.repository.BookingNightsRepository
import com.marina.marina.domain.repository.RoomsRepository
import com.marina.marina.domain.util.BookingFinancials
import com.marina.marina.domain.util.GuestSettlementEngine
import com.marina.marina.domain.session.UserSessionManager
import com.marina.marina.domain.util.HotelDayClock
import com.marina.marina.domain.util.HotelDayCommitGuard
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.StatusUtils
import java.time.LocalDate
import java.util.UUID
import javax.inject.Inject
import javax.inject.Singleton

/**
 * خدمة تعديلات سعر الضيف المؤرخة (خطة التسوية مراحل 1–4) — المسار
 * الوحيد لإضافة/تغيير/إيقاف/تصحيح `booking_price_adjustments` من
 * إدارة الضيوف، بنفس محرك المعاينة النقي [GuestSettlementEngine]
 * الذي تعرضه الواجهة قبل التأكيد.
 *
 * الحرّاس قبل أي كتابة: صلاحية `payments.discount` أو المدير
 * الكامل ولو بلا مفتاح، حجز مكتمل مجمّد إلا تصحيح
 * مدير رجعي، سبب إلزامي للتخفيض والرجعي، لا ليلة بأقل من ريال
 * واحد بعد جمع كل التعديلات والخصم الإرثي، تداخل فترات أو خصم
 * إرثي قائم لا يمرّان صامتاً (إقرار صريح)، وكل كتابة ذرية مع
 * إعادة بناء الليالي والإجماليات ورفعها والتدقيق في معاملة واحدة.
 * لا رد نقدي أثناء الإقامة هنا: الرصيد الدائن يبقى ويُرد عند
 * المغادرة فقط عبر مسارها القائم.
 */
@Singleton
class GuestPriceAdjustmentService @Inject constructor(
    private val db: AppDatabase,
    private val nightsRepository: BookingNightsRepository,
    private val roomsRepository: RoomsRepository,
    private val enhancedCalculation: EnhancedBookingCalculationService,
    private val derivedRefresh: BookingDerivedRefreshService,
    private val outboxRepository: OutboxRepository,
    private val auditLogsDao: AuditLogsDao,
    // اختياريان أخيران لاختبارات قائمة؛ إنتاجياً يحقنهما Hilt:
    // صلاحية من الجلسة الحالية داخل معاملة الالتزام، ويوم
    // المعاينة مقابل يوم الالتزام من المصدر التفاعلي الواحد.
    private val sessionManager: UserSessionManager? = null,
    private val hotelDayClock: HotelDayClock? = null
) {

    /** مسودة تعديل جديد من إدارة الضيوف. */
    data class Draft(
        val amount: Long,
        /** 0 تخفيض، 1 زيادة. */
        val type: Int,
        /** per_night أو total (المقطوع بفترة صريحة). */
        val mode: String,
        val fromDay: LocalDate,
        val toDay: LocalDate?,
        val reason: String?,
        /**
         * نطاق الغرفة/مقطع الإقامة الذي يخصه التعديل صراحة؛
         * null = غرفة الحجز الحالية. لا يُعاد كتابة نطاق فترة
         * تاريخية عند النقل أو التصحيح.
         */
        val roomNumber: String? = null
    )

    private data class Context(
        val booking: Booking,
        /** ليالٍ منقضية/جارية فقط — أفق الدفع والمغادرة نفسه. */
        val nights: List<GuestSettlementEngine.NightInput>,
        /** أفق توقّع منفصل حتى نهاية مقترحة/مغادرة مخططة. */
        val projectedNights: List<GuestSettlementEngine.NightInput>,
        val checkinDay: LocalDate,
        val adjustments: List<BookingPriceAdjustment>,
        val legacy: GuestSettlementEngine.LegacyDiscount,
        val paid: Long,
        val futureBaseRate: Long,
        val futureStartDay: LocalDate,
        val today: LocalDate,
        /** أيام فجوة إلغاء مستبعدة من المنقضي والتوقّع معاً. */
        val excludedHotelDays: Set<String> = emptySet()
    )

    /**
     * معاينة نقية بلا كتابة: قبل/بعد على أفق الليالي المنقضية
     * نفسه في الدفع والمغادرة والتقارير، وتوقّع منفصل معلّم حتى
     * نهاية الفترة المقترحة/المغادرة المخططة فلا يختلط الرقمان.
     */
    suspend fun preview(
        bookingId: Long,
        afterAdjustments: List<BookingPriceAdjustment>
    ): GuestSettlementEngine.Preview {
        val context = loadContext(bookingId, afterAdjustments)
        return GuestSettlementEngine.preview(
            nights = context.nights,
            beforeAdjustments = context.adjustments,
            afterAdjustments = afterAdjustments,
            legacy = context.legacy,
            paid = context.paid,
            futureBaseRate = context.futureBaseRate,
            futureStartDay = context.futureStartDay,
            todayHotelDay = context.today,
            projectedNights = context.projectedNights
        )
    }

    /** تسوية الحجز الحالية كما هي — بطاقة التسوية بعد الحفظ. */
    suspend fun currentSettlement(
        bookingId: Long
    ): GuestSettlementEngine.Settlement {
        val context = loadContext(bookingId, emptyList())
        return GuestSettlementEngine.settle(
            nights = context.nights,
            adjustments = context.adjustments,
            legacy = context.legacy,
            paid = context.paid,
            futureBaseRate = context.futureBaseRate,
            futureStartDay = context.futureStartDay
        )
    }

    /** إضافة زيادة/تخفيض مؤرخة جديدة بهوية UUID مستقلة. */
    suspend fun add(
        bookingId: Long,
        draft: Draft,
        user: AuthUser?,
        overlapAcknowledged: Boolean = false,
        legacyAcknowledged: Boolean = false,
        previewHotelDayKey: String? = null,
        crossingAcknowledged: Boolean = false
    ) = addInternal(
        bookingId, draft, user, overlapAcknowledged, legacyAcknowledged,
        operationType = "price_adjustment_add",
        allowRetroactiveDiscount = false,
        previewHotelDayKey = previewHotelDayKey,
        crossingAcknowledged = crossingAcknowledged
    )

    /**
     * تفاوض شاشة الدفع داخل عقد التسوية نفسه لا مسار خاص: صلاحية
     * خصم أو مدير كامل، سبب إلزامي، معاينة/تدقيق قبل-بعد، وسريان
     * رجعي للمدير فقط. سقف التفاوض القائم 5,000/ليلة مجموعاً ومنع
     * تكرار الضغطة خلال 10 ثوانٍ يبقيان. يعيد false عند تكرار
     * مطابق حديث فلا تُضاعف الزيادة والدفعة تكمل.
     */
    suspend fun negotiate(
        bookingId: Long,
        increasePerNight: Long,
        fromDay: LocalDate,
        reason: String?,
        user: AuthUser?,
        overlapAcknowledged: Boolean = false,
        legacyAcknowledged: Boolean = false,
        previewHotelDayKey: String? = null,
        crossingAcknowledged: Boolean = false
    ): Boolean {
        requireEditor(user)
        require(increasePerNight in 1..MAX_NEGOTIATED_PER_NIGHT_INCREASE) {
            "الزيادة التفاوضية يجب أن تكون بين 1 و" +
                "$MAX_NEGOTIATED_PER_NIGHT_INCREASE ريال لكل ليلة"
        }
        require(!reason.isNullOrBlank()) { "سبب التفاوض إلزامي" }
        var created = true
        db.withTransaction {
            // داخل معاملة الالتزام: صلاحية الجلسة الحالية لا لقطة
            // فتح الحوار، ويوم المعاينة مقابل يوم الالتزام.
            val user = commitUser(user, previewHotelDayKey, crossingAcknowledged)
            val context = loadContext(bookingId, emptyList())
            check(!fromDay.isBefore(context.checkinDay)) {
                "يوم سريان التفاوض قبل يوم دخول النزيل الفندقي"
            }
            requireOrdinaryAllowed(
                context, fromDay.isBefore(context.today), user, reason
            )
            val nowSeconds = SyncEpochs.nowSeconds()
            val duplicate = context.adjustments.any { adj ->
                adj.adjustmentType == 1 &&
                    (adj.adjustmentMode ?: "per_night") == "per_night" &&
                    GuestSettlementEngine.wholeAmount(adj.amount) ==
                        increasePerNight &&
                    adj.effectiveHotelDay == fromDay.toString() &&
                    adj.reason?.contains(reason.trim()) == true &&
                    (adj.appliedAt ?: 0L) >= nowSeconds - 10L
            }
            if (duplicate) {
                created = false
                return@withTransaction
            }
            val existingPerNight = context.adjustments
                .filter { adj ->
                    adj.adjustmentType == 1 &&
                        (adj.adjustmentMode ?: "per_night") == "per_night" &&
                        GuestSettlementEngine.coversDay(adj, fromDay)
                }
                .sumOf {
                    GuestSettlementEngine.effectiveShareForDay(
                        it, fromDay, context.adjustments
                    )
                }
            check(
                existingPerNight + increasePerNight <=
                    MAX_NEGOTIATED_PER_NIGHT_INCREASE
            ) {
                "سعر الليلة النهائي يتجاوز حد التفاوض — الزيادات " +
                    "السارية ($existingPerNight) + المدخلة " +
                    "($increasePerNight) > " +
                    "$MAX_NEGOTIATED_PER_NIGHT_INCREASE. للتعديلات " +
                    "الأكبر استخدم إدارة الضيوف"
            }
            addInTransaction(
                context,
                Draft(
                    amount = increasePerNight, type = 1,
                    mode = "per_night", fromDay = fromDay, toDay = null,
                    reason = reason.trim()
                ),
                user, overlapAcknowledged, legacyAcknowledged,
                operationType = "price_adjustment_negotiated",
                allowRetroactiveDiscount = false,
                alreadyGuarded = true
            )
        }
        return created
    }

    /**
     * خصم مبلغ من شاشة الدفع كتعديل مؤرخ `total` على الليالي
     * المنقضية (الدخول..اليوم الفندقي) لا خصم إرثي جديد ولا
     * تحويل صامت لقائم: سبب ومعاينة وتدقيق وحارس لا ليلة مجانية
     * داخل الخدمة، والقائم الإرثي يبقى محسوباً بلا ازدواج.
     */
    suspend fun addSettlementDiscount(
        bookingId: Long,
        amount: Long,
        reason: String?,
        user: AuthUser?,
        overlapAcknowledged: Boolean = false,
        legacyAcknowledged: Boolean = false,
        previewHotelDayKey: String? = null,
        crossingAcknowledged: Boolean = false
    ) {
        requireEditor(user)
        require(amount > 0) { "مبلغ الخصم يجب أن يكون أكبر من صفر" }
        require(!reason.isNullOrBlank()) { "سبب الخصم إلزامي" }
        db.withTransaction {
            // داخل معاملة الالتزام: صلاحية الجلسة الحالية لا لقطة
            // فتح الحوار، ويوم المعاينة مقابل يوم الالتزام.
            val user = commitUser(user, previewHotelDayKey, crossingAcknowledged)
            val context = loadContext(bookingId, emptyList())
            val toDay = context.nights.lastOrNull()?.day ?: context.today
            addInTransaction(
                context,
                Draft(
                    amount = amount, type = 0, mode = "total",
                    fromDay = context.checkinDay, toDay = toDay,
                    reason = reason.trim()
                ),
                user, overlapAcknowledged, legacyAcknowledged,
                operationType = "price_adjustment_settlement_discount",
                // خصم على ليالٍ منقضية بصلاحية الخصم/المدير وسبب
                // وتدقيق؛ الزيادة الرجعية وحدها للمدير فقط.
                allowRetroactiveDiscount = true,
                alreadyGuarded = false
            )
        }
    }

    private suspend fun addInternal(
        bookingId: Long,
        draft: Draft,
        user: AuthUser?,
        overlapAcknowledged: Boolean,
        legacyAcknowledged: Boolean,
        operationType: String,
        allowRetroactiveDiscount: Boolean,
        previewHotelDayKey: String? = null,
        crossingAcknowledged: Boolean = false
    ) {
        requireEditor(user)
        validateDraft(draft)
        db.withTransaction {
            // داخل معاملة الالتزام: صلاحية الجلسة الحالية لا لقطة
            // فتح الحوار، ويوم المعاينة مقابل يوم الالتزام.
            val user = commitUser(user, previewHotelDayKey, crossingAcknowledged)
            val context = loadContext(bookingId, emptyList())
            addInTransaction(
                context, draft, user, overlapAcknowledged,
                legacyAcknowledged, operationType,
                allowRetroactiveDiscount, alreadyGuarded = false
            )
        }
    }

    private suspend fun addInTransaction(
        context: Context,
        draft: Draft,
        user: AuthUser?,
        overlapAcknowledged: Boolean,
        legacyAcknowledged: Boolean,
        operationType: String,
        allowRetroactiveDiscount: Boolean,
        alreadyGuarded: Boolean
    ) {
        validateDraft(draft)
        check(!draft.fromDay.isBefore(context.checkinDay)) {
            "يوم سريان التعديل قبل يوم دخول النزيل الفندقي"
        }
        if (!alreadyGuarded) {
            val retroactive = draft.fromDay.isBefore(context.today) &&
                !(allowRetroactiveDiscount && draft.type == 0)
            requireOrdinaryAllowed(context, retroactive, user, draft.reason)
        }
        val opened = BookingPriceAdjustment(
            bookingLocalUuid = context.booking.localUuid,
            bookingLocalId = context.booking.id,
            bookingUuid = context.booking.localUuid,
            roomNumber = draft.roomNumber?.trim()?.takeIf { it.isNotEmpty() }
                ?: context.booking.roomNumber,
            amount = draft.amount.toDouble(),
            effectiveHotelDay = draft.fromDay.toString(),
            endHotelDay = draft.toDay?.toString(),
            isActive = true,
            reason = if (overlapAcknowledged) {
                GuestSettlementEngine.withStackAcknowledgement(draft.reason)
            } else {
                draft.reason?.trim()?.takeIf { it.isNotEmpty() }
            },
            adjustmentType = draft.type,
            adjustmentMode = draft.mode,
            appliedBy = user?.name,
            appliedAt = SyncEpochs.nowSeconds(),
            localUuid = UUID.randomUUID().toString()
        )
        val preview = previewIn(context, context.adjustments + opened)
        guardPreview(
            context, preview, draft.fromDay,
            overlapAcknowledged, legacyAcknowledged
        )
        nightsRepository.upsertAdjustment(opened)
        finishWrite(
            context, preview,
            operationType = operationType,
            entityUuid = opened.localUuid,
            previous = mapOf("exists" to false),
            newState = adjustmentState(opened),
            user = user
        )
    }

    /**
     * تغيير سعر اعتباراً من تاريخ: إغلاق الفترة القديمة في اليوم
     * السابق وفتح فترة جديدة — الماضي لا يتغير. تغيير عند/قبل
     * بداية الفترة تصحيح رجعي بمسار [correctInPlace] للمدير فقط.
     */
    suspend fun changeFrom(
        adjustmentUuid: String,
        changeDay: LocalDate,
        draft: Draft,
        user: AuthUser?,
        overlapAcknowledged: Boolean = false,
        legacyAcknowledged: Boolean = false,
        previewHotelDayKey: String? = null,
        crossingAcknowledged: Boolean = false
    ) {
        requireEditor(user)
        db.withTransaction {
            // داخل معاملة الالتزام: صلاحية الجلسة الحالية لا لقطة
            // فتح الحوار، ويوم المعاينة مقابل يوم الالتزام.
            val user = commitUser(user, previewHotelDayKey, crossingAcknowledged)
            val (context, current) = loadAdjustmentContext(adjustmentUuid)
            check(!changeDay.isBefore(context.checkinDay)) {
                "يوم تغيير السعر قبل يوم دخول النزيل الفندقي"
            }
            // نهاية غير مذكورة ترث نهاية الفترة الحالية (مقطوع
            // مغلق يبقى بفترته)؛ مقطوع بلا نهاية موروثة مرفوض
            // حتى تُذكر فترة صريحة — كما تعاينه الواجهة.
            val effectiveToDay = draft.toDay
                ?: GuestSettlementEngine.parseDay(current.endHotelDay)
            validateDraft(
                draft.copy(fromDay = changeDay, toDay = effectiveToDay)
            )
            val retroactive = changeDay.isBefore(context.today)
            requireOrdinaryAllowed(context, retroactive, user, draft.reason)
            val (closed, opened) = GuestSettlementEngine.closeAndOpen(
                adjustment = current,
                changeDay = changeDay,
                newAmount = draft.amount,
                newType = draft.type,
                newMode = draft.mode,
                newReason = draft.reason?.trim()?.takeIf { it.isNotEmpty() },
                newUuid = UUID.randomUUID().toString(),
                roomNumber = draft.roomNumber?.trim()
                    ?.takeIf { it.isNotEmpty() }
                    ?: context.booking.roomNumber,
                appliedBy = user?.name
            ) ?: throw IllegalStateException(
                "تغيير عند/قبل بداية الفترة أو بعد نهايتها تصحيح رجعي — " +
                    "للمدير فقط من خيار تصحيح خطأ سابق"
            )
            val openedWithEnd = opened.copy(
                endHotelDay = effectiveToDay?.toString()
                    ?: opened.endHotelDay,
                reason = if (overlapAcknowledged) {
                    GuestSettlementEngine.withStackAcknowledgement(
                        opened.reason
                    )
                } else {
                    opened.reason
                },
                appliedAt = SyncEpochs.nowSeconds()
            )
            val after = context.adjustments.map {
                if (it.localUuid == current.localUuid) closed else it
            } + openedWithEnd
            val preview = previewIn(context, after)
            guardPreview(context, preview, changeDay, overlapAcknowledged, legacyAcknowledged)
            persistClosed(closed, user)
            nightsRepository.upsertAdjustment(openedWithEnd)
            finishWrite(
                context, preview,
                operationType = "price_adjustment_change_from",
                entityUuid = openedWithEnd.localUuid,
                previous = adjustmentState(current),
                newState = adjustmentState(openedWithEnd) +
                    ("closed_previous_uuid" to closed.localUuid) +
                    ("closed_end_hotel_day" to closed.endHotelDay),
                user = user
            )
        }
    }

    /**
     * «تخفيض مبلغ من السعر الجاري» بتفسيره الصريح المختار:
     * الافتراضي إيقاف الزيادة والعودة إلى الأساس، أو النزول تحت
     * الأساس بتخفيض جديد، أو خصم مقطوع بفترة — إغلاق الزيادة
     * وفتح التخفيض ذرياً فلا تُعدَّل فترة الزيادة الماضية أبداً.
     */
    suspend fun reduceFromSurcharge(
        adjustmentUuid: String,
        amount: Long,
        fromDay: LocalDate,
        meaning: GuestSettlementEngine.ReductionMeaning,
        lumpToDay: LocalDate?,
        reason: String?,
        user: AuthUser?,
        overlapAcknowledged: Boolean = false,
        legacyAcknowledged: Boolean = false,
        previewHotelDayKey: String? = null,
        crossingAcknowledged: Boolean = false
    ) {
        requireEditor(user)
        require(amount > 0) { "مبلغ التخفيض يجب أن يكون أكبر من صفر" }
        require(!reason.isNullOrBlank()) { "سبب التخفيض إلزامي" }
        db.withTransaction {
            // داخل معاملة الالتزام: صلاحية الجلسة الحالية لا لقطة
            // فتح الحوار، ويوم المعاينة مقابل يوم الالتزام.
            val user = commitUser(user, previewHotelDayKey, crossingAcknowledged)
            val (context, current) = loadAdjustmentContext(adjustmentUuid)
            check(current.adjustmentType == 1) {
                "التخفيض من السعر الجاري يبدأ من زيادة نشطة"
            }
            check(
                (current.adjustmentMode?.ifBlank { "per_night" }
                    ?: "per_night") == "per_night"
            ) { "التخفيض من السعر الجاري لزيادة لكل ليلة فقط" }
            // «إيقاف الزيادة» يعني إيقافها كاملة: مبلغ جزئي لا
            // يُفسَّر صامتاً إيقافاً كاملاً — إما المبلغ كاملاً أو
            // اختيار النزول/المقطوع صراحة.
            if (meaning ==
                GuestSettlementEngine.ReductionMeaning.STOP_INCREASE_TO_BASE
            ) {
                require(
                    amount == BookingFinancials.wholeAmount(current.amount)
                        .toLong()
                ) {
                    "إيقاف الزيادة يكون بمبلغها الكامل " +
                        "${BookingFinancials.wholeAmount(current.amount).toLong()} " +
                        "ريال لليلة — لتخفيض جزئي اختر النزول تحت " +
                        "الأساس أو الخصم المقطوع"
                }
            }
            check(!fromDay.isBefore(context.checkinDay)) {
                "يوم سريان التخفيض قبل يوم دخول النزيل الفندقي"
            }
            requireOrdinaryAllowed(
                context, fromDay.isBefore(context.today), user, reason
            )
            val closed = GuestSettlementEngine.stopFrom(current, fromDay)
                ?: throw IllegalStateException(
                    "تخفيض عند/قبل بداية الزيادة إلغاء رجعي — للمدير فقط"
                )
            val openedRaw = when (meaning) {
                GuestSettlementEngine.ReductionMeaning.STOP_INCREASE_TO_BASE -> null
                GuestSettlementEngine.ReductionMeaning.BELOW_BASE ->
                    BookingPriceAdjustment(
                        bookingLocalUuid = context.booking.localUuid,
                        bookingLocalId = context.booking.id,
                        bookingUuid = context.booking.localUuid,
                        roomNumber = context.booking.roomNumber,
                        amount = amount.toDouble(),
                        effectiveHotelDay = fromDay.toString(),
                        endHotelDay = current.endHotelDay,
                        isActive = true,
                        reason = reason.trim(),
                        adjustmentType = 0,
                        adjustmentMode = "per_night",
                        appliedBy = user?.name,
                        appliedAt = SyncEpochs.nowSeconds(),
                        localUuid = UUID.randomUUID().toString()
                    )
                GuestSettlementEngine.ReductionMeaning.LUMP_SUM -> {
                    val toDay = lumpToDay ?: fromDay
                    require(!toDay.isBefore(fromDay)) {
                        "يوم نهاية الخصم المقطوع قبل بدايته"
                    }
                    BookingPriceAdjustment(
                        bookingLocalUuid = context.booking.localUuid,
                        bookingLocalId = context.booking.id,
                        bookingUuid = context.booking.localUuid,
                        roomNumber = context.booking.roomNumber,
                        amount = amount.toDouble(),
                        effectiveHotelDay = fromDay.toString(),
                        endHotelDay = toDay.toString(),
                        isActive = true,
                        reason = reason.trim(),
                        adjustmentType = 0,
                        adjustmentMode = "total",
                        appliedBy = user?.name,
                        appliedAt = SyncEpochs.nowSeconds(),
                        localUuid = UUID.randomUUID().toString()
                    )
                }
            }
            val opened = openedRaw?.let { raw ->
                if (overlapAcknowledged) {
                    raw.copy(
                        reason = GuestSettlementEngine
                            .withStackAcknowledgement(raw.reason)
                    )
                } else {
                    raw
                }
            }
            val after = context.adjustments.map {
                if (it.localUuid == current.localUuid) closed else it
            } + listOfNotNull(opened)
            val preview = previewIn(context, after)
            guardPreview(
                context, preview, fromDay,
                overlapAcknowledged, legacyAcknowledged
            )
            persistClosed(closed, user)
            if (opened != null) nightsRepository.upsertAdjustment(opened)
            finishWrite(
                context, preview,
                operationType = "price_adjustment_reduce_from_current",
                entityUuid = opened?.localUuid ?: closed.localUuid,
                previous = adjustmentState(current),
                newState = adjustmentState(opened ?: closed) +
                    ("reduction_meaning" to meaning.name) +
                    ("closed_previous_uuid" to closed.localUuid),
                user = user
            )
        }
    }

    /**
     * إيقاف من اليوم الفندقي الحالي افتراضياً (إغلاق عند أمس) —
     * لا إلغاء رجعي صامت. إيقاف عند/قبل البداية إلغاء كامل رجعي
     * للمدير فقط عبر [retroactiveCancel].
     */
    suspend fun stopFrom(
        adjustmentUuid: String,
        stopDay: LocalDate,
        reason: String?,
        user: AuthUser?,
        previewHotelDayKey: String? = null,
        crossingAcknowledged: Boolean = false
    ) {
        requireEditor(user)
        db.withTransaction {
            // داخل معاملة الالتزام: صلاحية الجلسة الحالية لا لقطة
            // فتح الحوار، ويوم المعاينة مقابل يوم الالتزام.
            val user = commitUser(user, previewHotelDayKey, crossingAcknowledged)
            val (context, current) = loadAdjustmentContext(adjustmentUuid)
            check(!stopDay.isBefore(context.checkinDay)) {
                "يوم إيقاف التعديل قبل يوم دخول النزيل الفندقي"
            }
            requireOrdinaryAllowed(
                context, stopDay.isBefore(context.today), user, reason
            )
            val closed = GuestSettlementEngine.stopFrom(current, stopDay)
                ?: throw IllegalStateException(
                    "إيقاف عند/قبل بداية الفترة إلغاء بأثر رجعي — للمدير فقط"
                )
            if (closed == current) {
                throw IllegalStateException("هذا التعديل منتهٍ أصلاً قبل يوم الإيقاف")
            }
            val after = context.adjustments.map {
                if (it.localUuid == current.localUuid) closed else it
            }
            val preview = previewIn(context, after)
            guardFreeNights(preview, stopDay)
            guardUnknownBase(context, preview, stopDay)
            persistClosed(closed, user)
            finishWrite(
                context, preview,
                operationType = "price_adjustment_stop",
                entityUuid = closed.localUuid,
                previous = adjustmentState(current),
                newState = adjustmentState(closed) +
                    ("stop_reason" to reason?.trim()?.takeIf { it.isNotEmpty() }),
                user = user
            )
        }
    }

    /** إلغاء كامل بأثر رجعي: مدير فقط، سبب إلزامي، تعطيل موثّق لا حذف. */
    suspend fun retroactiveCancel(
        adjustmentUuid: String,
        reason: String?,
        user: AuthUser?,
        previewHotelDayKey: String? = null,
        crossingAcknowledged: Boolean = false
    ) {
        requireRetroactiveManager(user)
        require(!reason.isNullOrBlank()) { "سبب الإلغاء الرجعي إلزامي" }
        db.withTransaction {
            // داخل معاملة الالتزام: صلاحية الجلسة الحالية لا لقطة
            // فتح الحوار، ويوم المعاينة مقابل يوم الالتزام.
            val user = commitUser(user, previewHotelDayKey, crossingAcknowledged)
            requireRetroactiveManager(user)
            val (context, current) = loadAdjustmentContext(adjustmentUuid)
            val after = context.adjustments.filter {
                it.localUuid != current.localUuid
            }
            val preview = previewIn(context, after)
            // إلغاء زيادة قد يكشف تخفيضاً يجعل ليلة مجانية.
            val effectiveDay =
                GuestSettlementEngine.parseDay(current.effectiveHotelDay)
                    ?: context.today
            guardFreeNights(preview, effectiveDay)
            guardUnknownBase(context, preview, effectiveDay)
            nightsRepository.deactivateAdjustmentByUuid(
                current.localUuid, user?.name
            )
            finishWrite(
                context, preview,
                operationType = "price_adjustment_retroactive_cancel",
                entityUuid = current.localUuid,
                previous = adjustmentState(current),
                newState = adjustmentState(current.copy(isActive = false)) +
                    ("retroactive_reason" to reason.trim()),
                user = user
            )
        }
    }

    /**
     * تصحيح خطأ إدخال في الصف نفسه بأثر رجعي — مدير فقط مع سبب
     * ومعاينة فرق وتدقيق. ليس طريقة تغيير سعر مستقبلي.
     */
    suspend fun correctInPlace(
        adjustmentUuid: String,
        draft: Draft,
        user: AuthUser?,
        overlapAcknowledged: Boolean = false,
        legacyAcknowledged: Boolean = false,
        previewHotelDayKey: String? = null,
        crossingAcknowledged: Boolean = false
    ) {
        requireRetroactiveManager(user)
        validateDraft(draft)
        require(!draft.reason.isNullOrBlank()) { "سبب التصحيح الرجعي إلزامي" }
        db.withTransaction {
            // داخل معاملة الالتزام: صلاحية الجلسة الحالية لا لقطة
            // فتح الحوار، ويوم المعاينة مقابل يوم الالتزام.
            val user = commitUser(user, previewHotelDayKey, crossingAcknowledged)
            requireRetroactiveManager(user)
            val (context, current) = loadAdjustmentContext(adjustmentUuid)
            check(!draft.fromDay.isBefore(context.checkinDay)) {
                "يوم سريان التصحيح قبل يوم دخول النزيل الفندقي"
            }
            val corrected = current.copy(
                amount = draft.amount.toDouble(),
                effectiveHotelDay = draft.fromDay.toString(),
                endHotelDay = draft.toDay?.toString(),
                adjustmentType = draft.type,
                adjustmentMode = draft.mode,
                reason = if (overlapAcknowledged) {
                    GuestSettlementEngine.withStackAcknowledgement(
                        draft.reason
                    )
                } else {
                    draft.reason.trim()
                }
            )
            val after = context.adjustments.map {
                if (it.localUuid == current.localUuid) corrected else it
            }
            val preview = previewIn(context, after)
            guardPreview(
                context, preview, draft.fromDay,
                overlapAcknowledged, legacyAcknowledged
            )
            nightsRepository.updateAdjustment(
                localUuid = corrected.localUuid,
                amount = corrected.amount,
                effectiveHotelDay = corrected.effectiveHotelDay,
                endHotelDay = corrected.endHotelDay,
                adjustmentType = corrected.adjustmentType ?: 0,
                adjustmentMode = corrected.adjustmentMode ?: "per_night",
                reason = corrected.reason
            )
            finishWrite(
                context, preview,
                operationType = "price_adjustment_retroactive_correction",
                entityUuid = corrected.localUuid,
                previous = adjustmentState(current),
                newState = adjustmentState(corrected),
                user = user
            )
        }
    }

    // ─── حرّاس ومساعدات ──────────────────────────────────────────

    /**
     * مستخدم الالتزام الطازج: إن وُجدت جلسة حية فهي الحسم (سحب
     * صلاحية أثناء الحوار يسري فوراً، وتبدّل الهوية يُرفض)، وإلا
     * المستخدم الممرّر (اختبارات/مسارات بلا جلسة). مع حارس يوم
     * المعاينة مقابل يوم الالتزام وإعادة فحص صلاحية التحرير.
     */
    private fun commitUser(
        passedUser: AuthUser?,
        previewHotelDayKey: String?,
        crossingAcknowledged: Boolean
    ): AuthUser? {
        HotelDayCommitGuard.requireFreshOrAcknowledged(
            previewHotelDayKey,
            hotelDayClock?.refresh() ?: HotelTimeEngine.currentHotelDayKey(),
            crossingAcknowledged
        )
        val sessionUser = sessionManager?.currentUser?.value
        val effective = if (sessionUser != null) {
            val passedUuid = passedUser?.cloudUserId?.trim()
                ?.takeIf { it.isNotEmpty() }
            val sessionUuid = sessionUser.cloudUserId?.trim()
                ?.takeIf { it.isNotEmpty() }
            check(passedUuid == null || sessionUuid == null ||
                passedUuid == sessionUuid) {
                "تبدّلت جلسة المستخدم أثناء فتح الحوار — أعد فتحه"
            }
            sessionUser
        } else {
            passedUser
        }
        requireEditor(effective)
        return effective
    }

    private fun requireEditor(user: AuthUser?) {
        check(user?.canDiscountPayments == true) {
            "ليست لديك صلاحية تعديل الخصم أو الزيادة"
        }
    }

    private fun requireRetroactiveManager(user: AuthUser?) {
        check(user?.canRetroactivePriceCorrection == true) {
            "التصحيح/الإلغاء/السريان بأثر رجعي للمدير فقط"
        }
    }

    private fun validateDraft(draft: Draft) {
        require(draft.amount > 0) { "المبلغ يجب أن يكون ريالات صحيحة أكبر من صفر" }
        require(draft.type == 0 || draft.type == 1) { "النوع يجب أن يكون تخفيضاً أو زيادة" }
        require(draft.mode == "per_night" || draft.mode == "total") {
            "النمط يجب أن يكون لكل ليلة أو مبلغاً مقطوعاً"
        }
        require(draft.toDay == null || !draft.toDay.isBefore(draft.fromDay)) {
            "يوم نهاية الفترة قبل بدايتها"
        }
        require(draft.mode != "total" || draft.toDay != null) {
            "المبلغ المقطوع يحتاج فترة صريحة (من يوم إلى يوم) حتى يوزع عليها"
        }
        require(draft.type != 0 || !draft.reason.isNullOrBlank()) {
            "سبب التخفيض إلزامي"
        }
    }

    private fun requireOrdinaryAllowed(
        context: Context,
        retroactive: Boolean,
        user: AuthUser?,
        reason: String?
    ) {
        val checkoutMillis = HotelTimeEngine.parseDate(context.booking.actualCheckout)
        val completed = StatusUtils.isBookingCompleted(context.booking.status) ||
            (checkoutMillis != null &&
                checkoutMillis <= System.currentTimeMillis())
        check(!completed) {
            "الحجز مكتمل ومجمّد — أي تصحيح بعده بمسار المدير الرجعي فقط"
        }
        if (retroactive) {
            requireRetroactiveManager(user)
            require(!reason.isNullOrBlank()) { "سبب الأثر الرجعي إلزامي" }
        }
    }

    /** إغلاق بحصة منقضية صفر: تعطيل موثّق لا حذف ولا مبلغ صفر. */
    private suspend fun persistClosed(
        closed: BookingPriceAdjustment,
        user: AuthUser?
    ) {
        if (closed.amount <= 0.0) {
            nightsRepository.deactivateAdjustmentByUuid(
                closed.localUuid, user?.name
            )
        } else {
            nightsRepository.updateAdjustment(
                localUuid = closed.localUuid,
                amount = closed.amount,
                effectiveHotelDay = closed.effectiveHotelDay,
                endHotelDay = closed.endHotelDay,
                adjustmentType = closed.adjustmentType ?: 0,
                adjustmentMode = closed.adjustmentMode ?: "per_night",
                reason = closed.reason
            )
        }
    }

    private fun guardUnknownBase(
        context: Context,
        preview: GuestSettlementEngine.Preview,
        fromDay: LocalDate
    ) {
        val unknownTouched = preview.after.unknownBaseDays.firstOrNull {
            it.isBefore(context.today) && !it.isBefore(fromDay)
        }
        check(unknownTouched == null) {
            GuestSettlementEngine.unknownBaseMessage(
                preview.after.unknownBaseDays.filter {
                    it.isBefore(context.today) && !it.isBefore(fromDay)
                }
            )
        }
    }

    private fun guardPreview(
        context: Context,
        preview: GuestSettlementEngine.Preview,
        fromDay: LocalDate,
        overlapAcknowledged: Boolean,
        legacyAcknowledged: Boolean
    ) {
        guardFreeNights(preview, fromDay)
        guardUnknownBase(context, preview, fromDay)
        val newOverlaps = preview.projectedAfter.overlaps.filter { overlap ->
            preview.projectedBefore.overlaps.none {
                it.firstUuid == overlap.firstUuid &&
                    it.secondUuid == overlap.secondUuid
            }
        }
        check(newOverlaps.isEmpty() || overlapAcknowledged) {
            "توجد فترات تعديل متداخلة من نفس النوع والنمط ستُجمع معاً — " +
                "راجع المعاينة وأقرّ الجمع صراحة قبل الحفظ"
        }
        check(context.legacy.amount <= 0 || legacyAcknowledged) {
            "على هذا الحجز خصم إداري إرثي قائم سيُجمع مع التعديل الجديد — " +
                "راجع مجموعهما في المعاينة وأقرّ صراحة، ولا يُستبدل صامتاً"
        }
    }

    private fun guardFreeNights(
        preview: GuestSettlementEngine.Preview,
        fromDay: LocalDate
    ) {
        // من يوم السريان فصاعداً كما كان، وأي ليلة مجانية جديدة
        // قبل ذلك أيضاً: تصحيح رجعي ينقل بداية زيادة لاحقاً أو
        // يقلّلها قد يكشف تخفيضاً يجعل ليالٍ مضت مجانية، ومرشّح
        // fromDay وحده كان يمرّرها صامتاً.
        val beforeViolations =
            preview.projectedBefore.freeNightViolations.toSet()
        val violation = preview.projectedAfter.freeNightViolations
            .firstOrNull {
                !it.isBefore(fromDay) || it !in beforeViolations
            }
        check(violation == null) {
            "لا ليالٍ مجانية: صافي ليلة $violation أقل من ريال واحد بعد " +
                "جمع كل التعديلات والخصم الإرثي — قلّل التخفيض قبل الحفظ"
        }
    }

    private fun previewIn(
        context: Context,
        after: List<BookingPriceAdjustment>
    ): GuestSettlementEngine.Preview {
        // أفق منقضٍ موحّد مع الدفع/المغادرة، وتوقّع منفصل يمتد
        // لنهاية أي فترة مقترحة بسقف سنة من اليوم.
        val horizonCap = context.today.plusDays(366)
        val proposedHorizon = after.mapNotNull {
            GuestSettlementEngine.parseDay(it.endHotelDay)
                ?: GuestSettlementEngine.parseDay(it.effectiveHotelDay)
        }.maxOrNull()
        val projected = if (
            proposedHorizon != null &&
            (context.projectedNights.lastOrNull()?.day?.isBefore(
                minOf(proposedHorizon, horizonCap)
            ) == true)
        ) {
            val extended = context.projectedNights.toMutableList()
            var day = extended.last().day.plusDays(1)
            val end = minOf(proposedHorizon, horizonCap)
            while (!day.isAfter(end)) {
                if (day.toString() !in context.excludedHotelDays) {
                    extended.add(
                        GuestSettlementEngine.NightInput(
                            day = day,
                            roomNumber = context.booking.roomNumber,
                            baseRate = context.futureBaseRate
                        )
                    )
                }
                day = day.plusDays(1)
            }
            extended
        } else {
            context.projectedNights
        }
        return GuestSettlementEngine.preview(
            nights = context.nights,
            beforeAdjustments = context.adjustments,
            afterAdjustments = after,
            legacy = context.legacy,
            paid = context.paid,
            futureBaseRate = context.futureBaseRate,
            futureStartDay = context.futureStartDay,
            todayHotelDay = context.today,
            projectedNights = projected
        )
    }

    /** إعادة بناء ورفع الليالي المعدلة والإجماليات + تدقيق، ذرياً. */
    private suspend fun finishWrite(
        context: Context,
        preview: GuestSettlementEngine.Preview,
        operationType: String,
        entityUuid: String,
        previous: Map<String, Any?>,
        newState: Map<String, Any?>,
        user: AuthUser?
    ) {
        // أساس ماضٍ مجهول: التعديل والتدقيق يُرفعان، لكن الليالي
        // المعاد بناؤها بسعر اليوم لا تُرفع فوق تاريخ غير مؤكد.
        val unknownPast = preview.after.unknownBaseDays
            .any { it.isBefore(context.today) }
        derivedRefresh.refreshForBookingId(
            context.booking.id,
            enqueueOutbox = !unknownPast,
            uploadBookingTotals = !unknownPast
        )
        // مصالحة دين المتبقي داخل معاملة تعديل السعر نفسها:
        // تخفيض 15,000 فوق متبقٍّ 40,000 يجعل الدين 25,000 لا
        // يبقى 40,000 يُحصَّل فوق المستحق الجديد.
        DebtReconciliation.reconcileBookingRemaining(
            db = db,
            outboxRepository = outboxRepository,
            bookingId = context.booking.id,
            bookingUuid = context.booking.localUuid.ifBlank { null },
            bookingRemaining = preview.after.remaining.toDouble()
        )
        // null الصريح جزء من عقد التدقيق (فترة مفتوحة بلا نهاية):
        // Gson الافتراضي يحذف المفتاح فيبدو الحقل ناقصاً.
        val auditGson = GsonBuilder().serializeNulls().create()
        val nowMillis = System.currentTimeMillis()
        val now = SyncEpochs.nowSeconds()
        val auditUuid = UUID.randomUUID().toString()
        val audit = AuditLogEntity(
            operationType = operationType,
            action = operationType,
            entityType = "booking_price_adjustments",
            entityUuid = entityUuid,
            entityId = null,
            previousState = auditGson.toJson(previous),
            newState = auditGson.toJson(
                newState + mapOf(
                    "booking_uuid" to context.booking.localUuid,
                    "room_number" to context.booking.roomNumber,
                    // غرفة/مقطع الفترة نفسها وفترتها وسببها ومنفذها
                    // وفرق المستحق صراحة — عقد تدقيق الخطة كاملاً.
                    "segment_room_number" to
                        (newState["room_number"] ?: context.booking.roomNumber),
                    "period_from_hotel_day" to
                        newState["effective_hotel_day"],
                    "period_to_hotel_day" to newState["end_hotel_day"],
                    "reason" to (newState["reason"]
                        ?: newState["stop_reason"]
                        ?: newState["retroactive_reason"]),
                    "performed_by" to
                        (user?.name?.takeIf { it.isNotBlank() } ?: "unknown"),
                    "due_before" to preview.before.totalDue,
                    "due_after" to preview.after.totalDue,
                    "due_difference" to preview.dueDifference,
                    "affected_nights" to preview.affectedNights,
                    "retroactive" to preview.isRetroactive,
                    "projected_due_before" to
                        preview.projectedBefore.totalDue,
                    "projected_due_after" to
                        preview.projectedAfter.totalDue,
                    "excess_discount_after" to
                        preview.after.excessDiscount,
                    "unknown_base_days" to
                        preview.after.unknownBaseDays.map { it.toString() },
                    "overlaps_after" to preview.after.overlaps.size
                )
            ),
            changedFields = auditGson.toJson(
                (previous.keys + newState.keys).distinct()
                    .filter { previous[it] != newState[it] }
            ),
            performedBy = user?.name?.takeIf { it.isNotBlank() } ?: "unknown",
            hotelDayKey = HotelTimeEngine.currentHotelDayKey(),
            timestamp = now,
            timestampIso = HotelTimeEngine.formatIso(nowMillis),
            isFinancial = true,
            amountImpact = preview.dueDifference,
            localUuid = auditUuid,
            createdAt = now, updatedAt = now, lastModified = now,
            lastModifiedEpoch = now
        )
        auditLogsDao.insert(audit)
        outboxRepository.enqueueObject("audit_logs", "insert", auditUuid, audit)
    }

    private fun adjustmentState(adj: BookingPriceAdjustment): Map<String, Any?> =
        mapOf(
            "amount" to adj.amount,
            "effective_hotel_day" to adj.effectiveHotelDay,
            "end_hotel_day" to adj.endHotelDay,
            "adjustment_type" to adj.adjustmentType,
            "adjustment_mode" to adj.adjustmentMode,
            "reason" to adj.reason,
            "is_active" to adj.isActive,
            "room_number" to adj.roomNumber,
            "booking_uuid" to (adj.bookingUuid ?: adj.bookingLocalUuid)
        )

    private suspend fun loadAdjustmentContext(
        adjustmentUuid: String
    ): Pair<Context, BookingPriceAdjustment> {
        val entity = db.bookingPriceAdjustmentsDao()
            .getByLocalUuid(adjustmentUuid.trim())
            ?: throw IllegalStateException("تعديل السعر غير موجود")
        check(entity.isActive && entity.deletedAt == null) {
            "تعديل السعر غير نشط"
        }
        val bookingId = entity.bookingLocalId
            ?: db.bookingsDao().getByLocalUuid(
                entity.bookingUuid ?: entity.bookingLocalUuid
            )?.id
            ?: throw IllegalStateException("حجز تعديل السعر غير موجود")
        val context = loadContext(bookingId, emptyList())
        val current = context.adjustments.firstOrNull {
            it.localUuid == entity.localUuid
        } ?: entity.toDomain()
        return context to current
    }

    private suspend fun loadContext(
        bookingId: Long,
        proposedAdjustments: List<BookingPriceAdjustment>
    ): Context {
        val booking = db.bookingsDao().getById(bookingId)?.toDomain()
            ?: throw IllegalStateException("الحجز غير موجود — ربما حُذف")
        check(booking.localUuid.isNotBlank()) {
            "لا يمكن تعديل سعر حجز بلا local_uuid"
        }
        val today = LocalDate.parse(HotelTimeEngine.currentHotelDayKey())
        val breakdown = enhancedCalculation.buildNightlyBreakdown(booking)
        val (_, adjustments) = enhancedCalculation.settlementInputs(booking)
        val excludedHotelDays = enhancedCalculation.cancelledGapDays(booking)
        val roomRate = roomsRepository.getByNumber(booking.roomNumber)?.price
            ?.let { BookingFinancials.wholeAmount(it).toLong() } ?: 0L
        val checkinDay = hotelDayOfStored(booking.checkinDate) ?: today
        val plannedDay = hotelDayOfStored(booking.checkoutDate)
        val proposedEnd = (adjustments + proposedAdjustments)
            .mapNotNull { GuestSettlementEngine.parseDay(it.endHotelDay) }
            .maxOrNull()
        val proposedStart = proposedAdjustments
            .mapNotNull { GuestSettlementEngine.parseDay(it.effectiveHotelDay) }
            .maxOrNull()
        // أفق التسوية/الدفع/المغادرة: آخر ليلة في التفكيك المنقضي
        // فقط، لا المغادرة المخططة. التوقّع أفق منفصل معلّم.
        val breakdownByDay = breakdown.associateBy { it.hotelDayKey }
        val elapsedDays = breakdown.mapNotNull {
            GuestSettlementEngine.parseDay(it.hotelDayKey)
        }.sorted()
        val hasTransferEvidence = adjustments.any {
            !it.roomNumber.isNullOrBlank() &&
                it.roomNumber != booking.roomNumber
        }
        fun nightInput(day: LocalDate): GuestSettlementEngine.NightInput {
            val stored = breakdownByDay[day.toString()]
            // غرفة المقطع بإجماع التعديلات السارية فقط، لا أول
            // تعديل: تعارض النسب يعلّم الغرفة غير مؤكدة.
            val coveringRooms = adjustments
                .filter {
                    GuestSettlementEngine.coversDay(it, day) &&
                        !it.roomNumber.isNullOrBlank()
                }
                .mapNotNull { it.roomNumber }
                .distinct()
            val roomKnown = when {
                coveringRooms.size == 1 -> true
                coveringRooms.size > 1 -> false
                day.isBefore(today) && hasTransferEvidence -> false
                else -> true
            }
            return GuestSettlementEngine.NightInput(
                day = day,
                roomNumber = coveringRooms.singleOrNull()
                    ?: booking.roomNumber,
                baseRate = stored?.let {
                    BookingFinancials.wholeAmount(it.baseRate).toLong()
                } ?: roomRate,
                baseKnown = stored?.baseKnown ?: !day.isBefore(today),
                roomKnown = roomKnown
            )
        }
        val nights = elapsedDays.map { nightInput(it) }
        val horizonCap = today.plusDays(366)
        var projectedHorizon = listOfNotNull(
            elapsedDays.lastOrNull(), plannedDay?.minusDays(1),
            proposedEnd, proposedStart
        ).maxOrNull() ?: today
        if (projectedHorizon.isAfter(horizonCap)) {
            projectedHorizon = horizonCap
        }
        val elapsedDaySet = elapsedDays.toSet()
        val projectedNights = mutableListOf<GuestSettlementEngine.NightInput>()
        var projectedDay = elapsedDays.firstOrNull() ?: checkinDay
        // توقّع من الدخول إن لم ينقضِ شيء بعد، وإلا من أول منقضية.
        if (elapsedDays.isEmpty() && projectedHorizon.isBefore(checkinDay)) {
            projectedHorizon = checkinDay
        }
        while (!projectedDay.isAfter(projectedHorizon)) {
            // يوم فجوة إلغاء لا يدخل التوقّع: لا فوترة لفترة الإلغاء
            // في أي أفق، منقضياً كان أو متوقعاً.
            if (projectedDay.toString() in excludedHotelDays) {
                projectedDay = projectedDay.plusDays(1)
                continue
            }
            projectedNights.add(
                if (projectedDay in elapsedDaySet) {
                    nightInput(projectedDay)
                } else {
                    GuestSettlementEngine.NightInput(
                        day = projectedDay,
                        roomNumber = booking.roomNumber,
                        baseRate = roomRate,
                        baseKnown = !projectedDay.isBefore(today)
                    )
                }
            )
            projectedDay = projectedDay.plusDays(1)
        }
        val payments = db.paymentsDao()
            .getByBookingOrUuidOnce(booking.id, booking.localUuid)
            .map { it.toDomain() }
        val predicate = CountedPaymentPredicate(listOf(booking))
        val paid = payments.filter { predicate(it) }
            .sumOf { BookingFinancials.wholeAmount(it.amount).toLong() }
        val legacy = GuestSettlementEngine.LegacyDiscount(
            amount = BookingFinancials.wholeAmount(booking.discount)
                .toLong().coerceAtLeast(0),
            type = booking.discountType,
            startDay = GuestSettlementEngine.parseDay(booking.discountStartDate)
        )
        return Context(
            booking = booking,
            nights = nights,
            projectedNights = projectedNights,
            checkinDay = checkinDay,
            adjustments = adjustments,
            legacy = legacy,
            paid = paid,
            futureBaseRate = roomRate,
            futureStartDay = generateSequence(
                (elapsedDays.lastOrNull() ?: today).plusDays(1)
            ) { it.plusDays(1) }
                .first { it.toString() !in excludedHotelDays },
            today = today,
            excludedHotelDays = excludedHotelDays
        )
    }

    /**
     * تاريخ بلا وقت هو يوم فندقي بذاته؛ اشتقاقه من منتصف الليل
     * كان يرجعه لليوم السابق قبل حد 14:01 فيضيف ليلة وهمية.
     * الطابع بوقت يخضع لحد 14:01 Asia/Aden كما في Dart.
     */
    private fun hotelDayOfStored(raw: String?): LocalDate? {
        val trimmed = raw?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        if (trimmed.length == 10) {
            GuestSettlementEngine.parseDay(trimmed)?.let { return it }
        }
        return HotelTimeEngine.parseDate(trimmed)
            ?.let { LocalDate.parse(HotelTimeEngine.hotelDayKey(it)) }
    }

    companion object {
        const val MAX_NEGOTIATED_PER_NIGHT_INCREASE: Long = 5_000L
    }
}
