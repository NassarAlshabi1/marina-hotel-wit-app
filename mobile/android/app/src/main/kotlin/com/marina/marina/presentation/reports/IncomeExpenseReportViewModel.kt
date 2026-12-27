package com.marina.marina.presentation.reports

import android.util.Log
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.domain.model.CountedPaymentPredicate
import com.marina.marina.domain.model.Expense
import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.repository.BookingsRepository
import com.marina.marina.domain.repository.DebtsRepository
import com.marina.marina.domain.repository.EmployeesRepository
import com.marina.marina.domain.repository.ExpensesRepository
import com.marina.marina.domain.repository.PaymentsRepository
import com.marina.marina.domain.repository.SalaryWithdrawalsRepository
import com.marina.marina.domain.util.BookingFinancials
import com.marina.marina.domain.util.HotelDayClock
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.SalaryExpenseClassifier
import com.marina.marina.domain.util.SalaryMirrorMatcher
import com.marina.marina.domain.util.StatusUtils
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.firstOrNull
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import java.util.Calendar

/**
 * تقرير الدخل والمصروفات — 1:1 port of `income_expense_report_screen.dart`:
 * merged income+expense entries (non-cash deductions excluded — the "cash
 * contract"), detailed/summary modes, daily/monthly/yearly grouping with
 * Arabic labels, the four financial indicators and CSV export.
 */
data class IncomeExpenseEntry(
    val date: Long,
    /** مفتاح اليوم الفندقي للتجميع — المدفوعات بمفتاح اليوم الفندقي المحلول
     *  (نظير `resolvePaymentHotelDayKey`)، والمصروفات بتاريخها المخزن. */
    val dateKey: String,
    val isIncome: Boolean,
    val description: String,
    val amount: Double,
    val roomNumber: String,
    val guestName: String,
    val paymentMethod: String,
    val revenueType: String,
    val isSalary: Boolean
)

data class ReportGroup(
    val key: String,
    val label: String,
    val entries: List<IncomeExpenseEntry>,
    val incomeTotal: Double,
    val expenseTotal: Double,
    val salaryTotal: Double
) {
    val net: Double get() = incomeTotal - expenseTotal
    val count: Int get() = entries.size
}

data class IncomeExpenseReportUiState(
    val isLoading: Boolean = false,
    /** فشل آخر جلب — لا يُبتلع؛ أي صفوف سابقة موسومة قديمة ولا تُصدَّر. */
    val error: String? = null,
    val isStale: Boolean = false,
    val range: ReportDateRange = ReportDateRange.defaultHotelDay(),
    val detailedMode: Boolean = true,
    val groupBy: String = "daily", // daily | monthly | yearly
    val entries: List<IncomeExpenseEntry> = emptyList(),
    val groups: List<ReportGroup> = emptyList(),
    val incomeTotal: Double = 0.0,
    val expenseTotal: Double = 0.0,
    val salaryTotal: Double = 0.0,
    val net: Double = 0.0,
    val unsettledDebtsAmount: Double = 0.0,
    val activeEmployees: Int = 0,
    val terminatedEmployees: Int = 0,
    val totalSalaryObligation: Double = 0.0,
    val bookingsInPeriod: Int = 0,
    val activeBookings: Int = 0,
    val checkoutBookings: Int = 0
) {
    /** التصدير فقط من جلب ناجح مطابق للنطاق الحالي. */
    val canExport: Boolean get() = !isLoading && error == null && !isStale
    // Dart l.463-473 — financial indicators.
    val profitMargin: Double get() = if (incomeTotal > 0) net / incomeTotal * 100 else 0.0
    val expenseRatio: Double get() = if (incomeTotal > 0) expenseTotal / incomeTotal * 100 else 0.0
    val salaryExpenseRatio: Double get() = if (incomeTotal > 0) salaryTotal / incomeTotal * 100 else 0.0
    val debtCoverage: Double get() = if (unsettledDebtsAmount > 0 && net > 0) net / unsettledDebtsAmount else 0.0
}

/** نظير `isSalaryExpense` في Dart (l.1245-1249): النقد الخارج للموظف فعلاً. */
private fun isSalaryExpense(type: String): Boolean =
    SalaryExpenseClassifier.isSalaryCashOut(type)

private val arabicMonths = mapOf(
    1 to "يناير", 2 to "فبراير", 3 to "مارس", 4 to "أبريل", 5 to "مايو", 6 to "يونيو",
    7 to "يوليو", 8 to "أغسطس", 9 to "سبتمبر", 10 to "أكتوبر", 11 to "نوفمبر", 12 to "ديسمبر"
)
private val arabicDayNames = mapOf(
    Calendar.SUNDAY to "الأحد", Calendar.MONDAY to "الاثنين", Calendar.TUESDAY to "الثلاثاء",
    Calendar.WEDNESDAY to "الأربعاء", Calendar.THURSDAY to "الخميس",
    Calendar.FRIDAY to "الجمعة", Calendar.SATURDAY to "السبت"
)

/** تجميع قيود الدخل/الخرج يومياً/شهرياً/سنوياً من مفتاح اليوم الفندقي. */
internal fun buildIncomeExpenseGroups(
    entries: List<IncomeExpenseEntry>,
    groupBy: String
): List<ReportGroup> {
    val normalizedGroupBy = when (groupBy) {
        "monthly", "yearly" -> groupBy
        else -> "daily"
    }
    return entries.groupBy { entry ->
        when (normalizedGroupBy) {
            "monthly" -> entry.dateKey.take(7)
            "yearly" -> entry.dateKey.take(4)
            else -> entry.dateKey.take(10)
        }
    }.map { (key, list) ->
        ReportGroup(
            key = key,
            label = incomeExpenseGroupLabel(key, normalizedGroupBy),
            entries = list.sortedByDescending { it.date },
            incomeTotal = list.filter { it.isIncome }.sumOf { it.amount },
            expenseTotal = list.filter { !it.isIncome }.sumOf { it.amount },
            salaryTotal = list.filter { !it.isIncome && it.isSalary }.sumOf { it.amount }
        )
    }.sortedByDescending { it.key }
}

internal fun incomeExpenseGroupLabel(key: String, groupBy: String): String = when (groupBy) {
    "monthly" -> {
        val parts = key.split("-")
        val month = parts.getOrNull(1)?.toIntOrNull()
        if (parts.size == 2 && month != null && month in 1..12) "${arabicMonths[month]} ${parts[0]}" else key
    }
    "yearly" -> "$key م"
    else -> {
        val cal = Calendar.getInstance(
            java.util.TimeZone.getTimeZone(HotelTimeEngine.HOTEL_TIME_ZONE_ID),
            java.util.Locale.US
        )
        val parsed = HotelTimeEngine.parseDate(key + " 12:00:00")
        if (parsed == null) {
            key
        } else {
            cal.timeInMillis = parsed
            "${cal.get(Calendar.DAY_OF_MONTH)} ${arabicMonths[cal.get(Calendar.MONTH) + 1]} " +
                "${cal.get(Calendar.YEAR)} (${arabicDayNames[cal.get(Calendar.DAY_OF_WEEK)]})"
        }
    }
}

internal fun incomeExpenseGroupByLabel(groupBy: String): String = when (groupBy) {
    "monthly" -> "شهري"
    "yearly" -> "سنوي"
    else -> "يومي"
}

/**
 * CSV ملف كامل: ملخص مجمع بحسب الاختيار أولاً ثم القيود التفصيلية،
 * بريالات صحيحة وحقول مقتبسة وتاريخ اليوم الفندقي.
 */
internal fun buildIncomeExpenseCsv(state: IncomeExpenseReportUiState): String {
    fun field(value: String): String = "\"" + value.replace("\"", "\"\"") + "\""
    fun money(value: Double): String =
        BookingFinancials.wholeAmount(value).toLong().toString()
    val sb = StringBuilder("\uFEFF")
    sb.append("ملخص مجمع ${incomeExpenseGroupByLabel(state.groupBy)}\n")
    sb.append("الفترة,المفتاح,الدخل,المصروفات,الرواتب,الصافي,عدد القيود\n")
    buildIncomeExpenseGroups(state.entries, state.groupBy)
        .sortedBy { it.key }
        .forEach { group ->
            sb.append(
                listOf(
                    field(group.label), field(group.key), money(group.incomeTotal),
                    money(group.expenseTotal), money(group.salaryTotal),
                    money(group.net), group.count.toString()
                ).joinToString(",") + "\n"
            )
        }
    sb.append("\nالقيود التفصيلية\n")
    sb.append("النوع,التاريخ,الوصف,المبلغ,التصنيف\n")
    state.entries.sortedBy { it.date }.forEach { e ->
        val type = if (e.isIncome) "دخل" else "مصروف"
        val classification = when {
            e.isIncome -> "دفعة"
            e.isSalary -> "راتب"
            else -> e.revenueType
        }
        sb.append(
            listOf(
                field(type), field(e.dateKey.take(10)), field(e.description),
                money(e.amount), field(classification)
            ).joinToString(",") + "\n"
        )
    }
    sb.append("\nالملخص\n")
    sb.append("${field("إجمالي الدخل")},${money(state.incomeTotal)}\n")
    sb.append("${field("إجمالي المصروفات")},${money(state.expenseTotal)}\n")
    sb.append("${field("مصروفات الرواتب")},${money(state.salaryTotal)}\n")
    sb.append("${field("صافي الربح")},${money(state.net)}\n")
    return sb.toString()
}

@HiltViewModel
class IncomeExpenseReportViewModel @Inject constructor(
    private val paymentsRepository: PaymentsRepository,
    private val expensesRepository: ExpensesRepository,
    private val salaryWithdrawalsRepository: SalaryWithdrawalsRepository,
    private val bookingsRepository: BookingsRepository,
    private val debtsRepository: DebtsRepository,
    private val employeesRepository: EmployeesRepository,
    private val hotelDayClock: HotelDayClock? = null
) : ViewModel() {

    private val _state = MutableStateFlow(IncomeExpenseReportUiState())
    val state: StateFlow<IncomeExpenseReportUiState> = _state.asStateFlow()

    private var fetchJob: Job? = null
    private var regroupJob: Job? = null

    private companion object {
        const val TAG = "IncomeExpenseReport"
    }

    init {
        fetch()
        hotelDayClock.followReportRange(
            viewModelScope, { _state.value.range }
        ) { setRange(it) }
    }

    fun setRange(range: ReportDateRange) {
        _state.value = _state.value.copy(range = range)
        fetch()
    }

    fun setDetailedMode(detailed: Boolean) {
        _state.value = _state.value.copy(detailedMode = detailed)
    }

    fun setGroupBy(groupBy: String) {
        _state.value = _state.value.copy(groupBy = groupBy)
        // التجميع على قيود قد تكون كبيرة: خلفية لا Main، وإلغاء السابق.
        regroupJob?.cancel()
        regroupJob = viewModelScope.launch(Dispatchers.Default) { regroup() }
    }

    fun fetch() {
        // الجلب والتجميع المالي على خلفية لا Main؛ جلب جديد يلغي
        // السابق فلا تكتب نتيجة نطاق قديم فوق الأحدث.
        fetchJob?.cancel()
        fetchJob = viewModelScope.launch(Dispatchers.Default) {
            try {
                _state.value = _state.value.copy(
                    isLoading = true,
                    error = null,
                    isStale = _state.value.entries.isNotEmpty()
                )
                val range = _state.value.range

                val payments = paymentsRepository.listFilteredByHotelDay(
                    fromHotelDay = range.fromHotelDayKey,
                    toHotelDay = range.toHotelDayKey,
                    excludeVoided = true,
                    excludePendingBalance = true
                )
                val expenses = expensesRepository.listFilteredByHotelDay(
                    fromHotelDay = range.fromHotelDayKey,
                    toHotelDay = range.toHotelDayKey
                )
                val allBookings = bookingsRepository.getAll().firstOrNull() ?: emptyList()
                val debts = debtsRepository.getAll().firstOrNull() ?: emptyList()
                val employees = employeesRepository.getAll().firstOrNull() ?: emptyList()

                // الحجوزات بيوم دخولها الفندقي المحلول (المخزّن يغلب؛
                // دخول 01:00 صباحاً ليومه السابق) ضمن نطاق التقرير.
                val bookings = allBookings
                    .filter { it.deletedAt == null }
                    .filter { b ->
                        val day = HotelTimeEngine.resolvePaymentHotelDayKey(
                            b.hotelDayCheckin, b.checkinDate
                        ) ?: return@filter false
                        day >= range.fromHotelDayKey && day <= range.toHotelDayKey
                    }
                val activeEmployees = employees
                    .filter { it.deletedAt == null }
                    .filter { StatusUtils.isEmployeeActive(it.status) }
                val terminatedEmployees = employees
                    .filter { it.deletedAt == null }
                    .filter { StatusUtils.isEmployeeTerminated(it.status) }

                // نظير `_loadDirectWithdrawalRows` (Dart l.273-352): السحوبات
                // المباشرة بلا مصروف مقابل ضمن النطاق — نوعها سلفة/سحب راتب،
                // مع استبعاد الخصوم والمرايا عبر SalaryMirrorMatcher.
                val withdrawals = salaryWithdrawalsRepository.getAll().firstOrNull() ?: emptyList()
                val mirrorCandidates = expenses
                    .filter { it.deletedAt == null }
                    .filter { SalaryExpenseClassifier.isSalaryCashOut(it.expenseType) }
                    .map { SalaryMirrorMatcher.fromExpense(it) }
                val directWithdrawalEntries = withdrawals
                    .filter { it.deletedAt == null }
                    .filter { w ->
                        val key = HotelTimeEngine.resolveWithdrawalHotelDayKey(
                            w.hotelDayKey, w.withdrawDate
                        ) ?: return@filter false
                        key >= range.fromHotelDayKey && key <= range.toHotelDayKey
                    }
                    .filter { w ->
                        // الخصوم ليست تدفق نقدي (المرايا السالبة تُهمل).
                        if (w.amount <= 0) return@filter false
                        !SalaryMirrorMatcher.isMirrorOfReadExpense(
                            expenseUuid = w.expenseUuid,
                            withdrawalLocalUuid = w.localUuid,
                            expenseId = w.expenseId,
                            reason = w.reason,
                            amount = BookingFinancials.wholeAmount(w.amount),
                            hotelDayKey = w.hotelDayKey,
                            withdrawDate = HotelTimeEngine.formatIso(
                                HotelTimeEngine.withdrawalMillis(w.withdrawDate)
                            ),
                            employeeId = w.employeeId,
                            expenses = mirrorCandidates
                        )
                    }
                    .map { w ->
                        val dayKey = HotelTimeEngine.resolveWithdrawalHotelDayKey(
                            w.hotelDayKey, w.withdrawDate
                        ).orEmpty()
                        IncomeExpenseEntry(
                            date = HotelTimeEngine.withdrawalMillis(w.withdrawDate),
                            dateKey = dayKey,
                            isIncome = false,
                            description = w.description?.takeIf { it.isNotBlank() }
                                ?: "سحب مباشر من شاشة الموظفين",
                            amount = BookingFinancials.wholeAmount(w.amount),
                            roomNumber = "",
                            guestName = "",
                            paymentMethod = "",
                            revenueType = if (w.withdrawalType.contains("سلفة")) "سلفة" else "سحب راتب",
                            isSalary = true
                        )
                    }

                // Income entries: مفتاح اليوم الفندقي المحلول للدفعات — نظير
                // Dart l.148-186 (`resolvePaymentHotelDayKey`) فتُجمَّع دفعة
                // الصباح تحت يومها الفندقي لا تحت تاريخها التقويمي.
                // مسند محسوب موحّد فوق فلتر DAO: ملغاة بعلامة
                // voided_at/void_reason ورد مغادرة حجز نشط خارج الدخل.
                val countedPredicate = CountedPaymentPredicate(allBookings)
                val income = payments.filter { countedPredicate(it) }
                    .mapNotNull { p ->
                    val date = HotelTimeEngine.parseDate(p.paymentDate)
                        ?: HotelTimeEngine.parseDate(
                            (HotelTimeEngine.resolvePaymentHotelDayKey(p.hotelDayKey, p.paymentDate)
                                ?: p.paymentDate) + " 12:00:00"
                        )
                        ?: return@mapNotNull null
                    val dateKey = HotelTimeEngine.resolvePaymentHotelDayKey(p.hotelDayKey, p.paymentDate)
                        ?: p.paymentDate.take(10)
                    IncomeExpenseEntry(
                        date = date,
                        dateKey = dateKey,
                        isIncome = true,
                        description = if (!p.roomNumber.isNullOrBlank()) "دفعة من حجز رقم ${p.roomNumber}" else "دفعة من حجز",
                        amount = BookingFinancials.wholeAmount(p.amount),
                        roomNumber = p.roomNumber ?: "",
                        guestName = "",
                        paymentMethod = p.paymentMethod,
                        revenueType = p.revenueType,
                        isSalary = false
                    )
                }

                // ✅ إصلاح المعادلة (نظير Dart l.1296-1311): الخصوم تسويات
                // استحقاق بلا تدفق نقدي وتسديد السلفة سداد رصيد — لا تدخل
                // قائمة المصروفات النقدية إطلاقاً (فحص contains الشامل).
                val expenseEntries = expenses.mapNotNull { e ->
                    val type = e.expenseType.trim()
                    if (SalaryExpenseClassifier.isSalaryDeduction(type)) return@mapNotNull null
                    if (SalaryExpenseClassifier.isLoanRepayment(type)) return@mapNotNull null
                    // مصروف بمفتاح مخزّن صالح لا يسقط لتعذر تحليل تاريخه.
                    val date = HotelTimeEngine.parseDate(e.date)
                        ?: HotelTimeEngine.parseDate(
                            (HotelTimeEngine.resolvePaymentHotelDayKey(
                                e.hotelDayKey, e.date
                            ) ?: e.date) + " 12:00:00"
                        )
                        ?: return@mapNotNull null
                    IncomeExpenseEntry(
                        date = date,
                        dateKey = HotelTimeEngine.resolvePaymentHotelDayKey(e.hotelDayKey, e.date) ?: e.date.take(10),
                        isIncome = false,
                        description = e.description.ifBlank { e.expenseType },
                        amount = BookingFinancials.wholeAmount(e.amount),
                        roomNumber = "",
                        guestName = "",
                        paymentMethod = "",
                        revenueType = e.expenseType,
                        isSalary = isSalaryExpense(type)
                    )
                }

                val all = (income + expenseEntries + directWithdrawalEntries)
                    .sortedByDescending { it.date }
                val incomeTotal = income.sumOf { it.amount }
                val expenseTotal = (expenseEntries + directWithdrawalEntries).sumOf { it.amount }
                val salaryTotal = (expenseEntries + directWithdrawalEntries)
                    .filter { it.isSalary }.sumOf { it.amount }
                val unsettled = debts.filter { !it.isSettled }
                    .sumOf { BookingFinancials.wholeAmount(it.remainingAmount) }

                ensureActive()
                _state.value = _state.value.copy(
                    isLoading = false,
                    error = null,
                    isStale = false,
                    entries = all,
                    incomeTotal = incomeTotal,
                    expenseTotal = expenseTotal,
                    salaryTotal = salaryTotal,
                    net = incomeTotal - expenseTotal,
                    unsettledDebtsAmount = unsettled,
                    activeEmployees = activeEmployees.size,
                    terminatedEmployees = terminatedEmployees.size,
                    totalSalaryObligation = activeEmployees.sumOf { BookingFinancials.wholeAmount(it.basicSalary) },
                    bookingsInPeriod = bookings.size,
                    activeBookings = bookings.count { StatusUtils.isBookingActive(it.status) },
                    checkoutBookings = bookings.count { it.status == "checked_out" }
                )
                regroup()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                Log.w(TAG, "فشل تحميل تقرير الدخل والمصروفات", e)
                _state.value = _state.value.copy(
                    isLoading = false,
                    error = REPORT_LOAD_ERROR,
                    isStale = _state.value.entries.isNotEmpty()
                )
            }
        }
    }

    private fun regroup() {
        val current = _state.value
        val groups = buildIncomeExpenseGroups(current.entries, current.groupBy)
        // لا تكتب تجميع لقطة قديمة فوق قيود/تجميع أحدث وصل أثناء الحساب.
        _state.update { latest ->
            if (latest.entries === current.entries && latest.groupBy == current.groupBy) {
                latest.copy(groups = groups)
            } else {
                latest
            }
        }
    }

    /** تجميع متزامن للتصدير حتى لا يسبق PDF/CSV إعادة التجميع الخلفية. */
    fun groupsForExport(): List<ReportGroup> =
        buildIncomeExpenseGroups(_state.value.entries, _state.value.groupBy)

    fun buildCsv(): String = buildIncomeExpenseCsv(_state.value)

}
