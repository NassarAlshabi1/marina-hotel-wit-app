package com.marina.marina.presentation.employees

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.domain.model.Employee
import com.marina.marina.domain.model.Expense
import com.marina.marina.domain.model.SalaryWithdrawal
import com.marina.marina.domain.repository.EmployeesRepository
import com.marina.marina.domain.repository.ExpensesRepository
import com.marina.marina.domain.repository.SalaryWithdrawalsRepository
import com.marina.marina.domain.session.UserSessionManager
import com.marina.marina.domain.util.ArabicQuery
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.HotelDayClock
import com.marina.marina.domain.util.HotelDayCommitGuard
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.StatusUtils
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.catch
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.launchIn
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.launch
import com.marina.marina.presentation.common.UiEventQueue
import com.marina.marina.presentation.common.UiMessage
import com.marina.marina.presentation.common.consumeUiEvent
import kotlinx.coroutines.flow.update
import androidx.lifecycle.SavedStateHandle
import com.marina.marina.presentation.common.PendingRecordUuid

data class EmployeeWithWithdrawals(
    val employee: Employee,
    val withdrawals: List<SalaryWithdrawal>,
    val totalWithdrawn: Double
)

data class EmployeesUiState(
    val isLoading: Boolean = false,
    val employees: List<EmployeeWithWithdrawals> = emptyList(),
    val searchQuery: String = "",
    val statusFilter: String = "active", // active | terminated | all
    /** خطأ تحميل دائم في الجسم؛ فشل العمليات حدث عابر في [events]. */
    val error: String? = null,
    val events: UiEventQueue<UiMessage> = UiEventQueue()
) {
    val filtered: List<EmployeeWithWithdrawals>
        get() {
            var list = employees
            when (statusFilter) {
                "active" -> list = list.filter { StatusUtils.isEmployeeActive(it.employee.status) }
                // كل غير نشط يظهر هنا (مفصول/استقالة/استغناء/مجمد/
                // inactive الإرثية من «فصل» قبل إصلاح التحويل) حتى
                // لا يختفي موظف من الفلترين معًا؛ التسمية الدقيقة
                // على البطاقة من employeeStatusLabel.
                "terminated" -> list = list.filter { !StatusUtils.isEmployeeActive(it.employee.status) }
            }
            val q = searchQuery.trim()
            if (q.isNotBlank()) {
                // بحث عربي مطبَّع: «احمد» تجد «أحمد» و«فاطمه» تجد
                // «فاطمة»، والهاتف بأرقام إنجليزية أياً كان إدخاله.
                val normalizedQuery = ArabicQuery.normalizeArabicForSearch(q)
                val digitQuery = CurrencyFormatter.normalizeDigits(q)
                list = list.filter {
                    ArabicQuery.normalizeArabicForSearch(it.employee.name).contains(normalizedQuery) ||
                        ArabicQuery.normalizeArabicForSearch(it.employee.position).contains(normalizedQuery) ||
                        (digitQuery.isNotBlank() &&
                            CurrencyFormatter.normalizeDigits(it.employee.phone).contains(digitQuery))
                }
            }
            return list
        }

    val activeCount: Int get() = employees.count { StatusUtils.isEmployeeActive(it.employee.status) }
    val totalSalaries: Double get() = employees.filter { StatusUtils.isEmployeeActive(it.employee.status) }.sumOf { it.employee.basicSalary }
}

@HiltViewModel
class EmployeesViewModel @Inject constructor(
    private val employeesRepository: EmployeesRepository,
    private val salaryWithdrawalsRepository: SalaryWithdrawalsRepository,
    private val expensesRepository: ExpensesRepository,
    private val userSessionManager: UserSessionManager,
    private val hotelDayClock: HotelDayClock? = null,
    savedStateHandle: SavedStateHandle = SavedStateHandle()
) : ViewModel() {

    /** هويتان ثابتتان عبر إعادات المحاولة: موظف جديد، وحركة سلفة/خصم/سحب. */
    private val pendingEmployeeUuid = PendingRecordUuid(savedStateHandle, "pendingEmployeeLocalUuid")
    private val pendingSalaryExpenseUuid = PendingRecordUuid(savedStateHandle, "pendingEmployeeExpenseLocalUuid")

    private val _state = MutableStateFlow(EmployeesUiState(isLoading = true))
    private var observeJob: Job? = null
    val state: StateFlow<EmployeesUiState> = _state.asStateFlow()

    init {
        observe()
    }

    /** سحب-للتحديث: إعادة اشتراك مصادر القائمة الحية. */
    fun refresh() {
        _state.value = _state.value.copy(isLoading = true)
        observe()
    }

    private fun observe() {
        observeJob?.cancel()
        observeJob =         combine(employeesRepository.getAll(), salaryWithdrawalsRepository.getAll()) { employees, withdrawals ->
            employees.map { employee ->
                // الربط بالـUUID أولًا (مبدأ المالك): سحب متزامن من
                // جهاز آخر يحمل employeeId محليًا مختلفًا فكان يختفي
                // من بطاقة الموظف؛ الرقمي احتياطي للإرثي بلا UUID فقط.
                val own = withdrawals.filter { withdrawal ->
                    val withdrawalUuid = withdrawal.employeeUuid?.trim().orEmpty()
                    if (withdrawalUuid.isNotEmpty()) {
                        employee.localUuid.isNotBlank() &&
                            withdrawalUuid.equals(employee.localUuid.trim(), ignoreCase = true)
                    } else {
                        withdrawal.employeeId == employee.id
                    }
                }
                EmployeeWithWithdrawals(
                    employee = employee,
                    withdrawals = own,
                    totalWithdrawn = own.sumOf { it.amount }
                )
            }
        }.flowOn(Dispatchers.Default).onEach { combined ->
            _state.value = _state.value.copy(isLoading = false, employees = combined, error = null)
        }.catch { e ->
            _state.value = _state.value.copy(
                isLoading = false, error = e.message ?: "تعذر تحميل الموظفين"
            )
        }.launchIn(viewModelScope)
    }

    fun setSearchQuery(query: String) {
        _state.value = _state.value.copy(searchQuery = CurrencyFormatter.normalizeDigits(query))
    }

    fun setStatusFilter(filter: String) {
        _state.value = _state.value.copy(statusFilter = filter)
    }

    fun consumeEvent(id: Long): Boolean =
        _state.consumeUiEvent({ it.events }, { state, queue -> state.copy(events = queue) }, id)

    fun saveEmployee(employee: Employee) {
        viewModelScope.launch {
            try {
                if (employee.id == 0L) {
                    employeesRepository.insert(
                        employee.copy(
                            status = employee.status.ifBlank { "نشط" },
                            localUuid = pendingEmployeeUuid.get()
                        )
                    )
                    pendingEmployeeUuid.consume()
                    _state.update { it.copy(events = it.events.enqueue(UiMessage("تمت إضافة الموظف بنجاح"))) }
                } else {
                    employeesRepository.update(employee)
                    _state.update { it.copy(events = it.events.enqueue(UiMessage("تم تعديل بيانات الموظف بنجاح"))) }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update { it.copy(events = it.events.enqueue(UiMessage("فشل حفظ الموظف: ${e.message}", isError = true))) }
            }
        }
    }

    /**
     * Dart terminate (employees_list l.215-482): carries the TYPE
     * (فصل/استقالة/استغناء) and a yyyy-MM-dd date; the message names both.
     */
    fun terminateEmployee(
        employee: Employee, terminationType: String,
        terminationDate: String, reason: String?,
        previewHotelDayKey: String? = null,
        crossingAcknowledged: Boolean = false
    ) {
        viewModelScope.launch {
            try {
                HotelDayCommitGuard.requireFreshOrAcknowledged(
                    previewHotelDayKey,
                    hotelDayClock?.refresh()
                        ?: HotelTimeEngine.currentHotelDayKey(),
                    crossingAcknowledged
                )
                check(
                    userSessionManager.currentUser.value
                        ?.canPerform("employees", "update") == true
                ) { "ليست لديك صلاحية تعديل الموظفين — راجع مدير النظام" }
                employeesRepository.terminate(employee.id, terminationType, terminationDate, reason)
                _state.update { it.copy(events = it.events.enqueue(UiMessage("تم إنهاء خدمة ${employee.name} ($terminationType)"))) }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update { it.copy(events = it.events.enqueue(UiMessage("فشل إنهاء الخدمة: ${e.message}", isError = true))) }
            }
        }
    }

    /** Dart delete flow (l.567-650). */
    fun deleteEmployee(employee: Employee) {
        viewModelScope.launch {
            try {
                employeesRepository.softDelete(employee.id)
                _state.update { it.copy(events = it.events.enqueue(UiMessage("تم حذف الموظف ${employee.name}"))) }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update { it.copy(events = it.events.enqueue(UiMessage("فشل حذف الموظف: ${e.message}", isError = true))) }
            }
        }
    }

    fun reactivateEmployee(employee: Employee) {
        viewModelScope.launch {
            try {
                employeesRepository.update(employee.copy(status = "نشط", terminationDate = null, terminationReason = null))
                _state.update { it.copy(events = it.events.enqueue(UiMessage("تمت إعادة تنشيط الموظف ${employee.name}"))) }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update { it.copy(events = it.events.enqueue(UiMessage(e.message ?: "حدث خطأ غير متوقع", isError = true))) }
            }
        }
    }

    /**
     * Dart accounting-parity fix (settings_employees l.1607-1664, 2026-09-13):
     * a direct withdrawal is MARRIED to a paired salary expense — the same
     * pattern the expenses screen uses — so entitlements (which read expenses
     * via relatedId), the salary-expenses report and the withdrawals report
     * all agree. The withdrawal links back via reason = exp_<expenseId>.
     */
    fun addWithdrawal(
        employee: Employee, amount: Double, type: String,
        reason: String?, previewHotelDayKey: String? = null,
        crossingAcknowledged: Boolean = false
    ) {
        // بوابة employees.withdraw الصريح أو المدير (نقد يخرج) — حارس
        // منطق لا إخفاء زر فقط، ونفسه على مصروف «رواتب» في المصروفات.
        if (userSessionManager.currentUser.value?.canWithdrawEmployee != true) {
            _state.update { it.copy(events = it.events.enqueue(UiMessage("ليست لديك صلاحية سلفة / سحب الموظفين — راجع مدير النظام", isError = true))) }
            return
        }
        // إنهاء الخدمة يوقف السلف والرواتب (تحذير حوار الإنهاء نفسه)
        // — حارس منطق لا إخفاء زر فقط.
        if (!StatusUtils.isEmployeeActive(employee.status)) {
            _state.update { it.copy(events = it.events.enqueue(UiMessage("الموظف منتهية خدمته — لا يمكن تسجيل سلفة أو سحب له", isError = true))) }
            return
        }
        viewModelScope.launch {
            try {
                // إعادة فحص داخل التنفيذ: صلاحية سُحبت والحوار
                // مفتوح لا تنفّذ، وعبور اليوم بلا إقرار لا ينفّذ.
                HotelDayCommitGuard.requireFreshOrAcknowledged(
                    previewHotelDayKey,
                    hotelDayClock?.refresh()
                        ?: HotelTimeEngine.currentHotelDayKey(),
                    crossingAcknowledged
                )
                check(
                    userSessionManager.currentUser.value
                        ?.canWithdrawEmployee == true
                ) { "ليست لديك صلاحية سلفة / سحب الموظفين — راجع مدير النظام" }
                if (amount <= 0) {
                    _state.update { it.copy(events = it.events.enqueue(UiMessage("يرجى إدخال مبلغ صحيح أكبر من صفر"))) }
                    return@launch
                }
                // لحظة واحدة للتاريخ ويومه الفندقي.
                val now = hotelDayClock?.nowMillis()
                    ?: System.currentTimeMillis()
                val dateIso = HotelTimeEngine.formatIso(now)
                val hotelDayKey = HotelTimeEngine.hotelDayKey(now)
                // «أخرى» isn't an accounting type — record as سحب راتب (Dart rule).
                val expenseType = when (type) {
                    "سلفة" -> "سلفة"
                    "خصم" -> "خصم من الراتب"
                    else -> "سحب راتب"
                }
                expensesRepository.insert(
                    Expense(
                        expenseType = expenseType,
                        localUuid = pendingSalaryExpenseUuid.get(),
                        relatedId = employee.id,
                        description = reason ?: "",
                        amount = amount,
                        date = dateIso,
                        hotelDayKey = hotelDayKey,
                        employeeUuid = employee.localUuid
                    )
                )
                pendingSalaryExpenseUuid.consume()
                _state.update { it.copy(events = it.events.enqueue(UiMessage("تم تسجيل $type بمبلغ ${CurrencyFormatter.formatAmount(amount)}"))) }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update { it.copy(events = it.events.enqueue(UiMessage("فشل تسجيل $type: ${e.message}", isError = true))) }
            }
        }
    }
}
