package com.marina.marina.presentation.employees

import androidx.compose.material3.MaterialTheme

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.material3.*
import com.marina.marina.presentation.common.MarinaOutlinedTextField
import com.marina.marina.ui.components.MarinaPullToRefresh
import com.marina.marina.ui.components.MarinaFab
import com.marina.marina.ui.components.MarinaSnackbarHost
import androidx.compose.runtime.*
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.hilt.navigation.compose.hiltViewModel
import com.marina.marina.domain.model.Employee
import com.marina.marina.presentation.common.can
import com.marina.marina.presentation.common.rememberCurrentUser
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.StatusUtils
import com.marina.marina.ui.components.MarinaSearchTextField
import com.marina.marina.ui.theme.AppColors
import com.marina.marina.ui.theme.AppTypography
import com.marina.marina.ui.theme.MarinaTheme
import com.marina.marina.components.MarinaTopAppBar
import com.marina.marina.components.SidebarMenuButton
import com.marina.marina.ui.components.MarinaCard
import com.marina.marina.ui.components.MarinaStatusChip
import com.marina.marina.ui.components.MarinaTone
import com.marina.marina.presentation.common.CollectUiEvents
import com.marina.marina.presentation.common.HotelDayCrossingNotice
import com.marina.marina.presentation.common.rememberHotelDayCrossing
import com.marina.marina.presentation.common.rememberHotelDayKey

@Composable
fun EmployeesListScreen(
    viewModel: EmployeesViewModel = hiltViewModel()
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    // بوابات الموظفين: إضافة/تعديل (ومعه إنهاء/تنشيط)/حذف بصلاحيات
    // employees.*، و«سلفة / سحب» بمفتاح employees.withdraw الصريح أو
    // المدير فقط (نقد يخرج — انظر AuthUser.canWithdrawEmployee)؛
    // الحارس نفسه في EmployeesViewModel ومسار مصروف «رواتب».
    val currentUser = rememberCurrentUser()
    val canCreateEmployee = currentUser.can("employees", "create")
    val canUpdateEmployee = currentUser.can("employees", "update")
    val canDeleteEmployee = currentUser.can("employees", "delete")
    val canWithdrawEmployee = currentUser?.canWithdrawEmployee == true
    var showAddDialog by remember { mutableStateOf(false) }
    var editingEmployee by remember { mutableStateOf<Employee?>(null) }
    var withdrawingEmployee by remember { mutableStateOf<Employee?>(null) }
    var terminateEmployee by remember { mutableStateOf<Employee?>(null) }
    var reactivatingEmployee by remember { mutableStateOf<Employee?>(null) }
    var deletingEmployee by remember { mutableStateOf<Employee?>(null) }

    val snackbarHostState = remember { SnackbarHostState() }
    CollectUiEvents(
        state = viewModel.state,
        queue = { it.events },
        consume = viewModel::consumeEvent
    ) { event ->
        snackbarHostState.showSnackbar(event.text)
    }

    MarinaTheme {
        Scaffold(
            containerColor = AppColors.BackgroundColor,
            snackbarHost = { MarinaSnackbarHost(snackbarHostState) },
            topBar = {
                MarinaTopAppBar(
                    title = { Text("الموظفون (${state.activeCount})", style = AppTypography.titleLarge) },
                    navigationIcon = { SidebarMenuButton() },
                    colors = TopAppBarDefaults.topAppBarColors(
                        containerColor = AppColors.SurfaceColor,
                        titleContentColor = AppColors.TextPrimary
                    )
                )
            },
            floatingActionButton = {
                MarinaFab(
                    onClick = { showAddDialog = true },
                    contentDescription = "إضافة موظف جديد",
                    enabled = canCreateEmployee
                ) {
                    Text("+", style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.Bold)
                }
            }
        ) { padding ->
            Column(
                modifier = Modifier
                    .fillMaxSize()
                    .padding(padding)
                    .padding(horizontal = 16.dp)
            ) {
                MarinaSearchTextField(
                    value = state.searchQuery,
                    onValueChange = viewModel::setSearchQuery,
                    placeholder = "بحث بالاسم أو المنصب أو الهاتف..."
                )

                Spacer(modifier = Modifier.height(10.dp))

                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    listOf("active" to "النشطون", "terminated" to "منتهية خدمتهم", "all" to "الكل").forEach { (key, label) ->
                        FilterChip(
                            selected = state.statusFilter == key,
                            onClick = { viewModel.setStatusFilter(key) },
                            label = { Text(label, style = MaterialTheme.typography.bodySmall) }
                        )
                    }
                }

                Spacer(modifier = Modifier.height(10.dp))

                MarinaCard(modifier = Modifier.fillMaxWidth(), containerColor = AppColors.AccentSoft) {
                    Row(
                        modifier = Modifier.padding(12.dp).fillMaxWidth(),
                        horizontalArrangement = Arrangement.SpaceBetween
                    ) {
                        Text("إجمالي الرواتب الشهرية:", style = AppTypography.bodyMedium)
                        Text(
                            "${CurrencyFormatter.formatAmount(state.totalSalaries)} ريال",
                            style = AppTypography.titleSmall,
                            fontWeight = FontWeight.Bold,
                            color = AppColors.TextPrimary
                        )
                    }
                }

                Spacer(modifier = Modifier.height(10.dp))

                MarinaPullToRefresh(
                    isRefreshing = state.isLoading && state.employees.isNotEmpty(),
                    onRefresh = viewModel::refresh,
                    modifier = Modifier.weight(1f)
                ) {
                when {
                    state.isLoading && state.employees.isEmpty() -> LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
                    // خطأ عملية (حفظ/حذف) يظهر Snackbar ولا يُخفي
                    // القائمة؛ نص الخطأ الكامل لفشل التحميل فقط.
                    state.error != null && state.employees.isEmpty() -> Text(
                        "تعذر تحميل الموظفين: ${state.error}",
                        style = AppTypography.bodyMedium,
                        color = AppColors.DangerColor,
                        modifier = Modifier.padding(16.dp)
                    )
                    state.filtered.isEmpty() -> LazyColumn(modifier = Modifier.fillMaxSize()) {
                        item {
                            Box(
                                modifier = Modifier.fillParentMaxSize().padding(32.dp),
                                contentAlignment = Alignment.Center
                            ) { Text("لا يوجد موظفون", style = AppTypography.bodyLarge, color = AppColors.TextSecondary) }
                        }
                    }
                    else -> LazyColumn(
                        verticalArrangement = Arrangement.spacedBy(10.dp),
                        contentPadding = PaddingValues(bottom = 88.dp)
                    ) {
                        items(state.filtered, key = { it.employee.id }) { item ->
                            EmployeeCard(
                                item = item,
                                canWithdraw = canWithdrawEmployee,
                                canUpdate = canUpdateEmployee,
                                canDelete = canDeleteEmployee,
                                onEdit = { editingEmployee = item.employee },
                                onWithdraw = { withdrawingEmployee = item.employee },
                                onTerminate = { terminateEmployee = item.employee },
                                onReactivate = { reactivatingEmployee = item.employee },
                                onDelete = { deletingEmployee = item.employee }
                            )
                        }
                    }
                }
                }
            }
        }
    }

    if (showAddDialog) {
        EmployeeDialog(
            employee = null,
            onDismiss = { showAddDialog = false },
            onSave = { viewModel.saveEmployee(it); showAddDialog = false }
        )
    }

    editingEmployee?.let { employee ->
        EmployeeDialog(
            employee = employee,
            onDismiss = { editingEmployee = null },
            onSave = { viewModel.saveEmployee(it); editingEmployee = null }
        )
    }

    withdrawingEmployee?.let { employee ->
        WithdrawalDialog(
            employee = employee,
            onDismiss = { withdrawingEmployee = null },
            onConfirm = { amount, type, reason, previewDay, crossingAck ->
                viewModel.addWithdrawal(
                    employee, amount, type, reason, previewDay, crossingAck
                )
                withdrawingEmployee = null
            }
        )
    }

    terminateEmployee?.let { employee ->
        // Dart terminate dialog (employees_list l.215-482): 3 termination
        // TYPES, a yyyy-MM-dd date (default today), an optional reason, and
        // the salary-freeze warning banner.
        val currentHotelDayKey = rememberHotelDayKey()
        val crossing = rememberHotelDayCrossing(currentHotelDayKey)
        val canUpdateLive = rememberCurrentUser()
            ?.canPerform("employees", "update") == true
        var reason by remember { mutableStateOf("") }
        var selectedType by remember { mutableStateOf("فصل") }
        var dateManual by remember { mutableStateOf(false) }
        var date by remember { mutableStateOf(currentHotelDayKey) }
        // افتراضي غير ملموس يتبع اليوم الجديد عند عبور 14:01.
        androidx.compose.runtime.LaunchedEffect(currentHotelDayKey) {
            if (!dateManual) date = currentHotelDayKey
        }
        var dateError by remember { mutableStateOf<String?>(null) }
        AlertDialog(
            onDismissRequest = { terminateEmployee = null },
            title = { Text("إنهاء خدمة الموظف") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    Text("سيتم إنهاء خدمة ${employee.name}.")
                    Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        listOf("فصل", "استقالة", "استغناء").forEach { type ->
                            FilterChip(
                                selected = selectedType == type,
                                onClick = { selectedType = type },
                                label = { Text(type, style = MaterialTheme.typography.bodySmall) }
                            )
                        }
                    }
                    MarinaOutlinedTextField(
                        value = date,
                        onValueChange = {
                            date = CurrencyFormatter.normalizeDateInput(it)
                            dateManual = true
                            dateError = null
                        },
                        label = { Text("تاريخ الإنهاء (yyyy-MM-dd)") },
                        isError = dateError != null,
                        supportingText = dateError?.let { { Text(it) } },
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Ascii),
                        singleLine = true
                    )
                    MarinaOutlinedTextField(
                        value = reason,
                        onValueChange = { reason = it },
                        label = { Text("سبب الإنهاء (اختياري)") },
                        singleLine = true
                    )
                    HotelDayCrossingNotice(
                        crossing = crossing,
                        currentHotelDayKey = currentHotelDayKey,
                        retroactiveWarning = dateManual &&
                            date.trim() < currentHotelDayKey,
                        canAcknowledgeRetroactive = true
                    )
                    if (!canUpdateLive) {
                        Text(
                            "سُحبت صلاحية تعديل الموظفين — التأكيد معطّل",
                            color = AppColors.DangerColor,
                            style = AppTypography.bodySmall,
                            fontWeight = FontWeight.Bold
                        )
                    }
                    Text(
                        "⚠ سيتم إيقاف صرف السلف والرواتب تلقائياً عند إنهاء الخدمة",
                        style = AppTypography.bodySmall,
                        color = AppColors.WarningColor
                    )
                }
            },
            confirmButton = {
                TextButton(onClick = {
                    // تاريخ مشوّه كان يُحفظ كما هو ويُزامَن؛ يُرفض هنا
                    // ولا يُغلق الحوار حتى يصحّح بصيغة yyyy-MM-dd حقيقية.
                    val parsed = Regex("""^(\d{4})-(\d{2})-(\d{2})$""").matchEntire(date.trim())
                    val valid = parsed != null && runCatching {
                        java.time.LocalDate.of(
                            parsed.groupValues[1].toInt(),
                            parsed.groupValues[2].toInt(),
                            parsed.groupValues[3].toInt()
                        )
                    }.isSuccess
                    if (!valid) {
                        dateError = "أدخل تاريخًا صحيحًا بصيغة yyyy-MM-dd"
                        return@TextButton
                    }
                    viewModel.terminateEmployee(
                        employee, selectedType, date.trim(),
                        reason.ifBlank { null },
                        crossing.openedHotelDayKey,
                        !crossing.needsAcknowledgement(currentHotelDayKey)
                    )
                    terminateEmployee = null
                }, enabled = canUpdateLive &&
                    !crossing.needsAcknowledgement(currentHotelDayKey)
                ) { Text("إنهاء الخدمة", color = AppColors.DangerColor) }
            },
            dismissButton = {
                TextButton(onClick = { terminateEmployee = null }) { Text("إلغاء") }
            }
        )
    }

    // Dart reactivate confirmation (l.485-529) — explains what will happen.
    reactivatingEmployee?.let { employee ->
        AlertDialog(
            onDismissRequest = { reactivatingEmployee = null },
            title = { Text("إعادة تنشيط الموظف") },
            text = {
                Text("سيتم تغيير حالة ${employee.name} إلى نشط ومسح بيانات الإنهاء (تاريخ وسبب الإنهاء). المتابعة؟")
            },
            confirmButton = {
                TextButton(onClick = {
                    viewModel.reactivateEmployee(employee)
                    reactivatingEmployee = null
                }) { Text("تنشيط", color = AppColors.SuccessColor, fontWeight = FontWeight.Bold) }
            },
            dismissButton = {
                TextButton(onClick = { reactivatingEmployee = null }) { Text("إلغاء") }
            }
        )
    }

    // Dart delete flow (l.567-650) — two-step confirm with the danger icon.
    deletingEmployee?.let { employee ->
        AlertDialog(
            onDismissRequest = { deletingEmployee = null },
            title = { Text("حذف الموظف", color = AppColors.DangerColor) },
            text = { Text("سيتم حذف ${employee.name} نهائياً من قائمة الموظفين. المتابعة؟") },
            confirmButton = {
                TextButton(onClick = {
                    viewModel.deleteEmployee(employee)
                    deletingEmployee = null
                }) { Text("حذف", color = AppColors.DangerColor, fontWeight = FontWeight.Bold) }
            },
            dismissButton = {
                TextButton(onClick = { deletingEmployee = null }) { Text("إلغاء") }
            }
        )
    }
}

@Composable
private fun EmployeeCard(
    item: EmployeeWithWithdrawals,
    canWithdraw: Boolean,
    canUpdate: Boolean,
    canDelete: Boolean,
    onEdit: () -> Unit,
    onWithdraw: () -> Unit,
    onTerminate: () -> Unit,
    onReactivate: () -> Unit,
    onDelete: () -> Unit
) {
    val employee = item.employee
    val isActive = StatusUtils.isEmployeeActive(employee.status)
    MarinaCard(modifier = Modifier.fillMaxWidth()) {
        Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically
            ) {
                Column {
                    Text(employee.name, style = AppTypography.titleMedium, fontWeight = FontWeight.Bold)
                    Text(employee.position, style = AppTypography.bodySmall, color = AppColors.TextSecondary)
                }
                MarinaStatusChip(
                    // التسمية الدقيقة (مفصول/استقالة/استغناء/مجمد)
                    // لا «منتهي» واحدة للكل؛ والإرثي inactive بتاريخ
                    // إنهاء يظهر «منتهي» لا «غير نشط».
                    text = if (!isActive && !employee.terminationDate.isNullOrBlank() &&
                        StatusUtils.employeeStatusLabel(employee.status) == "غير نشط"
                    ) "منتهي" else StatusUtils.employeeStatusLabel(employee.status),
                    tone = if (isActive) MarinaTone.Success else MarinaTone.Neutral
                )
            }

            Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                EmpCell("الراتب", "${CurrencyFormatter.formatAmount(employee.basicSalary)} ريال")
                EmpCell("إجمالي المسحوب", CurrencyFormatter.formatAmount(item.totalWithdrawn))
                EmpCell("عدد العمليات", "${item.withdrawals.size}")
                employee.hireDate.takeIf { it.isNotBlank() }?.let {
                    EmpCell("التعيين", it.take(10))
                }
            }

            if (employee.phone.isNotBlank()) {
                Text("📱 ${employee.phone}", style = AppTypography.bodySmall, color = AppColors.TextSecondary)
            }

            HorizontalDivider(color = AppColors.DividerColor)

            Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                // السلفة/السحب للنشط فقط — المنتهية خدمته لا زر له،
                // والحارس نفسه في EmployeesViewModel.addWithdrawal.
                if (canWithdraw && isActive) {
                    OutlinedButton(onClick = onWithdraw, modifier = Modifier.weight(1f)) {
                        Text("سلفة / سحب", style = MaterialTheme.typography.bodySmall)
                    }
                }
                if (canUpdate) {
                    TextButton(onClick = onEdit) { Text("تعديل", style = MaterialTheme.typography.bodySmall, color = AppColors.InfoColor) }
                    if (isActive) {
                        TextButton(onClick = onTerminate) {
                            Text("إنهاء", style = MaterialTheme.typography.bodySmall, color = AppColors.DangerColor)
                        }
                    } else {
                        TextButton(onClick = onReactivate) {
                            Text("تنشيط", style = MaterialTheme.typography.bodySmall, color = AppColors.SuccessColor)
                        }
                    }
                }
                if (canDelete) {
                    TextButton(onClick = onDelete) {
                        Text("حذف", style = MaterialTheme.typography.bodySmall, color = AppColors.DangerColor)
                    }
                }
            }
        }
    }
}

@Composable
private fun EmpCell(label: String, value: String) {
    Column(horizontalAlignment = Alignment.CenterHorizontally) {
        Text(value, style = AppTypography.titleSmall, fontWeight = FontWeight.SemiBold, color = AppColors.TextPrimary)
        Text(label, style = AppTypography.labelSmall, color = AppColors.TextSecondary)
    }
}

@Composable
private fun WithdrawalDialog(
    employee: Employee,
    onDismiss: () -> Unit,
    onConfirm: (Double, String, String?, String, Boolean) -> Unit
) {
    val currentHotelDayKey = rememberHotelDayKey()
    val crossing = rememberHotelDayCrossing(currentHotelDayKey)
    val canWithdrawLive = rememberCurrentUser()
        ?.canWithdrawEmployee == true
    var amount by remember { mutableStateOf("") }
    var amountError by remember { mutableStateOf<String?>(null) }
    var type by remember { mutableStateOf("سلفة") }
    var reason by remember { mutableStateOf("") }
    val types = listOf("سلفة", "سحب راتب", "خصم")

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("عملية مالية — ${employee.name}") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    types.forEach { t ->
                        FilterChip(selected = type == t, onClick = { type = t }, label = { Text(t, style = MaterialTheme.typography.bodySmall) })
                    }
                }
                MarinaOutlinedTextField(
                    value = amount,
                    onValueChange = { amount = CurrencyFormatter.normalizeAmountInput(it); amountError = null },
                    label = { Text("المبلغ (ريال)") },
                    isError = amountError != null,
                    supportingText = amountError?.let { { Text(it) } },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                    singleLine = true
                )
                MarinaOutlinedTextField(
                    value = reason,
                    onValueChange = { reason = it },
                    label = { Text("ملاحظات (اختياري)") },
                    singleLine = true
                )
                Text(
                    "تاريخ اليوم الفندقي: $currentHotelDayKey",
                    style = AppTypography.labelSmall,
                    color = AppColors.TextSecondary
                )
                HotelDayCrossingNotice(
                    crossing = crossing,
                    currentHotelDayKey = currentHotelDayKey
                )
                if (!canWithdrawLive) {
                    Text(
                        "سُحبت صلاحية السلفة/السحب — التأكيد معطّل",
                        color = AppColors.DangerColor,
                        style = AppTypography.bodySmall,
                        fontWeight = FontWeight.Bold
                    )
                }
            }
        },
        confirmButton = {
            TextButton(
                onClick = {
                    val value = CurrencyFormatter.parseAmount(amount)
                    if (value == null || value <= 0) {
                        amountError = "أدخل مبلغاً صحيحاً أكبر من صفر (ريالات كاملة)"
                        return@TextButton
                    }
                    onConfirm(
                        value, type, reason.ifBlank { null },
                        crossing.openedHotelDayKey,
                        !crossing.needsAcknowledgement(currentHotelDayKey)
                    )
                },
                enabled = canWithdrawLive &&
                    !crossing.needsAcknowledgement(currentHotelDayKey)
            ) { Text("تسجيل", color = AppColors.PrimaryColor, fontWeight = FontWeight.Bold) }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("إلغاء") }
        }
    )
}

@Composable
private // الحوار طويل شكلياً فقط: إعادة تنسيق أسطر الاستدعاءات (حارس الأرقام
// الإنجليزية) رفعت عدّاد الأسطر فوق 60؛ المنطق نفسه لم يتغير.
@Suppress("LongMethod")
fun EmployeeDialog(
    employee: Employee?,
    onDismiss: () -> Unit,
    onSave: (Employee) -> Unit
) {
    var name by remember { mutableStateOf(employee?.name ?: "") }
    var position by remember { mutableStateOf(employee?.position?.takeIf { it.isNotBlank() && !it.contains("employed") } ?: "موظف") }
    var salary by remember { mutableStateOf(if ((employee?.basicSalary ?: 0.0) > 0) employee!!.basicSalary.toInt().toString() else "") }
    var salaryError by remember { mutableStateOf<String?>(null) }
    var phone by remember { mutableStateOf(employee?.phone ?: "") }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(if (employee == null) "إضافة موظف" else "تعديل الموظف", style = AppTypography.titleLarge) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                MarinaOutlinedTextField(
                    value = name,
                    onValueChange = { name = it },
                    label = { Text("الاسم") },
                    singleLine = true
                )
                MarinaOutlinedTextField(
                    value = position,
                    onValueChange = { position = it },
                    label = { Text("المنصب") },
                    singleLine = true
                )
                MarinaOutlinedTextField(
                    value = salary,
                    onValueChange = { salary = CurrencyFormatter.normalizeAmountInput(it); salaryError = null },
                    label = { Text("الراتب الأساسي (ريال)") },
                    isError = salaryError != null,
                    supportingText = salaryError?.let { { Text(it) } },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                    singleLine = true
                )
                MarinaOutlinedTextField(
                    value = phone,
                    onValueChange = { phone = CurrencyFormatter.normalizePhoneInput(it) },
                    label = { Text("الهاتف") },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Phone),
                    singleLine = true
                )
            }
        },
        confirmButton = {
            TextButton(
                onClick = {
                    if (name.isBlank()) return@TextButton
                    val parsedSalary = if (salary.isBlank()) 0.0
                        else CurrencyFormatter.parseAmount(salary)
                    if (parsedSalary == null) {
                        salaryError = "أدخل راتباً صحيحاً (ريالات كاملة) أو اتركه فارغاً"
                        return@TextButton
                    }
                    onSave(
                        (employee ?: Employee()).copy(
                            name = name.trim(),
                            position = position.trim(),
                            basicSalary = parsedSalary,
                            phone = phone.trim(),
                            status = employee?.status?.ifBlank { "نشط" } ?: "نشط"
                        )
                    )
                }
            ) { Text("حفظ", color = AppColors.PrimaryColor, fontWeight = FontWeight.Bold) }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("إلغاء") }
        }
    )
}
