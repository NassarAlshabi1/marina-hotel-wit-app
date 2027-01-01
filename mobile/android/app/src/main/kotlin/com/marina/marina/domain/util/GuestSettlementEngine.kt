package com.marina.marina.domain.util

import com.marina.marina.domain.model.BookingPriceAdjustment
import java.time.LocalDate
import kotlin.math.abs
import kotlin.math.ceil

/**
 * محرك فترات/تسوية الضيف الواحد (خطة زيادة/تخفيض/نقل وتسوية الضيف،
 * مراحل 0–4) — نقي بلا كتابة ولا قاعدة بيانات، فتستخدمه المعاينة قبل
 * الحفظ وبطاقة التسوية والاختبارات بنفس الأرقام.
 *
 * القاعدة الحاكمة: صافي كل ليلة = أساس مقطع الإقامة + الزيادات
 * السارية في يومها الفندقي − التخفيضات السارية فيه − الخصم الإرثي
 * الليلي الساري. كل المبالغ ريالات صحيحة ([Long])، واليوم الفندقي
 * مفتاح `yyyy-MM-dd` بحدّ 14:01 Asia/Aden (يحسبه [HotelTimeEngine]
 * عند الإدخال؛ هنا أيام صريحة فقط).
 *
 * الماضي لا يتغير بتغيير مستقبلي: تغيير السعر من تاريخ = إغلاق
 * الفترة القديمة في اليوم السابق وفتح فترة جديدة بهوية UUID جديدة
 * ([closeAndOpen])، والإيقاف إغلاق عند اليوم السابق لبداية الإيقاف
 * ([stopFrom])، والإلغاء الرجعي الكامل استثناء مدير موثّق لا يمر
 * من هنا إلا كتعطيل صريح في طبقة الخدمة.
 */
object GuestSettlementEngine {

    /** ليلة واحدة بأساس مقطعها (غرفة/سعر تاريخي لا يُعاد تسعيره). */
    data class NightInput(
        val day: LocalDate,
        val roomNumber: String,
        val baseRate: Long,
        /** أساس مخزن/مقطع معروف؛ false = ليلة ماضية بلا أساس مخزن. */
        val baseKnown: Boolean = true,
        /** غرفة مقطع مؤكدة؛ false عند تعارض نسب التعديلات. */
        val roomKnown: Boolean = true
    )

    /** الخصم الإداري الإرثي `bookings.discount` كما هو مخزّن. */
    data class LegacyDiscount(
        val amount: Long = 0,
        val type: String = "per_night",
        val startDay: LocalDate? = null
    ) {
        val isPerNight: Boolean get() = amount > 0 && type != "total"
        val isTotal: Boolean get() = amount > 0 && type == "total"
    }

    /** فترة متصلة بنفس الغرفة والأساس والتعديلات — صف جدول التسوية. */
    data class Period(
        val fromDay: LocalDate,
        val toDay: LocalDate,
        val roomNumber: String,
        val nights: Int,
        val basePerNight: Long,
        val surchargePerNight: Long,
        val discountPerNight: Long,
        val netPerNight: Long,
        /** مستحق الفترة بعد توزيع الخصم الإرثي الكلي تناسبياً. */
        val due: Long,
        /** نصيب الفترة من المدفوع المحسوب (الأقدم أولاً). */
        val paidAllocated: Long,
        val roomKnown: Boolean = true,
        val baseKnown: Boolean = true
    ) {
        val remaining: Long get() = (due - paidAllocated).coerceAtLeast(0)
    }

    /** فترتا تعديل نشطتان متداخلتان من نفس النوع والنمط. */
    data class Overlap(
        val firstUuid: String,
        val secondUuid: String,
        val fromDay: LocalDate,
        val toDay: LocalDate?
    )

    data class Settlement(
        val periods: List<Period>,
        val nightsCount: Int,
        /** المستحق قبل الخصم الإرثي الكلي. */
        val grossDue: Long,
        /** الخصم الإرثي الكلي المطبق فعلاً بعد حدّ ريال/ليلة. */
        val legacyTotalApplied: Long,
        val totalDue: Long,
        /** المدفوع المحسوب فقط (بلا ملغاة/معلقة/رد مغادرة ملغي). */
        val paid: Long,
        /** المتبقي كما يُعرض: لا سالب أبداً. */
        val remaining: Long,
        /** الرصيد الدائن للنزيل (يبقى أثناء الإقامة، يُرد عند المغادرة). */
        val credit: Long,
        /** ليالٍ قادمة يغطيها الرصيد الدائن كاملة؛ null = تغطية بلا حدّ معروف. */
        val coveredFutureNights: Int?,
        val coverageEndDay: LocalDate?,
        /** أيام صافيها أقل من ريال واحد رغم أساس موجب — تُرفض قبل الحفظ. */
        val freeNightViolations: List<LocalDate>,
        val overlaps: List<Overlap>,
        /**
         * فائض خصم قائم (وارد مزامنة/نقل/إرثي) تجاوز صافي ليالٍ أو
         * حدّ ريال/ليلة: مرئي ومحفوظ هنا ولا يُقصّ صامتاً، ويقاصّ
         * مستحق ليالٍ أخرى في الأفق نفسه قبل أن يبقى فائضاً. ليس
         * رصيداً نقدياً يُردّ ما لم يقابله مدفوع فعلي في [credit].
         */
        val excessDiscount: Long = 0,
        /** ليالٍ ماضية بلا أساس مخزن — لا تُسعّر بسعر اليوم صامتاً. */
        val unknownBaseDays: List<LocalDate> = emptyList(),
        /** آخر يوم فندقي داخل نطاق هذه التسوية (أفق المعاينة). */
        val horizonDay: LocalDate?
    )

    data class Preview(
        val before: Settlement,
        val after: Settlement,
        /** توقّع حتى نهاية الفترة المقترحة/المغادرة إن امتد الأفق. */
        val projectedBefore: Settlement = before,
        val projectedAfter: Settlement = after,
        /** فرق المستحق (بعد − قبل) بريالات صحيحة موقّعة. */
        val dueDifference: Long,
        /** ليالٍ تغيّر صافيها فعلاً بين قبل/بعد. */
        val affectedNights: Int,
        /** هل يمسّ التغيير ليالٍ قبل اليوم الفندقي الحالي؟ */
        val isRetroactive: Boolean
    )

    /** تفسيرات «تخفيض مبلغ من السعر الجاري» الثلاثة الصريحة. */
    enum class ReductionMeaning { STOP_INCREASE_TO_BASE, BELOW_BASE, LUMP_SUM }

    data class ReductionOption(
        val meaning: ReductionMeaning,
        /** صافي الليلة الناتج (للمقطوع: صافي الليلة بعد إيقاف الزيادة). */
        val resultingNetPerNight: Long,
        val label: String
    )

    /**
     * خيارات تخفيض [amount] من صافي جارٍ [currentNet] أساسه
     * [baseNet]: الافتراضي العودة إلى الأساس بإيقاف الزيادة
     * (17,000 − 2,000 = 15,000 لا 13,000)، والنزول تحت الأساس
     * خيار منفصل صريح، والمقطوع مرة واحدة خيار ثالث.
     */
    fun reductionOptions(currentNet: Long, baseNet: Long, amount: Long): List<ReductionOption> {
        require(amount > 0) { "مبلغ التخفيض يجب أن يكون أكبر من صفر" }
        return listOf(
            ReductionOption(
                ReductionMeaning.STOP_INCREASE_TO_BASE, baseNet,
                "إيقاف الزيادة والعودة إلى ${baseNet} ريال لليلة"
            ),
            ReductionOption(
                ReductionMeaning.BELOW_BASE, baseNet - amount,
                "تخفيض تحت السعر الأصلي إلى ${baseNet - amount} ريال لليلة"
            ),
            ReductionOption(
                ReductionMeaning.LUMP_SUM, baseNet,
                "خصم تسوية مقطوع ${amount} ريال مرة واحدة مع إيقاف الزيادة"
            )
        )
    }

    fun parseDay(raw: String?): LocalDate? =
        raw?.trim()?.take(10)?.takeIf { it.length == 10 }
            ?.let { runCatching { LocalDate.parse(it) }.getOrNull() }

    fun wholeAmount(value: Double): Long =
        if (value.isFinite()) abs(value).toLong() else 0L

    /**
     * رسالة تشغيل واحدة لأساس ماضٍ مجهول في كل واجهة (إدارة
     * الضيوف/الدفع/المعاينة): ماذا ينقص بالضبط، وأن إجراء
     * المستخدم هو إكمال السحب/المزامنة، وأنه لا تغيير رجعي ولا
     * تسعير بسعر اليوم حتى تصل بيانات الليالي. بلا مصطلحات تقنية.
     */
    /**
     * ليالٍ ماضية منقضية بلا صف دفتر مخزن بين الدخول والأفق:
     * أساسها مجهول على هذا الجهاز فلا تُسعَّر بسعر اليوم صامتاً
     * في الدفع/المغادرة، ورسالتها [unknownBaseMessage].
     */
    fun unknownPastDays(
        checkinDay: LocalDate?,
        horizonDay: LocalDate?,
        storedDays: Collection<LocalDate>,
        todayHotelDay: LocalDate
    ): List<LocalDate> {
        if (checkinDay == null || horizonDay == null) return emptyList()
        val stored = storedDays.toSet()
        val lastPast = minOf(horizonDay, todayHotelDay.minusDays(1))
        if (lastPast.isBefore(checkinDay)) return emptyList()
        val result = mutableListOf<LocalDate>()
        var day: LocalDate = checkinDay
        while (!day.isAfter(lastPast)) {
            if (day !in stored) result.add(day)
            day = day.plusDays(1)
        }
        return result
    }

    fun unknownBaseMessage(days: List<LocalDate>): String {
        if (days.isEmpty()) return ""
        val ordered = days.distinct().sorted()
        val range = if (ordered.size == 1) {
            "ليلة ${ordered.first()}"
        } else {
            "${ordered.size} ليالٍ ماضية من ${ordered.first()} " +
                "إلى ${ordered.last()}"
        }
        return "ينقص سعر الأساس المخزن لـ$range على هذا الجهاز — " +
            "لم تصل بيانات تلك الليالي كاملة بعد. أكمل السحب/" +
            "المزامنة حتى تنتهي ثم أعد المحاولة؛ حتى تصل لن " +
            "يُغيَّر مستحق تلك الليالي بأثر رجعي ولن تُسعَّر " +
            "بسعر الغرفة الحالي."
    }

    /**
     * نصيب يوم فندقي من تعديل واحد موقّعاً: `per_night` كاملاً داخل
     * النطاق، و`total` موزعاً على كامل مدة النطاق المعلنة بحصص
     * صحيحة مجموعها المبلغ تماماً (الباقي +1 لأول الليالي)، وبلا
     * نهاية مرة واحدة في يوم السريان — لا يُحمّل كله على ليلة ثم
     * يُقصّ ويضيع باقيه. سجل `legacy_discount` مستثنى (مساره
     * خصم الحجز نفسه، تمريره هنا تخفيض مزدوج).
     */
    fun shareForDay(adjustment: BookingPriceAdjustment, day: LocalDate): Long {
        if (!adjustment.isActive || adjustment.reason == "legacy_discount") return 0L
        val start = parseDay(adjustment.effectiveHotelDay) ?: return 0L
        val end = parseDay(adjustment.endHotelDay)
        if (day.isBefore(start) || (end != null && day.isAfter(end))) return 0L
        val magnitude = wholeAmount(adjustment.amount)
        if (magnitude <= 0) return 0L
        val signed = if (adjustment.adjustmentType == 0) -magnitude else magnitude
        val mode = adjustment.adjustmentMode?.ifBlank { "per_night" } ?: "per_night"
        if (mode != "total") return signed
        if (end == null) return if (day == start) signed else 0L
        val span = (end.toEpochDay() - start.toEpochDay() + 1).coerceAtLeast(1)
        val index = day.toEpochDay() - start.toEpochDay()
        val share = magnitude / span + if (index < magnitude % span) 1 else 0
        return if (signed < 0) -share else share
    }

    fun coversDay(adjustment: BookingPriceAdjustment, day: LocalDate): Boolean {
        if (!adjustment.isActive) return false
        val start = parseDay(adjustment.effectiveHotelDay) ?: return false
        val end = parseDay(adjustment.endHotelDay)
        return !day.isBefore(start) && (end == null || !day.isAfter(end))
    }

    /**
     * علامة إقرار جمع فترات متداخلة صراحة في المعاينة. تسافر في
     * سبب التعديل نفسه عبر المزامنة بلا تغيير مخطط؛ بلا إقرار لا
     * يُجمع المتداخل الوارد من جهازين صامتاً في التسوية.
     */
    const val STACK_ACK_MARKER: String = "[جمع-مقر]"

    fun isStackAcknowledged(adjustment: BookingPriceAdjustment): Boolean =
        adjustment.reason?.contains(STACK_ACK_MARKER) == true

    fun withStackAcknowledgement(reason: String?): String {
        val base = reason?.trim().orEmpty()
        return if (base.contains(STACK_ACK_MARKER)) base
        else if (base.isEmpty()) STACK_ACK_MARKER
        else "$base $STACK_ACK_MARKER"
    }

    private fun isEarlierOverlap(
        first: BookingPriceAdjustment,
        second: BookingPriceAdjustment
    ): Boolean {
        val firstStart = parseDay(first.effectiveHotelDay) ?: LocalDate.MAX
        val secondStart = parseDay(second.effectiveHotelDay) ?: LocalDate.MAX
        if (firstStart != secondStart) return firstStart.isBefore(secondStart)
        val firstApplied = first.appliedAt ?: Long.MAX_VALUE
        val secondApplied = second.appliedAt ?: Long.MAX_VALUE
        if (firstApplied != secondApplied) return firstApplied < secondApplied
        return first.localUuid < second.localUuid
    }

    /**
     * تعديل مُجهّز مرة واحدة لحساب كامل: التواريخ والمبلغ والنمط
     * وعلامة الإقرار محلولة سلفاً، وقائمة المتداخلات الأسبق من
     * نفس النوع والنمط محسوبة سلفاً. بدونه كان كل يوم يعيد تحليل
     * كل تعديل ومسح كل التعديلات لكل تعديل — O(ليالٍ × تعديلات²)
     * مع تحليل تواريخ متكرر في التقارير وTelegram. النتائج
     * مطابقة حرفياً لـ[shareForDay]/[effectiveShareForDay].
     */
    private class PreparedAdjustment(
        val source: BookingPriceAdjustment,
        val start: LocalDate?,
        val end: LocalDate?,
        val signedMagnitude: Long,
        val mode: String,
        val acknowledged: Boolean,
        /**
         * النوع الفعلي كما يُحسب في [share]: 0 تخفيض، وأي قيمة
         * أخرى (منها null الوارد) زيادة — تجميع التداخل به لا
         * بالقيمة الخام حتى لا تُكبح زيادة بوصفها تخفيضاً.
         */
        val effectiveType: Int
    ) {
        /** متداخلات أسبق من نفس النوع والنمط قد تكبح الجمع. */
        var earlierOverlaps: List<PreparedAdjustment> = emptyList()

        fun covers(day: LocalDate): Boolean =
            source.isActive && start != null && !day.isBefore(start) &&
                (end == null || !day.isAfter(end))

        fun share(day: LocalDate): Long {
            if (!covers(day) || source.reason == "legacy_discount") {
                return 0L
            }
            val magnitude = abs(signedMagnitude)
            if (magnitude <= 0) return 0L
            if (mode != "total") return signedMagnitude
            val startDay = start ?: return 0L
            if (end == null) {
                return if (day == startDay) signedMagnitude else 0L
            }
            val span = (end.toEpochDay() - startDay.toEpochDay() + 1)
                .coerceAtLeast(1)
            val index = day.toEpochDay() - startDay.toEpochDay()
            val part = magnitude / span +
                if (index < magnitude % span) 1 else 0
            return if (signedMagnitude < 0) -part else part
        }

        fun effectiveShare(day: LocalDate): Long {
            val share = share(day)
            if (share == 0L || acknowledged) return share
            val suppressed = earlierOverlaps.any { it.covers(day) }
            return if (suppressed) 0L else share
        }
    }

    private fun prepare(
        adjustments: List<BookingPriceAdjustment>
    ): List<PreparedAdjustment> {
        val prepared = adjustments.map { adj ->
            val magnitude = wholeAmount(adj.amount)
            PreparedAdjustment(
                source = adj,
                start = parseDay(adj.effectiveHotelDay),
                end = parseDay(adj.endHotelDay),
                signedMagnitude =
                    if (adj.adjustmentType == 0) -magnitude else magnitude,
                // نمط غير معروف يُحسب لكل ليلة في shareForDay،
                // فيُجمّع للتداخل كذلك لا نمطاً ثالثاً يمرّ صامتاً.
                mode = if (adj.adjustmentMode == "total") {
                    "total"
                } else {
                    "per_night"
                },
                acknowledged = isStackAcknowledged(adj),
                effectiveType = if (adj.adjustmentType == 0) 0 else 1
            )
        }
        for (candidate in prepared) {
            candidate.earlierOverlaps = prepared.filter { other ->
                other !== candidate &&
                    other.source.localUuid != candidate.source.localUuid &&
                    other.source.isActive &&
                    other.source.reason != "legacy_discount" &&
                    other.effectiveType == candidate.effectiveType &&
                    other.mode == candidate.mode &&
                    isEarlierOverlap(other.source, candidate.source)
            }
        }
        return prepared
    }

    /**
     * النصيب الفعلي في التسوية: فترة متداخلة من نفس النوع والنمط
     * مع فترة أسبق لا تُجمع فوقها في أيام التداخل ما لم يُقرّ
     * جمعها صراحة عند إنشائها — تعارض جهازين يبقى مرئياً في
     * [overlaps] وقابلاً للحسم بإيقاف/تصحيح أحدهما، وبياناته لا
     * تُحذف ولا يتضاعف أثره صامتاً. خارج التداخل تسري كاملة.
     */
    fun effectiveShareForDay(
        adjustment: BookingPriceAdjustment,
        day: LocalDate,
        all: List<BookingPriceAdjustment>
    ): Long {
        val prepared = prepare(all)
        val self = prepared.firstOrNull {
            it.source.localUuid == adjustment.localUuid &&
                it.source === adjustment
        } ?: prepare(listOf(adjustment) + all).first()
        return self.effectiveShare(day)
    }

    /**
     * تقسيم مبلغ `total` عند يوم فاصل: حصة ما قبل الفاصل وحصة ما
     * بعده من توزيع الفترة الأصلية نفسها، مجموعهما المبلغ الأصلي
     * تماماً. إغلاق/نقل مقطوع لا يركّز كامل المبلغ في الماضي ولا
     * ينسخه كاملاً للمقطع الجديد فيتضاعف.
     */
    fun splitTotalAt(
        adjustment: BookingPriceAdjustment,
        splitDay: LocalDate
    ): Pair<Long, Long> {
        val magnitude = wholeAmount(adjustment.amount)
        val mode = adjustment.adjustmentMode?.ifBlank { "per_night" }
            ?: "per_night"
        if (mode != "total" || magnitude <= 0) return magnitude to magnitude
        val start = parseDay(adjustment.effectiveHotelDay)
            ?: return magnitude to 0L
        val end = parseDay(adjustment.endHotelDay)
        if (end == null) {
            // مرة واحدة في يوم السريان: قبل الفاصل كاملة، وبعده صفر.
            return if (start.isBefore(splitDay)) magnitude to 0L
            else 0L to magnitude
        }
        // حساب مباشر بلا حلقة أيام: حصص ما قبل الفاصل من نفس
        // توزيع الفترة (قاعدة + باقي +1 لأول الليالي).
        val span = (end.toEpochDay() - start.toEpochDay() + 1)
            .coerceAtLeast(1)
        val daysBefore = (splitDay.toEpochDay() - start.toEpochDay())
            .coerceIn(0, span)
        val basePart = magnitude / span
        val remainder = magnitude % span
        val before = daysBefore * basePart + minOf(daysBefore, remainder)
        return before to (magnitude - before).coerceAtLeast(0)
    }

    /** نسخة مغلقة عند اليوم السابق لـ[splitDay] بحصة total المنقضية. */
    private fun closedAt(
        adjustment: BookingPriceAdjustment,
        splitDay: LocalDate
    ): BookingPriceAdjustment {
        val (elapsed, _) = splitTotalAt(adjustment, splitDay)
        val mode = adjustment.adjustmentMode?.ifBlank { "per_night" }
            ?: "per_night"
        return adjustment.copy(
            amount = if (mode == "total") elapsed.toDouble()
            else adjustment.amount,
            endHotelDay = splitDay.minusDays(1).toString()
        )
    }

    /**
     * تداخلات فترات نشطة من نفس النوع والنمط: تكديس زيادتين مشروع
     * أحياناً (سقف التفاوض يجمعهما) لكنه لا يمر صامتاً — تُعرض في
     * المعاينة وتحتاج إقراراً صريحاً قبل الحفظ، وتعـارض نفس الصف
     * عند المزامنة يبقى بآلية التعارض اليدوي القائمة.
     */
    fun overlaps(adjustments: List<BookingPriceAdjustment>): List<Overlap> {
        val active = prepare(adjustments).filter {
            it.source.isActive && it.source.reason != "legacy_discount" &&
                it.start != null
        }
        val result = mutableListOf<Overlap>()
        for (i in active.indices) {
            for (j in i + 1 until active.size) {
                val a = active[i]
                val b = active[j]
                if (a.source.localUuid.isNotBlank() &&
                    a.source.localUuid == b.source.localUuid
                ) {
                    continue
                }
                if (a.effectiveType != b.effectiveType) continue
                if (a.mode != b.mode) continue
                val from = maxOf(a.start!!, b.start!!)
                val to = when {
                    a.end == null -> b.end
                    b.end == null -> a.end
                    else -> minOf(a.end, b.end)
                }
                if (to == null || !to.isBefore(from)) {
                    // الأسبق أولاً دائماً بمعيار الكبح نفسه
                    // (البداية ثم التطبيق ثم UUID) لا بترتيب
                    // القائمة الواردة — الواجهة تعرض first أسبقَ
                    // وتوقف second اللاحق المكبوح فعلاً.
                    val (earlier, later) =
                        if (isEarlierOverlap(a.source, b.source)) {
                            a to b
                        } else {
                            b to a
                        }
                    result.add(
                        Overlap(
                            earlier.source.localUuid,
                            later.source.localUuid, from, to
                        )
                    )
                }
            }
        }
        return result
    }

    /**
     * تسوية كاملة من ليالٍ صريحة الأساس: فترات، مستحق، مدفوع،
     * متبقٍ/رصيد دائن، ليالٍ مغطاة، وانتهاكات ليلة مجانية.
     * [futureBaseRate]/[futureStartDay] لحساب التغطية فقط.
     */
    fun settle(
        nights: List<NightInput>,
        adjustments: List<BookingPriceAdjustment>,
        legacy: LegacyDiscount = LegacyDiscount(),
        paid: Long = 0,
        futureBaseRate: Long = 0,
        futureStartDay: LocalDate? = null
    ): Settlement {
        val ordered = nights.sortedBy { it.day }
        data class Row(
            val night: NightInput, val surcharge: Long,
            val discount: Long, val net: Long
        )
        val prepared = prepare(adjustments)
        val rows = ordered.map { night ->
            var surcharge = 0L
            var discount = 0L
            for (adj in prepared) {
                val share = adj.effectiveShare(night.day)
                if (share > 0) surcharge += share else discount += -share
            }
            if (legacy.isPerNight &&
                (legacy.startDay == null || !night.day.isBefore(legacy.startDay))
            ) {
                discount += legacy.amount
            }
            // صافي موجب مقصوص عند 100× الأساس في مجموع التسوية
            // نفسه؛ السالب كامل فيقاصّ ويظهر فائضه.
            val rawNet = night.baseRate + surcharge - discount
            val net = if (rawNet > 0) {
                minOf(
                    rawNet,
                    night.baseRate.coerceIn(0L, Long.MAX_VALUE / 100L) * 100L
                )
            } else {
                rawNet
            }
            Row(night, surcharge, discount, net)
        }
        val violations = rows
            .filter { it.night.baseRate > 0 && it.net < 1 }
            .map { it.night.day }
        // فائض خصم ليلة يقاصّ مستحق ليالٍ أخرى في الأفق نفسه ولا
        // يُقصّ عند صفر صامتاً؛ ما زاد عن كامل المستحق يبقى
        // excessDiscount مرئياً محفوظاً (لا رصيد نقدي بلا مدفوع).
        val clippedDue = rows.sumOf { it.net.coerceAtLeast(0) }
        val nightExcess = rows.sumOf { (-it.net).coerceAtLeast(0) }
        val signedDue = clippedDue - nightExcess
        val grossDue = signedDue.coerceAtLeast(0)
        val legacyTotalApplied = if (legacy.isTotal && grossDue > 0) {
            val positiveNets = rows.map { it.net }.filter { it > 0 }
            val floor = if (positiveNets.isEmpty()) 0L else
                ceil(positiveNets.sum().toDouble() / positiveNets.min()).toLong()
                    .coerceAtLeast(1)
            minOf(legacy.amount, (grossDue - floor).coerceAtLeast(0))
        } else {
            0L
        }
        val totalDue = grossDue - legacyTotalApplied
        val excessDiscount = (-signedDue).coerceAtLeast(0) +
            if (legacy.isTotal) {
                (legacy.amount - legacyTotalApplied).coerceAtLeast(0)
            } else {
                0L
            }
        val paidWhole = paid.coerceAtLeast(0)
        val remaining = (totalDue - paidWhole).coerceAtLeast(0)
        val credit = (paidWhole - totalDue).coerceAtLeast(0)

        // فترات متصلة: نفس الغرفة والأساس والزيادة والتخفيض.
        val rawPeriods = mutableListOf<MutableList<Row>>()
        for (row in rows) {
            val last = rawPeriods.lastOrNull()?.lastOrNull()
            val continues = last != null &&
                last.night.roomNumber == row.night.roomNumber &&
                last.night.baseRate == row.night.baseRate &&
                last.surcharge == row.surcharge &&
                last.discount == row.discount &&
                last.night.roomKnown == row.night.roomKnown &&
                last.night.baseKnown == row.night.baseKnown &&
                row.night.day == last.night.day.plusDays(1)
            if (continues) rawPeriods.last().add(row)
            else rawPeriods.add(mutableListOf(row))
        }
        val rawDues = rawPeriods.map { period ->
            period.sumOf { it.net.coerceAtLeast(0) }
        }
        val periodDues = distribute(totalDue, rawDues)
        var paidLeft = paidWhole
        val periods = rawPeriods.mapIndexed { index, period ->
            val due = periodDues[index]
            val allocated = minOf(paidLeft, due)
            paidLeft -= allocated
            val first = period.first()
            Period(
                fromDay = first.night.day,
                toDay = period.last().night.day,
                roomNumber = first.night.roomNumber,
                nights = period.size,
                basePerNight = first.night.baseRate,
                surchargePerNight = first.surcharge,
                discountPerNight = first.discount,
                netPerNight = first.net,
                due = due,
                paidAllocated = allocated,
                roomKnown = first.night.roomKnown,
                baseKnown = first.night.baseKnown
            )
        }

        var covered: Int? = 0
        var coverageEnd: LocalDate? = null
        if (credit > 0 && futureStartDay != null) {
            var left = credit
            var day: LocalDate = futureStartDay
            var count = 0
            covered = null
            while (count <= MAX_COVERAGE_NIGHTS) {
                var rate = futureBaseRate
                for (adj in prepared) {
                    rate += adj.effectiveShare(day)
                }
                if (legacy.isPerNight &&
                    (legacy.startDay == null || !day.isBefore(legacy.startDay))
                ) {
                    rate -= legacy.amount
                }
                // تغطية الليلة القادمة بسعرها المقصوص نفسه 100×.
                if (rate > 0) {
                    rate = minOf(
                        rate,
                        futureBaseRate.coerceIn(
                            0L, Long.MAX_VALUE / 100L
                        ) * 100L
                    )
                }
                if (rate < 1) {
                    // ليلة قادمة صفرية/سالبة: التغطية بلا حدّ منتهٍ
                    // معروف — يُعرض الرصيد وحده بلا عدد مضلّل.
                    covered = null
                    coverageEnd = null
                    break
                }
                if (left < rate) {
                    covered = count
                    break
                }
                left -= rate
                count++
                coverageEnd = day
                day = day.plusDays(1)
                if (left == 0L) {
                    covered = count
                    break
                }
            }
            if (count > MAX_COVERAGE_NIGHTS) {
                covered = null
                coverageEnd = null
            }
        }

        return Settlement(
            periods = periods,
            nightsCount = ordered.size,
            grossDue = grossDue,
            legacyTotalApplied = legacyTotalApplied,
            totalDue = totalDue,
            paid = paidWhole,
            remaining = remaining,
            credit = credit,
            coveredFutureNights = covered,
            coverageEndDay = coverageEnd,
            freeNightViolations = violations,
            overlaps = overlaps(adjustments),
            excessDiscount = excessDiscount,
            unknownBaseDays = ordered.filter { !it.baseKnown }.map { it.day },
            horizonDay = ordered.lastOrNull()?.day
        )
    }

    /** معاينة نقية قبل/بعد بلا كتابة — لا حفظ قبل تأكيدها. */
    fun preview(
        nights: List<NightInput>,
        beforeAdjustments: List<BookingPriceAdjustment>,
        afterAdjustments: List<BookingPriceAdjustment>,
        legacy: LegacyDiscount = LegacyDiscount(),
        paid: Long = 0,
        futureBaseRate: Long = 0,
        futureStartDay: LocalDate? = null,
        todayHotelDay: LocalDate,
        projectedNights: List<NightInput> = nights
    ): Preview {
        val before = settle(nights, beforeAdjustments, legacy, paid, futureBaseRate, futureStartDay)
        val after = settle(nights, afterAdjustments, legacy, paid, futureBaseRate, futureStartDay)
        val projectedBefore = settle(
            projectedNights, beforeAdjustments, legacy, paid,
            futureBaseRate,
            projectedNights.lastOrNull()?.day?.plusDays(1) ?: futureStartDay
        )
        val projectedAfter = settle(
            projectedNights, afterAdjustments, legacy, paid,
            futureBaseRate,
            projectedNights.lastOrNull()?.day?.plusDays(1) ?: futureStartDay
        )
        var affected = 0
        var retroactive = false
        val preparedBefore = prepare(beforeAdjustments)
        val preparedAfter = prepare(afterAdjustments)
        for (night in projectedNights) {
            val beforeShare = preparedBefore.sumOf {
                it.effectiveShare(night.day)
            }
            val afterShare = preparedAfter.sumOf {
                it.effectiveShare(night.day)
            }
            if (beforeShare != afterShare) {
                affected++
                if (night.day.isBefore(todayHotelDay)) retroactive = true
            }
        }
        return Preview(
            before = before,
            after = after,
            projectedBefore = projectedBefore,
            projectedAfter = projectedAfter,
            dueDifference = after.totalDue - before.totalDue,
            affectedNights = affected,
            isRetroactive = retroactive
        )
    }

    /**
     * تغيير سعر اعتباراً من [changeDay]: إغلاق القديمة في اليوم
     * السابق وفتح جديدة بهوية [newUuid]. يعيد null متى كان التغيير
     * عند/قبل بداية الفترة (تصحيح رجعي لا تغيير مستقبلي) أو الفترة
     * منتهية قبل [changeDay] أصلاً.
     */
    fun closeAndOpen(
        adjustment: BookingPriceAdjustment,
        changeDay: LocalDate,
        newAmount: Long,
        newType: Int,
        newMode: String,
        newReason: String?,
        newUuid: String,
        roomNumber: String?,
        appliedBy: String?
    ): Pair<BookingPriceAdjustment, BookingPriceAdjustment>? {
        val start = parseDay(adjustment.effectiveHotelDay) ?: return null
        val end = parseDay(adjustment.endHotelDay)
        if (!changeDay.isAfter(start)) return null
        if (end != null && changeDay.isAfter(end)) return null
        require(newAmount > 0) { "مبلغ تعديل السعر يجب أن يكون أكبر من صفر" }
        // total مغلقة بحصة المنقضي فقط: لا إعادة تسعير للماضي
        // بتركيز كامل المبلغ فيه، والجديدة بمبلغ مسودتها الصريح.
        val closed = closedAt(adjustment, changeDay)
        val opened = adjustment.copy(
            id = 0,
            amount = newAmount.toDouble(),
            effectiveHotelDay = changeDay.toString(),
            endHotelDay = adjustment.endHotelDay,
            isActive = true,
            reason = newReason,
            adjustmentType = newType,
            adjustmentMode = newMode,
            roomNumber = roomNumber ?: adjustment.roomNumber,
            appliedBy = appliedBy,
            localUuid = newUuid
        )
        return closed to opened
    }

    /**
     * إيقاف اعتباراً من [stopDay] (الافتراضي اليوم الفندقي الحالي):
     * إغلاق عند اليوم السابق فلا يتغير الماضي. يعيد null متى كان
     * الإيقاف عند/قبل البداية — ذاك إلغاء رجعي كامل بمسار المدير.
     * فترة منتهية قبل الإيقاف تبقى كما هي.
     */
    fun stopFrom(
        adjustment: BookingPriceAdjustment,
        stopDay: LocalDate
    ): BookingPriceAdjustment? {
        val start = parseDay(adjustment.effectiveHotelDay) ?: return null
        if (!stopDay.isAfter(start)) return null
        val end = parseDay(adjustment.endHotelDay)
        val newEnd = stopDay.minusDays(1)
        if (end != null && !end.isAfter(newEnd)) return adjustment
        // إيقاف total مبكراً يبقي حصة المنقضي فقط؛ الباقي موقوف
        // صراحة لا مركّز في الماضي.
        return closedAt(adjustment, stopDay)
    }

    /** قرار استمرار/إيقاف التعديلات عند نقل الغرفة — لا افتراضي صامت. */
    enum class TransferDecision { CONTINUE, STOP }

    sealed interface TransferAction {
        /** إغلاق فترة الغرفة القديمة عند اليوم السابق للنقل. */
        data class Close(val closed: BookingPriceAdjustment) : TransferAction
        /** فتح فترة الغرفة الجديدة من يوم النقل بهوية جديدة. */
        data class Open(val opened: BookingPriceAdjustment) : TransferAction
        /** تعديل يبدأ يوم النقل/بعده: استمراره إعادة نسبة لغرفته الجديدة فقط. */
        data class RetagRoom(val updated: BookingPriceAdjustment) : TransferAction
        /** إيقاف تعديل يبدأ يوم النقل/بعده: تعطيل موثّق لا حذف. */
        data class Deactivate(val adjustment: BookingPriceAdjustment) : TransferAction
    }

    /**
     * خطة نقل بالمقاطع: المنتهي قبل النقل تاريخ لا يُمسّ، والجاري
     * يُغلق عند اليوم السابق ويُفتح من يوم النقل عند الاستمرار،
     * والقادم يُنسب للغرفة الجديدة أو يُعطَّل عند الإيقاف. لا
     * إعادة كتابة `room_number` في سجل تاريخي أبداً.
     */
    fun transferPlan(
        adjustments: List<BookingPriceAdjustment>,
        transferDay: LocalDate,
        decision: TransferDecision,
        newRoomNumber: String,
        appliedBy: String?,
        newUuid: () -> String
    ): List<TransferAction> {
        val actions = mutableListOf<TransferAction>()
        for (adj in adjustments) {
            if (!adj.isActive || adj.reason == "legacy_discount") continue
            val start = parseDay(adj.effectiveHotelDay) ?: continue
            val end = parseDay(adj.endHotelDay)
            if (end != null && end.isBefore(transferDay)) continue
            when {
                start.isBefore(transferDay) -> {
                    // total: المغلقة بحصة ما قبل النقل والمفتوحة
                    // بالباقي فقط — مجموعهما الأصلي، لا مضاعفة.
                    val (_, remainingTotal) = splitTotalAt(adj, transferDay)
                    val mode = adj.adjustmentMode?.ifBlank { "per_night" }
                        ?: "per_night"
                    actions.add(
                        TransferAction.Close(closedAt(adj, transferDay))
                    )
                    if (decision == TransferDecision.CONTINUE &&
                        (mode != "total" || remainingTotal > 0)
                    ) {
                        actions.add(
                            TransferAction.Open(
                                adj.copy(
                                    id = 0,
                                    amount = if (mode == "total") {
                                        remainingTotal.toDouble()
                                    } else {
                                        adj.amount
                                    },
                                    effectiveHotelDay = transferDay.toString(),
                                    endHotelDay = adj.endHotelDay,
                                    roomNumber = newRoomNumber,
                                    appliedBy = appliedBy ?: adj.appliedBy,
                                    localUuid = newUuid()
                                )
                            )
                        )
                    }
                }
                decision == TransferDecision.CONTINUE -> actions.add(
                    TransferAction.RetagRoom(adj.copy(roomNumber = newRoomNumber))
                )
                else -> actions.add(TransferAction.Deactivate(adj))
            }
        }
        return actions
    }

    /** هل توجد تعديلات يمسّها نقل في [transferDay] فيلزم سؤال صريح؟ */
    fun transferNeedsDecision(
        adjustments: List<BookingPriceAdjustment>,
        transferDay: LocalDate
    ): Boolean = adjustments.any { adj ->
        if (!adj.isActive || adj.reason == "legacy_discount") return@any false
        val end = parseDay(adj.endHotelDay)
        parseDay(adj.effectiveHotelDay) != null &&
            (end == null || !end.isBefore(transferDay))
    }

    /** توزيع مبلغ صحيح على أوزان بحصص صحيحة مجموعها المبلغ تماماً. */
    fun distribute(total: Long, weights: List<Long>): List<Long> {
        if (weights.isEmpty()) return emptyList()
        val clean = weights.map { it.coerceAtLeast(0) }
        val sum = clean.sum()
        if (total <= 0) return List(weights.size) { 0L }
        if (sum <= 0) {
            val base = total / weights.size
            var remainder = total % weights.size
            return weights.map { base + if (remainder-- > 0) 1 else 0 }
        }
        val shares = clean.map { total * it / sum }.toMutableList()
        var remainder = total - shares.sum()
        val order = clean.indices.sortedWith(
            compareByDescending<Int> { (total * clean[it]) % sum }.thenBy { it }
        )
        var cursor = 0
        while (remainder > 0) {
            shares[order[cursor % order.size]]++
            remainder--
            cursor++
        }
        return shares
    }

    private const val MAX_COVERAGE_NIGHTS = 3_650
}
