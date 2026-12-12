package com.marina.marina.presentation.reports

import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.hilt.navigation.compose.hiltViewModel
import com.marina.marina.domain.util.BookingFinancials
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.ui.theme.AppColors
import com.marina.marina.ui.theme.MarinaPalette
import com.marina.marina.ui.theme.AppTypography
import com.marina.marina.ui.theme.MarinaTheme
import com.marina.marina.util.PdfExporter
import com.marina.marina.components.MarinaBackButton
import com.marina.marina.components.MarinaTopAppBar

/** تقرير مدفوعات النزلاء التفصيلي — UI port of `guest_payments_detail_report_screen.dart`. */
@Composable
fun GuestDetailReportScreen(
    onBack: () -> Unit = {},
    viewModel: GuestDetailReportViewModel = hiltViewModel()
) {
    val state by viewModel.state.collectAsState()
    val context = LocalContext.current
    val rows = remember(state) { viewModel.filteredRows() }
    LaunchedEffect(rows) { viewModel.recalcTotals(rows) }

    MarinaTheme {
        Scaffold(
            containerColor = AppColors.BackgroundColor,
            topBar = {
                MarinaTopAppBar(
                    title = {
                        Column {
                            Text("مارينا هوتيل", style = AppTypography.titleLarge)
                            Text("تقرير مدفوعات النزلاء التفصيلي", fontSize = 11.sp, color = AppColors.TextSecondary)
                        }
                    },
                    navigationIcon = {
                        MarinaBackButton(onClick = onBack)
                    },
                    colors = TopAppBarDefaults.topAppBarColors(
                        containerColor = AppColors.SurfaceColor,
                        titleContentColor = AppColors.TextPrimary
                    )
                )
            }
        ) { padding ->
            Column(modifier = Modifier.fillMaxSize().padding(padding)) {
                // Search + filters + sort (Dart header controls).
                Column(modifier = Modifier.padding(horizontal = 16.dp, vertical = 6.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    OutlinedTextField(
                        value = state.searchQuery,
                        onValueChange = { viewModel.setSearch(it) },
                        modifier = Modifier.fillMaxWidth(),
                        placeholder = { Text("بحث (الاسم، الغرفة، الهاتف)", fontSize = 12.sp) },
                        singleLine = true,
                        shape = RoundedCornerShape(12.dp)
                    )
                    Row(modifier = Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        FilterChip(selected = state.showOnlyActive, onClick = { viewModel.setShowOnlyActive(!state.showOnlyActive) },
                            label = { Text("النشطة فقط", fontSize = 11.sp) })
                        listOf("all" to "الكل", "partial" to "دفع جزئي", "unpaid" to "غير مدفوع", "overpaid" to "زيادة").forEach { (key, label) ->
                            FilterChip(
                                selected = state.filterStatus == key,
                                onClick = { viewModel.setFilterStatus(key) },
                                label = { Text(label, fontSize = 11.sp) }
                            )
                        }
                    }
                    Row(modifier = Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        listOf("room" to "ترتيب: الغرفة", "remaining" to "ترتيب: المتبقي", "name" to "ترتيب: الاسم").forEach { (key, label) ->
                            FilterChip(
                                selected = state.sortBy == key,
                                onClick = { viewModel.setSortBy(key) },
                                label = { Text(label, fontSize = 11.sp) }
                            )
                        }
                    }
                }

                // Summary bar (Dart l.644-680).
                OutlinedCard(
                    shape = RoundedCornerShape(12.dp),
                    colors = CardDefaults.cardColors(containerColor = Color.Transparent),
                    modifier = Modifier.padding(horizontal = 16.dp).fillMaxWidth()
                ) {
                    Row(
                        modifier = Modifier
                            .background(Brush.horizontalGradient(listOf(MarinaPalette.OceanDeep, MarinaPalette.OceanDeep)), RoundedCornerShape(12.dp))
                            .padding(12.dp)
                            .fillMaxWidth(),
                        horizontalArrangement = Arrangement.SpaceBetween
                    ) {
                        SummaryBarItem("النزلاء", "${rows.size}")
                        SummaryBarItem("المستحق", CurrencyFormatter.formatAmount(state.totalDue))
                        SummaryBarItem("المحصل", CurrencyFormatter.formatAmount(state.totalPaid))
                        SummaryBarItem("المتبقي", CurrencyFormatter.formatAmount(state.totalRemaining))
                        // نظير شريط الملخص في Dart (l.723-730): الزيادة تظهر
                        // عند وجود أرصدة دائنة للنزلاء.
                        if (state.totalSurplus > 0) {
                            SummaryBarItem("زيادة", CurrencyFormatter.formatAmount(state.totalSurplus))
                        }
                    }
                }

                if (state.isLoading) {
                    Box(modifier = Modifier.fillMaxWidth().weight(1f), contentAlignment = Alignment.Center) {
                        CircularProgressIndicator()
                    }
                } else if (rows.isEmpty()) {
                    Box(modifier = Modifier.fillMaxWidth().weight(1f), contentAlignment = Alignment.Center) {
                        ReportEmptyCard("لا توجد بيانات تطابق معايير البحث", "")
                    }
                } else {
                    LazyColumn(
                        modifier = Modifier.weight(1f),
                        contentPadding = PaddingValues(16.dp),
                        verticalArrangement = Arrangement.spacedBy(10.dp)
                    ) {
                        items(rows.size, key = { rows[it].booking.id }) { index ->
                            GuestDetailCard(rows[index]) {
                                val phone = BookingFinancials.cleanAndFormatPhone(rows[index].booking.guestPhone)
                                PdfExporter.openWhatsAppText(context, phone, viewModel.buildGuestStatement(rows[index]))
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun SummaryBarItem(label: String, value: String) {
    Column(horizontalAlignment = Alignment.CenterHorizontally) {
        Text(value, color = Color.White, fontWeight = FontWeight.Bold, fontSize = 12.sp)
        Text(label, color = Color.White.copy(alpha = 0.8f), fontSize = 9.sp)
    }
}

@Composable
private fun GuestDetailCard(row: GuestDetailRow, onShare: () -> Unit) {
    val b = row.booking
    OutlinedCard(
        colors = CardDefaults.cardColors(containerColor = AppColors.SurfaceColor),
        shape = RoundedCornerShape(12.dp),
        elevation = CardDefaults.cardElevation(defaultElevation = 1.dp),
        modifier = Modifier.fillMaxWidth()
    ) {
        Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically
            ) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text(
                        "غرفة ${b.roomNumber}", fontSize = 11.sp, color = Color.White, fontWeight = FontWeight.Bold,
                        modifier = Modifier.background(MarinaPalette.OceanDeep, RoundedCornerShape(8.dp)).padding(horizontal = 8.dp, vertical = 3.dp)
                    )
                    Text(b.guestName.ifBlank { "ضيف" }, fontWeight = FontWeight.Bold, fontSize = 13.sp)
                }
                Column(horizontalAlignment = Alignment.End) {
                    Text("سعر الليلة: ${CurrencyFormatter.formatAmount(row.nightlyRate)} ريال", fontSize = 10.sp, color = AppColors.TextSecondary)
                    Text(
                        if (b.remainingBalanceCached >= 0) "متبقي: ${CurrencyFormatter.formatAmount(b.remainingBalanceCached)}" else "رصيد للنزيل: ${CurrencyFormatter.formatAmount(-b.remainingBalanceCached)}",
                        fontSize = 11.sp, fontWeight = FontWeight.Bold,
                        color = if (b.remainingBalanceCached > 0) AppColors.DangerColor else AppColors.SuccessColor
                    )
                }
            }

            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween
            ) {
                Text("الدخول: ${b.checkinDate.take(10)}", fontSize = 10.sp, color = AppColors.TextSecondary)
                Text("الليالي المدفوعة: ${row.paidNights} ليلة", fontSize = 10.sp, color = AppColors.TextSecondary)
                row.autoCheckoutMillis?.let {
                    Text(
                        (if (row.isAutoExtended) "المغادرة المخططة (مُمدَّدة)" else "المغادرة المخططة (محسوبة)") + ": " + HotelTimeEngine.formatDisplayDateOnly(it),
                        fontSize = 10.sp, color = if (row.isAutoExtended) AppColors.WarningColor else AppColors.TextSecondary
                    )
                }
            }

            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                MiniStat("المقضية", "${row.actualDays}", Modifier.weight(1f))
                // نظير `_buildDaysSection` (Dart l.1039-1085): إما تمديد
                // (+أيام) أو متبقية (حتى المغادرة المخططة)، والمخططة = الليالي
                // المدفوعة فعلاً لا المتوقعة.
                MiniStat(
                    if (row.autoOverdueDays > 0) "إضافية (تمديد)" else "المتبقية",
                    if (row.autoOverdueDays > 0) "+${row.autoOverdueDays}" else "${row.nightsUntilPlanned}",
                    Modifier.weight(1f)
                )
                MiniStat("المخططة", "${row.paidNights}", Modifier.weight(1f))
                MiniStat("المدفوع", CurrencyFormatter.formatAmount(b.totalPaidCached), Modifier.weight(1f))

                // تنبيه التأخير (نظير `_buildOverdueAlert` Dart l.1171-1196).
                if (row.autoOverdueDays > 0) {
                    Text(
                        "تجاوز موعد المغادرة بـ ${row.autoOverdueDays} يوم (تكلفة إضافية: " +
                            "${CurrencyFormatter.formatAmount(row.overdueCost)} ريال)",
                        fontSize = 10.sp, fontWeight = FontWeight.Bold,
                        color = AppColors.DangerColor,
                        modifier = Modifier
                            .fillMaxWidth()
                            .background(AppColors.DangerColor.copy(alpha = 0.08f), RoundedCornerShape(6.dp))
                            .padding(horizontal = 8.dp, vertical = 4.dp)
                    )
                }
            }

            // Coverage progress (Dart l.1116+).
            Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                    Text("تغطية التكاليف الحالية", fontSize = 9.sp, color = AppColors.TextSecondary)
                    Text("${"%.0f".format(row.paidPercent)}%", fontSize = 9.sp, color = AppColors.TextSecondary)
                }
                LinearProgressIndicator(
                    progress = { (row.paidPercent / 100.0).coerceIn(0.0, 1.0).toFloat() },
                    modifier = Modifier.fillMaxWidth().height(6.dp),
                    color = if (row.paidPercent >= 100) AppColors.SuccessColor else AppColors.WarningColor,
                    trackColor = AppColors.LightGray
                )
            }

            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically
            ) {
                Column {
                    Text(
                        "إجمالي العقد: ${CurrencyFormatter.formatAmount(b.totalDueCached)} ريال",
                        fontSize = 10.sp, color = AppColors.TextSecondary
                    )
                    // نظير الصف المالي في Dart (l.1139-1163): إجمالي المدفوع.
                    Text(
                        "إجمالي المدفوع: ${CurrencyFormatter.formatAmount(b.totalPaidCached)} ريال",
                        fontSize = 10.sp, color = AppColors.SuccessColor
                    )
                }
                TextButton(onClick = onShare, contentPadding = PaddingValues(horizontal = 8.dp)) {
                    Text("إرسال كشف (واتساب)", fontSize = 10.sp, color = AppColors.SuccessColor)
                }
            }
        }
    }
}

@Composable
private fun MiniStat(label: String, value: String, modifier: Modifier = Modifier) {
    Column(
        modifier = modifier.background(AppColors.LightGray, RoundedCornerShape(8.dp)).padding(vertical = 6.dp),
        horizontalAlignment = Alignment.CenterHorizontally
    ) {
        Text(value, fontSize = 12.sp, fontWeight = FontWeight.Bold, color = AppColors.TextPrimary)
        Text(label, fontSize = 9.sp, color = AppColors.TextSecondary)
    }
}
