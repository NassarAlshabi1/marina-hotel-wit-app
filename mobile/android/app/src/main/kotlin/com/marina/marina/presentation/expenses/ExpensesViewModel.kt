package com.marina.marina.presentation.expenses

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.model.Employee
import com.marina.marina.domain.model.Expense
import com.marina.marina.domain.repository.EmployeesRepository
import com.marina.marina.domain.repository.CustomListsRepository
import com.marina.marina.domain.repository.ExpensesRepository
import com.marina.marina.domain.model.SalaryWithdrawal
import com.marina.marina.domain.repository.SalaryWithdrawalsRepository
import com.marina.marina.domain.session.UserSessionManager
import com.marina.marina.domain.util.HotelDayClock
import com.marina.marina.domain.util.HotelDayCommitGuard
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.StatusUtils
import com.marina.marina.presentation.common.UiEventQueue
import com.marina.marina.presentation.reports.ReportDateRange
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.FlowPreview
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.catch
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.debounce
import kotlinx.coroutines.flow.flatMapLatest
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.launchIn
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import androidx.lifecycle.SavedStateHandle
import com.marina.marina.presentation.common.PendingRecordUuid

data class ExpensesMessage(val text: String, val isError: Boolean = false)

/**
 * Expenses screen state — mirrors the Dart screen behaviour in
 * `expenses_list.dart`: hotel-day range query through the repository
 * (l.249-287), dynamic type filter minus سلفة (l.99-105), debounced search
 * (l.436-444), permission gates (l.111, 692-693) and Arabic feedback
 * strings (l.870, 884, 1389).
 */
data class ExpensesUiState(
    val isLoading: Boolean = false,
    /** Result of the current listFilteredByHotelDay query (Dart _expensesStream). */
    val expenses: List<Expense> = emptyList(),
    /** أنواع المصروفات المخصصة النشطة من الإعدادات (custom_list_items). */
    val customExpenseTypes: List<String> = emptyList(),
    /** Active employees — the dialog dropdown source (Dart availableEmployees). */
    val employees: List<Employee> = emptyList(),
    val searchQuery: String = "",
    /** Dart _selectedFilterType — null = كل الأنواع. */
    val selectedType: String? = null,
    /** Manual range; its hotel-day keys are the contract keys (14:01/14:00). */
    val range: ReportDateRange = ReportDateRange.defaultHotelDay(),
    /** Dart _filterActive — false = the current hotel day only. */
    val filterActive: Boolean = false,
    val canCreate: Boolean = false,
    val canUpdate: Boolean = false,
    val canDelete: Boolean = false,
    /** سلفة/سحب موظف (مصروف «رواتب») بمفتاح employees.withdraw أو المدير. */
    val canWithdrawEmployee: Boolean = false,
    /** خطأ تحميل دائم في جسم الشاشة، لا حدث Snackbar عابر. */
    val loadError: String? = null,
    val events: UiEventQueue<ExpensesMessage> = UiEventQueue()
) {
    /**
     * Dart _expenseTypes (l.99-105): the dynamic catalog minus سلفة (its
     * amounts also appear as خصم installments, so showing it duplicates
     * rows). Kotlin parity: the default catalog union with every type
     * already present in data (the legacy/custom-type protection).
     *
     * «سحب راتب» ملغاة من القائمة المنسدلة بقرار المالك: هي نوع التخزين
     * التاريخي لعملية «سحب من الراتب» داخل «رواتب»، فلا تظهر خيارًا
     * مستقلًا في قائمة النوع/الفلتر. المصروفات التاريخية بهذا النوع
     * تبقى في القائمة والإجمالي كما هي، وتعديلها يفتحها «رواتب» +
     * «سحب من الراتب» عبر isSalaryAction/mapExpenseTypeToSalaryAction.
     */
    val typeOptions: List<String>
        get() = (kDefaultExpenseTypes.filter { it != SALARY_ADVANCE_ACTION } +
            // الأنواع المخصصة من الإعدادات تظهر في الفلتر والحوار حتى
            // لو لم يوجد أي مصروف بها اليوم (نظير customListNamesProvider
            // في Dart)؛ وأنواع البيانات القائمة تبقى حمايةً للقديم.
            customExpenseTypes +
            expenses.map { it.expenseType })
            .map { it.trim() }
            .filter { it.isNotEmpty() && it != "سحب راتب" && it != SALARY_ADVANCE_ACTION }
            .distinct()

    /**
     * Dart dedup (l.941-967): multi-device sync can deliver the same person
     * under different autoIncrement ids, so dedup by localUuid first, then
     * by name as the fallback for blank/legacy uuid rows.
     */
    val availableEmployees: List<Employee>
        get() {
            val seenUuids = HashSet<String>()
            val seenNames = HashSet<String>()
            // قائمة «اسم الموظف» في مصروفات الرواتب للنشطين فقط —
            // المنتهية خدمتهم لا يظهرون فيها (قرار المالك). التصفية
            // قبل إزالة التكرار حتى لا يحجب منتهٍ بنفس الاسم نشطًا.
            return employees
                .filter { it.deletedAt == null && StatusUtils.isEmployeeActive(it.status) }
                .filter { employee ->
                    val uuid = employee.localUuid.trim()
                    if (uuid.isNotEmpty() && !seenUuids.add(uuid)) return@filter false
                    val nameKey = employee.name.trim()
                    if (nameKey.isNotEmpty() && !seenNames.add(nameKey)) return@filter false
                    true
                }
        }

    /** Dart filteredTotal/filteredCount (l.151-155) — computed from the queried list. */
    val filteredTotal: Double get() = expenses.sumOf { it.amount }
    val filteredCount: Int get() = expenses.size
}

private data class FilterSnapshot(
    val search: String,
    val type: String?,
    val range: ReportDateRange,
    val active: Boolean,
    val hotelDayKey: String = ""
)

@OptIn(ExperimentalCoroutinesApi::class, FlowPreview::class)
@HiltViewModel
class ExpensesViewModel @Inject constructor(
    private val expensesRepository: ExpensesRepository,
    private val employeesRepository: EmployeesRepository,
    private val customListsRepository: CustomListsRepository,
    private val salaryWithdrawalsRepository: SalaryWithdrawalsRepository,
    private val userSessionManager: UserSessionManager,
    private val hotelDayClock: HotelDayClock,
    savedStateHandle: SavedStateHandle = SavedStateHandle()
) : ViewModel() {

    /** هوية السجل المالي الجاري — ثابتة عبر إعادات المحاولة (لا سجل ثانٍ). */
    private val pendingRecordUuid = PendingRecordUuid(savedStateHandle, "pendingExpenseRecordLocalUuid")

    private val _state = MutableStateFlow(ExpensesUiState(isLoading = true))
    val state: StateFlow<ExpensesUiState> = _state.asStateFlow()

    private val searchFlow = MutableStateFlow("")
    private val selectedTypeFlow = MutableStateFlow<String?>(null)
    private val rangeFlow = MutableStateFlow(ReportDateRange.defaultHotelDay())
    private val filterActiveFlow = MutableStateFlow(false)
    private val reloadTrigger = MutableStateFlow(0)

    init {
        // Dart authProvider.canPerform('expenses', …) (l.111, 692-693, 815-819).
        userSessionManager.currentUser.onEach { user ->
            _state.value = _state.value.copy(
                canCreate = user?.canPerform("expenses", "create") ?: false,
                canUpdate = user?.canPerform("expenses", "update") ?: false,
                canDelete = user?.canPerform("expenses", "delete") ?: false,
                canWithdrawEmployee = user?.canWithdrawEmployee ?: false
            )
        }.launchIn(viewModelScope)

        // Employees feed the card names and the dialog dropdown.
        employeesRepository.getAll().flowOn(Dispatchers.Default).onEach { employees ->
            _state.value = _state.value.copy(employees = employees)
        }.launchIn(viewModelScope)

        // أنواع المصروفات المخصصة من الإعدادات — تُبث حياً فتظهر في
        // الفلتر والحوار فور إضافتها، بلا اشتراط مصروف قائم بها.
        customListsRepository.getActiveNames("expense_type")
            .flowOn(Dispatchers.Default)
            .onEach { names ->
                _state.value = _state.value.copy(customExpenseTypes = names)
            }
            .catch { /* القائمة الافتراضية تبقى؛ لا حجب لقائمة المصروفات */ }
            .launchIn(viewModelScope)

        // Dart _buildExpensesStream (l.249-287): every filter change rebuilds
        // one repository query — hotel-day range with type + search pushed
        // down to listFilteredByHotelDay, not client-side filtering.
        combine(
            combine(
                searchFlow.debounce(300), // Dart _debounceTimer (l.436-444)
                selectedTypeFlow,
                rangeFlow,
                filterActiveFlow,
                reloadTrigger
            ) { query, type, range, active, _ ->
                FilterSnapshot(query, type, range, active)
            },
            // عبور 14:01 يعيد الجلب إن كان النطاق افتراضياً؛
            // النطاق اليدوي (active) لا يُمسّ — يبقى كما اختاره.
            hotelDayClock.hotelDayKey
        ) { snapshot, hotelDayKey ->
            snapshot.copy(hotelDayKey = hotelDayKey)
        }.flatMapLatest { snapshot ->
            flow {
                _state.value = _state.value.copy(isLoading = true)
                // Dart l.260-274: without a manual filter both ends are the
                // current hotel day (14:01 → 14:00).
                val fromKey = if (snapshot.active) snapshot.range.fromHotelDayKey
                else snapshot.hotelDayKey
                val toKey = if (snapshot.active) snapshot.range.toHotelDayKey
                else snapshot.hotelDayKey
                val rows = expensesRepository.listFilteredByHotelDay(
                    fromHotelDay = fromKey,
                    toHotelDay = toKey,
                    expenseType = snapshot.type,
                    search = snapshot.search.trim().takeIf { it.isNotBlank() }
                )
                _state.value = _state.value.copy(isLoading = false, expenses = rows, loadError = null)
                emit(rows)
            }
        }.catch { e ->
            // Dart snapshot.hasError branch (l.137-141).
            _state.value = _state.value.copy(
                isLoading = false,
                loadError = "حدث خطأ أثناء تحميل المصروفات: ${e.message}"
            )
        }.launchIn(viewModelScope)
    }

    fun setSearchQuery(query: String) {
        _state.value = _state.value.copy(searchQuery = CurrencyFormatter.normalizeDigits(query))
        searchFlow.value = CurrencyFormatter.normalizeDigits(query)
    }

    fun selectType(type: String?) {
        _state.value = _state.value.copy(selectedType = type)
        selectedTypeFlow.value = type
    }

    fun setRange(range: ReportDateRange) {
        // Dart _pickDate (l.315-377): picking a date activates the manual filter.
        _state.value = _state.value.copy(range = range, filterActive = true)
        rangeFlow.value = range
        filterActiveFlow.value = true
    }

    fun clearDateFilter() {
        // Dart l.593-596.
        _state.value = _state.value.copy(filterActive = false)
        filterActiveFlow.value = false
    }

    /** Pull-to-refresh / manual reload (Dart _refreshExpensesStream). */
    fun refresh() {
        reloadTrigger.value++
    }

    private fun enqueueMessage(text: String, isError: Boolean = false) {
        _state.update {
            it.copy(events = it.events.enqueue(ExpensesMessage(text, isError)))
        }
    }

    /** استهلاك بالهوية عند بدء المعالجة؛ لا يمسح رسالة أحدث ولا خطأ التحميل. */
    fun consumeEvent(id: Long): Boolean {
        var consumed = false
        _state.update { current ->
            if (current.events.pending.any { it.id == id }) {
                consumed = true
                current.copy(events = current.events.consume(id))
            } else {
                consumed = false
                current
            }
        }
        return consumed
    }

    /**
     * Dart archived-employee protection (l.970-983): the linked employee of
     * an edited expense may be soft-deleted, in which case it is fetched
     * through the raw lookup and displayed with a (مؤرشف) marker so saving
     * does not crash on a missing dropdown entry.
     */
    suspend fun getArchivedEmployee(id: Long): Employee? =
        employeesRepository.getByIdIncludingDeleted(id)

    /**
     * Dart _edit save path (l.1193-1331):
     * - رواتب: derive the storage type from the dialog action, link the
     *   employee (relatedId + employeeUuid written NOW — التوصية 1), and the
     *   repository mirrors the withdrawal in the same transaction.
     * - غير الرواتب: no employee link; update clears any old link (repo contract).
     * - hotelDayKey is always recomputed from the picked date via the 14:01 rule.
     */
    fun saveExpense(
        existing: Expense?,
        selectedType: String,
        salaryAction: String?,
        employee: Employee?,
        amount: Double,
        description: String,
        pickedDateKey: String,
        repayMode: String? = null,
        previewHotelDayKey: String? = null,
        crossingAcknowledged: Boolean = false
    ) {
        // مصروف «رواتب» هو سلفة/سحب موظف بعينه (مرآة سحب في المستودع):
        // نفس بوابة employees.withdraw الصريح أو المدير، فلا التفاف على
        // حارس شاشة الموظفين من هنا — إنشاءً وتعديلاً.
        if (selectedType == SALARY_TYPE &&
            userSessionManager.currentUser.value?.canWithdrawEmployee != true
        ) {
            enqueueMessage("ليست لديك صلاحية سلفة / سحب الموظفين — راجع مدير النظام")
            return
        }
        // المنتهية خدمته لا يُنشأ له مصروف رواتب جديد ولا يُبدَّل إليه
        // عند التعديل؛ يبقى فقط إن كان هو المرتبط أصلًا بالمصروف
        // التاريخي الجاري تعديله حتى لا ينكسر حفظه.
        if (selectedType == SALARY_TYPE && employee != null &&
            !StatusUtils.isEmployeeActive(employee.status) &&
            existing?.relatedId != employee.id
        ) {
            enqueueMessage("الموظف منتهية خدمته — لا يمكن تسجيل راتب أو سلفة له")
            return
        }
        viewModelScope.launch {
            try {
                // لحظة التزام واحدة: يوم المعاينة يجب أن يطابق يوم
                // الالتزام أو يُقرّ العبور صراحة، والصلاحية تُفحص
                // من الجلسة الحالية الآن لا لقطة فتح الحوار.
                HotelDayCommitGuard.requireFreshOrAcknowledged(
                    previewHotelDayKey, hotelDayClock.refresh(),
                    crossingAcknowledged
                )
                val user = userSessionManager.currentUser.value
                val allowed = if (existing == null) {
                    user?.canPerform("expenses", "create") == true
                } else {
                    user?.canPerform("expenses", "update") == true
                }
                check(allowed) {
                    "ليست لديك صلاحية حفظ المصروف — راجع مدير النظام"
                }
                if (selectedType == SALARY_TYPE) {
                    check(user?.canWithdrawEmployee == true) {
                        "ليست لديك صلاحية سلفة / سحب الموظفين — " +
                            "راجع مدير النظام"
                    }
                }
                val isSalary = selectedType == SALARY_TYPE
                val savedType = if (isSalary) {
                    deriveSalaryExpenseType(salaryAction ?: SALARY_WITHDRAW_ACTION)
                } else {
                    selectedType
                }
                val hotelDayKey = hotelDayKeyFromPickedDate(pickedDateKey)
                // تسديد سلفة نقدياً (نظير Dart): مرآة سالبة مباشرة بلا
                // مصروف — النقد دخل الصندوق فلا خرج يُسجَّل مصروفاً،
                // ويخفّض رصيد السلف فقط. إنشاء فقط؛ تعديل مصروف تسديد
                // قائم يبقى مصروفاً + مرآة سالبة عبر المستودع.
                if (existing == null && isSalary &&
                    salaryAction == SALARY_REPAY_ACTION &&
                    repayMode == REPAY_MODE_CASH
                ) {
                    val target = requireNotNull(employee) {
                        "يجب اختيار موظف عند تسديد السلفة"
                    }
                    salaryWithdrawalsRepository.insert(
                        SalaryWithdrawal(
                            localUuid = pendingRecordUuid.get(),
                            employeeId = target.id,
                            employeeUuid = target.localUuid,
                            employeeName = target.name,
                            amount = -amount,
                            withdrawDate = HotelTimeEngine.parseDate(
                                "$pickedDateKey 14:01:00"
                            ) ?: System.currentTimeMillis(),
                            hotelDayKey = hotelDayKey,
                            withdrawalType = SALARY_REPAY_ACTION,
                            reason = "تسديد سلفة نقدي",
                            description = description.ifBlank { "تسديد سلفة نقدي" }
                        )
                    )
                    pendingRecordUuid.consume()
                    autoExpandFilterIfNeeded(hotelDayKey)
                    enqueueMessage("تم تسجيل تسديد السلفة نقدياً")
                    refresh()
                    return@launch
                }
                if (existing == null) {
                    expensesRepository.insert(
                        Expense(
                            localUuid = pendingRecordUuid.get(),
                            expenseType = savedType,
                            relatedId = if (isSalary) employee?.id else null,
                            employeeUuid = if (isSalary) employee?.localUuid else null,
                            description = description,
                            amount = amount,
                            date = pickedDateKey,
                            hotelDayKey = hotelDayKey
                        )
                    )
                    pendingRecordUuid.consume()
                } else {
                    expensesRepository.update(
                        existing.copy(
                            expenseType = savedType,
                            relatedId = if (isSalary) employee?.id else null,
                            // Dart l.1304-1306: non-salary passes '' so any stale
                            // link is cleared — the Kotlin repo does the same clear.
                            employeeUuid = if (isSalary) employee?.localUuid else "",
                            description = description,
                            amount = amount,
                            date = pickedDateKey,
                            hotelDayKey = hotelDayKey
                        )
                    )
                }
                autoExpandFilterIfNeeded(hotelDayKey)
                enqueueMessage(
                    if (existing != null) "تم تعديل المصروف بنجاح"
                    else "تم إضافة المصروف بنجاح"
                )
                refresh()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                // Dart l.1383-1393.
                enqueueMessage("فشل حفظ المصروف: ${e.message}", isError = true)
            }
        }
    }

    /**
     * Dart _deleteExpense (l.850-885): the mirror (salary withdrawal) is
     * deleted first, then the expense — the Kotlin repository performs both
     * inside one transaction with the same ordering guarantees.
     */
    fun deleteExpense(expense: Expense) {
        viewModelScope.launch {
            try {
                expensesRepository.softDelete(expense.id)
                enqueueMessage("تم حذف المصروف بنجاح")
                refresh()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                enqueueMessage("فشل حذف المصروف: ${e.message}", isError = true)
            }
        }
    }

    /**
     * Dart l.1333-1358: widen the manual range so an expense saved outside
     * the current filter window is always visible right after saving.
     */
    private fun autoExpandFilterIfNeeded(savedHotelDayKey: String) {
        val s = _state.value
        val currentFrom = if (s.filterActive) s.range.fromHotelDayKey else HotelTimeEngine.currentHotelDayKey()
        val currentTo = if (s.filterActive) s.range.toHotelDayKey else HotelTimeEngine.currentHotelDayKey()
        if (savedHotelDayKey < currentFrom || savedHotelDayKey > currentTo) {
            val minKey = minOf(savedHotelDayKey, currentFrom)
            val maxKey = maxOf(savedHotelDayKey, currentTo)
            val fromMs = HotelTimeEngine.parseDate("$minKey 14:01:00")
            val toMs = HotelTimeEngine.parseDate("$maxKey 14:01:00")
            if (fromMs != null && toMs != null) {
                val newRange = ReportDateRange(
                    HotelTimeEngine.hotelDayStart(fromMs),
                    HotelTimeEngine.hotelDayEnd(toMs) - 1
                )
                _state.value = _state.value.copy(range = newRange, filterActive = true)
                rangeFlow.value = newRange
                filterActiveFlow.value = true
            }
        }
    }
}
