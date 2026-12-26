package com.marina.marina.presentation.reports

import androidx.compose.material3.MaterialTheme

import androidx.compose.foundation.background
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.hilt.navigation.compose.hiltViewModel
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.ui.theme.ReferenceLayout
import com.marina.marina.ui.theme.AppColors
import com.marina.marina.ui.theme.AppTypography
import com.marina.marina.ui.theme.MarinaTheme
import com.marina.marina.util.PdfExporter
import com.marina.marina.components.MarinaBackButton
import com.marina.marina.components.MarinaTopAppBar
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import com.marina.marina.ui.components.MarinaCard
import com.marina.marina.ui.components.MarinaCardVariant
import com.marina.marina.ui.components.MarinaTone
import com.marina.marina.ui.components.MarinaSearchTextField

// ---------------------------------------------------------------------------
// التقرير المخزني — UI port of `inventory_report_screen.dart`
// ---------------------------------------------------------------------------

@Composable
fun InventoryReportScreen(
    onBack: () -> Unit = {},
    viewModel: InventoryReportViewModel = hiltViewModel()
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val context = LocalContext.current

    MarinaTheme {
        Scaffold(
            containerColor = AppColors.BackgroundColor,
            topBar = {
                MarinaTopAppBar(
                    title = { Text("التقرير المخزني", style = AppTypography.titleLarge) },
                    navigationIcon = {
                        MarinaBackButton(onClick = onBack)
                    },
                    actions = {
                        PdfExportButton(
                            enabled = state.rows.isNotEmpty() && state.canExport,
                            shareTitle = "التقرير المخزني"
                        ) { exportInventoryPdf(it, state) }
                    },
                    colors = TopAppBarDefaults.topAppBarColors(
                        containerColor = AppColors.SurfaceColor,
                        titleContentColor = AppColors.TextPrimary
                    )
                )
            }
        ) { padding ->
            LazyColumn(
                modifier = Modifier.fillMaxSize().padding(padding),
                contentPadding = PaddingValues(horizontal = 12.dp, vertical = 8.dp),
                verticalArrangement = Arrangement.spacedBy(ReferenceLayout.ReportSectionGap)
            ) {
                item {
                    ReportDateFilter(range = state.range, onChange = { viewModel.setRange(it) })
                }
                item {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        Text("التصنيف:", style = MaterialTheme.typography.bodySmall, color = AppColors.TextSecondary)
                        Row(modifier = Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                            FilterChip(
                                selected = state.selectedCategory == null,
                                onClick = { viewModel.setCategory(null) },
                                label = { Text("الكل", style = MaterialTheme.typography.bodySmall) }
                            )
                            state.categories.forEach { category ->
                                FilterChip(
                                    selected = state.selectedCategory == category,
                                    onClick = { viewModel.setCategory(category) },
                                    label = { Text(category, style = MaterialTheme.typography.bodySmall) }
                                )
                            }
                        }
                        Spacer(modifier = Modifier.weight(1f))
                        ReportSearchButton(onClick = { viewModel.fetch() }, loading = state.isLoading)
                    }
                }

                if (state.error != null) {
                    item {
                        ReportErrorBanner(
                            error = state.error,
                            isStale = state.isStale,
                            onRetry = { viewModel.fetch() }
                        )
                    }
                }

                // Summary tiles (Dart l.283-289).
                item {
                    Row(horizontalArrangement = Arrangement.spacedBy(6.dp), modifier = Modifier.fillMaxWidth()) {
                        ReportStat("الأصناف", "${state.rows.size}", MarinaTone.Primary, Modifier.weight(1f))
                        ReportStat("تحت الحد", "${state.lowStockCount}", MarinaTone.Warning, Modifier.weight(1f))
                        ReportStat("الوارد", CurrencyFormatter.formatAmount(state.totalIn), MarinaTone.Success, Modifier.weight(1f))
                        ReportStat("الصرف", CurrencyFormatter.formatAmount(state.totalOut), MarinaTone.Danger, Modifier.weight(1f))
                    }
                }

                if (state.rows.isEmpty() && !state.isLoading && state.error == null) {
                    item { ReportEmptyCard("لا توجد بيانات مخزنية", "لا توجد أصناف نشطة أو حركات ضمن الفترة المحددة.") }
                } else {
                    items(state.rows.size, key = { state.rows[it].item.id }) { index ->
                        val row = state.rows[index]
                        MarinaCard(modifier = Modifier.fillMaxWidth()) {
                            Row(
                                modifier = Modifier.padding(12.dp).fillMaxWidth(),
                                horizontalArrangement = Arrangement.spacedBy(10.dp),
                                verticalAlignment = Alignment.CenterVertically
                            ) {
                                Text(
                                    if (row.isLowStock) "⚠️" else "📦",
                                    fontSize = 18.sp
                                )
                                Column(modifier = Modifier.weight(1f)) {
                                    Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
                                        Text(row.item.name, fontWeight = FontWeight.Bold, fontSize = 13.sp)
                                        if (row.isLowStock) {
                                            Text(
                                                "تحت الحد", fontSize = 11.sp, color = AppColors.WarningColor,
                                                modifier = Modifier.background(AppColors.AccentSoft, RoundedCornerShape(6.dp)).padding(horizontal = 4.dp, vertical = 1.dp)
                                            )
                                        }
                                    }
                                    Text(
                                        "التصنيف: ${row.item.category ?: "غير مصنف"} • الحد الأدنى: ${row.item.minimumQuantity.toInt()} ${row.item.unit}",
                                        fontSize = 11.sp, color = AppColors.TextSecondary
                                    )
                                    Text(
                                        "وارد ${row.totalIn.toInt()} • صرف ${row.totalOut.toInt()} • تسويات ${row.totalAdjustment.toInt()} • حركات ${row.movementCount}",
                                        fontSize = 11.sp, color = AppColors.TextSecondary
                                    )
                                }
                                Text(
                                    "${row.item.currentQuantity.toInt()} ${row.item.unit}",
                                    fontWeight = FontWeight.Bold, style = MaterialTheme.typography.bodyMedium,
                                    color = if (row.isLowStock) AppColors.WarningColor else AppColors.SuccessColor
                                )
                            }
                        }
                    }
                }
            }
        }
    }
}

/**
 * نظير InventoryReportPdf في Dart: سطر رأس إضافي بالتصنيف، بطاقة
 * ملخص 6 صفوف ملتصقة بالرأس، جدول intrinsic بلا عنوان ولا إحصاءات.
 */
private fun exportInventoryPdf(context: android.content.Context, state: InventoryReportUiState): java.io.File {
    return PdfExporter.buildReport(
        context = context,
        reportTitle = "التقرير المخزني",
        periodText = "الفترة من تاريخ ${state.range.fromHotelDayKey} إلى تاريخ ${state.range.toHotelDayKey}",
        extraHeaderLine = state.selectedCategory ?: "الأصناف النشطة",
        blocks = listOf(
            PdfExporter.PdfBlock.InfoCard(
                title = "ملخص التقرير",
                rows = listOf(
                    PdfExporter.InfoRow.KeyValue("عدد الأصناف", "${state.rows.size}"),
                    PdfExporter.InfoRow.KeyValue("تحت الحد الأدنى", "${state.lowStockCount}"),
                    PdfExporter.InfoRow.KeyValue("إجمالي الوارد", "${state.totalIn.toInt()}"),
                    PdfExporter.InfoRow.KeyValue("إجمالي الصرف", "${state.totalOut.toInt()}"),
                    PdfExporter.InfoRow.KeyValue("إجمالي التسويات", "${state.totalAdjustment.toInt()}"),
                    PdfExporter.InfoRow.KeyValue("عدد الحركات", "${state.movementCount}")
                )
            ),
            PdfExporter.PdfBlock.Spacer(12f),
            PdfExporter.PdfBlock.Table(
                PdfExporter.PdfTable(
                    headers = listOf(
                        "م", "الصنف", "التصنيف", "الرصيد", "الحد الأدنى",
                        "وارد", "صرف", "تسويات", "الحركات"
                    ),
                    rows = state.rows.mapIndexed { i, row ->
                        listOf(
                            "${i + 1}", row.item.name, row.item.category ?: "-",
                            "${row.item.currentQuantity.toInt()} ${row.item.unit}",
                            "${row.item.minimumQuantity.toInt()}",
                            "${row.totalIn.toInt()}", "${row.totalOut.toInt()}",
                            "${row.totalAdjustment.toInt()}", "${row.movementCount}"
                        )
                    }
                    // بلا columnWeights: عرض intrinsic كما Dart.
                )
            )
        ),
        fileName = PdfExporter.generateFileName("التقرير المخزني")
    )
}

// ---------------------------------------------------------------------------
// تقرير سحبيات الرواتب — UI port of `salary_withdrawals_report_screen.dart`
// ---------------------------------------------------------------------------

@Composable
fun SalaryWithdrawalsReportScreen(
    onBack: () -> Unit = {},
    viewModel: SalaryReportViewModel = hiltViewModel()
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val context = LocalContext.current
    var employeePickerExpanded by remember { mutableStateOf(false) }
    var employeeQuery by remember { mutableStateOf("") }

    MarinaTheme {
        Scaffold(
            containerColor = AppColors.BackgroundColor,
            topBar = {
                MarinaTopAppBar(
                    title = { Text("تقرير سحبيات الرواتب", style = AppTypography.titleLarge) },
                    navigationIcon = {
                        MarinaBackButton(onClick = onBack)
                    },
                    actions = {
                        PdfExportButton(
                            enabled = state.rows.isNotEmpty() && state.canExport,
                            shareTitle = "تقرير سحبيات الرواتب"
                        ) { exportSalaryPdf(it, state) }
                    },
                    colors = TopAppBarDefaults.topAppBarColors(
                        containerColor = AppColors.SurfaceColor,
                        titleContentColor = AppColors.TextPrimary
                    )
                )
            }
        ) { padding ->
            LazyColumn(
                modifier = Modifier.fillMaxSize().padding(padding),
                contentPadding = PaddingValues(horizontal = 12.dp, vertical = 8.dp),
                verticalArrangement = Arrangement.spacedBy(ReferenceLayout.ReportSectionGap)
            ) {
                item {
                    ReportDateFilter(range = state.range, onChange = { viewModel.setRange(it) })
                }
                item {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        Text("الموظف:", style = MaterialTheme.typography.bodySmall, color = AppColors.TextSecondary)
                        // منتقي بحثي بكل النشطين — لا قطع عند 12 موظفاً
                        // يخفي الباقين بلا أي مؤشر.
                        Box(modifier = Modifier.weight(1f)) {
                            OutlinedButton(
                                onClick = { employeePickerExpanded = true },
                                modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp)
                            ) {
                                Text(
                                    state.selectedEmployeeName
                                        ?: "الكل (${state.employeeOptions.size} موظف)",
                                    style = MaterialTheme.typography.bodySmall,
                                    maxLines = 1
                                )
                            }
                            DropdownMenu(
                                expanded = employeePickerExpanded,
                                onDismissRequest = { employeePickerExpanded = false },
                                modifier = Modifier.width(320.dp)
                            ) {
                                Column(modifier = Modifier.padding(horizontal = 12.dp, vertical = 8.dp)) {
                                    MarinaSearchTextField(
                                        value = employeeQuery,
                                        onValueChange = {
                                            employeeQuery = CurrencyFormatter.normalizeDigits(it)
                                        },
                                        placeholder = "ابحث باسم الموظف..."
                                    )
                                }
                                val query = employeeQuery.trim()
                                val visibleOptions = if (query.isBlank()) {
                                    state.employeeOptions
                                } else {
                                    state.employeeOptions.filter {
                                        it.name.contains(query, ignoreCase = true)
                                    }
                                }
                                LazyColumn(modifier = Modifier.heightIn(max = 360.dp)) {
                                    item(key = "all-employees") {
                                        DropdownMenuItem(
                                            text = { Text("الكل (${state.employeeOptions.size})") },
                                            onClick = {
                                                viewModel.setEmployee(null)
                                                employeePickerExpanded = false
                                                employeeQuery = ""
                                            },
                                            modifier = Modifier.heightIn(min = 48.dp)
                                        )
                                    }
                                    items(visibleOptions, key = { it.uuid ?: "employee-${it.id}" }) { option ->
                                        DropdownMenuItem(
                                            text = { Text(option.name) },
                                            onClick = {
                                                viewModel.setEmployee(option.uuid)
                                                employeePickerExpanded = false
                                                employeeQuery = ""
                                            },
                                            modifier = Modifier.heightIn(min = 48.dp)
                                        )
                                    }
                                    if (visibleOptions.isEmpty()) {
                                        item(key = "no-employee-match") {
                                            Text(
                                                "لا موظف مطابق للبحث",
                                                modifier = Modifier.padding(16.dp),
                                                color = AppColors.TextSecondary
                                            )
                                        }
                                    }
                                }
                            }
                        }
                        ReportSearchButton(onClick = { viewModel.fetch() }, loading = state.isLoading)
                    }
                }

                if (state.error != null) {
                    item {
                        ReportErrorBanner(
                            error = state.error,
                            isStale = state.isStale,
                            onRetry = { viewModel.fetch() }
                        )
                    }
                }

                // Summary strip (Dart l.517-558).
                item {
                    MarinaCard(
                        modifier = Modifier.fillMaxWidth(),
                        variant = MarinaCardVariant.Section,
                        containerColor = AppColors.InfoContainerColor
                    ) {
                        Row(
                            modifier = Modifier.padding(12.dp).fillMaxWidth(),
                            horizontalArrangement = Arrangement.SpaceBetween,
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            Text(
                                "سحبيات: ${state.selectedEmployeeName ?: "جميع الموظفين"} — ${state.rows.size} عملية",
                                style = MaterialTheme.typography.bodySmall, color = AppColors.PrimaryColor
                            )
                            Text(
                                "${CurrencyFormatter.formatAmount(state.totalAmount)} ريال",
                                fontWeight = FontWeight.Bold, fontSize = 15.sp, color = AppColors.PrimaryColor
                            )
                        }
                    }
                }

                if (state.rows.isEmpty() && !state.isLoading && state.error == null) {
                    item { ReportEmptyCard("لا توجد بيانات", "لم يتم العثور على سحبيات رواتب ضمن النطاق المحدد.") }
                } else {
                    state.groups.forEach { group ->
                        item(key = "salary_group_${group.employeeKey}") {
                            MarinaCard(modifier = Modifier.fillMaxWidth()) {
                                Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                                    Row(
                                        modifier = Modifier.fillMaxWidth(),
                                        horizontalArrangement = Arrangement.SpaceBetween,
                                        verticalAlignment = Alignment.CenterVertically
                                    ) {
                                        Text(group.employeeName, fontWeight = FontWeight.Bold, fontSize = 13.sp, color = AppColors.PrimaryColor)
                                        Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
                                            Text("${group.txCount} عملية", fontSize = 11.sp, color = AppColors.TextSecondary)
                                            Text(
                                                CurrencyFormatter.formatAmount(group.totalAmount),
                                                fontWeight = FontWeight.Bold, color = AppColors.InfoColor, style = MaterialTheme.typography.bodyMedium
                                            )
                                        }
                                    }
                                    HorizontalDivider(color = AppColors.DividerColor.copy(alpha = 0.5f))
                                    group.rows.forEach { row ->
                                        val w = row.withdrawal
                                        Row(
                                            modifier = Modifier.fillMaxWidth().padding(vertical = 3.dp),
                                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                                            verticalAlignment = Alignment.CenterVertically
                                        ) {
                                            Text(if (row.isDeduction) "➖" else "👛", fontSize = 13.sp)
                                            Column(modifier = Modifier.weight(1f)) {
                                                Row(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
                                                    Text(
                                                        if (row.isDeduction) "خصم" else "سحب",
                                                        fontSize = 11.sp, color = if (row.isDeduction) AppColors.DangerColor else AppColors.WarningColor,
                                                        modifier = Modifier.background(
                                                            (if (row.isDeduction) AppColors.DangerColor else AppColors.WarningColor).copy(alpha = 0.12f),
                                                            RoundedCornerShape(6.dp)
                                                        ).padding(horizontal = 4.dp, vertical = 1.dp)
                                                    )
                                                    Text(
                                                        run {
                                                            // التاريخ يوم السحبة الفندقي المحلول؛ الوقت وحده فعلي من createdAt.
                                                            val dateOnly = com.marina.marina.domain.util.HotelTimeEngine
                                                                .resolveWithdrawalHotelDayKey(w.hotelDayKey, w.withdrawDate)
                                                                ?.replace('-', '/') ?: "—"
                                                            row.createdAtMillis?.let {
                                                                "$dateOnly ${SimpleDateFormat("HH:mm", Locale.US).apply { timeZone = java.util.TimeZone.getTimeZone("Asia/Aden") }.format(Date(it))}"
                                                            } ?: dateOnly
                                                        },
                                                        fontSize = 11.sp, color = AppColors.TextSecondary
                                                    )
                                                }
                                                w.reason?.takeIf { it.isNotBlank() && !it.startsWith("exp_") }?.let {
                                                    Text(it, fontSize = 11.sp, color = AppColors.TextSecondary, maxLines = 1)
                                                }
                                                w.description?.let {
                                                    if (it.isNotBlank()) Text(it, fontSize = 11.sp, color = AppColors.TextSecondary, maxLines = 1)
                                                }
                                                // سطر الإسناد: منفّذ السحب → الجهاز → تلميح الساعة المتجهية
                                                // (نظير Dart l.443-444 و l.1044-1071).
                                                row.attribution?.let {
                                                    Text("سجّله: $it", fontSize = 11.sp, color = AppColors.TextSecondary, maxLines = 1)
                                                }
                                            }
                                            Text(
                                                CurrencyFormatter.formatAmount(w.amount),
                                                fontWeight = FontWeight.Bold, fontSize = 13.sp,
                                                color = if (row.isDeduction) AppColors.DangerColor else AppColors.InfoColor
                                            )
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

/**
 * نظير SalaryWithdrawalsReportPdf في Dart: بطاقة معلومات بعنوان،
 * جدول intrinsic بلا عنوان ولا إحصاءات، أعمدة تاريخ/مبلغ/نوع/
 * سبب/ملاحظات وموظف أخيراً عند غياب فلتر الموظف.
 */
private fun exportSalaryPdf(context: android.content.Context, state: SalaryReportUiState): java.io.File {
    val isAll = state.selectedEmployeeUuid == null
    val headers = if (isAll) {
        listOf("التاريخ", "المبلغ", "النوع", "السبب", "الملاحظات", "الموظف")
    } else {
        listOf("التاريخ", "المبلغ", "النوع", "السبب", "الملاحظات")
    }
    return PdfExporter.buildReport(
        context = context,
        reportTitle = "تقرير سحبيات الرواتب",
        periodText = "الفترة من تاريخ ${state.range.fromHotelDayKey} إلى تاريخ ${state.range.toHotelDayKey}",
        blocks = listOf(
            PdfExporter.PdfBlock.Spacer(16f),
            PdfExporter.PdfBlock.InfoCard(
                title = "تقرير سحبيات الرواتب",
                rows = listOf(
                    PdfExporter.InfoRow.KeyValue(
                        "الفترة",
                        "من ${state.range.fromHotelDayKey} إلى ${state.range.toHotelDayKey}"
                    ),
                    PdfExporter.InfoRow.KeyValue(
                        "الموظف", state.selectedEmployeeName ?: "الكل"
                    ),
                    PdfExporter.InfoRow.KeyValue("عدد السجلات", "${state.rows.size}")
                )
            ),
            PdfExporter.PdfBlock.Spacer(12f),
            PdfExporter.PdfBlock.Table(
                PdfExporter.PdfTable(
                    headers = headers,
                    rows = state.rows.map { row ->
                        val w = row.withdrawal
                        val cells = listOf(
                            com.marina.marina.domain.util.HotelTimeEngine
                                .resolveWithdrawalHotelDayKey(w.hotelDayKey, w.withdrawDate)
                                ?.replace('-', '/') ?: "—",
                            CurrencyFormatter.formatAmount(w.amount),
                            w.withdrawalType.ifBlank { "سحب" },
                            w.reason?.takeIf { it.isNotBlank() && !it.startsWith("exp_") } ?: "-",
                            w.description?.takeIf { it.isNotBlank() } ?: "-"
                        )
                        if (isAll) cells + row.employeeDisplayName else cells
                    },
                    totalRow = listOf(
                        "الإجمالي", CurrencyFormatter.formatAmount(state.totalAmount)
                    ) + List(headers.size - 2) { "" }
                    // بلا columnWeights: عرض intrinsic كما Dart.
                )
            )
        ),
        fileName = PdfExporter.generateFileName(
            if (isAll) "تقرير سحبيات الرواتب" else "سحبيات راتب ${state.selectedEmployeeName ?: ""}"
        )
    )
}
