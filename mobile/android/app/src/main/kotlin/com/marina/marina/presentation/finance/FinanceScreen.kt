package com.marina.marina.presentation.finance

import androidx.compose.material3.MaterialTheme

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ReceiptLong
import androidx.compose.material.icons.automirrored.filled.TrendingDown
import androidx.compose.material.icons.automirrored.filled.TrendingUp
import androidx.compose.material.icons.filled.AccountBalanceWallet
import androidx.compose.material.icons.filled.CalendarMonth
import androidx.compose.material.icons.filled.Hotel
import androidx.compose.material.icons.filled.NightlightRound
import androidx.compose.material.icons.filled.Savings
import androidx.compose.material.icons.filled.WbSunny
import androidx.compose.material.icons.filled.WarningAmber
import androidx.compose.material.icons.outlined.Payments
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.Scaffold
import com.marina.marina.ui.components.MarinaSnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.hilt.navigation.compose.hiltViewModel
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.ui.components.MarinaCard
import com.marina.marina.ui.components.MarinaCardVariant
import com.marina.marina.ui.components.MarinaStatusChip
import com.marina.marina.ui.components.MarinaTone
import com.marina.marina.ui.theme.AppColors
import com.marina.marina.ui.theme.AppTypography
import com.marina.marina.ui.theme.MarinaPalette
import com.marina.marina.ui.theme.MarinaTheme
import com.marina.marina.components.MarinaTopAppBar
import com.marina.marina.components.SidebarMenuButton

/**
 * الصندوق والمالية — مواءمة مرجعية حرفية لـ `mobile/lib/screens/finance/finance_screen.dart`
 * (فرع refactor/performance-fixes-v2):
 *  • بطاقة اليوم الفندقي (تدرّج Ocean→OceanDeep + أيقونة التقويم + شارة حدّ 14:01).
 *  • بطاقة حالة الصندوق: ايراد / مصروفات / متبقي أو عجز في ثلاث خلايا دلالية.
 *  • «تفاصيل مدفوعات اليوم الفندقي» في بطاقة واحدة: مجموعات الغرف (نيلي) ثم
 *    المدفوعات العامة (ذهبي هادئ) مع سطر تفصيلي لكل دفعة (ملاحظة + وقت + مبلغ)،
 *    واستبعاد الدفعات المُلغاة والمعلّقة (نظير فلاتر Dart).
 *  • «الحجوزات النشطة» في بطاقة واحدة للعرض فقط — لا زر دفع فيها
 *    (أُزيل بتوجيه المالك 2026-12-13).
 * الألوان دلالية واعية بالثيم (AppColors/MarinaTone) مع تدرّج Ocean للبطاقة
 * البطل؛ لا لوحة ثابتة ولا باستيل فاتح في الوضع الليلي.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun FinanceScreen(
    viewModel: FinanceViewModel = hiltViewModel()
) {
    val state by viewModel.state.collectAsStateWithLifecycle()

    val snackbarHostState = remember { SnackbarHostState() }
    LaunchedEffect(state.message, state.error) {
        val msg = state.error ?: state.message
        if (msg != null) {
            snackbarHostState.showSnackbar(msg)
            viewModel.consumeMessage()
        }
    }

    MarinaTheme {
        Scaffold(
            containerColor = AppColors.BackgroundColor,
            snackbarHost = { MarinaSnackbarHost(snackbarHostState) },
            topBar = {
                MarinaTopAppBar(
                    title = { Text("الصندوق والمالية", style = AppTypography.titleLarge) },
                    navigationIcon = { SidebarMenuButton() },
                    colors = TopAppBarDefaults.topAppBarColors(
                        containerColor = AppColors.SurfaceColor,
                        titleContentColor = AppColors.TextPrimary
                    )
                )
            }
        ) { padding ->
            when {
                state.isLoading -> Box(
                    modifier = Modifier.fillMaxSize().padding(padding),
                    contentAlignment = Alignment.Center
                ) { CircularProgressIndicator() }

                else -> LazyColumn(
                    modifier = Modifier.fillMaxSize().padding(padding),
                    contentPadding = PaddingValues(horizontal = 8.dp, vertical = 6.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    // ─── بطاقة يوم الفندق ───
                    item { HotelDayCard(state.hotelDayKey, state.isAfterCutoff) }

                    // ─── بطاقة الصندوق: الايراد / المصروفات / المتبقي ───
                    item { CashDeskCard(state.todayIncome, state.todayExpenses, state.balance) }

                    // ─── مدفوعات اليوم (مجمّعة حسب الغرفة ومفصلة) ───
                    item { TodayPaymentsCard(state.paymentGroups, state.paymentsCount) }

                    // ─── الحجوزات النشطة ───
                    item { ActiveBookingsCard(state.activeBookings) }

                    item { Spacer(modifier = Modifier.height(72.dp)) }
                }
            }
        }
    }
}

// ─── بطاقة يوم الفندق ───

@Composable
private fun HotelDayCard(hotelDayKey: String, isAfterCutoff: Boolean) {
    // MarinaCard قسم (16dp)؛ التدرّج Ocean→OceanDeep (قصد البعيد 61ce2bd7)
    // على المحتوى مقصوصًا بزوايا البطاقة، والحدّ بلون نهاية التدرّج.
    MarinaCard(
        modifier = Modifier.fillMaxWidth(),
        variant = MarinaCardVariant.Section,
        containerColor = MarinaPalette.OceanDeep,
        borderColor = MarinaPalette.OceanDeep
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .background(
                    Brush.linearGradient(
                        listOf(MarinaPalette.Ocean, MarinaPalette.OceanDeep)
                    ),
                    RoundedCornerShape(16.dp)
                )
                .padding(10.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            Box(
                modifier = Modifier
                    .background(Color.White.copy(alpha = 0.15f), RoundedCornerShape(10.dp))
                    .padding(7.dp)
            ) {
                Icon(
                    Icons.Default.CalendarMonth,
                    contentDescription = null,
                    tint = Color.White,
                    modifier = Modifier.size(18.dp)
                )
            }
            Spacer(modifier = Modifier.width(8.dp))
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    "اليوم الفندقي",
                    style = MaterialTheme.typography.labelSmall,
                    fontWeight = FontWeight.Medium,
                    color = Color.White.copy(alpha = 0.85f)
                )
                Spacer(modifier = Modifier.height(1.dp))
                Text(
                    hotelDayKey,
                    style = MaterialTheme.typography.bodyMedium,
                    fontWeight = FontWeight.Bold,
                    color = Color.White
                )
            }
            MarinaStatusChip(
                text = if (isAfterCutoff) "من 14:01" else "قبل 14:01",
                tone = if (isAfterCutoff) MarinaTone.Warning else MarinaTone.Success,
                icon = if (isAfterCutoff) Icons.Default.NightlightRound else Icons.Default.WbSunny
            )
        }
    }
}

// ─── بطاقة الصندوق: الايراد / المصروفات / المتبقي ───

@Composable
private fun CashDeskCard(income: Double, expenses: Double, balance: Double) {
    val positive = balance >= 0
    // MarinaCard قسم (16dp بدل 10dp للتوحيد) + حدّ هادئ 1dp.
    MarinaCard(
        modifier = Modifier.fillMaxWidth(),
        variant = MarinaCardVariant.Section,
        containerColor = AppColors.SurfaceColor
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(8.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp)
        ) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Box(
                modifier = Modifier
                    .background(AppColors.InfoContainerColor, RoundedCornerShape(7.dp))
                    .padding(5.dp)
            ) {
                Icon(
                    Icons.Default.AccountBalanceWallet,
                    contentDescription = null,
                    tint = AppColors.InfoColor,
                    modifier = Modifier.size(14.dp)
                )
            }
            Spacer(modifier = Modifier.width(5.dp))
            Text("حالة الصندوق", style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.Bold, color = AppColors.TextPrimary)
        }
        Row(modifier = Modifier.fillMaxWidth()) {
            CashCell(
                modifier = Modifier.weight(1f),
                icon = Icons.AutoMirrored.Filled.TrendingUp,
                amount = CurrencyFormatter.formatAmount(income),
                label = "الايراد",
                container = AppColors.SuccessContainerColor,
                iconTint = AppColors.SuccessColor
            )
            Spacer(modifier = Modifier.width(4.dp))
            CashCell(
                modifier = Modifier.weight(1f),
                icon = Icons.AutoMirrored.Filled.TrendingDown,
                amount = CurrencyFormatter.formatAmount(expenses),
                label = "المصروفات",
                container = AppColors.DangerContainerColor,
                iconTint = AppColors.DangerColor
            )
            Spacer(modifier = Modifier.width(4.dp))
            CashCell(
                modifier = Modifier.weight(1f),
                icon = if (positive) Icons.Default.Savings else Icons.Default.WarningAmber,
                amount = CurrencyFormatter.formatAmount(kotlin.math.abs(balance)),
                label = if (positive) "المتبقي" else "عجز",
                container = if (positive) AppColors.InfoContainerColor else AppColors.DangerContainerColor,
                iconTint = if (positive) AppColors.InfoColor else AppColors.DangerColor
            )
        }
        }
    }
}

@Composable
private fun CashCell(
    modifier: Modifier = Modifier,
    icon: androidx.compose.ui.graphics.vector.ImageVector,
    amount: String,
    label: String,
    container: Color,
    iconTint: Color
) {
    MarinaCard(
        modifier = modifier,
        variant = MarinaCardVariant.Cell,
        containerColor = container,
        borderColor = AppColors.DividerColor
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(vertical = 6.dp, horizontal = 4.dp),
            horizontalAlignment = Alignment.CenterHorizontally
        ) {
            Icon(icon, contentDescription = null, tint = iconTint, modifier = Modifier.size(14.dp))
            Spacer(modifier = Modifier.height(1.dp))
            Text(
                amount,
                style = MaterialTheme.typography.labelSmall,
                fontWeight = FontWeight.Bold,
                color = AppColors.TextPrimary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis
            )
            Spacer(modifier = Modifier.height(1.dp))
            Text(label, style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.SemiBold, color = AppColors.TextPrimary)
        }
    }
}

// ─── مدفوعات اليوم (مجمّعة حسب الغرفة ومفصلة) ───

@Composable
private fun TodayPaymentsCard(groups: List<RoomPaymentGroup>, count: Int) {
    // MarinaCard قسم (16dp بدل 12dp للتوحيد) + حدّ هادئ 1dp.
    MarinaCard(
        modifier = Modifier.fillMaxWidth(),
        variant = MarinaCardVariant.Section,
        containerColor = AppColors.SurfaceColor
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(vertical = 8.dp)
        ) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier.padding(horizontal = 10.dp, vertical = 8.dp)
        ) {
            Icon(
                Icons.AutoMirrored.Filled.ReceiptLong,
                contentDescription = null,
                tint = AppColors.InfoColor,
                modifier = Modifier.size(16.dp)
            )
            Spacer(modifier = Modifier.width(5.dp))
            Text(
                "تفاصيل مدفوعات اليوم الفندقي",
                style = MaterialTheme.typography.bodySmall,
                fontWeight = FontWeight.Bold,
                color = AppColors.TextPrimary
            )
            Spacer(modifier = Modifier.weight(1f))
            Text("$count عملية", fontSize = 11.sp, color = AppColors.TextSecondary)
        }

        if (groups.isEmpty()) {
            Text(
                "لا توجد مدفوعات اليوم",
                fontSize = 13.sp,
                color = AppColors.TextSecondary,
                textAlign = TextAlign.Center,
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(vertical = 16.dp)
            )
        } else {
            groups.forEachIndexed { index, group ->
                RoomPaymentGroupHeader(group)
                group.payments.forEach { payment -> SinglePaymentDetail(payment) }
                if (index != groups.lastIndex) {
                    HorizontalDivider(
                        color = AppColors.DividerColor,
                        modifier = Modifier.padding(horizontal = 40.dp, vertical = 5.dp)
                    )
                }
            }
        }
        }
    }
}

@Composable
private fun RoomPaymentGroupHeader(group: RoomPaymentGroup) {
    val isRoom = group.roomNumber != null
    MarinaCard(
        modifier = Modifier
            .padding(horizontal = 8.dp, vertical = 2.dp)
            .fillMaxWidth(),
        variant = MarinaCardVariant.Cell,
        containerColor = if (isRoom) AppColors.InfoContainerColor else AppColors.WarningContainerColor,
        borderColor = AppColors.DividerColor
    ) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 8.dp, vertical = 5.dp)
        ) {
        Icon(
            if (isRoom) Icons.Default.Hotel else Icons.Outlined.Payments,
            contentDescription = null,
            tint = if (isRoom) AppColors.InfoColor else AppColors.WarningColor,
            modifier = Modifier.size(14.dp)
        )
        Spacer(modifier = Modifier.width(7.dp))
        Text(
            if (isRoom) "غرفة ${group.roomNumber}" else "مدفوعات عامة",
            style = MaterialTheme.typography.labelSmall,
            fontWeight = FontWeight.Bold,
            color = AppColors.TextPrimary,
            modifier = Modifier.weight(1f)
        )
        Text(
            CurrencyFormatter.formatAmount(group.total),
            style = MaterialTheme.typography.bodySmall,
            fontWeight = FontWeight.Bold,
            color = AppColors.TextPrimary
        )
        }
    }
}

@Composable
private fun SinglePaymentDetail(payment: Payment) {
    val time = extractTime(payment.paymentDate)
    Row(
        verticalAlignment = Alignment.CenterVertically,
        modifier = Modifier
            .fillMaxWidth()
            .padding(start = 35.dp, end = 12.dp, top = 3.dp, bottom = 3.dp)
    ) {
        if (!payment.notes.isNullOrBlank()) {
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    payment.notes,
                    fontSize = 11.sp,
                    color = AppColors.TextPrimary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis
                )
                Text(time, fontSize = 11.sp, color = AppColors.TextSecondary)
            }
        } else {
            Text(
                time,
                fontSize = 11.sp,
                color = AppColors.TextSecondary,
                modifier = Modifier.weight(1f)
            )
        }
        Text(
            CurrencyFormatter.formatAmount(payment.amount),
            style = MaterialTheme.typography.labelSmall,
            fontWeight = FontWeight.Medium,
            color = AppColors.TextPrimary
        )
    }
}

/** نظير `_extractTime` في Dart — يستخرج HH:mm من تاريخ ISO أو SQL بأي صيغة. */
private fun extractTime(raw: String): String {
    val epoch = HotelTimeEngine.parseDate(raw) ?: return "--:--"
    return HotelTimeEngine.formatDisplay(epoch).substringAfter(' ', missingDelimiterValue = "--:--")
}

// ─── الحجوزات النشطة ───

@Composable
private fun ActiveBookingsCard(bookings: List<Booking>) {
    // MarinaCard قسم (16dp بدل 12dp للتوحيد) + حدّ هادئ 1dp.
    MarinaCard(
        modifier = Modifier.fillMaxWidth(),
        variant = MarinaCardVariant.Section,
        containerColor = AppColors.SurfaceColor
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(vertical = 8.dp)
        ) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier.padding(horizontal = 10.dp, vertical = 8.dp)
        ) {
            Icon(
                Icons.Default.Hotel,
                contentDescription = null,
                tint = AppColors.InfoColor,
                modifier = Modifier.size(16.dp)
            )
            Spacer(modifier = Modifier.width(5.dp))
            Text("الحجوزات النشطة", style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.Bold, color = AppColors.TextPrimary)
            Spacer(modifier = Modifier.weight(1f))
            Text("${bookings.size} حجز", fontSize = 11.sp, color = AppColors.TextSecondary)
        }

        if (bookings.isEmpty()) {
            Text(
                "لا توجد حجوزات نشطة",
                fontSize = 13.sp,
                color = AppColors.TextSecondary,
                textAlign = TextAlign.Center,
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(vertical = 16.dp)
            )
        } else {
            bookings.forEach { booking -> BookingTile(booking) }
        }
        }
    }
}

@Composable
private fun BookingTile(booking: Booking) {
    val isPaid = booking.isFullyPaid
    val hasBalance = booking.remainingBalanceCached > 0

    MarinaCard(
        modifier = Modifier
            .padding(horizontal = 8.dp, vertical = 2.dp)
            .fillMaxWidth(),
        variant = MarinaCardVariant.Cell,
        containerColor = when {
            isPaid -> AppColors.SuccessContainerColor
            hasBalance -> AppColors.WarningContainerColor
            else -> AppColors.LightGray
        }
    ) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier
                .fillMaxWidth()
                .padding(7.dp)
        ) {
        Box(
            modifier = Modifier
                .size(28.dp)
                .background(
                    when {
                        isPaid -> AppColors.SuccessActionColor
                        hasBalance -> AppColors.WarningActionColor
                        else -> AppColors.PrimaryActionColor
                    },
                    CircleShape
                ),
            contentAlignment = Alignment.Center
        ) {
            Text(
                booking.roomNumber,
                style = MaterialTheme.typography.labelSmall,
                fontWeight = FontWeight.Bold,
                color = Color.White
            )
        }
        Spacer(modifier = Modifier.width(7.dp))
        Column(modifier = Modifier.weight(1f)) {
            Text(booking.guestName, style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.Bold, color = AppColors.TextPrimary)
            Spacer(modifier = Modifier.height(1.dp))
            Row {
                Text(
                    booking.guestPhone,
                    fontSize = 11.sp,
                    color = AppColors.TextPrimary
                )
                Spacer(modifier = Modifier.width(6.dp))
                Text(
                    booking.guestNationality,
                    fontSize = 11.sp,
                    color = AppColors.TextPrimary
                )
            }
            if (hasBalance) {
                Text(
                    "متبقي: ${CurrencyFormatter.formatAmount(booking.remainingBalanceCached)}",
                    style = MaterialTheme.typography.labelSmall,
                    fontWeight = FontWeight.Bold,
                    color = AppColors.TextPrimary
                )
            }
        }
        }
    }
}
