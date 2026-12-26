package com.marina.marina.domain.util

import com.marina.marina.domain.model.AuthUser
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.BookingPriceAdjustment
import com.marina.marina.domain.model.Payment
import java.time.LocalDate
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * حالات اختبار خطة التسوية الإلزامية 1–15 على المحرك النقي
 * و[BookingFinancials] — أرقام المثال: دخول 2026-01-01 بسعر
 * 15,000، زيادة 2,000 من 2026-02-01، تسوية بعد 10 ليالٍ من شهر 5
 * (31 + 89 + 10 = 130 ليلة).
 */
class GuestSettlementEngineTest {

    private fun day(text: String): LocalDate = LocalDate.parse(text)

    private fun nights(
        from: String = "2026-01-01",
        count: Int = 130,
        room: String = "101",
        base: Long = 15_000
    ): List<GuestSettlementEngine.NightInput> =
        (0 until count).map {
            GuestSettlementEngine.NightInput(
                day(from).plusDays(it.toLong()), room, base
            )
        }

    private fun adjustment(
        uuid: String,
        amount: Long,
        type: Int,
        mode: String = "per_night",
        from: String,
        to: String? = null,
        room: String? = "101",
        reason: String? = "سبب موثق"
    ) = BookingPriceAdjustment(
        bookingLocalUuid = "booking-1",
        bookingUuid = "booking-1",
        roomNumber = room,
        amount = amount.toDouble(),
        effectiveHotelDay = from,
        endHotelDay = to,
        isActive = true,
        reason = reason,
        adjustmentType = type,
        adjustmentMode = mode,
        localUuid = uuid
    )

    private val increase = adjustment(
        "adj-increase", 2_000, type = 1, from = "2026-02-01"
    )

    private fun settle(
        adjustments: List<BookingPriceAdjustment>,
        paid: Long = 0,
        legacy: GuestSettlementEngine.LegacyDiscount =
            GuestSettlementEngine.LegacyDiscount(),
        nightInputs: List<GuestSettlementEngine.NightInput> = nights()
    ) = GuestSettlementEngine.settle(
        nights = nightInputs,
        adjustments = adjustments,
        legacy = legacy,
        paid = paid,
        futureBaseRate = 15_000,
        futureStartDay = day("2026-05-11")
    )

    // 1) زيادة شهر 2 لا تغير شهر 1.
    @Test
    fun increaseFromFebruaryDoesNotChangeJanuary() {
        val settlement = settle(listOf(increase))
        val january = settlement.periods.first()
        assertEquals(day("2026-01-01"), january.fromDay)
        assertEquals(day("2026-01-31"), january.toDay)
        assertEquals(31, january.nights)
        assertEquals(15_000L, january.netPerNight)
        assertEquals(465_000L, january.due)
        val after = settlement.periods[1]
        assertEquals(17_000L, after.netPerNight)
    }

    // 2) إيقاف الزيادة في شهر 5 = 2,128,000.
    @Test
    fun stoppingIncreaseInMayTotals2128000() {
        val stopped = GuestSettlementEngine.stopFrom(increase, day("2026-05-01"))!!
        assertEquals("2026-04-30", stopped.endHotelDay)
        val settlement = settle(listOf(stopped))
        assertEquals(130, settlement.nightsCount)
        assertEquals(2_128_000L, settlement.totalDue)
        assertEquals(
            listOf(465_000L, 1_513_000L, 150_000L),
            settlement.periods.map { it.due }
        )
    }

    // 3) تخفيض إلى 13,000 = 2,108,000.
    @Test
    fun reductionBelowBaseTo13000Totals2108000() {
        val stopped = GuestSettlementEngine.stopFrom(increase, day("2026-05-01"))!!
        val discount = adjustment(
            "adj-discount", 2_000, type = 0, from = "2026-05-01"
        )
        val settlement = settle(listOf(stopped, discount))
        assertEquals(13_000L, settlement.periods.last().netPerNight)
        assertEquals(2_108_000L, settlement.totalDue)
        // تفسيرات التخفيض الثلاثة صريحة والافتراضي العودة للأساس.
        val options = GuestSettlementEngine.reductionOptions(
            currentNet = 17_000, baseNet = 15_000, amount = 2_000
        )
        assertEquals(
            GuestSettlementEngine.ReductionMeaning.STOP_INCREASE_TO_BASE,
            options.first().meaning
        )
        assertEquals(15_000L, options[0].resultingNetPerNight)
        assertEquals(13_000L, options[1].resultingNetPerNight)
    }

    // 4) خصم مقطوع 2,000 = 2,126,000 ولا يضيع منه جزء.
    @Test
    fun lumpSumDiscountTotals2126000() {
        val stopped = GuestSettlementEngine.stopFrom(increase, day("2026-05-01"))!!
        val lump = adjustment(
            "adj-lump", 2_000, type = 0, mode = "total",
            from = "2026-05-01", to = "2026-05-10"
        )
        val settlement = settle(listOf(stopped, lump))
        assertEquals(2_126_000L, settlement.totalDue)
        val shares = (0 until 10).sumOf {
            GuestSettlementEngine.shareForDay(
                lump, day("2026-05-01").plusDays(it.toLong())
            )
        }
        assertEquals(-2_000L, shares)
    }

    // 5) تعديل/إلغاء رجعي يعرض فرق أشهر 2–4 ولا يتم صامتاً.
    @Test
    fun retroactivePreviewShowsFebruaryToAprilDifference() {
        val stopped = GuestSettlementEngine.stopFrom(increase, day("2026-05-01"))!!
        val preview = GuestSettlementEngine.preview(
            nights = nights(),
            beforeAdjustments = listOf(stopped),
            afterAdjustments = emptyList(),
            todayHotelDay = day("2026-05-11")
        )
        assertTrue(preview.isRetroactive)
        assertEquals(89, preview.affectedNights)
        assertEquals(-178_000L, preview.dueDifference)
        // تغيير من تاريخ عند/قبل البداية ليس تغييراً مستقبلياً.
        assertNull(
            GuestSettlementEngine.closeAndOpen(
                increase, day("2026-02-01"), 3_000, 1, "per_night",
                "سبب", "uuid-new", "101", "مدير"
            )
        )
    }

    // 6) نقل مع استمرار/إيقاف ونقل متكرر.
    @Test
    fun transferContinueStopAndRepeated() {
        val transferDay = day("2026-03-01")
        val continuePlan = GuestSettlementEngine.transferPlan(
            listOf(increase), transferDay,
            GuestSettlementEngine.TransferDecision.CONTINUE,
            newRoomNumber = "102", appliedBy = "مدير",
            newUuid = { "adj-continued" }
        )
        val closed = continuePlan
            .filterIsInstance<GuestSettlementEngine.TransferAction.Close>()
            .single().closed
        val opened = continuePlan
            .filterIsInstance<GuestSettlementEngine.TransferAction.Open>()
            .single().opened
        assertEquals("2026-02-28", closed.endHotelDay)
        assertEquals("101", closed.roomNumber)
        assertEquals("2026-03-01", opened.effectiveHotelDay)
        assertEquals("102", opened.roomNumber)
        assertEquals("adj-continued", opened.localUuid)

        // مقاطع: قبل النقل 17,000، بعده استمراراً 22,000 وإيقافاً 20,000.
        val segmentNights =
            nights("2026-02-25", 4, room = "101", base = 15_000) +
                nights("2026-03-01", 4, room = "102", base = 20_000)
        val continued = settle(listOf(closed, opened), nightInputs = segmentNights)
        assertEquals(listOf(17_000L, 22_000L), continued.periods.map { it.netPerNight })
        val stopPlan = GuestSettlementEngine.transferPlan(
            listOf(increase), transferDay,
            GuestSettlementEngine.TransferDecision.STOP,
            newRoomNumber = "102", appliedBy = "مدير",
            newUuid = { "unused" }
        )
        val stoppedOnly = stopPlan
            .filterIsInstance<GuestSettlementEngine.TransferAction.Close>()
            .single().closed
        val stopped = settle(listOf(stoppedOnly), nightInputs = segmentNights)
        assertEquals(listOf(17_000L, 20_000L), stopped.periods.map { it.netPerNight })

        // نقل متكرر: فترة الغرفة الثانية تُغلق وتُفتح للثالثة.
        val secondPlan = GuestSettlementEngine.transferPlan(
            listOf(closed, opened), day("2026-03-03"),
            GuestSettlementEngine.TransferDecision.CONTINUE,
            newRoomNumber = "103", appliedBy = "مدير",
            newUuid = { "adj-third" }
        )
        val third = secondPlan
            .filterIsInstance<GuestSettlementEngine.TransferAction.Open>()
            .single().opened
        assertEquals("103", third.roomNumber)
        assertEquals("2026-03-03", third.effectiveHotelDay)
    }

    // 7) نقل أوفلاين ثم مزامنة: الماضي لا يُعاد تسعيره — الفترات
    // المغلقة/المفتوحة بهويات مستقلة هي ما يسافر في outbox، وإعادة
    // الحساب من الليالي والتعديلات نفسها على جهاز ثانٍ تعطي الرقم نفسه.
    @Test
    fun offlineTransferSegmentsRecomputeIdenticallyOnSecondDevice() {
        val plan = GuestSettlementEngine.transferPlan(
            listOf(increase), day("2026-03-01"),
            GuestSettlementEngine.TransferDecision.CONTINUE,
            newRoomNumber = "102", appliedBy = "مدير",
            newUuid = { "adj-continued" }
        )
        val syncedAdjustments = plan.map {
            when (it) {
                is GuestSettlementEngine.TransferAction.Close -> it.closed
                is GuestSettlementEngine.TransferAction.Open -> it.opened
                is GuestSettlementEngine.TransferAction.RetagRoom -> it.updated
                is GuestSettlementEngine.TransferAction.Deactivate ->
                    it.adjustment.copy(isActive = false)
            }
        }
        val segmentNights =
            nights("2026-02-25", 4, room = "101", base = 15_000) +
                nights("2026-03-01", 4, room = "102", base = 20_000)
        val first = settle(syncedAdjustments, nightInputs = segmentNights)
        val second = settle(
            syncedAdjustments.reversed(), nightInputs = segmentNights
        )
        assertEquals(first.totalDue, second.totalDue)
        assertEquals(4 * 17_000L + 4 * 22_000L, first.totalDue)
        assertTrue(
            GuestSettlementEngine.transferNeedsDecision(
                listOf(increase), day("2026-03-01")
            )
        )
    }

    // 8) دفع مسبق بسعر 17,000 ثم تخفيض يولّد رصيداً دائناً صحيحاً.
    @Test
    fun prepaidAt17000ThenReductionCreatesCredit() {
        val stopped = GuestSettlementEngine.stopFrom(increase, day("2026-05-01"))!!
        // دُفع كامل المستحق قبل التخفيض (زيادة مفتوحة حتى 2026-05-10).
        val paidBefore = settle(listOf(increase)).totalDue
        val after = settle(listOf(stopped), paid = paidBefore)
        assertEquals(20_000L, after.credit)
        assertEquals(0L, after.remaining)
        // الرصيد يغطي ليلة قادمة كاملة بسعر 15,000 ويبقى 5,000.
        assertEquals(1, after.coveredFutureNights)
        assertEquals(day("2026-05-11"), after.coverageEndDay)
    }

    // 9) مغادرة برصيد دائن ترد مرة واحدة — مسند المدفوع المحسوب
    // يستبعد رد مغادرة ملغي/حجز أُعيد تفعيله، والرد الحقيقي يُحسب.
    @Test
    fun checkoutRefundCountedOnceAndCancelledRefundExcluded() {
        val activeBooking = Booking(
            id = 1, roomNumber = "101", checkinDate = "2026-01-01 15:00",
            status = "محجوزة", localUuid = "booking-1"
        )
        val payments = listOf(
            Payment(
                bookingLocalId = 1, bookingUuidCache = "booking-1",
                amount = 20_000.0, referenceNumber = "CHECKOUT_REFUND",
                localUuid = "refund-cancelled-checkout"
            ),
            Payment(
                bookingLocalId = 1, bookingUuidCache = "booking-1",
                amount = 15_000.0, localUuid = "pay-1"
            )
        )
        val summary = BookingFinancials.calculate(
            activeBooking, 15_000.0, payments,
            nowMillis = HotelTimeEngine.parseDate("2026-01-02 15:00")!!
        )
        // رد حجز بلا مغادرة فعلية لا يُحتسب: المدفوع 15,000 لا 35,000.
        assertEquals(15_000.0, summary.paidAmount, 0.0)
    }

    // 10) خصم يجعل ليلة صفراً يُرفض قبل الحفظ (انتهاك معروض).
    @Test
    fun discountMakingFreeNightIsViolation() {
        val free = adjustment(
            "adj-free", 15_000, type = 0, from = "2026-02-01"
        )
        val settlement = settle(listOf(free))
        assertTrue(settlement.freeNightViolations.isNotEmpty())
        assertEquals(day("2026-02-01"), settlement.freeNightViolations.first())
        // ريال واحد على الأقل: تخفيض 14,999 سليم.
        val ok = adjustment(
            "adj-ok", 14_999, type = 0, from = "2026-02-01"
        )
        assertTrue(settle(listOf(ok)).freeNightViolations.isEmpty())
    }

    // 11) تعديل total أكبر من ليلة واحدة لا يضيع منه جزء.
    @Test
    fun totalAdjustmentLargerThanOneNightLosesNothing() {
        val lump = adjustment(
            "adj-big-lump", 100_000, type = 0, mode = "total",
            from = "2026-02-01", to = "2026-02-10"
        )
        val shares = (0 until 10).map {
            GuestSettlementEngine.shareForDay(
                lump, day("2026-02-01").plusDays(it.toLong())
            )
        }
        assertEquals(-100_000L, shares.sum())
        assertTrue(shares.all { it == -10_000L })
        // باقي القسمة يوزع +1 لأول الليالي بلا كسر ولا ضياع.
        val odd = adjustment(
            "adj-odd", 10, type = 1, mode = "total",
            from = "2026-02-01", to = "2026-02-04"
        )
        val oddShares = (0 until 4).map {
            GuestSettlementEngine.shareForDay(
                odd, day("2026-02-01").plusDays(it.toLong())
            )
        }
        assertEquals(listOf(3L, 3L, 2L, 2L), oddShares)
    }

    // 12) حجز مكتمل مجمّد — بوابة الخدمة ترفض المسار العادي
    // (تغطية تكاملية في GuestSettlementRepositoryTest) والمحرك
    // يبقي فتراته التاريخية كما هي بلا إعادة تسعير.
    @Test
    fun completedStayPeriodsStayFrozen() {
        val stopped = GuestSettlementEngine.stopFrom(increase, day("2026-05-01"))!!
        val settlement = settle(listOf(stopped))
        assertEquals(2_128_000L, settlement.totalDue)
        assertEquals(15_000L, settlement.periods.first().basePerNight)
    }

    // 13) خصم إرثي + تعديل مؤرخ لا يتضاعفان دون عرض مجموعهما.
    @Test
    fun legacyPlusDatedAdjustmentShownCombined() {
        val legacy = GuestSettlementEngine.LegacyDiscount(
            amount = 1_000, type = "per_night", startDay = day("2026-02-01")
        )
        val settlement = settle(listOf(increase), legacy = legacy)
        val february = settlement.periods[1]
        assertEquals(2_000L, february.surchargePerNight)
        assertEquals(1_000L, february.discountPerNight)
        assertEquals(16_000L, february.netPerNight)
        // سجل legacy_discount نفسه لا يدخل مرتين.
        val legacyRow = adjustment(
            "adj-legacy-row", 1_000, type = 0, from = "2026-02-01",
            reason = "legacy_discount"
        )
        val withRow = settle(listOf(increase, legacyRow), legacy = legacy)
        assertEquals(settlement.totalDue, withRow.totalDue)
    }

    // 14) حدود اليوم الفندقي 14:01 لبداية التعديل ونهايته والنقل.
    @Test
    fun hotelDayBoundary1401() {
        val beforeBoundary = HotelTimeEngine.parseDate("2026-05-01 14:00")!!
        val atBoundary = HotelTimeEngine.parseDate("2026-05-01 14:01")!!
        val afterMidnight = HotelTimeEngine.parseDate("2026-05-01 01:00")!!
        assertEquals("2026-04-30", HotelTimeEngine.hotelDayKey(beforeBoundary))
        assertEquals("2026-05-01", HotelTimeEngine.hotelDayKey(atBoundary))
        assertEquals("2026-04-30", HotelTimeEngine.hotelDayKey(afterMidnight))
        // إيقاف اعتباراً من يوم النقل الفندقي يغلق عند اليوم السابق.
        val stopped = GuestSettlementEngine.stopFrom(
            increase,
            day(HotelTimeEngine.hotelDayKey(atBoundary))
        )!!
        assertEquals("2026-04-30", stopped.endHotelDay)
    }

    // 15) صلاحيات: المدير كامل ولو بلا مفتاح، صاحب المفتاح يعدّل
    // بلا رجعي، والمشرف وحده لا يرث الخصم.
    @Test
    fun permissionsViewDoesNotGrantEdit() {
        val managerWithoutKey = AuthUser(
            username = "manager", userType = "manager", permissions = emptyList()
        )
        assertTrue(managerWithoutKey.canViewPriceAdjustments)
        assertTrue(managerWithoutKey.canDiscountPayments)
        assertTrue(managerWithoutKey.canRetroactivePriceCorrection)
        val supervisor = AuthUser(
            username = "sup", userType = "supervisor",
            permissions = emptyList()
        )
        assertFalse(supervisor.canDiscountPayments)
        assertFalse(supervisor.canViewPriceAdjustments)
        assertFalse(supervisor.canRetroactivePriceCorrection)

        val employeeWithKey = AuthUser(
            username = "emp", userType = "employee",
            permissions = listOf("payments.discount")
        )
        assertTrue(employeeWithKey.canDiscountPayments)
        assertFalse(employeeWithKey.canRetroactivePriceCorrection)

        val managerWithKey = AuthUser(
            username = "manager2", userType = "manager",
            permissions = listOf("payments.discount")
        )
        assertTrue(managerWithKey.canRetroactivePriceCorrection)

        val admin = AuthUser(username = "admin", userType = "admin")
        assertTrue(admin.canDiscountPayments)
        assertTrue(admin.canRetroactivePriceCorrection)
    }

    // بلا دفتر نظيف لا تُتجاهل التعديلات في حساب الدفع/المغادرة.
    @Test
    fun fallbackWithoutCleanLedgerAppliesAdjustments() {
        val booking = Booking(
            id = 1, roomNumber = "101", checkinDate = "2026-01-01 15:00",
            status = "محجوزة", localUuid = "booking-1"
        )
        val summary = BookingFinancials.calculate(
            booking, 15_000.0, emptyList(),
            nights = emptyList(),
            nowMillis = HotelTimeEngine.parseDate("2026-01-03 15:00")!!,
            adjustments = listOf(
                adjustment("adj-fb", 2_000, type = 1, from = "2026-01-02")
            )
        )
        // 3 ليالٍ: 15,000 + 17,000 + 17,000.
        assertEquals(49_000.0, summary.totalAmount, 0.0)
        assertEquals(2, summary.surchargeNights)
        assertEquals(4_000.0, summary.totalSurcharge, 0.0)
    }

    // تداخل فترات من نفس النوع والنمط ظاهر لا مدموج صامتاً.
    @Test
    fun overlappingPeriodsAreSurfaced() {
        val other = adjustment(
            "adj-other", 1_000, type = 1, from = "2026-03-01"
        )
        val overlaps = GuestSettlementEngine.overlaps(listOf(increase, other))
        assertEquals(1, overlaps.size)
        assertEquals(day("2026-03-01"), overlaps.single().fromDay)
        assertNull(overlaps.single().toDay)
    }

    // P0: تداخل جهازين لا يُجمع صامتاً؛ الإقرار الصريح وحده يجمع.
    @Test
    fun overlappingFromTwoDevicesNotSilentlyStacked() {
        val first = adjustment(
            "adj-a", 2_000, type = 1, from = "2026-02-01"
        )
        val second = adjustment(
            "adj-b", 1_000, type = 1, from = "2026-02-01"
        )
        val tenNights = nights("2026-02-01", 10)
        val unacked = settle(listOf(first, second), nightInputs = tenNights)
        assertEquals(170_000L, unacked.totalDue)
        assertEquals(1, unacked.overlaps.size)
        val ackedSecond = second.copy(
            reason = GuestSettlementEngine.withStackAcknowledgement(
                second.reason
            )
        )
        val acked = settle(
            listOf(first, ackedSecond), nightInputs = tenNights
        )
        assertEquals(180_000L, acked.totalDue)
        assertEquals(1, acked.overlaps.size)
    }

    // P0: total يبقى مجموعه ثابتاً عبر نقل منتصفه وإغلاقه.
    @Test
    fun totalAmountConstantAcrossTransferAndClose() {
        val total = adjustment(
            "adj-total", 10_000, type = 1, mode = "total",
            from = "2026-01-01", to = "2026-01-10"
        )
        val plan = GuestSettlementEngine.transferPlan(
            listOf(total), day("2026-01-06"),
            GuestSettlementEngine.TransferDecision.CONTINUE,
            newRoomNumber = "102", appliedBy = "مدير",
            newUuid = { "adj-total-2" }
        )
        val closed = plan
            .filterIsInstance<GuestSettlementEngine.TransferAction.Close>()
            .single().closed
        val opened = plan
            .filterIsInstance<GuestSettlementEngine.TransferAction.Open>()
            .single().opened
        assertEquals(5_000.0, closed.amount, 0.0)
        assertEquals(5_000.0, opened.amount, 0.0)
        val due = settle(
            listOf(closed, opened),
            nightInputs = nights("2026-01-01", 10)
        )
        assertEquals(160_000L, due.totalDue)
        val stopped = GuestSettlementEngine.stopFrom(
            total, day("2026-01-06")
        )!!
        assertEquals(5_000.0, stopped.amount, 0.0)
        assertEquals("2026-01-05", stopped.endHotelDay)
    }

    // P0: فائض خصم وارد يبقى مرئياً محفوظاً لا مقصوصاً ولا نقدياً.
    @Test
    fun excessDiscountVisibleNotClippedNorCashCredit() {
        val discount = adjustment(
            "adj-excess", 20_000, type = 0, mode = "total",
            from = "2026-01-01", to = "2026-01-02"
        )
        val result = settle(
            listOf(discount),
            nightInputs = nights("2026-01-01", 2, base = 5_000)
        )
        assertEquals(0L, result.totalDue)
        assertEquals(10_000L, result.excessDiscount)
        assertEquals(0L, result.credit)
        assertTrue(result.freeNightViolations.isNotEmpty())
    }

    // P0: ليلة بلا أساس مخزن معلّمة، وخيارات التخفيض بصافي رقمي.
    @Test
    fun unknownBaseMarkedAndReductionOptionsNumeric() {
        val unknown = GuestSettlementEngine.NightInput(
            day = day("2026-01-01"), roomNumber = "101",
            baseRate = 15_000, baseKnown = false, roomKnown = false
        )
        val result = settle(emptyList(), nightInputs = listOf(unknown))
        assertEquals(listOf(day("2026-01-01")), result.unknownBaseDays)
        assertFalse(result.periods.single().baseKnown)
        assertFalse(result.periods.single().roomKnown)
        val options = GuestSettlementEngine.reductionOptions(
            currentNet = 17_000, baseNet = 15_000, amount = 2_000
        )
        assertEquals(
            listOf(15_000L, 13_000L, 15_000L),
            options.map { it.resultingNetPerNight }
        )
    }

    // رسالة أساس ماضٍ مجهول تشغيلية: الناقص والإجراء وحدّ الرجعي.
    @Test
    fun unknownBaseMessageNamesMissingActionAndRetroLimit() {
        val message = GuestSettlementEngine.unknownBaseMessage(
            listOf(day("2026-01-03"), day("2026-01-01"))
        )
        assertTrue(message.contains("2 ليالٍ"))
        assertTrue(message.contains("2026-01-01"))
        assertTrue(message.contains("أكمل السحب/المزامنة"))
        assertTrue(message.contains("بأثر رجعي"))
        assertTrue(message.contains("بسعر الغرفة الحالي"))
        val unknown = GuestSettlementEngine.unknownPastDays(
            checkinDay = day("2026-01-01"),
            horizonDay = day("2026-01-10"),
            storedDays = listOf(day("2026-01-01"), day("2026-01-03")),
            todayHotelDay = day("2026-01-05")
        )
        assertEquals(
            listOf(day("2026-01-02"), day("2026-01-04")),
            unknown
        )
    }

    // تقسيم total حسابياً يطابق توزيع الحصص يوماً بيوم.
    @Test
    fun splitTotalArithmeticMatchesDailyShares() {
        val lump = adjustment(
            "adj-split", 10_003, type = 0, mode = "total",
            from = "2026-01-01", to = "2026-03-31"
        )
        for (split in listOf("2026-01-01", "2026-01-02", "2026-02-15", "2026-04-01")) {
            val (before, after) = GuestSettlementEngine.splitTotalAt(
                lump, day(split)
            )
            var expected = 0L
            var cursor = day("2026-01-01")
            while (cursor.isBefore(day(split)) &&
                !cursor.isAfter(day("2026-03-31"))
            ) {
                expected += kotlin.math.abs(
                    GuestSettlementEngine.shareForDay(lump, cursor)
                )
                cursor = cursor.plusDays(1)
            }
            assertEquals(expected, before)
            assertEquals(10_003L, before + after)
        }
    }

    // ترتيب التداخل: الأسبق أولاً ولو ورد اللاحق أولاً في
    // القائمة، فيطابق عرض الواجهة وإيقاف اللاحق المكبوح فعلاً.
    @Test
    fun overlapPairOrderedEarlierFirstRegardlessOfInputOrder() {
        val earlier = adjustment(
            "adj-earlier", 2_000, type = 1, from = "2026-02-01"
        )
        val later = adjustment(
            "adj-later", 1_000, type = 1, from = "2026-03-01"
        )
        val overlap = GuestSettlementEngine
            .overlaps(listOf(later, earlier)).single()
        assertEquals("adj-earlier", overlap.firstUuid)
        assertEquals("adj-later", overlap.secondUuid)
        assertEquals(day("2026-03-01"), overlap.fromDay)
    }

    // نوع وارد null يُحسب زيادة في النصيب، فيُجمّع للتداخل مع
    // الزيادات ويُكبح بلا إقرار — لا يُعامل تخفيضاً في التجميع.
    // ونمط غير معروف يُحسب لكل ليلة فيُجمّع معها كذلك.
    @Test
    fun unknownTypeAndModeGroupByEffectiveSemantics() {
        val surcharge = adjustment(
            "adj-surcharge", 2_000, type = 1, from = "2026-02-01"
        )
        val nullType = adjustment(
            "adj-zzz-null-type", 1_000, type = 1, from = "2026-02-01"
        ).copy(adjustmentType = null, adjustmentMode = "weekly")
        val tenNights = nights("2026-02-01", 10)
        val result = settle(
            listOf(surcharge, nullType), nightInputs = tenNights
        )
        assertEquals(1, result.overlaps.size)
        // بلا إقرار جمع لا يتكدس المجهول فوق الزيادة.
        assertEquals(170_000L, result.totalDue)
    }

    // أداء/حجم: سنة ليالٍ × 60 تعديلاً متداخلاً — النتيجة تطابق
    // جمع النصيب الفعلي الساذج، وبلا انفجار تربيعي في التحليل.
    @Test
    fun settleLargeHorizonMatchesNaiveAndStaysFast() {
        val many = (0 until 60).map { index ->
            adjustment(
                uuid = "adj-many-$index",
                amount = 100L + index,
                type = if (index % 3 == 0) 0 else 1,
                mode = if (index % 5 == 0) "total" else "per_night",
                from = day("2026-01-01").plusDays((index * 5).toLong())
                    .toString(),
                to = day("2026-01-01").plusDays((index * 5 + 90).toLong())
                    .toString(),
                reason = if (index % 7 == 0) {
                    "سبب ${GuestSettlementEngine.STACK_ACK_MARKER}"
                } else {
                    "سبب موثق"
                }
            )
        }
        val year = nights("2026-01-01", 366)
        val started = System.nanoTime()
        val result = GuestSettlementEngine.settle(
            nights = year, adjustments = many, paid = 1_000_000,
            futureBaseRate = 15_000, futureStartDay = day("2027-01-02")
        )
        val preview = GuestSettlementEngine.preview(
            nights = year, beforeAdjustments = many,
            afterAdjustments = many.drop(1), paid = 1_000_000,
            futureBaseRate = 15_000, futureStartDay = day("2027-01-02"),
            todayHotelDay = day("2026-06-01"), projectedNights = year
        )
        val elapsedMillis = (System.nanoTime() - started) / 1_000_000
        var naiveDue = 0L
        for (night in year) {
            var net = night.baseRate
            for (adj in many) {
                net += GuestSettlementEngine.effectiveShareForDay(
                    adj, night.day, many
                )
            }
            naiveDue += net
        }
        assertEquals(naiveDue.coerceAtLeast(0), result.totalDue)
        assertEquals(result.totalDue, preview.before.totalDue)
        assertTrue(
            "تسوية سنة×60 تعديلاً بطيئة: ${elapsedMillis}ms",
            elapsedMillis < 5_000
        )
    }
}
