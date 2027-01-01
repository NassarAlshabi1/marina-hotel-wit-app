package com.marina.marina.domain.util

import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.BookingNight
import com.marina.marina.domain.model.billableNights
import com.marina.marina.domain.model.cancelledGapDays
import com.marina.marina.domain.model.BookingPriceAdjustment
import com.marina.marina.domain.model.CountedPaymentPredicate
import com.marina.marina.domain.model.Payment
import java.time.LocalDate
import kotlin.math.ceil
import kotlin.math.floor

/**
 * توجيه المالك: لا كسور عشرية في الحسابات إطلاقاً. كل مبلغ/خصم/زيادة/
 * متوسط يخرج من هذه المجموعة ريالاً صحيحاً باقتطاع الكسر نحو الصفر
 * — سياسة Dart وCurrencyFormatter نفسها بلا تقريب متعارض:
 * 1000.5 ← 1000 و-1000.5 ← -1000. القيم غير المنتهية تُصفَّر دفاعياً.
 * النسب المئوية وحدها تُقرَّب لأقرب عدد صحيح (عرض لا مال).
 */
private fun wholeMoney(value: Double): Double {
    if (!value.isFinite()) return 0.0
    val truncated = if (value >= 0) floor(value) else ceil(value)
    return if (truncated == 0.0) 0.0 else truncated
}

private fun wholePercentValue(part: Double, total: Double): Double {
    val wholeTotal = wholeMoney(total)
    if (wholeTotal <= 0) return 0.0
    val raw = wholeMoney(part) * 100.0 / wholeTotal
    return if (raw >= 0) floor(raw + 0.5) else ceil(raw - 0.5)
}

/**
 * The single financial calculation used by the payment-processing screens,
 * ported 1:1 from `booking_payment_screen.dart` `_calculateStay`
 * (l.273-407) and shared with `booking_checkout_screen.dart` (l.188-260).
 *
 * Priority of night totals:
 * 1. Per-night ledger (`BookingNight`) **only when it passes the Dart
 *    integrity guard** ([validateNightsIntegrity]: contiguous sequence
 *    1..n, no future extras, valid rates) — sum of [effectiveNightRate],
 *    and `nightsCount` is the stored count even when it trails the live
 *    night count. A genuine 100%-discounted night (`finalRate=0` with
 *    `baseRate>0` fully covered by a negative `adjustment`) is valid and
 *    contributes exactly 0; an unset `finalRate=0` without that proof
 *    still falls back to `nightlyRate`.
 * 2. Fallback formula using [HotelTimeEngine.nightsWithCutoff] and the
 *    per-night discount split (`_countNightsWithDiscount`).
 *
 * `actualNights` is live (Dart `_calculateStay`): nights from check-in to
 * the actual checkout when it has passed, otherwise to **now** — the
 * planned checkout never stops accrual, and the cached
 * `calculatedNights` is not consulted. `totalAmount` then applies a
 * `total`-type discount with a clamp to `[0, nightTotal]`.
 *
 * Owner rule: no decimal fractions anywhere in this calculation group.
 * Every amount, discount, surcharge, average and percentage returned
 * here is rounded to a whole riyal / whole percent via [wholeAmount].
 */
object BookingFinancials {

    data class Summary(
        val roomRate: Double,
        /** Dart `_StayCalculation.actualNights` — live nights to now/past checkout. */
        val actualNights: Int,
        /** Dart `nightsCount` — stored count when the ledger is clean, else [actualNights]. */
        val nightsCount: Int,
        val expectedNights: Int,
        val nightTotal: Double,
        val totalAmount: Double,
        /** Dart `effectiveNightlyRate` — ledger average or fallback average. */
        val effectiveNightlyRate: Double,
        /** Dart `nightsAreClean` — whether the stored ledger passed integrity. */
        val nightsAreClean: Boolean,
        val paidAmount: Double,
        val todayPaidAmount: Double,
        val remainingAmount: Double,
        val lastPayment: Payment?,
        val discountedNights: Int,
        val surchargeNights: Int,
        val normalNights: Int,
        val totalDiscount: Double,
        val totalSurcharge: Double,
        val hasDebt: Boolean,
        val debtAmount: Double,
        /**
         * السعر الحدي الفعلي لليلة القادمة (لا متوسط الليالي الماضية):
         * سعر الغرفة الحالي مع تعديل آخر ليلة دفترية وخصم ليلي يسري
         * على الليلة القادمة. ريال صحيح دائماً.
         */
        val futureNightlyRate: Double = 0.0,
        /**
         * فائض خصم قائم تجاوز المستحق/حدّ ريال لليلة: مرئي محفوظ
         * لا مقصوص صامتاً، وليس رصيداً نقدياً بلا مدفوع مقابل.
         */
        val excessDiscountAmount: Double = 0.0,
        /**
         * تفصيل الفاتورة الشاملة: الإجمالي قبل التخفيض/الزيادة
         * والمطبق منهما فعلاً على [totalAmount] الصافي، بريالات
         * كاملة. صفر يعني لا تفصيل يُعرض (بلا تخفيض ولا زيادة
         * أو بلا أساس موثوق) فلا سطر مضلل.
         */
        val grossAmountBeforeAdjustments: Double = 0.0,
        val appliedDiscountAmount: Double = 0.0,
        val appliedSurchargeAmount: Double = 0.0,
        /**
         * تصنيف عدّ الليالي الخام: فوق السقف تجميد معلن على
         * الدفتر المخزن لا مستحق صفر، والمستقبلي/المعكوس صفر
         * صريح — الشاشة تعلن السبب بدل رقم مضلل.
         */
        val nightCountResult: HotelTimeEngine.NightCountResult =
            HotelTimeEngine.NightCountResult.Valid(actualNights),
        /** أيام فجوة إلغاء مستبعدة من هذا الحساب (مفاتيح إنجليزية). */
        val excludedHotelDays: Set<String> = emptySet()
    ) {
        val isFullyPaid: Boolean get() = remainingAmount <= 0
        /** Positive when the guest overpaid (credit in the guest's favour). */
        val creditAmount: Double get() = if (remainingAmount < 0) -remainingAmount else 0.0
        /**
         * المتبقي كما يُعرض: لا ينزل عن صفر أبداً. القيمة الموقّعة
         * [remainingAmount] تبقى داخلية (سالبها رصيد دائن يُرد عند
         * المغادرة)، والزيادة تُعرض عبر [creditAmount] لا رقماً سالباً.
         */
        val displayRemainingAmount: Double get() = remainingAmount.coerceAtLeast(0.0)
        /** نسبة صحيحة بلا كسور: مدفوع 1 من 3 ← 33% لا 33.3%. */
        val paidPercentage: Double get() = wholePercentValue(paidAmount, totalAmount)
    }

    /** اقتطاع أي مبلغ لريال صحيح نحو الصفر (سياسة Dart الموحدة). */
    fun wholeAmount(value: Double): Double = wholeMoney(value)

    /** هل المبلغ ريال صحيح أصلاً؟ الإدخال الكسري يُرفض لا يُقرَّب صامتاً. */
    fun isWholeAmount(value: Double): Boolean =
        value.isFinite() && value == wholeMoney(value)

    /** نسبة مئوية من مبلغ، بريال صحيح مقتطع: 75% من 10001 ← 7500. */
    fun wholePercentage(amount: Double, percent: Int): Double =
        wholeMoney(wholeMoney(amount) * percent / 100.0)

    /** متوسط بريال صحيح: 10000 على 3 ليالٍ ← 3333 لا 3333.33. */
    fun wholeAverage(total: Double, count: Int): Double =
        if (count <= 0) 0.0 else wholeMoney(wholeMoney(total) / count)

    /**
     * سقف صافي الليلة الموجب عند 100× أساسها في كل مجموع، لا في
     * `finalRate` المعروض وحده: زيادة مسحوبة ضخمة لا تتضخم بها
     * المستحقات. الصافي السالب يبقى كاملاً فيقاصّ ليالٍ أخرى
     * ويظهر فائضه، فلا يُقصّ خصم تجاوز الأساس صامتاً.
     */
    private fun cappedNightNet(baseRate: Double, net: Double): Double {
        val wholeNet = wholeMoney(net)
        return if (wholeNet > 0) {
            minOf(
                wholeNet,
                wholeMoney(baseRate).coerceAtLeast(0.0) * 100.0
            )
        } else {
            wholeNet
        }
    }

    /** تعديل موجب مقصوص عند 99× الأساس (الصافي ≤100×)؛ السالب كامل. */
    private fun cappedNightAdjustment(
        baseRate: Double,
        adjustment: Double
    ): Double {
        val wholeAdjustment = wholeMoney(adjustment)
        return if (wholeAdjustment > 0) {
            minOf(
                wholeAdjustment,
                wholeMoney(baseRate).coerceAtLeast(0.0) * 99.0
            )
        } else {
            wholeAdjustment
        }
    }

    /**
     * توزيع مبلغ كلي على حصص صحيحة مجموعها المبلغ نفسه تماماً
     * (أكبر باقٍ أولاً): توزيع 10000 على 3 ← 3334/3333/3333،
     * وتوزيع صافي 20000 بعد خصم كلي على 3 ليالٍ متساوية ←
     * 6667/6667/6666. لا كسور ولا ضياع ريال.
     */
    fun distributeWholeAmount(totalAmount: Double, weights: List<Double>): List<Double> {
        if (weights.isEmpty()) return emptyList()
        val total = wholeMoney(totalAmount).coerceAtLeast(0.0)
        val cleanWeights = weights.map { wholeMoney(it).coerceAtLeast(0.0) }
        val weightSum = cleanWeights.sum()
        val effectiveWeights = if (weightSum > 0) cleanWeights else List(weights.size) { 1.0 }
        val effectiveSum = effectiveWeights.sum()
        val rawShares = effectiveWeights.map { total * it / effectiveSum }
        val shares = rawShares.map { floor(it) }.toMutableList()
        var remainder = (total - shares.sum()).toInt()
        val order = rawShares.indices.sortedWith(
            compareByDescending<Int> { rawShares[it] - floor(rawShares[it]) }.thenBy { it }
        )
        var cursor = 0
        while (remainder > 0 && order.isNotEmpty()) {
            shares[order[cursor % order.size]] += 1.0
            remainder--
            cursor++
        }
        return shares.map { wholeMoney(it) }
    }

    /**
     * أدنى صافي يبقي لكل ليلة موجبة ريالاً كاملاً عند توزيع الصافي
     * تناسبياً مع الأسعار: ceil(مجموع الموجبة ÷ أرخص موجبة).
     * الليالي الصفرية الحقيقية القائمة مستثناة؛ كلها صفرية ← صفر.
     */
    fun minNetTotal(rates: List<Double>): Double {
        val positive = rates.map { wholeMoney(it) }.filter { it > 0 }
        if (positive.isEmpty()) return 0.0
        return ceil(positive.sum() / positive.minOrNull()!!).coerceAtLeast(1.0)
    }

    /**
     * نصيب يوم فندقي من تعديلات سعر مجدولة (booking_price_adjustments):
     * per_night كاملاً داخل النطاق، وtotal موزعاً على كامل مدة النطاق
     * المعلنة لا على الليالي المنقضية فقط (نهاية مستقبلية لا تركّز
     * الخصم في الماضي فتصنع ليلة صفرية). total بلا نهاية يُطبَّق مرة
     * واحدة في يوم سريانه. تعديل legacy_discount مستثنى (مساره خصم
     * الحجز نفسه).
     */
    fun scheduledAdjustmentForDay(
        adjustments: List<BookingPriceAdjustment>,
        day: LocalDate?
    ): Double {
        if (day == null || adjustments.isEmpty()) return 0.0
        // مصدر واحد مع محرك التسوية، بما فيه منع ازدواج فترات
        // متداخلة واردة من جهازين بلا إقرار جمع صريح.
        var total = 0L
        for (adj in adjustments) {
            total += GuestSettlementEngine.effectiveShareForDay(
                adj, day, adjustments
            )
        }
        return total.toDouble()
    }

    /**
     * عدد الليالي المفوترة بين لحظتين بعد استبعاد أيام فجوة
     * الإلغاء من دفتر [nights] — شاشات الدفع/المغادرة تعدّ بهذا
     * لا بعدّاد تقويمي خام يعيد فوترة الفجوة في العرض والكاش.
     * فوق السقف يعيد عدد الدفتر الحي (تجميد) لا صفراً.
     */
    fun billableNightCount(
        checkinMillis: Long,
        endMillis: Long,
        nights: List<BookingNight> = emptyList()
    ): Int = when (
        val result = HotelTimeEngine.nightCountExcluding(
            checkinMillis, endMillis, nights.cancelledGapDays()
        )
    ) {
        is HotelTimeEngine.NightCountResult.Valid -> result.nights
        is HotelTimeEngine.NightCountResult.OverCap ->
            nights.billableNights().size
        else -> 0
    }

    fun calculate(
        booking: Booking,
        roomRate: Double,
        payments: List<Payment>,
        nights: List<BookingNight> = emptyList(),
        debtRemaining: Double = 0.0,
        nowMillis: Long = System.currentTimeMillis(),
        adjustments: List<BookingPriceAdjustment> = emptyList()
    ): Summary {
        val checkinMillis = HotelTimeEngine.parseDate(booking.checkinDate)
        // عقد أيام فجوة الإلغاء من الدفتر نفسه: قبور cancelled-gap
        // أيام مستبعدة، والحية المفوترة وحدها تدخل كل ما يلي.
        // دخول Jan1 سعر 100 إلغاء Jan3 إعادة تفعيل Jan6 ← 400 لا 600.
        val excludedHotelDays = nights.cancelledGapDays()
        val allNights = nights
        @Suppress("NAME_SHADOWING")
        val nights = allNights.billableNights()

        // Dart `_calculateStay` (l.287-298): the planned checkout never stops
        // accrual for a live stay — effective checkout is the actual
        // checkout only once it has passed, otherwise now. A completed
        // stay ends at its completed bound instead (planned checkout
        // when explicitly completed without an actual one), the same
        // bound the rebuilt ledger and EBCS use. Live, never the
        // cached calculatedNights. وصول مستقبلي: النهاية الآن قبل
        // الوصول فيعطي العدّاد صفراً — لا استحقاق حتى يصل.
        val completedRebuild = rebuildCompletedNights(
            booking, allNights, nowMillis, adjustments
        )
        val effectiveCheckoutMillis =
            if (isCompletedStay(booking, nowMillis)) {
                completedStayEndMillis(booking, nowMillis)
            } else {
                nowMillis
            }
        val nightCountResult = if (checkinMillis != null) {
            HotelTimeEngine.nightCountExcluding(
                checkinMillis, effectiveCheckoutMillis, excludedHotelDays
            )
        } else {
            HotelTimeEngine.NightCountResult.Valid(
                if (booking.calculatedNights > 0) {
                    booking.calculatedNights
                } else {
                    booking.expectedNights
                }
            )
        }
        val actualNights = completedRebuild?.size
            ?: when (nightCountResult) {
                is HotelTimeEngine.NightCountResult.Valid ->
                    nightCountResult.nights
                // فوق السقف: تجميد على الدفتر الحي المخزن وحده —
                // 366 ليلة × 100 تبقى 36,600 لا صفراً.
                is HotelTimeEngine.NightCountResult.OverCap -> nights.size
                else -> 0
            }

        // كل المدخلات المالية تُقتطع لريال صحيح قبل أي حساب: سعر غرفة
        // أو خصم مخزّن بكسور (بيانات قديمة/مسحوبة) لا يسرّب كسراً.
        val roomRateWhole = wholeMoney(roomRate).coerceAtLeast(0.0)
        val discount = wholeMoney(booking.discount).coerceAtLeast(0.0)
        val discountType = booking.discountType
        val debtWhole = wholeMoney(debtRemaining).coerceAtLeast(0.0)

        // Dart integrity guard: a dirty ledger (duplicate/gapped sequence,
        // future extras, invalid rates) is ignored wholesale. A genuine
        // zero night (100% discount) is valid — see effectiveNightRate.
        // دفتر مكتملة أطول/أقصر من نطاقها المعدّل ليس قذراً: محرك
        // إعادة البناء يقصّه/يمدّده بسعر كل ليلة الأصلي، فلا يسقط
        // لصيغة سعر الغرفة الحالي (تقصير 5×8000 لثلاث ← 24000).
        val nightsAreClean = completedRebuild?.isNotEmpty()
            ?: validateNightsIntegrity(nights, actualNights)
        val useLedger = completedRebuild != null ||
            (nightsAreClean && nights.isNotEmpty())
        val nightsCount = completedRebuild?.size
            ?: if (useLedger) nights.size else actualNights

        // ------------------------------------------------------------------
        // nightTotal — clean per-night ledger preferred, fallback otherwise.
        // ------------------------------------------------------------------
        val nightTotal: Double
        // الصافي الموقّع قبل قصّ الصفر: فائض خصم يقاصّ ويظهر في
        // excessDiscountAmount كما في ملخص EBCS، لا يضيع بالقصّ.
        val signedNightTotal: Double
        val effectiveNightlyRate: Double
        if (completedRebuild != null) {
            signedNightTotal = wholeMoney(
                completedRebuild.sumOf {
                    cappedNightNet(
                        it.baseRate,
                        it.baseRate + it.adjustmentAmount
                    )
                }
            )
            nightTotal = signedNightTotal.coerceAtLeast(0.0)
            effectiveNightlyRate = if (completedRebuild.isNotEmpty()) {
                wholeAverage(nightTotal, completedRebuild.size)
            } else {
                roomRateWhole
            }
        } else if (useLedger) {
            // الصفر الحقيقي يُجمع صفراً لا nightlyRate. دفتر متأخر عن
            // الليالي الحية لا يمحو الليالي الناقصة: تُسعَّر بالسعر
            // الحدي (مع تعديل مجدول يسري عليها) لا بصفر.
            // مع تعديلات نشطة يُعاد تسعير كل ليلة من أساس مقطعها
            // المخزن + التعديلات السارية في يومها + الخصم الإرثي
            // الليلي، لا من نهائي دفتر قد يسبق وصول تعديل مسحوب أو
            // إلغائه — مصدر واحد مع محرك التسوية والتفكيك الليلي.
            val storedTotal = if (adjustments.isNotEmpty()) {
                nights.sortedBy { it.sequence }.sumOf { night ->
                    val day = parseHotelDayKey(night.hotelDayKey)
                    val base = storedBaseRate(night)
                    val legacyShare = if (discount > 0 && discountType != "total" &&
                        perNightDiscountAppliesOn(booking, day)
                    ) discount else 0.0
                    // صافي سالب يقاصّ ليالٍ أخرى؛ الفائض النهائي
                    // يظهر excessDiscountAmount لا يُقصّ صامتاً.
                    cappedNightNet(
                        base,
                        base + scheduledAdjustmentForDay(adjustments, day) -
                            legacyShare
                    )
                }
            } else {
                nights.sumOf { night ->
                    val rate = effectiveNightRate(night)
                    val adjustment = wholeMoney(night.adjustment)
                    val base = wholeMoney(night.baseRate)
                    // خصم دفتري تجاوز الأساس: الفائض يقاصّ ولا يضيع
                    // بقصّ النهائي عند صفر.
                    if (adjustment < 0 && base > 0 && base + adjustment < 0) {
                        base + adjustment
                    } else {
                        cappedNightNet(storedBaseRate(night), rate)
                    }
                }
            }
            val missingTotal = if (actualNights > nights.size) {
                (nights.size until actualNights).sumOf { index ->
                    futureNightlyRate(booking, roomRateWhole, allNights, index, adjustments)
                }
            } else {
                0.0
            }
            signedNightTotal = wholeMoney(storedTotal + missingTotal)
            nightTotal = signedNightTotal.coerceAtLeast(0.0)
            effectiveNightlyRate = if (maxOf(nightsCount, actualNights) > 0) {
                wholeAverage(nightTotal, maxOf(nightsCount, actualNights))
            } else {
                roomRateWhole
            }
        } else {
            // بلا دفتر نظيف لا تُتجاهل تعديلات السعر أبداً (P0 خطة
            // التسوية): كل ليلة بسعر الغرفة + تعديلاتها السارية في
            // يومها الفندقي − الخصم الإرثي الليلي الساري، بريال
            // صحيح ولا صافي سالب. بلا تعديلات وبلا خصم = الصيغة
            // القديمة نفسها.
            signedNightTotal = wholeMoney(
                (0 until actualNights.coerceAtLeast(0)).sumOf { index ->
                    val day = hotelDayForNightIndex(booking, emptyList(), index, excludedHotelDays)
                    val legacyShare = if (discount > 0 && discountType != "total" &&
                        perNightDiscountAppliesOn(booking, day)
                    ) discount else 0.0
                    cappedNightNet(
                        roomRateWhole,
                        roomRateWhole +
                            scheduledAdjustmentForDay(adjustments, day) -
                            legacyShare
                    )
                }
            )
            nightTotal = signedNightTotal.coerceAtLeast(0.0)
            effectiveNightlyRate = if (actualNights > 0) {
                wholeAverage(nightTotal, actualNights)
            } else {
                roomRateWhole
            }
        }

        // خصم كلي مخزّن لا يصنع ليالٍ مجانية: صافي الإقامة لا ينزل
        // تحت حدّ ريال لكل ليلة موجبة عند التوزيع التناسبي
        // (5×10000 وخصم 50000 ← مستحق 5 لا صفر).
        val legacyTotalDiscount =
            if (discount > 0 && discountType == "total") discount else 0.0
        val totalAmount = if (legacyTotalDiscount > 0) {
            val rates = completedRebuild?.map { it.finalRate }
                ?: (0 until maxOf(actualNights, nightsCount)).map { index ->
                    nightRateAtIndex(
                        booking, roomRateWhole, allNights, index, adjustments
                    )
                }
            val positiveDue = nightTotal.coerceAtLeast(0.0)
            val floor = minNetTotal(rates).coerceAtMost(positiveDue)
            wholeMoney(
                (nightTotal - legacyTotalDiscount).coerceIn(floor, positiveDue)
            )
        } else {
            wholeMoney(nightTotal.coerceAtLeast(0.0))
        }
        // فائض لا يقاصّ مستحقاً قائماً: الفرق بين الصافي الخام
        // والمستحق بعد حدّ ريال/ليلة، مرئي محفوظ لا نقدي بلا مدفوع.
        val excessDiscountAmount = wholeMoney(
            (totalAmount - (signedNightTotal - legacyTotalDiscount))
                .coerceAtLeast(0.0)
        )
        // السعر الحدي لليلة القادمة بعد الليالي المستحقة حالياً — أساس
        // التمديد والليالي المدفوعة مستقبلاً، لا المتوسط. لمكتملة
        // معاد بناؤها هو سعر آخر ليلة أصلية، قاعدة التمديد نفسها،
        // لا سعر الغرفة الحالي.
        val futureRate = completedRebuild?.let { rebuild ->
            rebuild.lastOrNull()?.finalRate ?: 0.0
        } ?: futureNightlyRate(
            booking = booking,
            roomRate = roomRateWhole,
            nights = if (useLedger || excludedHotelDays.isNotEmpty()) allNights else emptyList(),
            nightIndex = actualNights.coerceAtLeast(0),
            adjustments = adjustments
        )

        // ------------------------------------------------------------------
        // Discount / surcharge night breakdown (whole riyals only).
        // ------------------------------------------------------------------
        var discountedNights = 0
        var surchargeNights = 0
        var totalDiscount = 0.0
        var totalSurcharge = 0.0
        var legacyDiscountZeroed = false
        if (adjustments.isNotEmpty()) {
            // العدّادات من التعديلات السارية نفسها (دفتراً كان أو
            // احتياطياً): خصم الليلة الفعلي لا يتجاوز أساسها وزيادتها.
            val horizon = maxOf(nightsCount, actualNights)
            val sortedLedger = nights.sortedBy { it.sequence }
            for (index in 0 until horizon) {
                val day = hotelDayForNightIndex(
                    booking,
                    if (useLedger) sortedLedger else emptyList(),
                    index, excludedHotelDays
                )
                val share = scheduledAdjustmentForDay(adjustments, day)
                val legacyShare = if (discount > 0 && discountType != "total" &&
                    perNightDiscountAppliesOn(booking, day)
                ) discount else 0.0
                if (share > 0) {
                    surchargeNights++
                    // الزيادة المعروضة هي المطبقة فعلاً بعد سقف
                    // صافي الليلة 100× أساسها، لا النصيب الخام.
                    val baseForNight = when {
                        completedRebuild != null &&
                            index < completedRebuild.size ->
                            completedRebuild[index].baseRate
                        useLedger && index < sortedLedger.size ->
                            storedBaseRate(sortedLedger[index])
                        else -> roomRateWhole
                    }
                    val cappedNet = cappedNightNet(
                        baseForNight,
                        baseForNight + share - legacyShare
                    )
                    totalSurcharge += (
                        cappedNet - baseForNight + legacyShare
                        ).coerceIn(0.0, share)
                }
                val discountShare = legacyShare + if (share < 0) -share else 0.0
                if (discountShare > 0) {
                    discountedNights++
                    // كامل الخصم معروض؛ فائضه فوق الأساس في
                    // excessDiscountAmount لا مقصوص من العرض.
                    totalDiscount += discountShare
                }
            }
            totalDiscount = wholeMoney(totalDiscount)
            totalSurcharge = wholeMoney(totalSurcharge)
        } else if (completedRebuild != null) {
            // عدّادات الدفتر المعاد بناؤه وحده: ليالٍ مقصوصة خارج
            // النطاق لا تُعدّ، ومضافة بالتمديد تُعدّ بتعديلها الأصلي.
            discountedNights = completedRebuild.count {
                it.adjustmentAmount < 0
            }
            surchargeNights = completedRebuild.count {
                it.adjustmentAmount > 0
            }
            totalDiscount = wholeMoney(
                completedRebuild.filter { it.adjustmentAmount < 0 }
                    .sumOf { -it.adjustmentAmount }
            )
            totalSurcharge = wholeMoney(
                completedRebuild.filter { it.adjustmentAmount > 0 }
                    .sumOf {
                        cappedNightAdjustment(it.baseRate, it.adjustmentAmount)
                    }
            )
        } else if (useLedger) {
            discountedNights = nights.count { wholeMoney(it.adjustment) < 0 }
            surchargeNights = nights.count { wholeMoney(it.adjustment) > 0 }
            // خصم الليلة الفعلي لا يتجاوز أساسها: تعديل -12000 على أساس
            // 10000 خصمه المعروض 10000 (ليلة صفرية) لا 12000.
            totalDiscount = wholeMoney(
                nights.filter { wholeMoney(it.adjustment) < 0 }
                    .sumOf { -wholeMoney(it.adjustment) }
            )
            totalSurcharge = wholeMoney(
                nights.filter { wholeMoney(it.adjustment) > 0 }
                    .sumOf {
                        cappedNightAdjustment(
                            storedBaseRate(it), wholeMoney(it.adjustment)
                        )
                    }
            )
            // Legacy-data guard (Dart l.370-386): ignore stale ledger discounts
            // when the booking itself carries no discount and the rates look
            // like un-adjusted copies. Real discounts (finalRate BELOW baseRate,
            // including a genuine zero) are KEPT — Dart only zeroes when no
            // base rates exist at all, or when every night's finalRate equals
            // its baseRate.
            if (discount <= 0 && totalDiscount > 0) {
                val hasValidBaseRates = nights.any { wholeMoney(it.baseRate) > 0 }
                val allRatesMatchBase = nights.all {
                    effectiveNightRate(it) == wholeMoney(it.baseRate)
                }
                if (!hasValidBaseRates || allRatesMatchBase) {
                    totalDiscount = 0.0
                    discountedNights = 0
                    legacyDiscountZeroed = true
                }
            }
        } else if (discount > 0 && discountType == "per_night" && checkinMillis != null) {
            discountedNights = HotelTimeEngine.countNightsWithDiscount(
                checkinMillis, effectiveCheckoutMillis, booking.discountStartDate,
                excludedHotelDays
            )
            // الخصم الفعلي لليلة مقيّد بسعرها: خصم 7000 على غرفة 5000
            // خصمه 5000/ليلة لا 7000.
            totalDiscount = wholeMoney(discountedNights * minOf(discount, roomRateWhole))
        } else if (discount > 0 && discountType == "total") {
            totalDiscount = (nightTotal - totalAmount).coerceAtLeast(0.0)
        }
        if (discount > 0 && discountType == "total") {
            // الخصم الكلي الفعلي بعد حدّ ريال/ليلة، لا المخزّن
            // الخام، ويُجمع مع التخفيض المؤرخ/الدفتري القائم
            // مرة واحدة لا يستبدله ولا يزدوج معه.
            val legacyTotalApplied =
                (nightTotal - totalAmount).coerceAtLeast(0.0)
            totalDiscount = if (adjustments.isNotEmpty() || useLedger) {
                wholeMoney(totalDiscount + legacyTotalApplied)
            } else {
                // بلا دفتر وبلا تعديلات حُسب أصلاً مطبقاً أعلاه.
                totalDiscount
            }
            if (useLedger) {
                discountedNights = maxOf(nightsCount, actualNights)
            }
        }
        // Dart bases normalNights on nightsCount (stored count when clean),
        // not on the live actualNights; the legacy guard resets it to the
        // full nightsCount.
        val normalNights = if (legacyDiscountZeroed) {
            nightsCount
        } else {
            (nightsCount - discountedNights - surchargeNights).coerceAtLeast(0)
        }

        // ------------------------------------------------------------------
        // Paid amounts (voided + pending-balance excluded — Dart l.402-433):
        // رصيد تراكمي معلّق لا يُحتسب رصيداً فعلياً حتى تُعالجه الصيانة.
        // كل دفعة تُقتطع لريال صحيح قبل الجمع فلا كسور في المدفوع/المتبقي.
        // ------------------------------------------------------------------
        // مسند محسوب موحّد بسياق هذا الحجز: ملغاة بأي علامة
        // (voided_at/void_reason ولو بلا علم) ورد CHECKOUT_REFUND
        // ما دام الحجز بلا مغادرة فعلية خارج المدفوع.
        val countedPredicate = CountedPaymentPredicate(listOf(booking))
        val validPayments = payments.filter { countedPredicate(it) }
        val paidAmount = wholeMoney(validPayments.sumOf { wholeMoney(it.amount) })
        // «اليوم» من لحظة الحساب نفسها لا من ساعة الجهاز لحظة التنفيذ،
        // وتصنيف الدفعة بمفتاحها الفندقي المحلول: دفعة 10:00 صباحاً بلا
        // مفتاح مخزّن تنتمي لليوم الفندقي السابق (حدّ 14:01) — مطابقة
        // بادئة التاريخ التقويمي كانت تحسبها في اليوم الخطأ.
        val todayHotelDay = HotelTimeEngine.hotelDayKey(nowMillis)
        val todayPaidAmount = wholeMoney(
            paymentsForHotelDay(validPayments, todayHotelDay, listOf(booking))
                .sumOf { wholeMoney(it.amount) }
        )
        val lastPayment = lastPaymentByHotelDay(validPayments, listOf(booking))

        // Negative balances are kept: they are money owed back to the guest
        // (credit). Clamping to zero silently dropped overpayments from reports
        // and cached balances — parity with Flutter
        // `enhanced_booking_calculation_service.dart:586`.
        val remainingAmount = wholeMoney(totalAmount - paidAmount)

        // تفصيل الفاتورة الشاملة من مصدر الحساب نفسه: أساس كل
        // ليلة قبل تعديلها (المخزن التاريخي أو سعر الغرفة)،
        // والزيادة المسجلة، والتخفيض المطبق فعلاً على الصافي
        // (فائض الخصم وحدّ ريال/ليلة خارج المعادلة). بلا دليل
        // تخفيض مؤرخ/إرثي لا يُسمّى فرق سعر يدوي تخفيضاً.
        val grossAmount = wholeMoney(
            if (completedRebuild != null) {
                completedRebuild.sumOf { it.baseRate }
            } else if (useLedger) {
                nights.sumOf { storedBaseRate(it) } +
                    (actualNights - nights.size).coerceAtLeast(0) *
                    roomRateWhole
            } else {
                actualNights.coerceAtLeast(0) * roomRateWhole
            }
        )
        val appliedSurcharge = wholeMoney(totalSurcharge).coerceAtLeast(0.0)
        val appliedDiscountRaw =
            grossAmount + appliedSurcharge - totalAmount
        val hasDiscountEvidence = totalDiscount > 0 || discount > 0
        val appliedDiscount = if (
            hasDiscountEvidence && appliedDiscountRaw > 0
        ) {
            wholeMoney(appliedDiscountRaw)
        } else {
            0.0
        }
        val showBreakdown = grossAmount > 0 &&
            appliedDiscountRaw >= 0 &&
            (appliedDiscount > 0 || appliedSurcharge > 0)

        return Summary(
            roomRate = roomRateWhole,
            actualNights = actualNights,
            nightsCount = nightsCount,
            expectedNights = booking.expectedNights,
            nightTotal = nightTotal,
            totalAmount = totalAmount,
            effectiveNightlyRate = effectiveNightlyRate,
            nightsAreClean = nightsAreClean,
            paidAmount = paidAmount,
            todayPaidAmount = todayPaidAmount,
            remainingAmount = remainingAmount,
            lastPayment = lastPayment,
            discountedNights = discountedNights,
            surchargeNights = surchargeNights,
            normalNights = normalNights,
            totalDiscount = totalDiscount,
            totalSurcharge = totalSurcharge,
            hasDebt = debtWhole > 0,
            debtAmount = debtWhole,
            futureNightlyRate = futureRate,
            excessDiscountAmount = excessDiscountAmount,
            grossAmountBeforeAdjustments =
                if (showBreakdown) grossAmount else 0.0,
            appliedDiscountAmount =
                if (showBreakdown) appliedDiscount else 0.0,
            appliedSurchargeAmount =
                if (showBreakdown) appliedSurcharge else 0.0,
            nightCountResult = nightCountResult,
            excludedHotelDays = excludedHotelDays
        )
    }

    /**
     * صفوف تفصيل الفاتورة الشاملة (قبل التخفيض/الزيادة، ثم كل
     * مبلغ، ثم الصافي بمعادلته الصريحة مثل
     * `18,000 − 3,000 = 15,000`)، أو قائمة فارغة بلا تخفيض
     * ولا زيادة أو بمعادلة غير متحققة — لا سطر مضلل. القيم
     * بلا كلمة «ريال»؛ يضيفها عارض PDF. العرض لكل المستخدمين.
     */
    fun invoicePriceBreakdownRows(
        summary: Summary,
        format: (Double) -> String
    ): List<Pair<String, String>> {
        val gross = wholeMoney(summary.grossAmountBeforeAdjustments)
        val discount = wholeMoney(summary.appliedDiscountAmount)
        val surcharge = wholeMoney(summary.appliedSurchargeAmount)
        val net = wholeMoney(summary.totalAmount)
        if (discount <= 0 && surcharge <= 0) return emptyList()
        if (gross <= 0 || discount < 0 || surcharge < 0 || net < 0) {
            return emptyList()
        }
        if (gross + surcharge - discount != net) return emptyList()
        val grossLabel = when {
            discount > 0 && surcharge > 0 ->
                "الإجمالي قبل التخفيض والزيادة"
            discount > 0 -> "الإجمالي قبل التخفيض"
            else -> "الإجمالي قبل الزيادة"
        }
        val equation = buildString {
            append(format(gross))
            if (surcharge > 0) append(" + ").append(format(surcharge))
            if (discount > 0) append(" − ").append(format(discount))
            append(" = ").append(format(net))
        }
        return buildList {
            add(grossLabel to format(gross))
            if (surcharge > 0) add("الزيادة" to "+${format(surcharge)}")
            if (discount > 0) add("التخفيض" to "−${format(discount)}")
            add("الصافي" to equation)
        }
    }

    /**
     * صفر حقيقي (خصم 100%): `finalRate` صفري لكن الأساس موجب والتعديل
     * السالب يغطيه كاملاً — مثال base=10000, adjustment=-10000,
     * final=0. يميَّز عن `finalRate=0` غير المضبوط (بلا أساس/تعديل
     * كافٍ) الذي يسقط إلى `nightlyRate` كما كان.
     */
    fun isGenuineZeroRate(night: BookingNight): Boolean {
        val base = wholeMoney(night.baseRate)
        val adjustment = wholeMoney(night.adjustment)
        return wholeMoney(night.finalRate) == 0.0 && base > 0 && base + adjustment <= 0
    }

    /**
     * سعر الليلة الفعلي بريال صحيح: النهائي الموجب، أو صفر حقيقي
     * لخصم 100% (يُجمع صفراً لا `nightlyRate`)، أو `nightlyRate`
     * عند نهائي غير مضبوط.
     */
    fun effectiveNightRate(night: BookingNight): Double {
        val finalRate = wholeMoney(night.finalRate)
        val rawRate = when {
            finalRate > 0 -> finalRate
            isGenuineZeroRate(night) -> 0.0
            else -> wholeMoney(night.nightlyRate)
        }
        // سقف 100× الأساس الصريح جذرياً: نهائي مسحوب ضخم لا يدخل
        // أي مجموع (دفتر/تسوية/استعادة) فوقه ولو بقي مخزناً كما هو.
        val base = wholeMoney(night.baseRate)
        return if (rawRate > 0 && base > 0) {
            minOf(rawRate, base * 100.0)
        } else {
            rawRate
        }
    }

    /** أساس ليلة مخزنة التاريخي: الصريح، وإلا النهائي ناقص تعديلها. */
    fun storedBaseRate(night: BookingNight): Double {
        val base = wholeMoney(night.baseRate)
        if (base > 0) return base
        val derived = effectiveNightRate(night) - wholeMoney(night.adjustment)
        return derived.coerceAtLeast(0.0)
    }

    /** دفتر صالح التسلسل والأسعار (بلا قيد عدد مقابل الليالي الحية). */
    private fun validLedger(nights: List<BookingNight>): List<BookingNight> {
        val live = nights.billableNights()
        return if (live.isNotEmpty() &&
            validateNightsIntegrity(nights, live.size)
        ) {
            live.sortedBy { it.sequence }
        } else {
            emptyList()
        }
    }

    private fun parseHotelDayKey(raw: String?): LocalDate? = try {
        // أرقام عربية في مفتاح مخزن/تاريخ خصم تُطبَّع كما في
        // HotelTimeEngine، فلا تسقط الليلة من دفترها بصمت.
        raw?.let { CurrencyFormatter.normalizeDigits(it) }
            ?.trim()?.take(10)?.takeIf { it.length == 10 }
            ?.let { LocalDate.parse(it) }
    } catch (_: Exception) {
        null
    }

    /** اليوم الفندقي لليلة رقم [nightIndex] (0 = ليلة الدخول). */
    private fun hotelDayForNightIndex(
        booking: Booking,
        ledger: List<BookingNight>,
        nightIndex: Int,
        excludedHotelDays: Set<String> = emptySet()
    ): LocalDate? {
        val checkinMillis = HotelTimeEngine.parseDate(booking.checkinDate)
        if (checkinMillis != null) {
            // دخول صباحي قبل 14:01 ينتمي لليوم الفندقي السابق:
            // hotelDayKey يطبّق الحدّ، فليلة الدخول هي ذلك اليوم.
            // فهرس الليلة مفوتر: أيام فجوة الإلغاء تُتخطى فالليلة
            // رقم 3 بعد فجوة Jan4..Jan5 هي Jan6 لا Jan4.
            var day = LocalDate.parse(HotelTimeEngine.hotelDayKey(checkinMillis))
            var remaining = nightIndex
            while (true) {
                if (day.toString() !in excludedHotelDays) {
                    if (remaining == 0) return day
                    remaining--
                }
                day = day.plusDays(1)
            }
        }
        val latest = ledger.lastOrNull() ?: return null
        val latestDay = parseHotelDayKey(latest.hotelDayKey) ?: return null
        return latestDay.plusDays((nightIndex - ledger.lastIndex).toLong())
    }

    private fun perNightDiscountAppliesOn(booking: Booking, day: LocalDate?): Boolean {
        val startRaw = booking.discountStartDate
        if (startRaw.isNullOrBlank()) return true
        val startDay = parseHotelDayKey(startRaw) ?: return true
        return day == null || !day.isBefore(startDay)
    }

    // ------------------------------------------------------------------
    // محرك تسعير الإقامة المكتملة الواحد — يستخدمه هذا الملف و
    // EnhancedBookingCalculationService معاً فلا يختلف مستحق مكتملة
    // بين شاشة الدفع والتفكيك الليلي/إعادة البناء بعد السحب.
    // ------------------------------------------------------------------

    /** ليلة مكتملة معاد بناؤها بسعرها الأصلي، وصفّها المخزن إن وُجد. */
    data class CompletedNight(
        val hotelDayKey: String,
        val baseRate: Double,
        val adjustmentAmount: Double,
        val finalRate: Double,
        /** الصف المخزن لهذا اليوم بعينه، أو `null` لليلة مولّدة بالتمديد. */
        val storedNight: BookingNight?
    )

    /** مكتملة: حالة صريحة، أو خروج فعلي مضى ولو بقيت الحالة نشطة. */
    fun isCompletedStay(booking: Booking, nowMillis: Long): Boolean {
        if (StatusUtils.isBookingCompleted(booking.status)) return true
        val actual = HotelTimeEngine.parseDate(booking.actualCheckout)
        return actual != null && actual <= nowMillis
    }

    /**
     * نهاية إقامة مكتملة بلا استحقاق مستقبلي: الخروج الفعلي إن مضى،
     * والآن إن كان الفعلي مستقبلياً، وبغياب الفعلي الخروج المخطط إن
     * مضى لحالة مكتملة صريحة وإلا الآن. نفس حدّ
     * `EnhancedBookingCalculationService.resolveDateRange` للمكتملة.
     */
    fun completedStayEndMillis(booking: Booking, nowMillis: Long): Long {
        val actual = HotelTimeEngine.parseDate(booking.actualCheckout)
        if (actual != null) return minOf(actual, nowMillis)
        val planned = HotelTimeEngine.parseDate(booking.checkoutDate)
        if (StatusUtils.isBookingCompleted(booking.status) &&
            planned != null && planned <= nowMillis
        ) {
            return planned
        }
        return nowMillis
    }

    /**
     * تعديل ليلة مخزنة كما يدلّ عليه سعرها النهائي الأصلي
     * (نهائي − أساس)، مع حفظ فائض خصم تجاوز الأساس كاملاً
     * (أساس 8000 وتعديل −10000 ونهائي صفر ← −10000 لا −8000،
     * فيقاصّ الفائض ليالٍ أخرى ويظهر في فائض الخصم).
     */
    private fun derivedStoredAdjustment(night: BookingNight, base: Double): Double {
        val storedAdjustment = wholeMoney(night.adjustment)
        if (storedAdjustment < 0 && base + storedAdjustment < 0) {
            return storedAdjustment
        }
        return wholeMoney(effectiveNightRate(night) - base)
    }

    /**
     * إعادة بناء دفتر إقامة مكتملة عند تعديل تواريخها، بحدّين
     * صريحين وسعر كل ليلة الأصلي — القاعدة المعلنة الواحدة:
     *
     * - النطاق [يوم الوصول الفندقي .. آخر ليلة قبل الخروج] بعدد
     *   [HotelTimeEngine.nightsWithCutoff]: تقصير 5×8000 لثلاث
     *   وسعر الغرفة الحالي 10000 ← 24000 لا 30000 بسعر اليوم،
     *   وتقديم الوصول (تأخيره فعلياً) لا يحتفظ بليالٍ قبل الوصول
     *   الجديد، وليالٍ بعد الخروج الجديد تُقصّ.
     * - تمديد 3×8000 لخمس ← الليالي المضافة بسعر الليلة الأصلية
     *   الأقرب (آخر مخزنة قبلها، أو أول مخزنة لتمديد من الأمام)
     *   أساساً وتعديلاً ضمنياً، لا بسعر الغرفة الحالي: 40000.
     * - تعديلات مجدولة نشطة تُعاد على الأساس الأصلي ليوم كل ليلة
     *   مع الخصم الإرثي الليلي، كما في مسار الدفتر القائم؛ وبلا
     *   تعديلات مجدولة يبقى نهائي الليلة المخزنة كما هو (الخصم
     *   الإرثي منعكس فيه أصلاً فلا يزدوج)، والمضافة تأخذ خصمها
     *   الإرثي إن سرى على يومها.
     * - مجال معكوس/وصول مستقبلي ← قائمة فارغة صريحة (مستحق
     *   صفر). أطول من سقف الليالي ← تجميد على الدفتر الحي
     *   المخزن كما هو (366×100 تبقى 36,600) لا دفن وتصفير.
     * - أيام فجوة إلغاء مستبعدة من النطاق ولو داخل حدّيه.
     *
     * `null` حين لا ينطبق المحرك: ليست مكتملة، أو بلا دفتر مخزن،
     * أو وصول غير قابل للتحليل، أو دفتر بلا ليلة حية صالحة (كل
     * قبور، أو متسخ التسلسل كـ1,3 بلا فجوة إلغاء) — فلا يُسعَّر
     * صفراً ولا بسعر دفتر متسخ، ويبقى مسار المستدعي القائم.
     * دفتر فجوة 1,2,3,6 بقبور cancelled-gap صالح، ودفتر 1..5
     * أطول من النطاق صالح ويُقصّ بحدّيه كما هو معلن أعلاه.
     * دفتر بلا مفاتيح أيام أصلاً يُرسم بتسلسله من يوم الوصول
     * (لا دليل على مواضعه الأصلية فيستحيل قصّ ما قبل وصول جديد).
     */
    fun rebuildCompletedNights(
        booking: Booking,
        nights: List<BookingNight>,
        nowMillis: Long,
        adjustments: List<BookingPriceAdjustment> = emptyList()
    ): List<CompletedNight>? {
        if (nights.isEmpty() || !isCompletedStay(booking, nowMillis)) return null
        val checkinMillis = HotelTimeEngine.parseDate(booking.checkinDate)
            ?: return null
        val excludedHotelDays = nights.cancelledGapDays()
        val liveNights = nights.billableNights()
        // لا ليلة حية صالحة ← لا إعادة بناء: كل قبور أو دفتر متسخ
        // (1,3) يُرفض بدل تسعير صفر/متسخ. validLedger يقبل فجوة
        // الإلغاء 1,2,3,6 والدفتر الأطول من النطاق 1..5.
        if (liveNights.isEmpty() || validLedger(nights).isEmpty()) {
            return null
        }
        val countResult = HotelTimeEngine.nightCount(
            checkinMillis, completedStayEndMillis(booking, nowMillis)
        )
        if (countResult is HotelTimeEngine.NightCountResult.OverCap) {
            // تجميد معلن: الدفتر الحي المخزن بسعره الأصلي كما هو،
            // بلا توليد فوق السقف وبلا قصّ/دفن يصفّر المستحق.
            return liveNights
                .sortedWith(compareBy({ parseHotelDayKey(it.hotelDayKey) }, { it.sequence }))
                .map { night ->
                    val base = storedBaseRate(night)
                    val adjustment = cappedNightAdjustment(
                        base, derivedStoredAdjustment(night, base)
                    )
                    CompletedNight(
                        hotelDayKey = com.marina.marina.domain.model
                            .normalizedHotelDayKey(night.hotelDayKey),
                        baseRate = wholeMoney(base),
                        adjustmentAmount = wholeMoney(adjustment),
                        finalRate = wholeMoney(
                            (base + adjustment).coerceIn(0.0, base * 100.0)
                        ),
                        storedNight = night
                    )
                }
        }
        val count = (countResult as? HotelTimeEngine.NightCountResult.Valid)
            ?.nights ?: return emptyList()
        if (count <= 0) return emptyList()
        val firstDay = LocalDate.parse(HotelTimeEngine.hotelDayKey(checkinMillis))
        val days = (0 until count)
            .map { firstDay.plusDays(it.toLong()) }
            .filter { it.toString() !in excludedHotelDays }

        val keyed = liveNights.mapNotNull { night ->
            parseHotelDayKey(night.hotelDayKey)?.let { it to night }
        }
        val storedByDay: Map<LocalDate, BookingNight> = if (keyed.isEmpty()) {
            liveNights.sortedBy { it.sequence }
                .mapIndexed { index, night ->
                    firstDay.plusDays(index.toLong()) to night
                }
                .toMap()
        } else {
            keyed.groupBy({ it.first }, { it.second })
                .mapValues { (_, rows) -> rows.maxByOrNull { it.sequence }!! }
        }
        val storedDays = storedByDay.keys.sorted()
        fun sourceFor(day: LocalDate): BookingNight? =
            storedDays.lastOrNull { !it.isAfter(day) }
                ?.let { storedByDay[it] }
                ?: storedDays.firstOrNull()?.let { storedByDay[it] }

        val discount = wholeMoney(booking.discount).coerceAtLeast(0.0)
        return days.map { day ->
            val stored = storedByDay[day]
            val source = stored ?: sourceFor(day)
            val base = source?.let { storedBaseRate(it) } ?: 0.0
            val legacyShare = if (discount > 0 && booking.discountType != "total" &&
                perNightDiscountAppliesOn(booking, day)
            ) discount else 0.0
            val rawAdjustment = when {
                adjustments.isNotEmpty() ->
                    scheduledAdjustmentForDay(adjustments, day) - legacyShare
                stored != null -> derivedStoredAdjustment(stored, base)
                legacyShare > 0 -> -legacyShare
                source != null -> derivedStoredAdjustment(source, base)
                else -> 0.0
            }
            // التعديل نفسه مقصوص موجباً عند 99× الأساس فلا يتضخم
            // مجموع base+adjustment فوق سقف النهائي 100×.
            val adjustment = cappedNightAdjustment(base, rawAdjustment)
            CompletedNight(
                hotelDayKey = day.toString(),
                baseRate = wholeMoney(base),
                adjustmentAmount = wholeMoney(adjustment),
                finalRate = wholeMoney(
                    (base + adjustment).coerceIn(0.0, base * 100.0)
                ),
                storedNight = stored
            )
        }
    }

    /**
     * السعر الحدي الفعلي لليلة رقم [nightIndex] القادمة، بريال صحيح:
     * سعر الغرفة الحالي + التعديل الضمني لآخر ليلة دفترية
     * (نهائيها − أساسها: خصم/زيادة مستمرة)، وخصم ليلي يسري على تلك
     * الليلة ولم يكن منعكساً في آخر ليلة. الخصم الكلي لا يتكرر
     * مستقبلاً فلا يدخل. أمثلة: دفتر [4000,10000] وسعر غرفة 10000
     * ← المستقبلي 10000 لا المتوسط 7000؛ دفتر زيادة [12000,12000]
     * ← 12000 لا الخام 10000؛ خصم ليلي 6000 بلا دفتر ← 4000.
     */
    fun futureNightlyRate(
        booking: Booking,
        roomRate: Double,
        nights: List<BookingNight> = emptyList(),
        nightIndex: Int? = null,
        adjustments: List<BookingPriceAdjustment> = emptyList(),
        nowMillis: Long = System.currentTimeMillis()
    ): Double {
        // مكتملة بدفتر: الليلة التالية بسعر آخر ليلة أصلية (قاعدة
        // تمديد المكتملة المعلنة)، لا بسعر الغرفة الحالي.
        if (nights.isNotEmpty() && adjustments.isEmpty()) {
            rebuildCompletedNights(booking, nights, nowMillis)
                ?.let { return it.lastOrNull()?.finalRate ?: 0.0 }
        }
        val roomWhole = wholeMoney(roomRate).coerceAtLeast(0.0)
        val excludedHotelDays = nights.cancelledGapDays()
        val ledger = validLedger(nights)
        val latest = ledger.lastOrNull()
        val targetIndex = (nightIndex ?: maxOf(ledger.size, booking.calculatedNights, 0))
            .coerceAtLeast(0)
        val base = when {
            roomWhole > 0 -> roomWhole
            latest != null && wholeMoney(latest.baseRate) > 0 -> wholeMoney(latest.baseRate)
            latest != null && wholeMoney(latest.nightlyRate) > 0 -> wholeMoney(latest.nightlyRate)
            else -> 0.0
        }
        val impliedAdjustment = if (latest == null) {
            0.0
        } else {
            val latestBase = wholeMoney(latest.baseRate)
            effectiveNightRate(latest) - if (latestBase > 0) latestBase else base
        }
        val discount = wholeMoney(booking.discount).coerceAtLeast(0.0)
        if (adjustments.isNotEmpty()) {
            // مصدر واحد: أساس الغرفة الحالية + التعديلات السارية في
            // يوم الليلة المستهدفة − الخصم الإرثي الليلي الساري فيه.
            // لا تعديل ضمني من آخر ليلة دفترية قد يسبق إلغاء/إيقافاً.
            val targetDay = hotelDayForNightIndex(booking, ledger, targetIndex, excludedHotelDays)
            val legacyShare = if (discount > 0 && booking.discountType != "total" &&
                perNightDiscountAppliesOn(booking, targetDay)
            ) discount else 0.0
            return cappedNightNet(
                base,
                base + scheduledAdjustmentForDay(adjustments, targetDay) -
                    legacyShare
            ).coerceAtLeast(0.0)
        }
        var rate = base + impliedAdjustment
        if (discount > 0 && booking.discountType == "per_night") {
            val targetDay = hotelDayForNightIndex(booking, ledger, targetIndex, excludedHotelDays)
            val latestDay = if (latest == null) {
                null
            } else {
                hotelDayForNightIndex(booking, ledger, ledger.lastIndex, excludedHotelDays)
            }
            val alreadyInLedger = latest != null &&
                perNightDiscountAppliesOn(booking, latestDay)
            if (perNightDiscountAppliesOn(booking, targetDay) && !alreadyInLedger) {
                rate -= discount
            }
        }
        return cappedNightNet(base, rate).coerceAtLeast(0.0)
    }

    /**
     * تكلفة ليلة بعينها: لمكتملة بدفتر من دفترها المعاد بناؤه
     * بحدّيه (مقصوصة خارجه لا تُسعَّر، ومضافة بسعرها الأصلي)،
     * وإلا من الدفتر إن وُجدت فيه ثم بالسعر الحدي.
     */
    fun nightRateAtIndex(
        booking: Booking,
        roomRate: Double,
        nights: List<BookingNight>,
        nightIndex: Int,
        adjustments: List<BookingPriceAdjustment> = emptyList(),
        nowMillis: Long = System.currentTimeMillis()
    ): Double {
        val index = nightIndex.coerceAtLeast(0)
        if (nights.isNotEmpty()) {
            rebuildCompletedNights(booking, nights, nowMillis, adjustments)
                ?.let { rebuild ->
                    if (rebuild.isEmpty()) return 0.0
                    return rebuild.getOrNull(index)?.finalRate
                        ?: rebuild.last().finalRate
                }
        }
        val ledger = validLedger(nights)
        return if (index < ledger.size && adjustments.isNotEmpty()) {
            val night = ledger[index]
            val day = parseHotelDayKey(night.hotelDayKey)
                ?: hotelDayForNightIndex(booking, ledger, index, nights.cancelledGapDays())
            val discount = wholeMoney(booking.discount).coerceAtLeast(0.0)
            val legacyShare = if (discount > 0 && booking.discountType != "total" &&
                perNightDiscountAppliesOn(booking, day)
            ) discount else 0.0
            cappedNightNet(
                storedBaseRate(night),
                storedBaseRate(night) +
                    scheduledAdjustmentForDay(adjustments, day) - legacyShare
            ).coerceAtLeast(0.0)
        } else if (index < ledger.size) {
            cappedNightNet(
                storedBaseRate(ledger[index]),
                effectiveNightRate(ledger[index])
            )
        } else {
            futureNightlyRate(
                booking, roomRate, nights, index, adjustments, nowMillis
            )
        }
    }

    /** مجموع تكلفة [count] ليالٍ تبدأ من [startNightIndex]، بريالات صحيحة. */
    fun nightCostsTotal(
        booking: Booking,
        roomRate: Double,
        nights: List<BookingNight>,
        startNightIndex: Int,
        count: Int,
        adjustments: List<BookingPriceAdjustment> = emptyList()
    ): Double {
        if (count <= 0) return 0.0
        return wholeMoney(
            (0 until count).sumOf { offset ->
                nightRateAtIndex(booking, roomRate, nights, startNightIndex + offset, adjustments)
            }
        )
    }

    /**
     * ليالي التمديد التي يشتريها فائض، بالسعر الحدي المستقبلي ليلةً
     * ليلة لا بالمتوسط: دفتر [4000,10000] (متوسط 7000) وفائض 8000
     * ← ليلة واحدة بسعر 10000 لا ليلتين. `null` حين الليلة القادمة
     * صفرية السعر (خصم 100% مستمر) فلا عدد منتهياً للتمديد —
     * يبقى خيار الرصيد التراكمي.
     */
    fun extensionNightsForSurplus(
        booking: Booking,
        roomRate: Double,
        nights: List<BookingNight>,
        startNightIndex: Int,
        surplus: Double,
        adjustments: List<BookingPriceAdjustment> = emptyList()
    ): Int? {
        var remaining = wholeMoney(surplus)
        if (remaining <= 0) return 0
        var index = startNightIndex.coerceAtLeast(0)
        var count = 0
        while (remaining > 0) {
            val rate = nightRateAtIndex(booking, roomRate, nights, index, adjustments)
            if (rate <= 0) return null
            count++
            remaining -= rate
            index++
            if (count > 100_000) return null
        }
        return count
    }

    /** معاينة تفاوض بريالات صحيحة ورصيد موقّع لا مقصوص عند الصفر. */
    data class NegotiatedRatePreview(
        val currentEffectiveRate: Double,
        val newEffectiveRate: Double,
        val newStayTotal: Double,
        /** سالب = رصيد دائن للنزيل بعد الدفعة. */
        val remainingAfter: Double
    )

    /**
     * مثال: إجمالي 15000 على ليلتين (فعلي 7500 لا خام 10000 بعد خصم
     * كلي 5000)، زيادة 500/ليلة، متبقٍّ 3000 ودفعة 5000 ← سعر جديد
     * 8000، إجمالي 16000، ومتبقٍّ بعد الدفعة -1000 (دائن) لا صفر.
     */
    fun negotiatedRatePreview(
        stayTotal: Double,
        nightsCount: Int,
        remaining: Double,
        amount: Double,
        increasePerNight: Int,
        affectedNights: Int = nightsCount
    ): NegotiatedRatePreview {
        val currentRate = wholeAverage(stayTotal, nightsCount)
        // الزيادة من يوم سريانها فقط: تفاوض يبدأ اليوم لا يعيد
        // تسعير ليالٍ مضت، فالفرق = الزيادة × الليالي المتأثرة.
        val increaseTotal = wholeMoney(
            increasePerNight.toDouble() * affectedNights.coerceAtLeast(0)
        )
        return NegotiatedRatePreview(
            currentEffectiveRate = currentRate,
            newEffectiveRate = wholeMoney(currentRate + increasePerNight),
            newStayTotal = wholeMoney(wholeMoney(stayTotal) + increaseTotal),
            remainingAfter = wholeMoney(
                wholeMoney(remaining) + increaseTotal - wholeMoney(amount)
            )
        )
    }

    /**
     * هل يُعرض حوار معالجة الفائض؟ فقط حين متبقٍّ موجب والدفعة
     * تتجاوزه. ما دام الرصيد دائناً أو صفراً (متبقٍّ ≤ 0) تُقبل
     * الدفعات اللاحقة رصيداً تراكمياً بلا حوار مجدداً.
     */
    fun shouldPromptForSurplus(
        amount: Double,
        remaining: Double,
        isPendingBalance: Boolean = false,
        isCumulativeBalance: Boolean = false
    ): Boolean = !isPendingBalance && !isCumulativeBalance &&
        wholeMoney(remaining) > 0 &&
        wholeMoney(amount) > wholeMoney(remaining)

    /** المتبقي الموقّع بعد دفعة: متبقٍّ -5000 ودفعة 3000 ← -8000. */
    fun remainingAfterPayment(remaining: Double, amount: Double): Double =
        wholeMoney(wholeMoney(remaining) - wholeMoney(amount))

    /**
     * دفعات يوم فندقي بمفتاحها المحلول لا ببادئة التاريخ التقويمي:
     * دفعة 2026-09-03 10:00 بلا مفتاح تنتمي لليوم الفندقي
     * 2026-09-02 (حدّ 14:01)، والمفتاح المخزّن يغلب التاريخ.
     */
    fun paymentsForHotelDay(
        payments: List<Payment>,
        hotelDayKey: String,
        bookings: Collection<Booking> = emptyList()
    ): List<Payment> {
        // المعلّقة ليست مقبوضاً: لا تدخل دفعات اليوم ولا إلغاءها الجماعي،
        // حسمها يدوي فردي فقط (قرار المالك 2026-12-18). والمسند
        // الموحّد يخرج الملغاة بأي علامة ورد مغادرة حجز نشط.
        val countedPredicate = CountedPaymentPredicate(bookings)
        return payments.filter { payment ->
            countedPredicate(payment) &&
                HotelTimeEngine.resolvePaymentHotelDayKey(
                    payment.hotelDayKey, payment.paymentDate
                ) == hotelDayKey
        }
    }

    /**
     * آخر دفعة بحسب اليوم الفندقي لا التاريخ التقويمي: دفعة
     * 2026-12-25 01:00 تنتمي لليوم الفندقي 2026-12-24 (حدّ 14:01)،
     * فتتقدم دفعات ذلك اليوم ولا تتقدم دفعة اليوم الفندقي 2026-12-25.
     * المفتاح المخزّن يغلب التاريخ، وداخل اليوم نفسه الأحدث وقتًا ثم
     * الأحدث إنشاءً/معرّفًا. الملغاة والمعلّقة خارج الحساب.
     */
    fun lastPaymentByHotelDay(
        payments: List<Payment>,
        bookings: Collection<Booking> = emptyList()
    ): Payment? =
        payments
            .filter { CountedPaymentPredicate(bookings)(it) }
            .maxWithOrNull(
                compareBy<Payment> {
                    HotelTimeEngine.resolvePaymentHotelDayKey(it.hotelDayKey, it.paymentDate)
                        .orEmpty()
                }.thenBy {
                    HotelTimeEngine.parseHotelDateTime(it.paymentDate) ?: Long.MIN_VALUE
                }.thenBy { it.createdAt }
                    .thenBy { it.id }
            )

    /**
     * Dart `_validateNightsIntegrity` (booking_payment_screen.dart
     * l.410-448, duplicated in booking_checkout_screen.dart l.94-132):
     * the stored ledger is trusted only when sequences are exactly 1..n
     * with no duplicates or gaps and the count does not exceed the live
     * [expectedNights] (no future extras). Rates must be valid whole
     * riyals: positive, or a genuine zero ([isGenuineZeroRate]) — a
     * 100%-discounted night no longer poisons the whole ledger into
     * the adjustment-blind fallback (30000 لا 50000).
     */
    fun validateNightsIntegrity(nights: List<BookingNight>, expectedNights: Int): Boolean {
        val live = nights.billableNights()
        if (live.isEmpty()) return false
        if (live.size > expectedNights) return false
        val sequences = live.map { it.sequence }.sorted()
        if (sequences.size != sequences.toSet().size) return false
        if (nights.cancelledGapDays().isEmpty()) {
            for (index in sequences.indices) {
                if (sequences[index] != index + 1) return false
            }
        } else {
            // بفجوة إلغاء التسلسل التاريخي يقفز فوق أيامها
            // (Jan1..Jan3 ثم Jan6 بتسلسل 6): القفزة مشروعة ما دام
            // اليوم فريداً والتسلسل متزايداً — لا دفتر قذراً يُرمى
            // كله فيُفوتر بسعر الغرفة الحالي.
            val days = live.map {
                com.marina.marina.domain.model.normalizedHotelDayKey(it.hotelDayKey)
            }
            if (days.size != days.toSet().size) return false
            if (sequences.any { it <= 0 }) return false
        }
        return live.all { night ->
            isGenuineZeroRate(night) || effectiveNightRate(night) > 0
        }
    }

    /**
     * الليالي المدفوعة والمغادرة التلقائية: تُستهلك الدفعات ليلةً
     * ليلة بسعرها الفعلي من الدفتر (خصم/زيادة/صفر حقيقي)، ثم
     * بالسعر الحدي المستقبلي — لا قسمة على سعر الغرفة الخام.
     * الخصم الكلي يوزَّع على الليالي حصصاً صحيحة مجموعها الصافي
     * تماماً ([distributeWholeAmount]) ولا يتكرر مستقبلاً.
     * المغادرة التلقائية من اليوم الفندقي للدخول (حدّ 14:01: دخول
     * 2026-09-01 10:00 يومه الفندقي 2026-08-31، فليلة مدفوعة واحدة
     * مغادرتها 2026-09-01 ظهراً لا 2026-09-02).
     */
    data class StayBalance(
        val totalPaidNights: Int,
        val autoCheckoutMillis: Long?,
        val isAutoExtended: Boolean
    )

    fun stayBalance(
        booking: Booking,
        roomRate: Double,
        paidAmount: Double,
        nowMillis: Long = System.currentTimeMillis(),
        nights: List<BookingNight> = emptyList(),
        adjustments: List<BookingPriceAdjustment> = emptyList()
    ): StayBalance {
        val paidWhole = wholeMoney(paidAmount)
        if (paidWhole <= 0) return StayBalance(0, null, false)
        val checkinMillis = HotelTimeEngine.parseDate(booking.checkinDate)
            ?: return StayBalance(0, null, false)
        val roomWhole = wholeMoney(roomRate).coerceAtLeast(0.0)
        val ledger = validLedger(nights)
        if (roomWhole <= 0 && ledger.isEmpty()) return StayBalance(0, null, false)

        val actualCheckoutMillis = HotelTimeEngine.parseDate(booking.actualCheckout)
        val effectiveCheckoutMillis =
            if (actualCheckoutMillis != null && actualCheckoutMillis <= nowMillis) {
                actualCheckoutMillis
            } else {
                nowMillis
            }
        val excludedHotelDays = nights.cancelledGapDays()
        val actualNights = (HotelTimeEngine.nightCountExcluding(
            checkinMillis, effectiveCheckoutMillis, excludedHotelDays
        ) as? HotelTimeEngine.NightCountResult.Valid)?.nights
            ?: nights.billableNights().size

        val discount = wholeMoney(booking.discount).coerceAtLeast(0.0)
        val completedRebuild = rebuildCompletedNights(
            booking, nights, nowMillis, adjustments
        )
        val costs: List<Double> = when {
            discount > 0 && booking.discountType == "total" -> {
                // الخصم الكلي المجمد يوزَّع على كامل أفق الإقامة
                // المخططة لا على الليالي المنقضية/الدفترية فقط،
                // وبحدّ ريال لكل ليلة موجبة فلا ليلة صفرية مصطنعة.
                val horizon = maxOf(booking.expectedNights, actualNights, ledger.size, 1)
                val baseCosts = (0 until horizon).map { index ->
                    nightRateAtIndex(
                        booking, roomWhole, nights, index, adjustments,
                        nowMillis
                    )
                }
                val netTotal = (baseCosts.sum() - discount)
                    .coerceIn(minNetTotal(baseCosts), baseCosts.sum())
                distributeWholeAmount(netTotal, baseCosts)
            }
            // مكتملة معدّلة التواريخ: تكاليف الدفتر المعاد بحدّيه،
            // فليلة مقصوصة لا تستهلك مدفوعاً ومضافة بسعرها الأصلي.
            completedRebuild != null ->
                completedRebuild.map { it.finalRate }
            ledger.isNotEmpty() -> ledger.map {
                cappedNightNet(storedBaseRate(it), effectiveNightRate(it))
            }
            else -> emptyList()
        }
        // ليالٍ صفرية مستقبلية (خصم 100% مستمر) تُعدّ حتى أفق معروف
        // (الدفتر/المتوقع/المستحق حياً) فقط — لا عدد لا نهائي.
        val freeLimit = maxOf(costs.size, booking.expectedNights, actualNights)

        var money = paidWhole
        var index = 0
        var paidNights = 0
        while (index < 100_000) {
            val cost = if (index < costs.size) {
                costs[index]
            } else {
                futureNightlyRate(
                    booking, roomWhole, nights, index, adjustments, nowMillis
                )
            }
            if (cost <= 0) {
                if (index >= freeLimit) break
                paidNights++
                index++
                continue
            }
            if (money < cost) break
            money -= cost
            paidNights++
            index++
        }

        // يوم المغادرة التلقائية هو يوم الليلة المفوترة التالية
        // لآخر مدفوعة: فجوة إلغاء بينهما تُتخطى لا تُستهلك مدفوعاً.
        val autoCheckoutDay = hotelDayForNightIndex(
            booking, ledger, paidNights, excludedHotelDays
        ) ?: LocalDate.parse(HotelTimeEngine.hotelDayKey(checkinMillis))
            .plusDays(paidNights.toLong())
        val autoCheckoutMillis = HotelTimeEngine.atHotelTime(
            autoCheckoutDay.year, autoCheckoutDay.monthValue, autoCheckoutDay.dayOfMonth,
            12, 0
        )
        val planned = HotelTimeEngine.parseDate(booking.checkoutDate)
        val isAutoExtended = planned != null && autoCheckoutMillis > planned
        return StayBalance(paidNights, autoCheckoutMillis, isAutoExtended)
    }

    /**
     * Dart `_shouldShowExtendedStayOptions` (l.1171-1188): true when the guest
     * has stayed past the planned checkout (`currentStay > expectedNights` or
     * `now > plannedCheckout`).
     */
    fun isExtendedStayActive(booking: Booking, nowMillis: Long = System.currentTimeMillis()): Boolean {
        val checkinMillis = HotelTimeEngine.parseDate(booking.checkinDate) ?: return false
        val plannedCheckout = HotelTimeEngine.parseDate(booking.checkoutDate)
        val currentStay = HotelTimeEngine.nightsWithCutoff(checkinMillis, nowMillis)
        val pastPlanned = plannedCheckout != null && nowMillis > plannedCheckout
        return currentStay > booking.expectedNights || pastPlanned
    }

    /**
     * Dart early-checkout refund calculation (l.2041-2103):
     * `unusedNights = plannedNights - actualNights`;
     * `refund = (totalPaid - actualNightsCost).clamp(0, totalPaid)`.
     */
    data class EarlyCheckout(
        val actualNights: Int,
        val plannedNights: Int,
        val unusedNights: Int,
        val actualNightsCost: Double,
        val refundAmount: Double
    )

    fun earlyCheckout(
        booking: Booking,
        roomRate: Double,
        paidAmount: Double,
        nights: List<BookingNight> = emptyList(),
        nowMillis: Long = System.currentTimeMillis(),
        adjustments: List<BookingPriceAdjustment> = emptyList()
    ): EarlyCheckout? {
        val checkinMillis = HotelTimeEngine.parseDate(booking.checkinDate) ?: return null
        val plannedCheckout = HotelTimeEngine.parseDate(booking.checkoutDate) ?: return null
        if (nowMillis >= plannedCheckout) return null

        val excludedHotelDays = nights.cancelledGapDays()
        fun billable(end: Long): Int =
            (HotelTimeEngine.nightCountExcluding(
                checkinMillis, end, excludedHotelDays
            ) as? HotelTimeEngine.NightCountResult.Valid)?.nights ?: 0
        val actualNights = billable(nowMillis)
        val plannedNights = billable(plannedCheckout)
        val unusedNights = plannedNights - actualNights

        val paidWhole = wholeMoney(paidAmount).coerceAtLeast(0.0)
        val roomWhole = wholeMoney(roomRate).coerceAtLeast(0.0)
        // تكلفة الليالي الفعلية ليلةً ليلة: دفتر متأخر (3 مخزنة من 5
        // فعلية) تُسعَّر ناقصتاه بالسعر الحدي فلا ردّ وهمي، وبلا دفتر
        // يسري الخصم الليلي وتاريخ بدايته والتعديل المجدول، والليلة
        // الصفرية الحقيقية صفر كما في كل المسارات.
        val actualRates = (0 until actualNights.coerceAtLeast(0)).map { index ->
            nightRateAtIndex(
                booking, roomWhole, nights, index, adjustments, nowMillis
            )
        }
        val grossActualCost = wholeMoney(actualRates.sum())
        // الخصم الكلي يتجمد كما هو عند المغادرة المبكرة (قرار المالك
        // 2026-12-18): مبلغ ثابت يُطرح كاملاً من تكلفة الليالي الفعلية
        // لا حصة تناسبية منها، وبحدّ ريال لكل ليلة موجبة فلا مجانية.
        val frozenTotalDiscount =
            if (booking.discount > 0 && booking.discountType == "total") {
                wholeMoney(booking.discount).coerceAtLeast(0.0)
            } else {
                0.0
            }
        val actualNightsCost = wholeMoney(
            (grossActualCost - frozenTotalDiscount)
                .coerceIn(minNetTotal(actualRates).coerceAtMost(grossActualCost), grossActualCost)
        )
        val refundAmount = wholeMoney(
            (paidWhole - actualNightsCost).coerceIn(0.0, paidWhole)
        )
        return EarlyCheckout(actualNights, plannedNights, unusedNights, actualNightsCost, refundAmount)
    }

    // -------------------------------------------------------------------------
    // Dart `_cleanAndFormatPhone` (booking_payment_screen.dart l.129-163)
    // -------------------------------------------------------------------------

    /** Normalizes a Yemeni/Saudi phone number to E.164-ish digits. */
    fun cleanAndFormatPhone(raw: String): String {
        var digits = CurrencyFormatter.normalizeDigits(raw).filter { it in '0'..'9' }
        if (digits.isBlank()) return ""
        if (digits.startsWith("00")) digits = digits.removePrefix("00")
        if (digits.startsWith("967")) return digits
        if (digits.startsWith("966")) return digits
        if (digits.startsWith("07") && digits.length >= 10) return "967${digits.substring(1)}"
        if (digits.startsWith("7") && digits.length == 9) return "967$digits"
        if (digits.startsWith("5") && digits.length == 9) return "966$digits"
        if (digits.length <= 10) return "967$digits"
        return digits
    }

    /**
     * الخصم الإداري الإجمالي الجديد عند إضافة [additionalAmount] فوق
     * الخصم القائم وتحويل النوع إلى `total`: الخصم الليلي القائم
     * يُحوَّل بقيمته على كامل الإقامة المخططة (قيمة الليلة × كل
     * الليالي المشمولة مستقبلاً) لا المنقضية فقط — 1000/ليلة ×
     * 10 ليالٍ + 500 = 10500 ولو انقضت ليلتان فقط.
     * تعديلات السعر (booking_price_adjustments) ليست جزءاً من خصم
     * الحجز فلا تدخل هنا (تبقى مطبقة على الليالي بعد إعادة البناء).
     */
    /**
     * سقف الخصم الإداري الكلي الإضافي بقاعدة الفندق «لا ليالٍ
     * مجانية» (قرار المالك، ونظير Dart `_assertNoFreeNights`:
     * السعر الفعلي لكل ليلة > 0، أي ريال واحد على الأقل لكل ليلة
     * بأعداد صحيحة). الخصم الإضافي لا يجوز أن يُنزل صافي الإقامة
     * [Summary.totalAmount] تحت حدّ يبقي لكل ليلة مبلغاً موجباً عند
     * توزيع الصافي على الليالي تناسبياً مع أسعارها الفعلية
     * ([distributeWholeAmount] كما في [stayBalance]): الحدّ الأدنى
     * للصافي هو أصغر مبلغ حصّة أرخص ليلة موجبة منه ريال كامل،
     * أي `ceil(مجموع الأسعار الموجبة ÷ أرخص سعر موجب)` — لليالٍ
     * متساوية 10000×5 هو 5 فيكون السقف 49995 لا 50000، ولتقسيم
     * نقل 8500×3+13500 هو 5 فيكون السقف 38995 من إجمالي 39000.
     * الليالي الصفرية الحقيقية القائمة أصلاً (خصم ليلي 100%)
     * لا يصنعها هذا الخصم فتُستثنى من الحدّ. بلا دفتر نظيف
     * تُفترض ليالٍ متساوية فالحدّ ريال لكل ليلة فعلية. سقف
     * «لا يتجاوز المتبقي» حارس مستقل في المستدعي ولا يتغير هنا،
     * فالرصيد التراكمي الدائن لا يُمسّ. خصم كلي قديم/مسحوب صفّر
     * الليالي أصلاً لا يُعاد كتابته صامتاً؛ السقف يمنع الجديد فقط.
     */
    fun maxAdditionalAdminDiscount(
        summary: Summary,
        nights: List<BookingNight>
    ): Double {
        val count = maxOf(summary.nightsCount, summary.actualNights)
        if (count <= 0) return 0.0
        val live = nights.billableNights()
        val rates = if (summary.nightsAreClean && live.isNotEmpty()) {
            live.map {
                cappedNightNet(storedBaseRate(it), effectiveNightRate(it))
            } +
                List((count - live.size).coerceAtLeast(0)) { summary.futureNightlyRate }
        } else {
            List(count) { summary.effectiveNightlyRate }
        }
        if (rates.all { it <= 0 }) return 0.0
        return wholeMoney(summary.totalAmount - minNetTotal(rates)).coerceAtLeast(0.0)
    }

    fun adminDiscountTotal(
        booking: Booking,
        additionalAmount: Double,
        nowMillis: Long = System.currentTimeMillis(),
        nights: List<BookingNight> = emptyList()
    ): Double {
        // المخزّن بريال صحيح دائماً: خصم قائم كسري يُقتطع قبل التحويل،
        // والإضافي الكسري يرفضه المستدعي قبل الوصول هنا.
        val existingDiscount = wholeMoney(booking.discount).coerceAtLeast(0.0)
        val existingEffective = when {
            existingDiscount <= 0 -> 0.0
            booking.discountType == "total" -> existingDiscount
            else -> {
                // التحويل إلى خصم كلي يحفظ قيمة الخصم الليلي على كامل
                // الإقامة المخططة لا المنقضية فقط: 10 ليالٍ انقضت منها
                // 2 بخصم 1000/ليلة ثم إداري 500 ← الكلي 10500، فلا
                // يفقد النزيل خصم الليالي القادمة خلاف Dart.
                val checkinMillis = HotelTimeEngine.parseDate(booking.checkinDate)
                val plannedMillis = HotelTimeEngine.parseDate(booking.checkoutDate)
                val actualCheckoutMillis = HotelTimeEngine.parseDate(booking.actualCheckout)
                val effectiveNow =
                    if (actualCheckoutMillis != null && actualCheckoutMillis <= nowMillis) {
                        actualCheckoutMillis
                    } else {
                        nowMillis
                    }
                val excludedHotelDays = nights.cancelledGapDays()
                fun billable(end: Long): Int =
                    (checkinMillis?.let {
                        HotelTimeEngine.nightCountExcluding(
                            it, end, excludedHotelDays
                        )
                    } as? HotelTimeEngine.NightCountResult.Valid)
                        ?.nights ?: 0
                val horizon = maxOf(
                    booking.expectedNights,
                    billable(effectiveNow),
                    plannedMillis?.let { billable(it) } ?: 0,
                    0
                )
                val discountedNights = (0 until horizon).count { index ->
                    perNightDiscountAppliesOn(
                        booking,
                        hotelDayForNightIndex(
                            booking, emptyList(), index, excludedHotelDays
                        )
                    )
                }
                discountedNights * existingDiscount
            }
        }
        return wholeMoney(existingEffective + wholeMoney(additionalAmount))
    }
}
