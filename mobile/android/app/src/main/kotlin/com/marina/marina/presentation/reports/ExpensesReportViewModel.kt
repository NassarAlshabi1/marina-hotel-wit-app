package com.marina.marina.presentation.reports

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.domain.model.Expense
import com.marina.marina.domain.model.SalaryWithdrawal
import com.marina.marina.domain.repository.EmployeesRepository
import com.marina.marina.domain.repository.ExpensesRepository
import com.marina.marina.domain.repository.SalaryWithdrawalsRepository
import com.marina.marina.domain.util.BookingFinancials
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.ExpenseSearchMatcher
import com.marina.marina.domain.util.HotelDayClock
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.SalaryExpenseClassifier
import com.marina.marina.domain.util.SalaryMirrorMatcher
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.firstOrNull
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

/** Salary mirrors are suppressed only through an explicit, unique source UUID. */
data class ExpenseReportRow(
    val date: String,
    val displayDate: String,
    val type: String,
    val description: String,
    val amount: Double,
    val employeeId: Long?,
    val employeeName: String?,
    val isSalaryWithdrawal: Boolean,
    /** سحب بعلامة مرآة لم تُحل — يُحصى للتنبيه ضمن النتائج المعروضة فقط. */
    val hasUnresolvedMirror: Boolean = false
)

data class ExpenseTypeGroup(
    val type: String,
    val rows: List<ExpenseReportRow>,
    val subtotal: Double
)

data class ExpensesReportUiState(
    val isLoading: Boolean = false,
    /** فشل آخر جلب — لا يُبتلع؛ أي صفوف سابقة موسومة قديمة ولا تُصدَّر. */
    val error: String? = null,
    val isStale: Boolean = false,
    val range: ReportDateRange = ReportDateRange.defaultHotelDay(),
    val availableTypes: List<String> = emptyList(),
    val selectedType: String? = null, // null = الكل
    /** نص البحث الحالي — [groups] والمجاميع نتائجه بعد فلاتر النطاق/النوع. */
    val searchQuery: String = "",
    val groups: List<ExpenseTypeGroup> = emptyList(),
    val totalAmount: Double = 0.0,
    val salaryTotal: Double = 0.0,
    val unresolvedMirrorCount: Int = 0,
    val salaryCount: Int = 0
) {
    /** التصدير فقط من جلب ناجح مطابق للنطاق الحالي. */
    val canExport: Boolean get() = !isLoading && error == null && !isStale
    val operationalTotal: Double get() = totalAmount - salaryTotal
    val operationalCount: Int get() = groups.sumOf { it.rows.size } - salaryCount
}

private val salaryTypes = setOf(
    "رواتب", "سحب راتب", "سحب من الراتب", "سلفة",
    "خصم راتب", "خصم من الراتب", "خصم", "غياب"
)
private val cashSalaryTypes = setOf("رواتب", "سحب راتب", "سحب من الراتب", "سلفة")

private fun isSalaryType(type: String?): Boolean =
    type != null &&
        (SalaryExpenseClassifier.isSalaryRelated(type) || type.trim() in salaryTypes)

private fun uuidComparable(value: String): String = value.trim().replace("-", "").lowercase()

/** نتيجة بحث التقرير: المجموعات المعروضة ومجاميعها من الصفوف نفسها. */
internal data class ExpensesReportSearchResult(
    val groups: List<ExpenseTypeGroup>,
    val totalAmount: Double,
    val salaryTotal: Double,
    val salaryCount: Int,
    val unresolvedMirrorCount: Int
)

/**
 * بحث تقرير المصروفات فوق نتيجة فلاتر النطاق/النوع: تطبيع عربي وكلمات
 * AND والمبلغ عبر [ExpenseSearchMatcher]، ويشمل اسم الموظف المعروض
 * وسحوبات الرواتب المولّدة. المجاميع تُحسب من الصفوف المطابقة فقط،
 * فالمعروض والمصدَّر (PDF يقرأ الحالة نفسها) متطابقان دائماً.
 */
internal fun searchExpensesReport(
    groups: List<ExpenseTypeGroup>,
    query: String
): ExpensesReportSearchResult {
    val filtered = groups.mapNotNull { group ->
        val rows = group.rows.filter { row ->
            ExpenseSearchMatcher.matchesFields(
                description = row.description,
                type = row.type,
                amount = row.amount,
                date = row.date,
                hotelDayKey = row.displayDate,
                extraText = row.employeeName.orEmpty(),
                query = query
            )
        }
        if (rows.isEmpty()) null
        else ExpenseTypeGroup(group.type, rows, rows.sumOf { it.amount })
    }.sortedByDescending { it.subtotal }
    val allRows = filtered.flatMap { it.rows }
    val salaryRows = allRows.filter { cashSalaryTypes.contains(it.type.trim()) }
    return ExpensesReportSearchResult(
        groups = filtered,
        totalAmount = allRows.sumOf { it.amount },
        salaryTotal = salaryRows.sumOf { it.amount },
        salaryCount = salaryRows.size,
        unresolvedMirrorCount = allRows.count { it.hasUnresolvedMirror }
    )
}

/**
 * ترشيح مصروفات لغرض المطابقة — نظير `expenseCandidates` في Dart:
 * المرشحون هم مصروفات الرواتب النقدية (سحب/سلفة) ضمن النطاق المقروء.
 */
internal fun mirrorCandidates(expenses: List<Expense>): List<SalaryMirrorMatcher.MirrorExpenseCandidate> =
    expenses.filter { it.deletedAt == null }
        .filter { SalaryExpenseClassifier.isSalaryCashOut(it.expenseType) }
        .map { SalaryMirrorMatcher.fromExpense(it) }

/**
 * نظير استدعاء `SalaryMirrorMatcher.isMirrorOfReadExpense` في Dart
 * (expenses_report_screen.dart l.429-451): مطابقة المرآة عبر
 * expenseUuid / الختم العكسي / expense_id / exp_N / مطابقة حتمية.
 */
internal fun isMirrorOfReadExpense(
    withdrawal: SalaryWithdrawal,
    candidates: List<SalaryMirrorMatcher.MirrorExpenseCandidate>
): Boolean = SalaryMirrorMatcher.isMirrorOfReadExpense(
    expenseUuid = withdrawal.expenseUuid,
    withdrawalLocalUuid = withdrawal.localUuid,
    expenseId = withdrawal.expenseId,
    reason = withdrawal.reason,
    amount = withdrawal.amount,
    hotelDayKey = withdrawal.hotelDayKey,
    withdrawDate = HotelTimeEngine.formatIso(
        HotelTimeEngine.withdrawalMillis(withdrawal.withdrawDate)
    ),
    employeeId = withdrawal.employeeId,
    expenses = candidates
)

@HiltViewModel
class ExpensesReportViewModel @Inject constructor(
    private val expensesRepository: ExpensesRepository,
    private val salaryWithdrawalsRepository: SalaryWithdrawalsRepository,
    private val employeesRepository: EmployeesRepository,
    private val hotelDayClock: HotelDayClock? = null
) : ViewModel() {

    private val _state = MutableStateFlow(ExpensesReportUiState())
    val state: StateFlow<ExpensesReportUiState> = _state.asStateFlow()

    /**
     * آخر نتيجة جلب ناجحة قبل البحث (بعد فلاتر النطاق/النوع). البحث
     * يُطبَّق عليها محلياً فوراً بلا إعادة جلب، واكتمال جلب جديد يطبّق
     * نص البحث الحالي عليها — القفل يمنع سباق كتابة/اكتمال جلب.
     */
    private var unfilteredGroups: List<ExpenseTypeGroup> = emptyList()
    private val searchLock = Any()

    init {
        fetch()
        hotelDayClock.followReportRange(
            viewModelScope, { _state.value.range }
        ) { setRange(it) }
    }

    fun setSearchQuery(query: String) {
        val normalized = CurrencyFormatter.forceEnglishDigits(query)
        synchronized(searchLock) {
            val result = searchExpensesReport(unfilteredGroups, normalized)
            _state.value = _state.value.copy(
                searchQuery = normalized,
                groups = result.groups,
                totalAmount = result.totalAmount,
                salaryTotal = result.salaryTotal,
                salaryCount = result.salaryCount,
                unresolvedMirrorCount = result.unresolvedMirrorCount
            )
        }
    }

    fun setRange(range: ReportDateRange) {
        _state.value = _state.value.copy(range = range)
        fetch()
    }

    fun setType(type: String?) {
        _state.value = _state.value.copy(selectedType = type)
        fetch()
    }

    fun fetch() {
        // قراءة الجداول الكاملة وتجميع التقرير على Default لا Main
        // (نظير IncomeExpenseReportViewModel)؛ StateFlow آمن عبر الخيوط.
        viewModelScope.launch(Dispatchers.Default) {
            try {
                _state.value = _state.value.copy(
                    isLoading = true,
                    error = null,
                    isStale = _state.value.groups.isNotEmpty()
                )
                val range = _state.value.range
                val selectedType = _state.value.selectedType

                val expenses = expensesRepository.listFilteredByHotelDay(
                    fromHotelDay = range.fromHotelDayKey,
                    toHotelDay = range.toHotelDayKey,
                    expenseType = selectedType
                )
                val employees = employeesRepository.getAll().firstOrNull() ?: emptyList()
                fun employeeForLink(employeeUuid: String?, employeeId: Long?) =
                    employeeUuid?.trim()?.takeIf { it.isNotEmpty() }?.let { uuid ->
                        employees.find { uuidComparable(it.localUuid) == uuidComparable(uuid) }
                    } ?: if (employeeUuid.isNullOrBlank()) {
                        employees.find { it.id == employeeId }
                    } else {
                        null
                    }

                // Distinct types for the dropdown — 'سحب راتب' filtered out (Dart l.164-169).
                val allTypes = expensesRepository.getAllOnce()
                    .map { it.expenseType }
                    .distinct()
                    .filter { it.isNotBlank() && it != "سحب راتب" }
                    .sorted()

                // ------------------------------------------------------------------
                // Explicit source links only; unverified rows remain visible.
                // ------------------------------------------------------------------
                val rows = mutableListOf<ExpenseReportRow>()
                val showSalary = selectedType == null || isSalaryType(selectedType)

                // ✅ إصلاح المعادلة (نظير Dart l.394-397): الخصوم تسويات
                // استحقاق بلا تدفق نقدي وتسديد السلفة سداد رصيد — لا تدخل
                // في مصروفات الصندوق إطلاقاً.
                expenses.forEach { e ->
                    if (SalaryExpenseClassifier.isSalaryDeduction(e.expenseType) ||
                        SalaryExpenseClassifier.isLoanRepayment(e.expenseType)
                    ) {
                        return@forEach
                    }
                    val employee = employeeForLink(e.employeeUuid, e.relatedId)
                    rows.add(
                        ExpenseReportRow(
                            date = e.date,
                            displayDate = HotelTimeEngine.resolvePaymentHotelDayKey(e.hotelDayKey, e.date)
                                ?: e.date.take(10),
                            type = e.expenseType,
                            description = e.description,
                            amount = BookingFinancials.wholeAmount(e.amount),
                            employeeId = employee?.id,
                            employeeName = employee?.name,
                            isSalaryWithdrawal = false
                        )
                    )
                }

                if (showSalary) {
                    val withdrawals = (salaryWithdrawalsRepository.getAll().firstOrNull() ?: emptyList())
                        .filter { it.deletedAt == null }
                    val rangeFrom = range.fromHotelDayKey
                    val rangeTo = range.toHotelDayKey
                    // نظير `expenseCandidates` في Dart: مرشحو المطابقة هم
                    // مصروفات الرواتب النقدية المقروءة (بما فيها خارج النطاق؟
                    // لا — نفس القائمة المقروءة بالنطاق كما في Dart).
                    val candidates = mirrorCandidates(expenses)
                    withdrawals.filter { w ->
                        val key = HotelTimeEngine.resolveWithdrawalHotelDayKey(
                            w.hotelDayKey, w.withdrawDate
                        ) ?: return@filter false
                        key >= rangeFrom && key <= rangeTo
                    }.forEach { w ->
                        // ✅ dedup موحّد عبر SalaryMirrorMatcher (نظير Dart
                        // l.429-451): expenseUuid / الختم العكس / expense_id /
                        // exp_N / مطابقة حتمية — مع حارس direct_withdrawal_.
                        val isMirror = isMirrorOfReadExpense(w, candidates)
                        if (isMirror) return@forEach

                        val isDeductionWithdrawal =
                            SalaryExpenseClassifier.isSalaryDeduction(w.withdrawalType) ||
                                w.withdrawalType.contains("deduction")

                        // ✅ إصلاح المعادلة (نظير Dart l.468-470): مرايا الخصوم
                        // تسويات استحقاق بلا تدفق نقدي والمبالغ غير الموجبة
                        // ليست خرجاً نقدياً — تُستبعد من التقرير النقدي.
                        if (isDeductionWithdrawal || w.amount <= 0) {
                            return@forEach
                        }

                        // ✅ (نظير Dart l.472-474): السلفة تُعرض بنوعها الصحيح.
                        val displayType = if (SalaryExpenseClassifier.isAdvanceWithdrawal(w.withdrawalType)) {
                            "سلفة"
                        } else {
                            "سحب راتب"
                        }
                        // فلتر نوع بعينه لا يسرّب النوع الآخر: اختيار
                        // «سلفة» لا يعرض سحوبات راتب والعكس.
                        if (selectedType != null && displayType != selectedType.trim()) {
                            return@forEach
                        }

                        // علامة مرآة لم تحل (رابط أجنبي/يتيم) — تُعلَّم على
                        // الصف وتُحصى للتنبيه ضمن نتائج البحث المعروضة فقط.
                        val hasUnresolvedMirror =
                            SalaryMirrorMatcher.hasMirrorMarker(w.expenseId, w.reason)

                        val employee = employeeForLink(w.employeeUuid, w.employeeId)
                        // نظير Dart l.477-486: reason يُخفى إن كان exp_N.
                        val descParts = mutableListOf<String>()
                        val reasonText = w.reason?.trim().orEmpty()
                        if (reasonText.isNotEmpty() && !reasonText.startsWith("exp_")) {
                            descParts.add(reasonText)
                        }
                        w.description?.trim()?.takeIf { it.isNotEmpty() }?.let { descParts.add(it) }
                        rows.add(
                            ExpenseReportRow(
                                date = "",
                                displayDate = HotelTimeEngine.resolveWithdrawalHotelDayKey(
                                    w.hotelDayKey, w.withdrawDate
                                ) ?: "",
                                type = displayType,
                                description = descParts.joinToString(" — "),
                                amount = BookingFinancials.wholeAmount(w.amount),
                                employeeId = employee?.id,
                                employeeName = employee?.name ?: w.employeeName.ifBlank { null },
                                isSalaryWithdrawal = true,
                                hasUnresolvedMirror = hasUnresolvedMirror
                            )
                        )
                    }
                }

                // Sort newest first (Dart l.528).
                val sorted = rows.sortedByDescending { it.displayDate }

                // Group by type; groups ordered by subtotal descending (Dart l.205-220).
                val grouped = sorted.groupBy { it.type }
                    .map { (type, list) -> ExpenseTypeGroup(type, list, list.sumOf { it.amount }) }
                    .sortedByDescending { it.subtotal }

                // البحث الحالي يُطبَّق على نتيجة الجلب الجديدة داخل القفل
                // نفسه الذي تكتب فيه setSearchQuery — لا حالة وسيطة يعرض
                // فيها النص بحثاً والمجموعات نتيجة بحث سابق.
                synchronized(searchLock) {
                    unfilteredGroups = grouped
                    val result = searchExpensesReport(grouped, _state.value.searchQuery)
                    _state.value = _state.value.copy(
                        isLoading = false,
                        error = null,
                        isStale = false,
                        availableTypes = allTypes,
                        groups = result.groups,
                        totalAmount = result.totalAmount,
                        salaryTotal = result.salaryTotal,
                        salaryCount = result.salaryCount,
                        unresolvedMirrorCount = result.unresolvedMirrorCount
                    )
                }
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                _state.value = _state.value.copy(
                    isLoading = false,
                    error = REPORT_LOAD_ERROR,
                    isStale = _state.value.groups.isNotEmpty()
                )
            }
        }
    }
}
