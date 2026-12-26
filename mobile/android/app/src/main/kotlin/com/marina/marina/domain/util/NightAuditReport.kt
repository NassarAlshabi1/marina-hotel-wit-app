package com.marina.marina.domain.util

import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.CashTransaction
import com.marina.marina.domain.model.Debt
import com.marina.marina.domain.model.Expense
import com.marina.marina.domain.model.ExpenseKind
import com.marina.marina.domain.model.CountedPaymentPredicate
import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.model.isVoidedOrMarked
import com.marina.marina.domain.model.Room
import com.marina.marina.domain.model.SalaryWithdrawal

/** تجميع مالي صغير قابل للاختبار: عدد العمليات ومجموعها بالريال الصحيح. */
data class NightAuditMoneyBucket(
    val label: String,
    val count: Int,
    val amount: Double
)

/**
 * ملخص إقفال اليوم الفندقي — حساب نقي من لقطات المستودعات المحلية.
 *
 * لا كتابة ولا مزامنة هنا: التقرير يقرأ ما هو موجود على الجهاز فقط،
 * فيعمل أوفلاين ولا يغيّر outbox أو حالة الحجوزات. كل المبالغ تُقتطع
 * لريال صحيح قبل الجمع، والعرض بأرقام إنجليزية عبر [CurrencyFormatter].
 */
data class NightAuditSummary(
    val hotelDayKey: String,
    val generatedAtLabel: String,
    val totalRooms: Int,
    val occupiedRooms: Int,
    val vacantRooms: Int,
    val maintenanceRooms: Int,
    val otherRooms: Int,
    val activeBookings: Int,
    val checkinsToday: Int,
    val actualCheckoutsToday: Int,
    val expectedCheckoutsToday: Int,
    val overdueBookings: Int,
    val checkoutReviewBookings: Int,
    val revenue: Double,
    val paymentCount: Int,
    val cashExpenses: Double,
    val cashExpenseCount: Int,
    val salaryExpenses: Double,
    val salaryExpenseCount: Int,
    val directSalaryWithdrawals: Double,
    val directSalaryWithdrawalCount: Int,
    val otherExpenses: Double,
    val otherExpenseCount: Int,
    val nonCashSalaryAdjustments: Double,
    val nonCashSalaryAdjustmentCount: Int,
    val activeRemaining: Double,
    val activeRemainingCount: Int,
    val guestCredit: Double,
    val guestCreditCount: Int,
    val unsettledDebts: Double,
    val unsettledDebtCount: Int,
    val debtsOpenedToday: Int,
    val debtsClosedToday: Int,
    val pendingPayments: Double,
    val pendingPaymentCount: Int,
    val voidedPaymentsToday: Double,
    val voidedPaymentCountToday: Int,
    val cashTransactionsToday: Double,
    val cashTransactionCountToday: Int,
    val syncPendingCount: Int,
    val syncDeadLetterCount: Int,
    val paymentMethods: List<NightAuditMoneyBucket>,
    val revenueTypes: List<NightAuditMoneyBucket>,
    val expenseTypes: List<NightAuditMoneyBucket>
) {
    val occupancyPercent: Double
        get() = if (totalRooms > 0) occupiedRooms * 100.0 / totalRooms else 0.0

    val net: Double get() = revenue - cashExpenses

    /** تنبيهات تنفيذية مشتقة من الأرقام نفسها، لا من نصوص حرة. */
    val alertCount: Int
        get() = listOf(
            overdueBookings,
            checkoutReviewBookings,
            maintenanceRooms,
            pendingPaymentCount,
            syncPendingCount,
            syncDeadLetterCount,
            if (activeRemaining > 0) 1 else 0,
            if (unsettledDebtCount > 0) 1 else 0
        ).count { it > 0 }
}

object NightAuditReportBuilder {

    fun build(
        hotelDayKey: String,
        generatedAtLabel: String,
        rooms: List<Room>,
        bookings: List<Booking>,
        payments: List<Payment>,
        expenses: List<Expense>,
        debts: List<Debt>,
        salaryWithdrawals: List<SalaryWithdrawal>,
        cashTransactions: List<CashTransaction> = emptyList(),
        syncPendingCount: Int = 0,
        syncDeadLetterCount: Int = 0
    ): NightAuditSummary {
        val liveRooms = rooms.filter { it.deletedAt == null }
        val occupied = liveRooms.count { StatusUtils.isRoomOccupied(it.status) }
        val vacant = liveRooms.count { StatusUtils.isRoomAvailable(it.status) }
        val maintenance = liveRooms.count { room ->
            !StatusUtils.isRoomOccupied(room.status) &&
                !StatusUtils.isRoomAvailable(room.status) &&
                (room.requiresMaintenance ||
                    StatusUtils.isRoomUnderMaintenance(room.status))
        }

        val liveBookings = bookings.filter { it.deletedAt == null }
        val activeBookings = liveBookings.filter { StatusUtils.isBookingActive(it.status) }

        val livePayments = payments.filter { it.deletedAt == null }
        // مسند محسوب موحّد: ملغاة بأي علامة ورد مغادرة لحجز نشط
        // بلا مغادرة فعلية خارج الإيرادات (حالة الرد الملغي).
        val countedPredicate = CountedPaymentPredicate(liveBookings)
        val countedPayments = livePayments.filter { payment ->
            countedPredicate(payment) &&
                HotelTimeEngine.resolvePaymentHotelDayKey(
                    payment.hotelDayKey, payment.paymentDate
                ) == hotelDayKey
        }
        val pendingPayments = livePayments.filter {
            it.isPendingBalance && !it.isVoidedOrMarked
        }
        val voidedToday = livePayments.filter { payment ->
            payment.isVoidedOrMarked && HotelTimeEngine.resolvePaymentHotelDayKey(
                payment.hotelDayKey, payment.paymentDate
            ) == hotelDayKey
        }

        val liveExpenses = expenses.filter { it.deletedAt == null }
        val expensesToday = liveExpenses.filter { expense ->
            HotelTimeEngine.resolvePaymentHotelDayKey(
                expense.hotelDayKey, expense.date
            ) == hotelDayKey
        }
        val nonCashAdjustments = expensesToday.filter { isNonCashSalaryAdjustment(it) }
        val cashExpenseRows = expensesToday.filterNot { isNonCashSalaryAdjustment(it) }
        val salaryExpenseRows = cashExpenseRows.filter { isSalaryCashExpense(it) }

        // سحوبات الموظفين المباشرة نقد خارج أيضاً، لكن المرآة المرتبطة
        // بمصروف رواتب مقروء لا تُعدّ مرة ثانية (نفس عقد تقرير الدخل).
        val mirrorCandidates = liveExpenses
            .filter { isSalaryCashExpense(it) }
            .map { SalaryMirrorMatcher.fromExpense(it) }
        val directWithdrawals = salaryWithdrawals.filter { withdrawal ->
            withdrawal.deletedAt == null &&
                withdrawal.amount > 0 &&
                !SalaryExpenseClassifier.isSalaryDeduction(withdrawal.withdrawalType) &&
                !SalaryExpenseClassifier.isLoanRepayment(withdrawal.withdrawalType) &&
                HotelTimeEngine.resolveWithdrawalHotelDayKey(
                    withdrawal.hotelDayKey, withdrawal.withdrawDate
                ) == hotelDayKey &&
                !SalaryMirrorMatcher.isMirrorOfReadExpense(
                    expenseUuid = withdrawal.expenseUuid,
                    withdrawalLocalUuid = withdrawal.localUuid,
                    expenseId = withdrawal.expenseId,
                    reason = withdrawal.reason,
                    amount = whole(withdrawal.amount),
                    hotelDayKey = withdrawal.hotelDayKey,
                    withdrawDate = HotelTimeEngine.formatIso(
                        HotelTimeEngine.withdrawalMillis(withdrawal.withdrawDate)
                    ),
                    employeeId = withdrawal.employeeId,
                    expenses = mirrorCandidates
                )
        }

        val salaryTotal = sumWhole(salaryExpenseRows.map { it.amount }) +
            sumWhole(directWithdrawals.map { it.amount })
        val salaryCount = salaryExpenseRows.size + directWithdrawals.size
        val cashExpenseTotal = sumWhole(cashExpenseRows.map { it.amount }) +
            sumWhole(directWithdrawals.map { it.amount })
        val cashExpenseCount = cashExpenseRows.size + directWithdrawals.size

        val remainingRows = activeBookings.filter { whole(it.remainingBalanceCached) > 0 }
        val creditRows = activeBookings.filter { whole(it.remainingBalanceCached) < 0 }

        val liveDebts = debts.filter { it.deletedAt == null }
        val unsettledDebts = liveDebts.filter {
            !it.isSettled && whole(it.remainingAmount) > 0
        }

        val cashToday = cashTransactions.filter {
            HotelTimeEngine.computeHotelDayKey(it.transactionTime) == hotelDayKey
        }

        return NightAuditSummary(
            hotelDayKey = hotelDayKey,
            generatedAtLabel = cleanLabel(generatedAtLabel),
            totalRooms = liveRooms.size,
            occupiedRooms = occupied,
            vacantRooms = vacant,
            maintenanceRooms = maintenance,
            otherRooms = (liveRooms.size - occupied - vacant - maintenance)
                .coerceAtLeast(0),
            activeBookings = activeBookings.size,
            checkinsToday = liveBookings.count { booking ->
                HotelTimeEngine.resolvePaymentHotelDayKey(
                    booking.hotelDayCheckin, booking.checkinDate
                ) == hotelDayKey
            },
            actualCheckoutsToday = liveBookings.count { booking ->
                val checkoutDay = booking.hotelDayCheckout?.trim()?.takeIf { it.isNotEmpty() }
                    ?: HotelTimeEngine.computeHotelDayKey(booking.actualCheckout)
                checkoutDay == hotelDayKey
            },
            expectedCheckoutsToday = activeBookings.count { booking ->
                HotelTimeEngine.computeHotelDayKey(booking.checkoutDate) == hotelDayKey
            },
            overdueBookings = activeBookings.count { it.isOverdue },
            checkoutReviewBookings = activeBookings.count { it.needsCheckoutReview },
            revenue = sumWhole(countedPayments.map { it.amount }),
            paymentCount = countedPayments.size,
            cashExpenses = cashExpenseTotal,
            cashExpenseCount = cashExpenseCount,
            salaryExpenses = salaryTotal,
            salaryExpenseCount = salaryCount,
            directSalaryWithdrawals = sumWhole(directWithdrawals.map { it.amount }),
            directSalaryWithdrawalCount = directWithdrawals.size,
            otherExpenses = cashExpenseTotal - salaryTotal,
            otherExpenseCount = cashExpenseCount - salaryCount,
            nonCashSalaryAdjustments = sumWhole(nonCashAdjustments.map { it.amount }),
            nonCashSalaryAdjustmentCount = nonCashAdjustments.size,
            activeRemaining = sumWhole(remainingRows.map { it.remainingBalanceCached }),
            activeRemainingCount = remainingRows.size,
            guestCredit = -sumWhole(creditRows.map { it.remainingBalanceCached }),
            guestCreditCount = creditRows.size,
            unsettledDebts = sumWhole(unsettledDebts.map { it.remainingAmount }),
            unsettledDebtCount = unsettledDebts.size,
            debtsOpenedToday = liveDebts.count { it.hotelDayOpened == hotelDayKey },
            debtsClosedToday = liveDebts.count { it.hotelDayClosed == hotelDayKey },
            pendingPayments = sumWhole(pendingPayments.map { it.amount }),
            pendingPaymentCount = pendingPayments.size,
            voidedPaymentsToday = sumWhole(voidedToday.map { it.amount }),
            voidedPaymentCountToday = voidedToday.size,
            cashTransactionsToday = sumWhole(cashToday.map { it.amount }),
            cashTransactionCountToday = cashToday.size,
            syncPendingCount = syncPendingCount.coerceAtLeast(0),
            syncDeadLetterCount = syncDeadLetterCount.coerceAtLeast(0),
            paymentMethods = buckets(countedPayments) {
                it.paymentMethod.ifBlank { "غير محددة" } to it.amount
            },
            revenueTypes = buckets(countedPayments) {
                it.revenueType.ifBlank { "إيرادات أخرى" } to it.amount
            },
            expenseTypes = buckets(cashExpenseRows) {
                it.expenseType.ifBlank { "مصروفات أخرى" } to it.amount
            }
        )
    }

    private fun isSalaryCashExpense(expense: Expense): Boolean = when (
        expense.expenseKind?.trim()
    ) {
        ExpenseKind.ADVANCE, ExpenseKind.WITHDRAWAL -> true
        ExpenseKind.NORMAL, ExpenseKind.DEDUCTION,
        ExpenseKind.INSTALLMENT, ExpenseKind.UNCLASSIFIED -> false
        else -> SalaryExpenseClassifier.isSalaryCashOut(expense.expenseType)
    }

    private fun isNonCashSalaryAdjustment(expense: Expense): Boolean = when (
        expense.expenseKind?.trim()
    ) {
        ExpenseKind.DEDUCTION, ExpenseKind.INSTALLMENT -> true
        ExpenseKind.NORMAL, ExpenseKind.ADVANCE,
        ExpenseKind.WITHDRAWAL, ExpenseKind.UNCLASSIFIED -> false
        else -> SalaryExpenseClassifier.isSalaryDeduction(expense.expenseType) ||
            SalaryExpenseClassifier.isLoanRepayment(expense.expenseType)
    }

    private fun <T> buckets(
        rows: List<T>,
        selector: (T) -> Pair<String, Double>
    ): List<NightAuditMoneyBucket> = rows
        .groupBy { cleanLabel(selector(it).first) }
        .map { (label, grouped) ->
            NightAuditMoneyBucket(
                label = label,
                count = grouped.size,
                amount = sumWhole(grouped.map { selector(it).second })
            )
        }
        .sortedWith(compareByDescending<NightAuditMoneyBucket> { it.amount }
            .thenBy { it.label })

    private fun whole(value: Double): Double = BookingFinancials.wholeAmount(value)

    private fun sumWhole(values: List<Double>): Double =
        values.sumOf { whole(it) }.let { if (it == 0.0) 0.0 else it }

    internal fun cleanLabel(value: String): String =
        CurrencyFormatter.normalizeDigits(value)
            .replace(Regex("[\\r\\n]+"), " ")
            .trim()
            .ifBlank { "غير محدد" }
}

object NightAuditReportFormatter {

    fun format(summary: NightAuditSummary): String = buildString {
        appendLine("تقرير إقفال اليوم - MARINA HOTEL")
        appendLine("اليوم الفندقي: ${summary.hotelDayKey}")
        if (summary.generatedAtLabel.isNotBlank()) {
            appendLine("وقت إنشاء التقرير: ${summary.generatedAtLabel}")
        }
        appendLine("المصدر: بيانات الجهاز المحلية (يعمل أوفلاين، دون تغيير المزامنة)")
        appendLine()
        appendLine("【الملخص التنفيذي】")
        appendLine(
            "• الإشغال: ${summary.occupiedRooms}/${summary.totalRooms} " +
                "(${CurrencyFormatter.formatPercent(summary.occupancyPercent)})"
        )
        appendLine("• صافي اليوم: ${money(summary.net)} ريال")
        appendLine("• الحجوزات النشطة: ${summary.activeBookings}")
        appendLine("• التنبيهات: ${summary.alertCount}")
        appendLine()
        appendLine("【الغرف】")
        appendLine("• إجمالي الغرف: ${summary.totalRooms}")
        appendLine("• مشغولة: ${summary.occupiedRooms}")
        appendLine("• شاغرة: ${summary.vacantRooms}")
        appendLine("• صيانة: ${summary.maintenanceRooms}")
        if (summary.otherRooms > 0) {
            appendLine("• حالات أخرى/غير مصنفة: ${summary.otherRooms}")
        }
        appendLine()
        appendLine("【حركة الحجوزات】")
        appendLine("• دخول اليوم: ${summary.checkinsToday}")
        appendLine("• مغادرة فعلية اليوم: ${summary.actualCheckoutsToday}")
        appendLine("• مغادرة متوقعة اليوم (نشطة): ${summary.expectedCheckoutsToday}")
        appendLine("• نشطة الآن: ${summary.activeBookings}")
        appendLine("• متأخرة: ${summary.overdueBookings}")
        appendLine("• تحتاج مراجعة مغادرة: ${summary.checkoutReviewBookings}")
        appendLine()
        appendLine("【المالي - اليوم الفندقي】")
        appendLine(
            "• الإيرادات: ${money(summary.revenue)} ريال " +
                "(${summary.paymentCount} دفعة محتسبة)"
        )
        appendLine(
            "• المصروفات النقدية: ${money(summary.cashExpenses)} ريال " +
                "(${summary.cashExpenseCount} عملية)"
        )
        appendLine(
            "  - رواتب وسلف نقدية منها: ${money(summary.salaryExpenses)} ريال " +
                "(${summary.salaryExpenseCount} عملية)"
        )
        if (summary.directSalaryWithdrawalCount > 0) {
            appendLine(
                "  - سحوبات رواتب مباشرة بلا مصروف مقابل: " +
                    "${money(summary.directSalaryWithdrawals)} ريال " +
                    "(${summary.directSalaryWithdrawalCount} عملية، داخلة في الرواتب أعلاه)"
            )
        }
        appendLine(
            "  - مصروفات أخرى: ${money(summary.otherExpenses)} ريال " +
                "(${summary.otherExpenseCount} عملية)"
        )
        appendLine("• الصافي (إيرادات - مصروفات نقدية): ${money(summary.net)} ريال")
        if (summary.nonCashSalaryAdjustmentCount > 0) {
            appendLine(
                "• تسويات رواتب غير نقدية مستبعدة من الصافي: " +
                    "${money(summary.nonCashSalaryAdjustments)} ريال " +
                    "(${summary.nonCashSalaryAdjustmentCount} عملية)"
            )
        }
        appendLine()
        appendLine("【الأرصدة - حسب أرصدة الحجوزات المحلية الحالية】")
        appendLine(
            "• متبقي الحجوزات النشطة: ${money(summary.activeRemaining)} ريال " +
                "(${summary.activeRemainingCount} حجز)"
        )
        appendLine(
            "• رصيد دائن للنزلاء النشطين: ${money(summary.guestCredit)} ريال " +
                "(${summary.guestCreditCount} حجز)"
        )
        appendLine(
            "• ديون غير مسددة: ${money(summary.unsettledDebts)} ريال " +
                "(${summary.unsettledDebtCount} دين)"
        )
        appendLine()
        appendLine("【المعاملات】")
        appendBuckets("طرق الدفع", summary.paymentMethods)
        appendBuckets("أنواع الإيرادات", summary.revenueTypes)
        appendBuckets("أنواع المصروفات النقدية", summary.expenseTypes)
        appendLine(
            "• ديون فُتحت اليوم: ${summary.debtsOpenedToday} | " +
                "أُغلقت اليوم: ${summary.debtsClosedToday}"
        )
        appendLine(
            "• دفعات ملغاة اليوم (غير محتسبة): ${summary.voidedPaymentCountToday} " +
                "بقيمة ${money(summary.voidedPaymentsToday)} ريال"
        )
        if (summary.cashTransactionCountToday > 0) {
            appendLine(
                "• حركات صندوق مسجلة اليوم: ${summary.cashTransactionCountToday} " +
                    "بقيمة ${money(summary.cashTransactionsToday)} ريال " +
                    "(للعرض فقط، لا تُضاف للصافي منعًا للعدّ المزدوج)"
            )
        }
        appendLine()
        appendLine("【التنبيهات】")
        val alerts = buildList {
            if (summary.overdueBookings > 0) {
                add("حجوزات نشطة متأخرة: ${summary.overdueBookings}")
            }
            if (summary.checkoutReviewBookings > 0) {
                add("حجوزات تحتاج مراجعة مغادرة: ${summary.checkoutReviewBookings}")
            }
            if (summary.maintenanceRooms > 0) {
                add("غرف صيانة: ${summary.maintenanceRooms}")
            }
            if (summary.activeRemaining > 0) {
                add(
                    "متبقي نشط يحتاج متابعة: ${money(summary.activeRemaining)} ريال " +
                        "على ${summary.activeRemainingCount} حجز"
                )
            }
            if (summary.unsettledDebtCount > 0) {
                add(
                    "ديون غير مسددة: ${summary.unsettledDebtCount} " +
                        "بقيمة ${money(summary.unsettledDebts)} ريال"
                )
            }
            if (summary.pendingPaymentCount > 0) {
                add(
                    "دفعات معلّقة غير محتسبة حتى تُحسم يدويًا: " +
                        "${summary.pendingPaymentCount} بقيمة " +
                        "${money(summary.pendingPayments)} ريال"
                )
            }
            if (summary.syncPendingCount > 0) {
                add("تغييرات مزامنة بانتظار الرفع: ${summary.syncPendingCount}")
            }
            if (summary.syncDeadLetterCount > 0) {
                add("تغييرات مزامنة ميتة تحتاج مراجعة: ${summary.syncDeadLetterCount}")
            }
        }
        if (alerts.isEmpty()) {
            appendLine("• لا تنبيهات")
        } else {
            alerts.forEach { appendLine("• $it") }
        }
    }.trimEnd()

    private fun StringBuilder.appendBuckets(
        title: String,
        buckets: List<NightAuditMoneyBucket>
    ) {
        if (buckets.isEmpty()) {
            appendLine("• $title: لا عمليات")
            return
        }
        appendLine("• $title:")
        buckets.forEach { bucket ->
            appendLine(
                "  - ${bucket.label}: ${money(bucket.amount)} ريال (${bucket.count})"
            )
        }
    }

    private fun money(value: Double): String = CurrencyFormatter.formatAmount(value)
}
