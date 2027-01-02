package com.marina.marina.presentation.payments

import androidx.compose.material3.MaterialTheme

import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import com.marina.marina.presentation.common.MarinaOutlinedTextField
import androidx.compose.runtime.*
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.hilt.navigation.compose.hiltViewModel
import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.ui.components.MarinaPullToRefresh
import com.marina.marina.ui.components.MarinaCard
import com.marina.marina.ui.components.MarinaCardVariant
import com.marina.marina.ui.components.MarinaStatusChip
import com.marina.marina.ui.components.MarinaTone
import com.marina.marina.ui.theme.AppColors
import com.marina.marina.ui.theme.MarinaPalette
import com.marina.marina.ui.theme.AppTypography
import com.marina.marina.ui.theme.MarinaTheme
import com.marina.marina.components.MarinaBackButton
import com.marina.marina.components.MarinaTopAppBar
import java.util.Calendar

/**
 * تاريخ المدفوعات — 1:1 port of `payment_history_screen.dart`:
 * filter dialog (revenue type / method / from-to dates), active filter
 * chips, total banner, payment tiles with details dialog.
 */
@Composable
fun PaymentHistoryScreen(
    bookingId: Long? = null,
    showBack: Boolean = true,
    onBack: () -> Unit = {},
    viewModel: PaymentHistoryViewModel = hiltViewModel()
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    var showFilterDialog by remember { mutableStateOf(false) }
    var detailsPayment by remember { mutableStateOf<Payment?>(null) }
    // حسم المعلّقة: تأكيد ثانٍ صريح قبل التأكيد كمدفوعة أو الإلغاء.
    var pendingResolution by remember { mutableStateOf<Pair<Payment, Boolean>?>(null) }
    // إلغاء دفعة اليوم الفندقي الحالي فقط بصلاحية payments.void.
    var voidTarget by remember { mutableStateOf<Payment?>(null) }

    LaunchedEffect(bookingId) { viewModel.filterBooking(bookingId) }

    MarinaTheme {
        Scaffold(
            containerColor = AppColors.BackgroundColor,
            topBar = {
                MarinaTopAppBar(
                    title = { Text("تاريخ المدفوعات", style = AppTypography.titleLarge) },
                    navigationIcon = {
                        if (showBack) {
                            MarinaBackButton(onClick = onBack)
                        }
                    },
                    actions = {
                        TextButton(onClick = { showFilterDialog = true }) { Text("فلترة") }
                        if (state.hasActiveFilters) {
                            TextButton(onClick = { viewModel.clearFilters() }) { Text("مسح") }
                        }
                    },
                    colors = TopAppBarDefaults.topAppBarColors(
                        containerColor = AppColors.SurfaceColor,
                        titleContentColor = AppColors.TextPrimary
                    )
                )
            }
        ) { padding ->
            Column(modifier = Modifier.fillMaxSize().padding(padding)) {
                // Active filter chips (Dart l.366-397).
                if (state.hasActiveFilters) {
                    Row(
                        modifier = Modifier
                            .padding(horizontal = 16.dp, vertical = 4.dp)
                            .horizontalScroll(rememberScrollState()),
                        horizontalArrangement = Arrangement.spacedBy(6.dp)
                    ) {
                        state.selectedRevenueType?.let {
                            FilterChip(selected = true, onClick = { viewModel.setRevenueType(null) },
                                label = { Text("النوع: ${revenueLabel(it)}", style = MaterialTheme.typography.bodySmall) })
                        }
                        state.selectedPaymentMethod?.let {
                            FilterChip(selected = true, onClick = { viewModel.setMethod(null) },
                                label = { Text("الطريقة: $it", style = MaterialTheme.typography.bodySmall) })
                        }
                        state.fromDate?.let {
                            FilterChip(selected = true, onClick = { viewModel.setDateRange(null, state.toDate) },
                                label = { Text("من: ${HotelTimeEngine.hotelDayKey(it).replace("-", "/")}", style = MaterialTheme.typography.bodySmall) })
                        }
                        state.toDate?.let {
                            FilterChip(selected = true, onClick = { viewModel.setDateRange(state.fromDate, null) },
                                label = { Text("إلى: ${HotelTimeEngine.hotelDayKey(it).replace("-", "/")}", style = MaterialTheme.typography.bodySmall) })
                        }
                    }
                }

                (state.message ?: state.error)?.let { text ->
                    Text(
                        text,
                        color = if (state.error != null) AppColors.DangerColor
                            else AppColors.SuccessColor,
                        style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.Bold,
                        modifier = Modifier.padding(horizontal = 16.dp, vertical = 4.dp)
                    )
                }

                MarinaPullToRefresh(
                    isRefreshing = state.isLoading && state.payments.isNotEmpty(),
                    onRefresh = viewModel::refresh,
                    modifier = Modifier.weight(1f)
                ) {
                LazyColumn(
                    modifier = Modifier.fillMaxSize(),
                    contentPadding = PaddingValues(16.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    item {
                        // Total banner (Dart l.180-218) — green gradient card.
                        MarinaCard(
                            containerColor = Color.Transparent,
                            borderColor = Color.Transparent,
                            modifier = Modifier.fillMaxWidth()
                        ) {
                            Box(
                                modifier = Modifier
                                    .background(
                                        Brush.horizontalGradient(
                                            listOf(MarinaPalette.Success, MarinaPalette.SuccessDeep)
                                        ),
                                        RoundedCornerShape(12.dp)
                                    )
                                    .padding(16.dp)
                                    .fillMaxWidth()
                            ) {
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    horizontalArrangement = Arrangement.SpaceBetween
                                ) {
                                    Column {
                                        Text("إجمالي المدفوعات", color = Color.White.copy(alpha = 0.85f), fontSize = 11.sp)
                                        Text(
                                            "${CurrencyFormatter.formatAmount(state.totalAmount)} ريال",
                                            color = Color.White, fontWeight = FontWeight.Bold, style = MaterialTheme.typography.titleLarge
                                        )
                                    }
                                    Text(
                                        "عدد المدفوعات: ${state.paymentCount}" +
                                            if (state.pendingCount > 0)
                                                " • معلّقة بلا احتساب: ${state.pendingCount}"
                                            else "",
                                        color = Color.White.copy(alpha = 0.85f), style = MaterialTheme.typography.bodySmall,
                                        modifier = Modifier.align(Alignment.CenterVertically)
                                    )
                                }
                            }
                        }
                    }

                    if (!state.isLoading && state.visible.isEmpty()) {
                        item {
                            EmptyHistoryCard(
                                if (state.hasActiveFilters) "لا توجد مدفوعات تطابق الفلاتر المحددة"
                                else "لا توجد مدفوعات مسجلة"
                            )
                        }
                    } else {
                        items(state.visible, key = { it.id }) { payment ->
                            HistoryPaymentRow(payment) { detailsPayment = payment }
                        }
                    }
                }
                }
            }
        }
    }

    if (showFilterDialog) {
        FilterDialog(
            state = state,
            onDismiss = { showFilterDialog = false },
            onApply = { revenue, method, from, to ->
                viewModel.setRevenueType(revenue)
                viewModel.setMethod(method)
                viewModel.setDateRange(from, to)
                showFilterDialog = false
            }
        )
    }

    detailsPayment?.let { payment ->
        AlertDialog(
            onDismissRequest = { detailsPayment = null },
            title = { Text("تفاصيل الدفعة") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    HistoryDetailRow("المبلغ", "${CurrencyFormatter.formatAmount(payment.amount)} ريال")
                    HistoryDetailRow("طريقة الدفع", payment.paymentMethod)
                    HistoryDetailRow("نوع الإيراد", revenueLabel(payment.revenueType))
                    HistoryDetailRow("التاريخ", payment.paymentDate.take(16).replace("T", " "))
                    payment.roomNumber?.let { HistoryDetailRow("رقم الغرفة", it) }
                    payment.referenceNumber?.let { HistoryDetailRow("رقم المرجع", it) }
                    payment.notes?.let { if (it.isNotBlank()) HistoryDetailRow("ملاحظات", it) }
                    if (payment.isVoided) {
                        HistoryDetailRow("الحالة", "ملغاة — ${payment.voidReason ?: ""}", AppColors.DangerColor)
                    } else if (payment.isPendingBalance) {
                        HistoryDetailRow(
                            "الحالة",
                            "معلّقة — لا تُحتسب مدفوعاً ولا في الصندوق حتى تُحسم يدوياً",
                            AppColors.WarningColor
                        )
                        if (state.canResolvePending) {
                            Row(
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                                modifier = Modifier.fillMaxWidth()
                            ) {
                                Button(
                                    onClick = {
                                        pendingResolution = payment to true
                                        detailsPayment = null
                                    },
                                    modifier = Modifier.weight(1f)
                                ) { Text("تأكيد كمدفوعة", style = MaterialTheme.typography.bodySmall) }
                                OutlinedButton(
                                    onClick = {
                                        pendingResolution = payment to false
                                        detailsPayment = null
                                    },
                                    modifier = Modifier.weight(1f)
                                ) {
                                    Text(
                                        "إلغاء الدفعة", style = MaterialTheme.typography.bodySmall,
                                        color = AppColors.DangerColor
                                    )
                                }
                            }
                        } else {
                            Text(
                                "حسم الدفعة المعلّقة يحتاج صلاحية إلغاء الدفعات — راجع مدير النظام",
                                fontSize = 11.sp, color = AppColors.TextSecondary
                            )
                        }
                    } else if (state.canVoidPayment(payment)) {
                        // دفعة محتسبة من اليوم الفندقي الحالي فقط تُلغى
                        // بصلاحية payments.void مع تأكيد وسبب.
                        OutlinedButton(
                            onClick = {
                                voidTarget = payment
                                detailsPayment = null
                            },
                            modifier = Modifier.fillMaxWidth()
                        ) {
                            Text(
                                "إلغاء الدفعة", style = MaterialTheme.typography.bodySmall,
                                color = AppColors.DangerColor
                            )
                        }
                    } else if (state.canVoidPayments) {
                        Text(
                            "إلغاء الدفعات مسموح لليوم الفندقي الحالي فقط",
                            fontSize = 11.sp, color = AppColors.TextSecondary
                        )
                    }
                }
            },
            confirmButton = {
                TextButton(onClick = { detailsPayment = null }) { Text("إغلاق") }
            }
        )
    }

    voidTarget?.let { payment ->
        var reason by remember(payment.id) { mutableStateOf("") }
        AlertDialog(
            onDismissRequest = { voidTarget = null },
            title = { Text("إلغاء الدفعة") },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(
                        "ستُلغى دفعة بمبلغ " +
                            "${CurrencyFormatter.formatAmount(payment.amount)} ريال " +
                            "بتاريخ ${payment.paymentDate.take(16).replace("T", " ")} " +
                            "ويُحدَّث الرصيد والصندوق والتقارير، " +
                            "مع بقاء أثرها للتدقيق. متابعة؟"
                    )
                    MarinaOutlinedTextField(
                        value = reason,
                        onValueChange = { reason = it },
                        label = { Text("سبب الإلغاء") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth()
                    )
                }
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        viewModel.voidPayment(payment, reason)
                        voidTarget = null
                    },
                    enabled = reason.isNotBlank()
                ) {
                    Text(
                        "تأكيد الإلغاء",
                        color = AppColors.DangerColor,
                        fontWeight = FontWeight.Bold
                    )
                }
            },
            dismissButton = {
                TextButton(onClick = { voidTarget = null }) { Text("تراجع") }
            }
        )
    }

    pendingResolution?.let { (payment, confirm) ->
        AlertDialog(
            onDismissRequest = { pendingResolution = null },
            title = { Text(if (confirm) "تأكيد دفعة معلّقة" else "إلغاء دفعة معلّقة") },
            text = {
                Text(
                    if (confirm)
                        "سيُحتسب مبلغ ${CurrencyFormatter.formatAmount(payment.amount)} ريال " +
                            "مدفوعاً فعلياً في الرصيد والصندوق والتقارير من الآن. متابعة؟"
                    else
                        "ستُلغى الدفعة المعلّقة بمبلغ " +
                            "${CurrencyFormatter.formatAmount(payment.amount)} ريال نهائياً " +
                            "مع بقاء أثرها للتدقيق. متابعة؟"
                )
            },
            confirmButton = {
                TextButton(onClick = {
                    if (confirm) viewModel.confirmPending(payment)
                    else viewModel.voidPending(payment)
                    pendingResolution = null
                }) {
                    Text(
                        if (confirm) "تأكيد كمدفوعة" else "إلغاء الدفعة",
                        color = if (confirm) AppColors.SuccessColor else AppColors.DangerColor,
                        fontWeight = FontWeight.Bold
                    )
                }
            },
            dismissButton = {
                TextButton(onClick = { pendingResolution = null }) { Text("تراجع") }
            }
        )
    }
}

@Composable
private fun HistoryPaymentRow(payment: Payment, onTap: () -> Unit) {
    val (color, icon) = methodVisual(payment.paymentMethod)
    MarinaCard(
        containerColor = AppColors.SurfaceColor,
        modifier = Modifier.fillMaxWidth(),
        onClick = onTap
    ) {
        Row(
            modifier = Modifier.padding(12.dp).fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(10.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            Box(
                modifier = Modifier.size(42.dp).background(color.copy(alpha = 0.15f), RoundedCornerShape(10.dp)),
                contentAlignment = Alignment.Center
            ) { Text(icon, fontSize = 18.sp) }
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    "${CurrencyFormatter.formatAmount(payment.amount)} ريال",
                    fontWeight = FontWeight.Bold, fontSize = 15.sp,
                    color = if (payment.isVoided) AppColors.TextSecondary else AppColors.TextPrimary
                )
                Text("${payment.paymentMethod} • ${revenueLabel(payment.revenueType)}", fontSize = 11.sp, color = AppColors.TextSecondary)
                Text(payment.paymentDate.take(16).replace("T", " "), fontSize = 11.sp, color = AppColors.TextSecondary)
                payment.notes?.let {
                    if (it.isNotBlank()) Text(it, fontSize = 11.sp, color = AppColors.TextSecondary, maxLines = 1)
                }
                if (payment.isVoided) {
                    Text(
                        "ملغاة${payment.voidReason?.let { " — $it" } ?: ""}",
                        fontSize = 11.sp, color = AppColors.DangerColor
                    )
                } else if (payment.isPendingBalance) {
                    Text(
                        "معلّقة — مستبعدة من الاحتساب حتى تُحسم يدوياً",
                        style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.Bold,
                        color = AppColors.WarningColor
                    )
                }
            }
            payment.roomNumber?.let { room ->
                MarinaStatusChip(text = room, tone = MarinaTone.Primary)
            }
        }
    }
}

@Composable
private fun FilterDialog(
    state: PaymentHistoryUiState,
    onDismiss: () -> Unit,
    onApply: (String?, String?, Long?, Long?) -> Unit
) {
    var revenue by remember { mutableStateOf(state.selectedRevenueType) }
    var method by remember { mutableStateOf(state.selectedPaymentMethod) }
    var from by remember { mutableStateOf(state.fromDate) }
    var to by remember { mutableStateOf(state.toDate) }
    val context = androidx.compose.ui.platform.LocalContext.current

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("فلترة المدفوعات") },
        text = {
            Column(
                modifier = Modifier.verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(10.dp)
            ) {
                Text("نوع الإيراد", style = AppTypography.labelLarge)
                listOf(null to "جميع الأنواع", "room" to "إيراد غرفة", "service" to "خدمات إضافية", "deposit" to "عربون", "other" to "أخرى")
                    .forEach { (key, label) ->
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            RadioButton(selected = revenue == key, onClick = { revenue = key })
                            Text(label, fontSize = 13.sp)
                        }
                    }
                HorizontalDivider()
                Text("طريقة الدفع", style = AppTypography.labelLarge)
                listOf(null to "جميع الطرق", "نقدي" to "نقدي", "تحويل" to "تحويل")
                    .forEach { (key, label) ->
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            RadioButton(selected = method == key, onClick = { method = key })
                            Text(label, fontSize = 13.sp)
                        }
                    }
                HorizontalDivider()
                Text("الفترة", style = AppTypography.labelLarge)
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedButton(
                        onClick = {
                            // اليوم المختار يوم فندقي: بدايته 14:01 بتوقيت
                            // عدن، لا منتصف ليل تقويمي بمنطقة الجهاز.
                            val cal = Calendar.getInstance(
                                java.util.TimeZone.getTimeZone(HotelTimeEngine.HOTEL_TIME_ZONE_ID)
                            )
                            cal.timeInMillis = from ?: System.currentTimeMillis()
                            android.app.DatePickerDialog(
                                context, { _, y, m, d ->
                                    from = HotelTimeEngine.atHotelTime(
                                        y, m + 1, d,
                                        HotelTimeEngine.BOUNDARY_HOUR,
                                        HotelTimeEngine.BOUNDARY_MINUTE
                                    )
                                }, cal.get(Calendar.YEAR), cal.get(Calendar.MONTH), cal.get(Calendar.DAY_OF_MONTH)
                            ).show()
                        },
                        modifier = Modifier.weight(1f)
                    ) { Text("من تاريخ", fontSize = 11.sp) }
                    OutlinedButton(
                        onClick = {
                            // نهاية اليوم الفندقي المختار: 14:00:59.999 من
                            // اليوم التقويمي التالي بتوقيت عدن.
                            val cal = Calendar.getInstance(
                                java.util.TimeZone.getTimeZone(HotelTimeEngine.HOTEL_TIME_ZONE_ID)
                            )
                            cal.timeInMillis = to?.let { HotelTimeEngine.hotelDayStart(it) } ?: System.currentTimeMillis()
                            android.app.DatePickerDialog(
                                context, { _, y, m, d ->
                                    to = HotelTimeEngine.hotelDayEnd(
                                        HotelTimeEngine.atHotelTime(
                                            y, m + 1, d,
                                            HotelTimeEngine.BOUNDARY_HOUR,
                                            HotelTimeEngine.BOUNDARY_MINUTE
                                        )
                                    ) - 1L
                                }, cal.get(Calendar.YEAR), cal.get(Calendar.MONTH), cal.get(Calendar.DAY_OF_MONTH)
                            ).show()
                        },
                        modifier = Modifier.weight(1f)
                    ) { Text("إلى تاريخ", fontSize = 11.sp) }
                }
                from?.let { Text("من: ${HotelTimeEngine.hotelDayKey(it).replace("-", "/")}", fontSize = 11.sp, color = AppColors.TextSecondary) }
                to?.let { Text("إلى: ${HotelTimeEngine.hotelDayKey(it).replace("-", "/")}", fontSize = 11.sp, color = AppColors.TextSecondary) }
            }
        },
        confirmButton = {
            TextButton(onClick = { onApply(revenue, method, from, to) }) {
                Text("تطبيق الفلاتر", color = AppColors.PrimaryColor, fontWeight = FontWeight.Bold)
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("إلغاء") }
        }
    )
}

private fun revenueLabel(revenueType: String): String = when (revenueType.lowercase()) {
    "room" -> "إيراد غرفة"
    "service" -> "خدمات إضافية"
    "deposit" -> "عربون"
    else -> "أخرى"
}

@Composable
private fun methodVisual(method: String): Pair<Color, String> = when {
    method.contains("نقدي") -> AppColors.SuccessColor to "💵"
    method.contains("بطاقة") -> AppColors.PrimaryColor to "💳"
    method.contains("تحويل") -> AppColors.WarningColor to "🏦"
    method.contains("شيك") -> AppColors.InfoColor to "🧾"
    else -> AppColors.TextSecondary to "💳"
}

@Composable
private fun HistoryDetailRow(label: String, value: String, valueColor: Color? = null) {
    Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
        Text(label, style = AppTypography.bodySmall, color = AppColors.TextSecondary)
        Text(value, style = AppTypography.bodySmall, color = valueColor ?: AppColors.TextPrimary, fontWeight = FontWeight.SemiBold)
    }
}

@Composable
private fun EmptyHistoryCard(message: String) {
    MarinaCard(
        variant = MarinaCardVariant.Section,
        containerColor = AppColors.SurfaceColor,
        modifier = Modifier.fillMaxWidth()
    ) {
        Column(
            modifier = Modifier.padding(24.dp).fillMaxWidth(),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(4.dp)
        ) {
            Text("لا توجد مدفوعات", style = AppTypography.titleMedium, color = AppColors.TextPrimary)
            Text(message, style = AppTypography.bodySmall, color = AppColors.TextSecondary, textAlign = TextAlign.Center)
        }
    }
}
