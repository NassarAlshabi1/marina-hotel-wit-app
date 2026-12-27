package com.marina.marina.presentation.employees

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.domain.model.Employee
import com.marina.marina.domain.repository.EmployeesRepository
import com.marina.marina.domain.repository.ExpensesRepository
import com.marina.marina.domain.repository.SalaryWithdrawalsRepository
import com.marina.marina.domain.util.HotelDayClock
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.SalaryEntitlementCalculator
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.catch
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.flow.launchIn
import kotlinx.coroutines.flow.onEach

/**
 * Dart SalaryEntitlementService parity: entitlements derive from the
 * employee-linked EXPENSES (months worked × salary − withdrawals − advances −
 * deductions), plus the monthly cycle card math from SalaryCycleCalculator.
 */
data class SalaryEntitlementsUiState(
    val isLoading: Boolean = true,
    val entitlements: List<SalaryEntitlementCalculator.Entitlement> = emptyList(),
    // Dart summary card (l.116-172).
    val totalCount: Int = 0,
    val totalEntitlements: Double = 0.0,
    val totalWithdrawals: Double = 0.0,
    val totalAdvances: Double = 0.0,
    val totalDeductions: Double = 0.0,
    val totalNet: Double = 0.0,
    // Dart monthly cycle card per employee (expandable) — keyed by employee id.
    val cycleResults: Map<Long, SalaryEntitlementCalculator.CycleResult> = emptyMap(),
    /** خطأ تحميل دائم في جسم الشاشة؛ لا رسائل عابرة هنا. */
    val error: String? = null
) {
    val isEmpty: Boolean get() = !isLoading && entitlements.isEmpty()
}

@HiltViewModel
class SalaryEntitlementsViewModel @Inject constructor(
    private val employeesRepository: EmployeesRepository,
    private val expensesRepository: ExpensesRepository,
    private val salaryWithdrawalsRepository: SalaryWithdrawalsRepository,
    private val hotelDayClock: HotelDayClock? = null
) : ViewModel() {

    private val _state = MutableStateFlow(SalaryEntitlementsUiState())
    val state: StateFlow<SalaryEntitlementsUiState> = _state.asStateFlow()

    init {
        // حساب الاستحقاقات والدورات على Default؛ نشر الحالة على Main.
        combine(
            combine(
                employeesRepository.getAll(),
                expensesRepository.getAll(),
                salaryWithdrawalsRepository.getAll()
            ) { employees, expenses, withdrawals ->
                Triple(employees, expenses, withdrawals)
            },
            // عبور 14:01 يعيد حساب الدورة الحالية باليوم الجديد.
            hotelDayClock?.hotelDayKey
                ?: kotlinx.coroutines.flow.MutableStateFlow(
                    HotelTimeEngine.currentHotelDayKey()
                )
        ) { (employees, expenses, withdrawals), _ ->
            computeState(employees, expenses, withdrawals)
        }.flowOn(Dispatchers.Default).onEach { computed ->
            _state.value = computed
        }.catch { e ->
            _state.value = _state.value.copy(
                isLoading = false, error = "فشل تحميل البيانات: ${e.message}"
            )
        }.launchIn(viewModelScope)
    }

    private fun computeState(
        employees: List<Employee>,
        expenses: List<com.marina.marina.domain.model.Expense>,
        withdrawals: List<com.marina.marina.domain.model.SalaryWithdrawal>
    ): SalaryEntitlementsUiState {
        // السحوبات المباشرة غير المرتبطة بمصروف تدخل الاستحقاق
        // (كانت تُتجاهل فيُدفع الراتب مرتين).
        val entitlements = SalaryEntitlementCalculator.calculateAll(
            employees, expenses, withdrawals = withdrawals
        )
        // بطاقة الدورة الشهرية بمجاميع الدورة الحالية وحدها مع
        // المرحّل المتراكم — لا مجاميع العمر كله مقابل راتب شهر.
        val cycles = entitlements.associate { ent ->
            ent.employee.id to SalaryEntitlementCalculator.calculateCurrentCycle(
                ent.employee, expenses, withdrawals
            )
        }
        return SalaryEntitlementsUiState(
            isLoading = false,
            entitlements = entitlements,
            cycleResults = cycles,
            totalCount = entitlements.size,
            totalEntitlements = entitlements.sumOf { it.totalEntitlement },
            totalWithdrawals = entitlements.sumOf { it.totalWithdrawals },
            totalAdvances = entitlements.sumOf { it.totalAdvances },
            totalDeductions = entitlements.sumOf { it.totalDeductions },
            totalNet = entitlements.sumOf { it.netEntitlement },
            error = null
        )
    }

}
