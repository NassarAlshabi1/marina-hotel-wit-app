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
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.StatusUtils
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.launchIn
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.launch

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
    val error: String? = null,
    val message: String? = null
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
    private val userSessionManager: UserSessionManager
) : ViewModel() {

    private val _state = MutableStateFlow(EmployeesUiState(isLoading = true))
    val state: StateFlow<EmployeesUiState> = _state.asStateFlow()

    init {
        combine(employeesRepository.getAll(), salaryWithdrawalsRepository.getAll()) { employees, withdrawals ->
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
        }.onEach { combined ->
            _state.value = _state.value.copy(isLoading = false, employees = combined, error = null)
        }.launchIn(viewModelScope)
    }

    fun setSearchQuery(query: String) {
        _state.value = _state.value.copy(searchQuery = CurrencyFormatter.normalizeDigits(query))
    }

    fun setStatusFilter(filter: String) {
        _state.value = _state.value.copy(statusFilter = filter)
    }

    fun consumeMessage() {
        // الخطأ أيضًا يُستهلك بعد عرضه Snackbar؛ بقاؤه كان يُخفي
        // قائمة الموظفين كلها خلف نص الخطأ حتى تغيير بيانات لاحق.
        _state.value = _state.value.copy(message = null, error = null)
    }

    fun saveEmployee(employee: Employee) {
        viewModelScope.launch {
            try {
                if (employee.id == 0L) {
                    employeesRepository.insert(employee.copy(status = employee.status.ifBlank { "نشط" }))
                    _state.value = _state.value.copy(message = "تمت إضافة الموظف بنجاح")
                } else {
                    employeesRepository.update(employee)
                    _state.value = _state.value.copy(message = "تم تعديل بيانات الموظف بنجاح")
                }
            } catch (e: Exception) {
                _state.value = _state.value.copy(error = "فشل حفظ الموظف: ${e.message}")
            }
        }
    }

    /**
     * Dart terminate (employees_list l.215-482): carries the TYPE
     * (فصل/استقالة/استغناء) and a yyyy-MM-dd date; the message names both.
     */
    fun terminateEmployee(employee: Employee, terminationType: String, terminationDate: String, reason: String?) {
        viewModelScope.launch {
            try {
                employeesRepository.terminate(employee.id, terminationType, terminationDate, reason)
                _state.value = _state.value.copy(
                    message = "تم إنهاء خدمة ${employee.name} ($terminationType)"
                )
            } catch (e: Exception) {
                _state.value = _state.value.copy(error = "فشل إنهاء الخدمة: ${e.message}")
            }
        }
    }

    /** Dart delete flow (l.567-650). */
    fun deleteEmployee(employee: Employee) {
        viewModelScope.launch {
            try {
                employeesRepository.softDelete(employee.id)
                _state.value = _state.value.copy(message = "تم حذف الموظف ${employee.name}")
            } catch (e: Exception) {
                _state.value = _state.value.copy(error = "فشل حذف الموظف: ${e.message}")
            }
        }
    }

    fun reactivateEmployee(employee: Employee) {
        viewModelScope.launch {
            try {
                employeesRepository.update(employee.copy(status = "نشط", terminationDate = null, terminationReason = null))
                _state.value = _state.value.copy(message = "تمت إعادة تنشيط الموظف ${employee.name}")
            } catch (e: Exception) {
                _state.value = _state.value.copy(error = e.message)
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
    fun addWithdrawal(employee: Employee, amount: Double, type: String, reason: String?) {
        // بوابة employees.withdraw الصريح أو المدير (نقد يخرج) — حارس
        // منطق لا إخفاء زر فقط، ونفسه على مصروف «رواتب» في المصروفات.
        if (userSessionManager.currentUser.value?.canWithdrawEmployee != true) {
            _state.value = _state.value.copy(
                error = "ليست لديك صلاحية سلفة / سحب الموظفين — راجع مدير النظام"
            )
            return
        }
        // إنهاء الخدمة يوقف السلف والرواتب (تحذير حوار الإنهاء نفسه)
        // — حارس منطق لا إخفاء زر فقط.
        if (!StatusUtils.isEmployeeActive(employee.status)) {
            _state.value = _state.value.copy(
                error = "الموظف منتهية خدمته — لا يمكن تسجيل سلفة أو سحب له"
            )
            return
        }
        viewModelScope.launch {
            try {
                if (amount <= 0) {
                    _state.value = _state.value.copy(message = "يرجى إدخال مبلغ صحيح أكبر من صفر")
                    return@launch
                }
                val now = System.currentTimeMillis()
                val dateIso = HotelTimeEngine.formatIso(now)
                val hotelDayKey = HotelTimeEngine.currentHotelDayKey()
                // «أخرى» isn't an accounting type — record as سحب راتب (Dart rule).
                val expenseType = when (type) {
                    "سلفة" -> "سلفة"
                    "خصم" -> "خصم من الراتب"
                    else -> "سحب راتب"
                }
                expensesRepository.insert(
                    Expense(
                        expenseType = expenseType,
                        relatedId = employee.id,
                        description = reason ?: "",
                        amount = amount,
                        date = dateIso,
                        hotelDayKey = hotelDayKey,
                        employeeUuid = employee.localUuid
                    )
                )
                _state.value = _state.value.copy(
                    message = "تم تسجيل $type بمبلغ ${CurrencyFormatter.formatAmount(amount)}"
                )
            } catch (e: Exception) {
                _state.value = _state.value.copy(error = "فشل تسجيل $type: ${e.message}")
            }
        }
    }
}
