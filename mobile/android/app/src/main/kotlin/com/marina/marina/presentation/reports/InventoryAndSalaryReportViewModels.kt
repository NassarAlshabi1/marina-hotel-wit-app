package com.marina.marina.presentation.reports

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.domain.model.InventoryItem
import com.marina.marina.domain.model.InventoryTransaction
import com.marina.marina.domain.model.SalaryWithdrawal
import com.marina.marina.domain.repository.EmployeesRepository
import com.marina.marina.domain.repository.InventoryRepository
import com.marina.marina.domain.repository.SalaryWithdrawalsRepository
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.BookingFinancials
import com.marina.marina.domain.util.HotelDayClock
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.SalaryMirrorMatcher
import com.marina.marina.domain.util.StatusUtils
import com.marina.marina.domain.model.Employee
import com.marina.marina.domain.repository.ExpensesRepository
import org.json.JSONObject
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.firstOrNull
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

// ---------------------------------------------------------------------------
// التقرير المخزني — port of `inventory_report_screen.dart`
// ---------------------------------------------------------------------------

data class InventoryReportRow(
    val item: InventoryItem,
    val totalIn: Double,
    val totalOut: Double,
    val totalAdjustment: Double,
    val movementCount: Int
) {
    val isLowStock: Boolean get() = item.minimumQuantity > 0 && item.currentQuantity <= item.minimumQuantity
}

data class InventoryReportUiState(
    val isLoading: Boolean = false,
    /** فشل آخر جلب — لا يُبتلع؛ أي صفوف سابقة موسومة قديمة ولا تُصدَّر. */
    val error: String? = null,
    val isStale: Boolean = false,
    val range: ReportDateRange = ReportDateRange.defaultHotelDay(),
    val categories: List<String> = emptyList(),
    val selectedCategory: String? = null,
    val rows: List<InventoryReportRow> = emptyList(),
    val totalIn: Double = 0.0,
    val totalOut: Double = 0.0,
    val totalAdjustment: Double = 0.0,
    val movementCount: Int = 0
) {
    /** التصدير فقط من جلب ناجح مطابق للنطاق الحالي. */
    val canExport: Boolean get() = !isLoading && error == null && !isStale
    val lowStockCount: Int get() = rows.count { it.isLowStock }
}

@HiltViewModel
class InventoryReportViewModel @Inject constructor(
    private val inventoryRepository: InventoryRepository,
    private val hotelDayClock: HotelDayClock? = null
) : ViewModel() {

    private val _state = MutableStateFlow(InventoryReportUiState())
    val state: StateFlow<InventoryReportUiState> = _state.asStateFlow()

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

    fun setCategory(category: String?) {
        _state.value = _state.value.copy(selectedCategory = category)
        fetch()
    }

    fun fetch() {
        // قراءة الجداول الكاملة وتجميع التقرير على Default لا Main.
        viewModelScope.launch(Dispatchers.Default) {
            try {
                _state.value = _state.value.copy(
                    isLoading = true,
                    error = null,
                    isStale = _state.value.rows.isNotEmpty()
                )
                val range = _state.value.range
                val items = inventoryRepository.getAllItems().firstOrNull() ?: emptyList()
                val filteredItems = items.filter {
                    _state.value.selectedCategory == null || it.category == _state.value.selectedCategory
                }
                val categories = items.mapNotNull { it.category?.takeIf { c -> c.isNotBlank() } }.distinct().sorted()

                val rows = filteredItems.map { item ->
                    val txs = inventoryRepository.getTransactionsForItem(item.id).firstOrNull() ?: emptyList()
                    val inRange = txs.filter { it.transactionTime in range.from..range.to }
                    InventoryReportRow(
                        item = item,
                        // نظير SQL Dart: `movement_type IN ('in','opening')` —
                        // الأرصدة الافتتاحية وارد ضمن النافذة.
                        totalIn = inRange
                            .filter { it.transactionType == "in" || it.transactionType == "opening" }
                            .sumOf { it.quantity },
                        totalOut = inRange.filter { it.transactionType == "out" }.sumOf { it.quantity },
                        totalAdjustment = inRange.filter { it.transactionType == "adjustment" }.sumOf { it.quantity },
                        movementCount = inRange.size
                    )
                }.sortedWith(
                    // Low-stock items float to top (Dart ORDER BY contract).
                    compareBy({ !it.isLowStock }, { it.item.name })
                )

                _state.value = _state.value.copy(
                    isLoading = false,
                    error = null,
                    isStale = false,
                    categories = categories,
                    rows = rows,
                    totalIn = rows.sumOf { it.totalIn },
                    totalOut = rows.sumOf { it.totalOut },
                    totalAdjustment = rows.sumOf { it.totalAdjustment },
                    movementCount = rows.sumOf { it.movementCount }
                )
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.value = _state.value.copy(
                    isLoading = false,
                    error = REPORT_LOAD_ERROR,
                    isStale = _state.value.rows.isNotEmpty()
                )
            }
        }
    }
}

// ---------------------------------------------------------------------------
// تقرير سحبيات الرواتب — port of `salary_withdrawals_report_screen.dart`
// ---------------------------------------------------------------------------

data class SalaryWithdrawalRow(
    val withdrawal: SalaryWithdrawal,
    /** الموظف المحلول من القائمة الكاملة (نشِطاً كانت أو محذوفاً ناعمياً). */
    val employee: Employee?,
    val employeeName: String,
    val employeeUuid: String?
) {
    val isDeduction: Boolean
        get() = withdrawal.withdrawalType.contains("خصم") ||
            withdrawal.withdrawalType.contains("deduction")

    /** نظير `_employeeDisplayName`: المحذوف ناعمياً يُميَّز صراحة. */
    val employeeDisplayName: String
        get() {
            employee?.let {
                return if (it.deletedAt == null) it.name else "${it.name} (محذوف)"
            }
            return employeeName.ifBlank { "غير محدد" }
        }

    /** وقت الإنشاء الفعلي من createdAt (epoch ثوانٍ) — إن وُجد. */
    val createdAtMillis: Long?
        get() = withdrawal.createdAt.takeIf { it > 0 }?.let { it * 1000L }

    /** سطر الإسناد: اسم المنفّذ → جهاز الكاتب → تلميح الساعة المتجهية. */
    val attribution: String?
        get() {
            recorderName()?.let { return it }
            deviceId()?.let { return it }
            return deviceHint()
        }

    private fun recorderName(): String? =
        withdrawal.recorderName?.trim()?.takeIf { it.isNotEmpty() }

    private fun deviceId(): String? =
        withdrawal.deviceId.trim().takeIf { it.isNotEmpty() }

    /** نظير `deviceHintFromVectorClock`: أول مفتاح في الساعة المتجهية. */
    private fun deviceHint(): String? {
        val raw = withdrawal.vectorClock.trim()
        if (raw.isEmpty() || raw == "{}") return null
        return try {
            val decoded = JSONObject(raw)
            if (decoded.length() == 0) return null
            var id = decoded.keys().next().toString()
            if (id.startsWith("marina_")) id = id.substring(7)
            if (id.isEmpty()) return null
            val lastUnderscore = id.lastIndexOf('_')
            if (lastUnderscore <= 0 || lastUnderscore == id.length - 1) {
                id
            } else {
                "${id.substring(0, lastUnderscore)} (${id.substring(lastUnderscore + 1)})"
            }
        } catch (_: Exception) {
            null
        }
    }
}

data class SalaryWithdrawalGroup(
    /** مفتاح التجميع الثابت: UUID الموظف أو legacy:<id> للتاريخية بلا UUID. */
    val employeeKey: String,
    val employeeName: String,
    val rows: List<SalaryWithdrawalRow>,
    val totalAmount: Double,
    val txCount: Int
)

/** خيار القائمة المنسدلة — النشطون فقط للعرض (نظير `activeEmployeesForPicker`). */
data class SalaryEmployeeOption(
    val uuid: String?,
    val id: Long,
    val name: String,
    val active: Boolean
)

data class SalaryReportUiState(
    val isLoading: Boolean = false,
    /** فشل آخر جلب — لا يُبتلع؛ أي صفوف سابقة موسومة قديمة ولا تُصدَّر. */
    val error: String? = null,
    val isStale: Boolean = false,
    val range: ReportDateRange = ReportDateRange.defaultHotelDay(),
    val employeeOptions: List<SalaryEmployeeOption> = emptyList(),
    val selectedEmployeeUuid: String? = null,
    val rows: List<SalaryWithdrawalRow> = emptyList(),
    val groups: List<SalaryWithdrawalGroup> = emptyList(),
    val totalAmount: Double = 0.0
) {
    /** التصدير فقط من جلب ناجح مطابق للنطاق الحالي. */
    val canExport: Boolean get() = !isLoading && error == null && !isStale
    val selectedEmployeeName: String?
        get() = employeeOptions.find { it.uuid == selectedEmployeeUuid }?.name
}

/**
 * دمج سحوبات المرآة المكررة لنفس مصروف راتب واحد في سحبة تمثيلية واحدة
 * (الأحدث تحديثاً) — port 1:1 من `dedupeMirrorDuplicates`
 * (salary_withdrawals_report_screen.dart l.119-202، فرع
 * `refactor/performance-fixes-v2`). قراءة فقط — بلا كتابة في قاعدة البيانات.
 */
internal fun dedupeMirrorDuplicates(
    withdrawals: List<SalaryWithdrawal>,
    expenses: List<SalaryMirrorMatcher.MirrorExpenseCandidate>
): List<SalaryWithdrawal> {
    fun isNewer(a: SalaryWithdrawal, b: SalaryWithdrawal): Boolean =
        if (a.updatedAt != b.updatedAt) a.updatedAt > b.updatedAt else a.id > b.id

    fun groupKey(sw: SalaryWithdrawal): String {
        val day = HotelTimeEngine.resolveWithdrawalHotelDayKey(
            sw.hotelDayKey, sw.withdrawDate
        ).orEmpty()
        val family = if (sw.amount >= 0) "cash" else "deduction"
        val employeeKey = sw.employeeUuid?.trim()?.lowercase().orEmpty()
        val stableOrLegacyKey = if (employeeKey.isNotEmpty()) "uuid:$employeeKey"
        else "legacy-id:${sw.employeeId}"
        return "$stableOrLegacyKey|$day|$family"
    }

    val kept = mutableListOf<SalaryWithdrawal>()
    val anchored = mutableMapOf<Long, SalaryWithdrawal>() // expenseId -> أحدث سحبة
    val orphansByGroup = linkedMapOf<String, MutableList<SalaryWithdrawal>>()

    for (sw in withdrawals.filter { it.deletedAt == null }) {
        val resolvedId = SalaryMirrorMatcher.resolveLinkedExpenseId(
            expenseUuid = sw.expenseUuid,
            expenseId = sw.expenseId,
            reason = sw.reason,
            expenses = expenses
        )
        if (resolvedId != null) {
            val current = anchored[resolvedId]
            if (current == null || isNewer(sw, current)) anchored[resolvedId] = sw
            continue
        }
        val hasMarker = SalaryMirrorMatcher.hasMirrorMarker(sw.expenseId, sw.reason)
        if (!hasMarker) {
            kept.add(sw) // سحوبة مباشرة/تاريخية — تبقى كما هي
            continue
        }
        orphansByGroup.getOrPut(groupKey(sw)) { mutableListOf() }.add(sw)
    }

    kept.addAll(anchored.values)

    // مجموعات المُرسّاة (موظف+يوم+عائلة) — لحسم تبنّي اليتامى.
    val anchoredGroupCounts = mutableMapOf<String, Int>()
    for (sw in anchored.values) {
        anchoredGroupCounts[groupKey(sw)] = (anchoredGroupCounts[groupKey(sw)] ?: 0) + 1
    }

    for ((key, orphans) in orphansByGroup) {
        when (anchoredGroupCounts[key] ?: 0) {
            1 -> {
                // مصروف واحد بالضبط مُرسّى لنفس المفتاح — كل اليتامى هنا
                // مكررون له (القيمة معروضة أصلاً من جدول expenses).
            }
            0 -> {
                if (orphans.size > 1) {
                    // نفس مصروف الراتب عُدّل أكثر من قبل أي مزامنة — الأحدث فقط.
                    val newest = orphans.reduce { a, b -> if (isNewer(b, a)) b else a }
                    kept.add(newest)
                } else {
                    kept.addAll(orphans)
                }
            }
            else -> kept.addAll(orphans) // غامض — لا نُخفي سحبة حقيقية
        }
    }
    return kept
}

@HiltViewModel
class SalaryReportViewModel @Inject constructor(
    private val salaryWithdrawalsRepository: SalaryWithdrawalsRepository,
    private val expensesRepository: ExpensesRepository,
    private val employeesRepository: EmployeesRepository,
    private val hotelDayClock: HotelDayClock? = null
) : ViewModel() {

    private val _state = MutableStateFlow(SalaryReportUiState())
    val state: StateFlow<SalaryReportUiState> = _state.asStateFlow()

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

    fun setEmployee(uuid: String?) {
        _state.value = _state.value.copy(selectedEmployeeUuid = uuid)
        fetch()
    }

    fun fetch() {
        // قراءة الجداول الكاملة وتجميع التقرير على Default لا Main.
        viewModelScope.launch(Dispatchers.Default) {
            try {
                _state.value = _state.value.copy(
                    isLoading = true,
                    error = null,
                    isStale = _state.value.rows.isNotEmpty()
                )
                val range = _state.value.range
                // كل الموظفين (بما فيهم المحذوفون ناعمياً) لحلّ الأسماء التاريخية.
                val allEmployees = (employeesRepository.getAll().firstOrNull() ?: emptyList())
                    .sortedBy { it.name }
                // نظير `activeEmployeesForPicker`: النشطون فقط في القائمة،
                // وتُصفّر العلامة إن لم يعد الموظف نشطاً.
                val picker = allEmployees
                    .filter { it.deletedAt == null && StatusUtils.isEmployeeActive(it.status) }
                val selected = _state.value.selectedEmployeeUuid
                val selectedStillActive = selected == null ||
                    picker.any { uuidComparable(it.localUuid) == uuidComparable(selected) }
                if (!selectedStillActive) _state.value = _state.value.copy(selectedEmployeeUuid = null)

                val rawWithdrawals = salaryWithdrawalsRepository.getAll().firstOrNull() ?: emptyList()

                // مرشحو المطابقة: مصروفات النطاق المقروءة — نظير Dart.
                val rangeExpenses = expensesRepository.listFilteredByHotelDay(
                    fromHotelDay = range.fromHotelDayKey,
                    toHotelDay = range.toHotelDayKey
                )
                val expenseCandidates = rangeExpenses
                    .filter { it.deletedAt == null }
                    .map { SalaryMirrorMatcher.fromExpense(it) }

                val withdrawals = dedupeMirrorDuplicates(rawWithdrawals, expenseCandidates)

                // خرائط الحل: UUID أولاً ثم id للتاريخية — نظير Dart.
                val employeeByUuid = mutableMapOf<String, Employee>()
                val employeeById = mutableMapOf<Long, Employee>()
                for (emp in allEmployees) {
                    val uuid = emp.localUuid.trim().lowercase()
                    if (uuid.isNotEmpty()) employeeByUuid[uuid] = emp
                    employeeById[emp.id] = emp
                }

                val rows = withdrawals
                    .filter { w ->
                        // فلترة بهوية الموظف الثابتة (UUID) — نظير Dart
                        // l.346-349: employeeId المحلي لا يُستخدم للفلترة.
                        val sel = _state.value.selectedEmployeeUuid
                        sel == null || uuidComparable(w.employeeUuid.orEmpty()) == uuidComparable(sel)
                    }
                    .filter { w ->
                        val key = HotelTimeEngine.resolveWithdrawalHotelDayKey(
                            w.hotelDayKey, w.withdrawDate
                        ) ?: return@filter false
                        key >= range.fromHotelDayKey && key <= range.toHotelDayKey
                    }
                    .map { w ->
                        val employeeUuid = w.employeeUuid?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }
                        val employee = employeeUuid?.let { employeeByUuid[it] }
                            ?: employeeById[w.employeeId]
                        SalaryWithdrawalRow(
                            withdrawal = w,
                            employee = employee,
                            employeeName = employee?.name ?: w.employeeName,
                            employeeUuid = employeeUuid
                        )
                    }
                    .sortedWith(
                        // التاريخ الأحدث ثم وقت الإنشاء الفعلي الأحدث (Dart l.450-456).
                        compareByDescending<SalaryWithdrawalRow> { it.withdrawal.withdrawDate }
                            .thenByDescending { it.createdAtMillis ?: 0L }
                    )

                val groups = rows.groupBy { row ->
                    // مفتاح ثابت عبر الأجهزة — legacy-namespaced للتاريخية.
                    row.employeeUuid?.takeIf { it.isNotEmpty() }
                        ?: "legacy:${row.employee?.id ?: row.withdrawal.id}"
                }.map { (key, list) ->
                    SalaryWithdrawalGroup(
                        employeeKey = key,
                        employeeName = list.firstOrNull()?.employeeDisplayName ?: "غير محدد",
                        rows = list,
                        totalAmount = list.sumOf { BookingFinancials.wholeAmount(it.withdrawal.amount) },
                        txCount = list.size
                    )
                }.sortedByDescending { g -> g.rows.maxOfOrNull { it.withdrawal.withdrawDate } ?: 0L }

                _state.value = _state.value.copy(
                    isLoading = false,
                    error = null,
                    isStale = false,
                    employeeOptions = picker.map {
                        SalaryEmployeeOption(
                            uuid = it.localUuid.takeIf { u -> u.isNotBlank() },
                            id = it.id,
                            name = it.name,
                            active = true
                        )
                    },
                    rows = rows,
                    groups = groups,
                    totalAmount = rows.sumOf { BookingFinancials.wholeAmount(it.withdrawal.amount) }
                )
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.value = _state.value.copy(
                    isLoading = false,
                    error = REPORT_LOAD_ERROR,
                    isStale = _state.value.rows.isNotEmpty()
                )
            }
        }
    }
}

private fun uuidComparable(value: String): String =
    value.trim().replace("-", "").lowercase()
