package com.marina.marina.presentation.finance

import androidx.compose.foundation.background
import androidx.compose.foundation.border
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
import androidx.compose.material.icons.filled.AccountBalanceWallet
import androidx.compose.material.icons.filled.CalendarMonth
import androidx.compose.material.icons.filled.Hotel
import androidx.compose.material.icons.filled.NightlightRound
import androidx.compose.material.icons.filled.Payment
import androidx.compose.material.icons.filled.Savings
import androidx.compose.material.icons.filled.TrendingDown
import androidx.compose.material.icons.filled.TrendingUp
import androidx.compose.material.icons.filled.WbSunny
import androidx.compose.material.icons.filled.WarningAmber
import androidx.compose.material.icons.outlined.Payments
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarHost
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
import com.marina.marina.ui.theme.AppColors
import com.marina.marina.ui.theme.AppTypography
import com.marina.marina.ui.theme.MarinaPalette
import com.marina.marina.ui.theme.MarinaTheme
import com.marina.marina.components.MarinaTopAppBar
import com.marina.marina.components.SidebarMenuButton

/**
 * الصندوق والمالية — مواءمة مرجعية حرفية لـ `mobile/lib/screens/finance/finance_screen.dart`
 * (فرع refactor/performance-fixes-v2):
 *  • بطاقة اليوم الفندقي (تدرّج ألوان التطبيق Ocean + أيقونة التقويم + شارة حدّ 14:01).
 *  • بطاقة حالة الصندوق: ايراد / مصروفات / متبقي أو عجز في ثلاث خلايا متدرجة.
 *  • «تفاصيل مدفوعات اليوم الفندقي» في بطاقة واحدة: مجموعات الغرف (أساسي) ثم
 *    المدفوعات العامة (BrassSoft) مع سطر تفصيلي لكل دفعة (ملاحظة + وقت + مبلغ)،
 *    واستبعاد الدفعات المُلغاة والمعلّقة (نظير فلاتر Dart).
 *  • «الحجوزات النشطة» في بطاقة واحدة مع زر دفع يفتح شاشة تسجيل الخروج
 *    (BookingCheckoutScreen في Dart — نفس توجيه NavGraph هنا).
 * لا زر دفع سريع عائم: المرجع الدارتي لا يحتويه (أُزيل بتوجيه المالك 2026-12-13).
 * الألوان: استُرجعت لوحة الثيم (MarinaPalette) كما كانت قبل المواءمة — توجيه المالك 2026-12-13.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun FinanceScreen(
    onBookingClick: (Long) -> Unit = {},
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
            snackbarHost = { SnackbarHost(snackbarHostState) },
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
                    item { ActiveBookingsCard(state.activeBookings, onBookingClick) }

                    item { Spacer(modifier = Modifier.height(72.dp)) }
                }
            }
        }
    }
}

/** ألوان الثيم المسترجعة (توجيه المالك 2026-12-13: «الألوان سيئة أعدها كما كانت»)
 *  — نفس لوحة الشاشة القديمة قبل مواءمة Dart: Ocean للأساسي، SuccessSoft/DangerSoft
 *  للخلايا، BrassSoft للمدفوعات العامة، Neutral/Muted للثانوي. الأسماء تبقى بحسب
 *  الدور (Indigo=أساسي، Green=نجاح، Red=خطر، Orange=حجز عليه رصيد، Amber=عام، Grey=ثانوي). */
private object FinanceColors {
    val Indigo50 = MarinaPalette.OceanSoft
    val Indigo100 = MarinaPalette.Line
    val Indigo700 = MarinaPalette.Ocean
    val Indigo800 = MarinaPalette.OceanDeep
    val Indigo900 = MarinaPalette.OceanDeep
    val Green50 = MarinaPalette.SuccessSoft
    val Green100 = MarinaPalette.SuccessSoft
    val Green200 = MarinaPalette.Success.copy(alpha = 0.4f)
    val Green700 = MarinaPalette.Success
    val Green800 = MarinaPalette.SuccessDeep
    val Green600 = MarinaPalette.Success
    val Red50 = MarinaPalette.DangerSoft
    val Red100 = MarinaPalette.DangerSoft
    val Red200 = MarinaPalette.Danger.copy(alpha = 0.4f)
    val Red700 = MarinaPalette.Danger
    val Red800 = MarinaPalette.DangerDeep
    val Red600 = MarinaPalette.Danger
    val Orange50 = MarinaPalette.WarningSoft
    val Orange100 = MarinaPalette.WarningSoft
    val Orange700 = MarinaPalette.Warning
    val Orange800 = MarinaPalette.WarningDeep
    val Amber50 = MarinaPalette.BrassSoft
    val Amber100 = MarinaPalette.Line
    val Amber700 = MarinaPalette.Walnut
    val Amber800 = MarinaPalette.Walnut
    val Amber900 = MarinaPalette.WarningDeep
    val Grey200 = MarinaPalette.NeutralSoft
    val Grey400 = MarinaPalette.Line
    val Grey500 = MarinaPalette.Neutral
    val Grey600 = MarinaPalette.Muted
    val Grey700 = MarinaPalette.Muted
    val Grey800 = MarinaPalette.Ink
}

// ─── بطاقة يوم الفندق ───

@Composable
private fun HotelDayCard(hotelDayKey: String, isAfterCutoff: Boolean) {
    Box(
        modifier = Modifier
            .fillMaxWidth()
            .background(
                Brush.linearGradient(listOf(MarinaPalette.Ocean, MarinaPalette.OceanDeep)),
                RoundedCornerShape(12.dp)
            )
            .padding(10.dp)
    ) {
        Row(verticalAlignment = Alignment.CenterVertically) {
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
                    fontSize = 10.sp,
                    fontWeight = FontWeight.Medium,
                    color = Color.White.copy(alpha = 0.7f)
                )
                Spacer(modifier = Modifier.height(1.dp))
                Text(
                    hotelDayKey,
                    fontSize = 14.sp,
                    fontWeight = FontWeight.Bold,
                    color = Color.White
                )
            }
            Box(
                modifier = Modifier
                    .background(
                        if (isAfterCutoff) MarinaPalette.WarningDeep else MarinaPalette.SuccessDeep,
                        RoundedCornerShape(16.dp)
                    )
                    .padding(horizontal = 8.dp, vertical = 4.dp)
            ) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Icon(
                        if (isAfterCutoff) Icons.Default.NightlightRound else Icons.Default.WbSunny,
                        contentDescription = null,
                        tint = Color.White,
                        modifier = Modifier.size(12.dp)
                    )
                    Spacer(modifier = Modifier.width(3.dp))
                    Text(
                        if (isAfterCutoff) "من 14:01" else "قبل 14:01",
                        fontSize = 10.sp,
                        fontWeight = FontWeight.Bold,
                        color = Color.White
                    )
                }
            }
        }
    }
}

// ─── بطاقة الصندوق: الايراد / المصروفات / المتبقي ───

@Composable
private fun CashDeskCard(income: Double, expenses: Double, balance: Double) {
    val positive = balance >= 0
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .background(AppColors.SurfaceColor, RoundedCornerShape(10.dp))
            .padding(8.dp),
        verticalArrangement = Arrangement.spacedBy(6.dp)
    ) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Box(
                modifier = Modifier
                    .background(FinanceColors.Indigo50, RoundedCornerShape(7.dp))
                    .padding(5.dp)
            ) {
                Icon(
                    Icons.Default.AccountBalanceWallet,
                    contentDescription = null,
                    tint = FinanceColors.Indigo700,
                    modifier = Modifier.size(14.dp)
                )
            }
            Spacer(modifier = Modifier.width(5.dp))
            Text("حالة الصندوق", fontSize = 11.sp, fontWeight = FontWeight.Bold)
        }
        Row(modifier = Modifier.fillMaxWidth()) {
            CashCell(
                modifier = Modifier.weight(1f),
                icon = Icons.Default.TrendingUp,
                amount = CurrencyFormatter.formatAmount(income),
                label = "الايراد",
                container = FinanceColors.Green50,
                containerBottom = FinanceColors.Green100,
                border = FinanceColors.Green200,
                iconTint = FinanceColors.Green700,
                amountTint = FinanceColors.Green800,
                labelTint = FinanceColors.Green600
            )
            Spacer(modifier = Modifier.width(4.dp))
            CashCell(
                modifier = Modifier.weight(1f),
                icon = Icons.Default.TrendingDown,
                amount = CurrencyFormatter.formatAmount(expenses),
                label = "المصروفات",
                container = FinanceColors.Red50,
                containerBottom = FinanceColors.Red100,
                border = FinanceColors.Red200,
                iconTint = FinanceColors.Red700,
                amountTint = FinanceColors.Red800,
                labelTint = FinanceColors.Red600
            )
            Spacer(modifier = Modifier.width(4.dp))
            CashCell(
                modifier = Modifier.weight(1f),
                icon = if (positive) Icons.Default.Savings else Icons.Default.WarningAmber,
                amount = CurrencyFormatter.formatAmount(kotlin.math.abs(balance)),
                label = if (positive) "المتبقي" else "عجز",
                container = if (positive) FinanceColors.Indigo50 else FinanceColors.Red50,
                containerBottom = if (positive) FinanceColors.Indigo100 else FinanceColors.Red100,
                border = if (positive) FinanceColors.Indigo100 else FinanceColors.Red200,
                iconTint = if (positive) FinanceColors.Indigo700 else FinanceColors.Red700,
                amountTint = if (positive) FinanceColors.Indigo800 else FinanceColors.Red800,
                labelTint = if (positive) FinanceColors.Indigo700 else FinanceColors.Red700
            )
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
    containerBottom: Color,
    border: Color,
    iconTint: Color,
    amountTint: Color,
    labelTint: Color
) {
    Box(
        modifier = modifier
            .background(
                Brush.verticalGradient(listOf(container, containerBottom)),
                RoundedCornerShape(8.dp)
            )
            .border(1.dp, border, RoundedCornerShape(8.dp))
            .padding(vertical = 6.dp, horizontal = 4.dp),
        contentAlignment = Alignment.Center
    ) {
        Column(horizontalAlignment = Alignment.CenterHorizontally) {
            Icon(icon, contentDescription = null, tint = iconTint, modifier = Modifier.size(14.dp))
            Spacer(modifier = Modifier.height(1.dp))
            Text(
                amount,
                fontSize = 11.sp,
                fontWeight = FontWeight.Bold,
                color = amountTint,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis
            )
            Spacer(modifier = Modifier.height(1.dp))
            Text(label, fontSize = 9.sp, fontWeight = FontWeight.SemiBold, color = labelTint)
        }
    }
}

// ─── مدفوعات اليوم (مجمّعة حسب الغرفة ومفصلة) ───

@Composable
private fun TodayPaymentsCard(groups: List<RoomPaymentGroup>, count: Int) {
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .background(AppColors.SurfaceColor, RoundedCornerShape(12.dp))
            .padding(vertical = 8.dp)
    ) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier.padding(horizontal = 10.dp, vertical = 8.dp)
        ) {
            Icon(
                Icons.AutoMirrored.Filled.ReceiptLong,
                contentDescription = null,
                tint = FinanceColors.Indigo700,
                modifier = Modifier.size(16.dp)
            )
            Spacer(modifier = Modifier.width(5.dp))
            Text(
                "تفاصيل مدفوعات اليوم الفندقي",
                fontSize = 12.sp,
                fontWeight = FontWeight.Bold
            )
            Spacer(modifier = Modifier.weight(1f))
            Text("$count عملية", fontSize = 11.sp, color = FinanceColors.Grey500)
        }

        if (groups.isEmpty()) {
            Text(
                "لا توجد مدفوعات اليوم",
                fontSize = 13.sp,
                color = FinanceColors.Grey500,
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
                        color = FinanceColors.Grey200,
                        modifier = Modifier.padding(horizontal = 40.dp, vertical = 5.dp)
                    )
                }
            }
        }
    }
}

@Composable
private fun RoomPaymentGroupHeader(group: RoomPaymentGroup) {
    val isRoom = group.roomNumber != null
    Row(
        verticalAlignment = Alignment.CenterVertically,
        modifier = Modifier
            .padding(horizontal = 8.dp, vertical = 2.dp)
            .fillMaxWidth()
            .background(
                if (isRoom) FinanceColors.Indigo50 else FinanceColors.Amber50,
                RoundedCornerShape(8.dp)
            )
            .border(
                1.dp,
                if (isRoom) FinanceColors.Indigo100 else FinanceColors.Amber100,
                RoundedCornerShape(8.dp)
            )
            .padding(horizontal = 8.dp, vertical = 5.dp)
    ) {
        Icon(
            if (isRoom) Icons.Default.Hotel else Icons.Outlined.Payments,
            contentDescription = null,
            tint = if (isRoom) FinanceColors.Indigo700 else FinanceColors.Amber700,
            modifier = Modifier.size(14.dp)
        )
        Spacer(modifier = Modifier.width(7.dp))
        Text(
            if (isRoom) "غرفة ${group.roomNumber}" else "مدفوعات عامة",
            fontSize = 11.sp,
            fontWeight = FontWeight.Bold,
            color = if (isRoom) FinanceColors.Indigo800 else FinanceColors.Amber800,
            modifier = Modifier.weight(1f)
        )
        Text(
            CurrencyFormatter.formatAmount(group.total),
            fontSize = 12.sp,
            fontWeight = FontWeight.Bold,
            color = if (isRoom) FinanceColors.Indigo900 else FinanceColors.Amber900
        )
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
                    fontSize = 10.sp,
                    color = FinanceColors.Grey800,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis
                )
                Text(time, fontSize = 8.sp, color = FinanceColors.Grey500)
            }
        } else {
            Text(
                time,
                fontSize = 10.sp,
                color = FinanceColors.Grey600,
                modifier = Modifier.weight(1f)
            )
        }
        Text(
            CurrencyFormatter.formatAmount(payment.amount),
            fontSize = 10.sp,
            fontWeight = FontWeight.Medium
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
private fun ActiveBookingsCard(bookings: List<Booking>, onBookingClick: (Long) -> Unit) {
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .background(AppColors.SurfaceColor, RoundedCornerShape(12.dp))
            .padding(vertical = 8.dp)
    ) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier.padding(horizontal = 10.dp, vertical = 8.dp)
        ) {
            Icon(
                Icons.Default.Hotel,
                contentDescription = null,
                tint = FinanceColors.Indigo700,
                modifier = Modifier.size(16.dp)
            )
            Spacer(modifier = Modifier.width(5.dp))
            Text("الحجوزات النشطة", fontSize = 12.sp, fontWeight = FontWeight.Bold)
            Spacer(modifier = Modifier.weight(1f))
            Text("${bookings.size} حجز", fontSize = 11.sp, color = FinanceColors.Grey500)
        }

        if (bookings.isEmpty()) {
            Text(
                "لا توجد حجوزات نشطة",
                fontSize = 13.sp,
                color = FinanceColors.Grey500,
                textAlign = TextAlign.Center,
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(vertical = 16.dp)
            )
        } else {
            bookings.forEach { booking -> BookingTile(booking, onBookingClick) }
        }
    }
}

@Composable
private fun BookingTile(booking: Booking, onBookingClick: (Long) -> Unit) {
    val isPaid = booking.isFullyPaid
    val hasBalance = booking.remainingBalanceCached > 0

    Row(
        verticalAlignment = Alignment.CenterVertically,
        modifier = Modifier
            .padding(horizontal = 8.dp, vertical = 2.dp)
            .fillMaxWidth()
            .background(
                when {
                    isPaid -> FinanceColors.Green50
                    hasBalance -> FinanceColors.Orange50
                    else -> FinanceColors.Grey200.copy(alpha = 0.4f)
                },
                RoundedCornerShape(8.dp)
            )
            .padding(7.dp)
    ) {
        Box(
            modifier = Modifier
                .size(28.dp)
                .background(
                    when {
                        isPaid -> FinanceColors.Green100
                        hasBalance -> FinanceColors.Orange100
                        else -> FinanceColors.Grey200
                    },
                    CircleShape
                ),
            contentAlignment = Alignment.Center
        ) {
            Text(
                booking.roomNumber,
                fontSize = 10.sp,
                fontWeight = FontWeight.Bold,
                color = when {
                    isPaid -> FinanceColors.Green800
                    hasBalance -> FinanceColors.Orange800
                    else -> FinanceColors.Grey700
                }
            )
        }
        Spacer(modifier = Modifier.width(7.dp))
        Column(modifier = Modifier.weight(1f)) {
            Text(booking.guestName, fontSize = 11.sp, fontWeight = FontWeight.Bold)
            Spacer(modifier = Modifier.height(1.dp))
            Row {
                Text(
                    booking.guestPhone,
                    fontSize = 9.sp,
                    color = FinanceColors.Grey600
                )
                Spacer(modifier = Modifier.width(6.dp))
                Text(
                    booking.guestNationality,
                    fontSize = 9.sp,
                    color = FinanceColors.Grey600
                )
            }
            if (hasBalance) {
                Text(
                    "متبقي: ${CurrencyFormatter.formatAmount(booking.remainingBalanceCached)}",
                    fontSize = 10.sp,
                    fontWeight = FontWeight.Bold,
                    color = FinanceColors.Orange700
                )
            }
        }
        Button(
            onClick = { onBookingClick(booking.id) },
            colors = ButtonDefaults.buttonColors(
                containerColor = if (isPaid) FinanceColors.Grey400 else FinanceColors.Green700,
                contentColor = Color.White
            ),
            contentPadding = PaddingValues(horizontal = 8.dp),
            modifier = Modifier.height(26.dp)
        ) {
            Icon(Icons.Default.Payment, contentDescription = null, modifier = Modifier.size(12.dp))
            Spacer(modifier = Modifier.width(2.dp))
            Text("دفع", fontSize = 10.sp)
        }
    }
}
