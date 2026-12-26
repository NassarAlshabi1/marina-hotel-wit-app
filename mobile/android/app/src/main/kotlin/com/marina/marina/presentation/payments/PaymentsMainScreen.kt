package com.marina.marina.presentation.payments

import androidx.compose.material3.MaterialTheme

import androidx.compose.material.icons.automirrored.filled.List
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
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Dashboard
import androidx.compose.material.icons.filled.ErrorOutline
import androidx.compose.material.icons.filled.Hotel
import androidx.compose.material.icons.filled.Payment
import androidx.compose.material.icons.filled.Today
import androidx.compose.material.icons.filled.WarningAmber
import androidx.compose.material.icons.outlined.CheckCircle
import androidx.compose.material.icons.outlined.Hotel
import androidx.compose.material.icons.outlined.Payment
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Tab
import androidx.compose.material3.TabRow
import androidx.compose.material3.TabRowDefaults.SecondaryIndicator
import androidx.compose.material3.TabRowDefaults.tabIndicatorOffset
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.hilt.navigation.compose.hiltViewModel
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.ui.components.MarinaPullToRefresh
import com.marina.marina.ui.components.MarinaCard
import com.marina.marina.ui.components.MarinaCardVariant
import com.marina.marina.ui.components.MarinaStatCard
import com.marina.marina.ui.components.MarinaStatusChip
import com.marina.marina.ui.components.MarinaTone
import com.marina.marina.ui.theme.AppColors
import com.marina.marina.ui.theme.AppTypography
import com.marina.marina.ui.theme.MarinaTheme
import com.marina.marina.components.SidebarMenuButton
import com.marina.marina.components.MarinaTopAppBar
import kotlin.math.roundToInt
import com.marina.marina.presentation.common.CollectUiEvents

// ─── Theme-aware semantic shades (filled actions use separate strong tones). ───
private val Grey: Color
    @Composable get() = AppColors.TextSecondary
private val Orange100: Color
    @Composable get() = AppColors.WarningContainerColor
private val Red100: Color
    @Composable get() = AppColors.DangerContainerColor

/**
 * إدارة المدفوعات — نقل 1:1 لـ payments_main_screen.dart
 * (فرع feat/cloudflare-sync-execution):
 *
 *  • تبويبات: نظرة عامة / المعاملات (PaymentHistoryScreen مضمّنة كاملة
 *    كما في Dart l.389) / الحجوزات النشطة.
 *  • إضافة الدفعات من شاشتي الحجز والمغادرة فقط.
 *  • نظرة عامة: بطاقة واحدة لمبالغ اليوم الفندقي الحالي فقط +
 *    مدفوعات اليوم الفندقي مع «عرض الكل» (ينتقل للتبويب الثاني).
 *  • الحجوزات النشطة: نوافذ التأخر 22:00 (تنبيه) و23:00-05:00 (متأخر)
 *    بألوان الحدود والشارات وزر الدفع المتحول للأحمر/البرتقالي.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun PaymentsMainScreen(
    onOpenBookingCheckout: (bookingId: Long) -> Unit = {},
    viewModel: PaymentsViewModel = hiltViewModel()
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    var snackbarTone by remember { mutableStateOf(MsgTone.INFO) }
    var selectedTab by remember { mutableIntStateOf(0) }
    val snackbarHostState = remember { SnackbarHostState() }

    CollectUiEvents(
        state = viewModel.state,
        queue = { it.events },
        consume = viewModel::consumeEvent
    ) { event ->
        snackbarTone = event.tone
        snackbarHostState.showSnackbar(event.text)
    }

    MarinaTheme {
        Scaffold(
            containerColor = AppColors.BackgroundColor,
            snackbarHost = { PaymentSnackbarHost(snackbarHostState, snackbarTone) },
            topBar = {
                MarinaTopAppBar(
                    title = { Text("إدارة المدفوعات", style = AppTypography.titleLarge) },
                    navigationIcon = { SidebarMenuButton() },
                    colors = TopAppBarDefaults.topAppBarColors(
                        containerColor = AppColors.SurfaceColor,
                        titleContentColor = AppColors.TextPrimary
                    )
                )
            },
        ) { padding ->
            Column(modifier = Modifier.fillMaxSize().padding(padding)) {
                TabRow(
                    selectedTabIndex = selectedTab,
                    containerColor = AppColors.SurfaceColor,
                    // Dart: indicatorColor أخضر — SecondaryIndicator بنفس النمط الرسمي.
                    indicator = { positions ->
                        SecondaryIndicator(
                            modifier = Modifier.tabIndicatorOffset(positions[selectedTab]),
                            color = GreenPrimary
                        )
                    }
                ) {
                    // Dart l.82-88: labelStyle 12 bold / unselected 11.
                    Tab(
                        selected = selectedTab == 0, onClick = { selectedTab = 0 },
                        text = { Text("نظرة عامة", style = MaterialTheme.typography.bodySmall, fontWeight = if (selectedTab == 0) FontWeight.Bold else FontWeight.Normal) },
                        icon = { Icon(Icons.Filled.Dashboard, null, modifier = Modifier.size(18.dp)) },
                        selectedContentColor = Green800,
                        unselectedContentColor = Grey600
                    )
                    Tab(
                        selected = selectedTab == 1, onClick = { selectedTab = 1 },
                        text = { Text("المعاملات", style = MaterialTheme.typography.bodySmall, fontWeight = if (selectedTab == 1) FontWeight.Bold else FontWeight.Normal) },
                        icon = { Icon(Icons.AutoMirrored.Filled.List, null, modifier = Modifier.size(18.dp)) },
                        selectedContentColor = Green800,
                        unselectedContentColor = Grey600
                    )
                    Tab(
                        selected = selectedTab == 2, onClick = { selectedTab = 2 },
                        text = { Text("الحجوزات النشطة", style = MaterialTheme.typography.bodySmall, fontWeight = if (selectedTab == 2) FontWeight.Bold else FontWeight.Normal) },
                        icon = { Icon(Icons.Filled.Hotel, null, modifier = Modifier.size(18.dp)) },
                        selectedContentColor = Green800,
                        unselectedContentColor = Grey600
                    )
                }

                when (selectedTab) {
                    0 -> MarinaPullToRefresh(
                        isRefreshing = state.isLoading && state.payments.isNotEmpty(),
                        onRefresh = viewModel::refresh,
                        modifier = Modifier.weight(1f)
                    ) {
                        OverviewTab(state = state, onShowAll = { selectedTab = 1 })
                    }
                    // Dart l.389: `_buildTransactionsTab()` = PaymentHistoryScreen().
                    1 -> PaymentHistoryScreen(showBack = false)
                    2 -> MarinaPullToRefresh(
                        isRefreshing = state.isLoading && state.allBookings.isNotEmpty(),
                        onRefresh = viewModel::refresh,
                        modifier = Modifier.weight(1f)
                    ) {
                        ActiveBookingsTab(state = state, onPay = { onOpenBookingCheckout(it.id) })
                    }
                }
            }
        }
    }

}

// ---------------------------------------------------------------------------
// Tab 1 — نظرة عامة (Dart _buildOverviewTab l.110-384)
// ---------------------------------------------------------------------------

@Composable
private fun OverviewTab(state: PaymentsUiState, onShowAll: () -> Unit) {
    if (state.isLoading && state.payments.isEmpty()) {
        Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
            CircularProgressIndicator()
        }
        return
    }
    if (state.payments.isEmpty()) {
        // Dart l.119-131: payment_outlined 64 grey + نص 18 رمادي.
        LazyColumn(modifier = Modifier.fillMaxSize()) {
            item {
                Box(modifier = Modifier.fillParentMaxSize(), contentAlignment = Alignment.Center) {
                    Column(horizontalAlignment = Alignment.CenterHorizontally) {
                        Icon(Icons.Outlined.Payment, null, modifier = Modifier.size(64.dp), tint = Grey)
                        Spacer(Modifier.height(16.dp))
                        Text("لا توجد مدفوعات مسجلة", fontSize = 18.sp, color = Grey)
                    }
                }
            }
        }
        return
    }
    Column(
        modifier = Modifier
            .fillMaxSize()
            .verticalScroll(rememberScrollState())
            .padding(16.dp)
    ) {
        QuickStats(state)
        Spacer(Modifier.height(16.dp))
        RecentPaymentsCard(state, onShowAll)
    }
}

/** بطاقة إدارة المدفوعات: مبالغ اليوم الفندقي الحالي فقط —
 *  لا إجمالي كل المدفوعات ولا مجموع الشهر. */
@Composable
private fun QuickStats(state: PaymentsUiState) {
    MarinaStatCard(
        label = "اليوم الفندقي",
        value = CurrencyFormatter.formatAmount(state.todayTotal),
        modifier = Modifier.fillMaxWidth(),
        tone = MarinaTone.Warning,
        icon = Icons.Filled.Today
    )
}

/** Dart `_buildRecentPayments` (l.327-384) — مدفوعات اليوم الفندقي (أول 10). */
@Composable
private fun RecentPaymentsCard(state: PaymentsUiState, onShowAll: () -> Unit) {
    MarinaCard(variant = MarinaCardVariant.Section) {
        Column(modifier = Modifier.padding(16.dp)) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically
            ) {
                Text("مدفوعات اليوم الفندقي", style = AppTypography.titleMedium)
                TextButton(onClick = onShowAll) { Text("عرض الكل") }
            }
            Spacer(Modifier.height(8.dp))
            state.recentTodayPayments.forEach { payment ->
                TodayPaymentRow(payment)
            }
        }
    }
}

@Composable
private fun TodayPaymentRow(payment: Payment) {
    Row(
        modifier = Modifier.fillMaxWidth().padding(vertical = 4.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Icon(
            dbMethodIcon(payment.paymentMethod),
            null,
            tint = dbMethodColor(payment.paymentMethod)
        )
        Spacer(Modifier.width(12.dp))
        Column(modifier = Modifier.weight(1f)) {
            Text(CurrencyFormatter.formatAmount(payment.amount), fontWeight = FontWeight.Bold)
            Text(
                "${payment.paymentMethod} • ${payment.paymentDate}",
                style = MaterialTheme.typography.bodySmall,
                color = AppColors.TextSecondary
            )
        }
        payment.roomNumber?.let { room ->
            MarinaStatusChip(text = room, tone = MarinaTone.Primary)
        }
    }
}

// ---------------------------------------------------------------------------
// Tab 3 — الحجوزات النشطة (Dart _buildActiveBookingsTab l.406-636)
// ---------------------------------------------------------------------------

@Composable
private fun ActiveBookingsTab(state: PaymentsUiState, onPay: (Booking) -> Unit) {
    if (state.allBookings.isEmpty()) {
        // Dart l.415-428: لا حجوزات إطلاقاً.
        LazyColumn(modifier = Modifier.fillMaxSize()) {
            item {
                Box(modifier = Modifier.fillParentMaxSize(), contentAlignment = Alignment.Center) {
                    Column(horizontalAlignment = Alignment.CenterHorizontally) {
                        Icon(Icons.Outlined.Hotel, null, modifier = Modifier.size(64.dp), tint = Grey)
                        Spacer(Modifier.height(16.dp))
                        Text("لا توجد حجوزات نشطة", fontSize = 18.sp, color = Grey)
                    }
                }
            }
        }
        return
    }
    if (state.activeBookings.isEmpty()) {
        // Dart l.432-445: كل الحجوزات مكتملة.
        LazyColumn(modifier = Modifier.fillMaxSize()) {
            item {
                Box(modifier = Modifier.fillParentMaxSize(), contentAlignment = Alignment.Center) {
                    Column(horizontalAlignment = Alignment.CenterHorizontally) {
                        Icon(Icons.Outlined.CheckCircle, null, modifier = Modifier.size(64.dp), tint = GreenPrimary)
                        Spacer(Modifier.height(16.dp))
                        Text("جميع الحجوزات مكتملة!", fontSize = 18.sp, color = GreenPrimary)
                    }
                }
            }
        }
        return
    }
    // ساعة الفندق (Asia/Aden) لا الجهاز، وتتحدث كل دقيقة فتعبر
    // نافذتا 22:00/23:00 أثناء بقاء الشاشة مفتوحة (كانت remember
    // بلا مفتاح تجمّد ساعة الجهاز عند أول تركيب لكل بطاقة).
    var hotelHour by remember { mutableIntStateOf(HotelTimeEngine.hotelHour()) }
    LaunchedEffect(Unit) {
        while (true) {
            kotlinx.coroutines.delay(60_000L)
            hotelHour = HotelTimeEngine.hotelHour()
        }
    }
    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(12.dp),
        verticalArrangement = Arrangement.spacedBy(6.dp)
    ) {
        items(state.activeBookings, key = { it.id }) { booking ->
            ActiveBookingCard(booking, hotelHour, onPay)
        }
    }
}

@Composable
private fun ActiveBookingCard(booking: Booking, hour: Int, onPay: (Booking) -> Unit) {
    // ✅ نوافذ التأخر بتوقيت الفندق: 22:00-23:00 تنبيه برتقالي، 23:00-05:00 متأخر أحمر.
    val isLateWindow = hour >= 22 && hour < 23
    val isOverdueWindow = hour >= 23 || hour < 5
    val hasRemainingBalance = booking.remainingBalanceCached.roundToInt() > 0
    val isLate = hasRemainingBalance && isLateWindow
    val isOverdue = hasRemainingBalance && isOverdueWindow

    // Dart l.532-543: لون دائرة الغرفة (برتقالي افتراضياً، أحمر عند التأخر).
    val avatarBg = if (isOverdue) Red100 else Orange100
    val avatarFg = when {
        isOverdue -> Red700
        isLate -> Orange700
        else -> OrangePrimary
    }

    MarinaCard(
        modifier = Modifier.fillMaxWidth(),
        containerColor = AppColors.SurfaceColor,
        borderColor = when {
            isOverdue -> Red700
            isLate -> Orange700
            else -> AppColors.DividerColor
        }
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 12.dp, vertical = 8.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            Box(
                modifier = Modifier.size(32.dp).background(avatarBg, CircleShape),
                contentAlignment = Alignment.Center
            ) {
                Text(booking.roomNumber, style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.Bold, color = avatarFg)
            }
            Spacer(Modifier.width(10.dp))
            Column(modifier = Modifier.weight(1f)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(
                        booking.guestName,
                        style = MaterialTheme.typography.bodySmall,
                        fontWeight = FontWeight.Bold,
                        modifier = Modifier.weight(1f)
                    )
                    if (isLate) {
                        MarinaStatusChip(
                            text = "تنبيه 22:00",
                            tone = MarinaTone.Warning,
                            icon = Icons.Filled.WarningAmber
                        )
                    } else if (isOverdue) {
                        MarinaStatusChip(
                            text = "متأخر",
                            tone = MarinaTone.Danger,
                            icon = Icons.Filled.ErrorOutline
                        )
                    }
                }
                Text("الهاتف: ${booking.guestPhone}", fontSize = 11.sp, color = Grey)
                Text("دخول: ${booking.checkinDate}", fontSize = 11.sp, color = Grey)
                Text("الجنسية: ${booking.guestNationality}", fontSize = 11.sp, color = Grey)
            }
            Spacer(Modifier.width(8.dp))
            // Dart l.622-643: زر دفع يتحول أحمر/برتقالي حسب التأخر.
            Button(
                onClick = { onPay(booking) },
                colors = ButtonDefaults.buttonColors(
                    containerColor = when {
                        isOverdue -> AppColors.DangerActionColor
                        isLate -> AppColors.WarningActionColor
                        else -> AppColors.SuccessActionColor
                    },
                    contentColor = Color.White
                ),
                contentPadding = PaddingValues(horizontal = 8.dp, vertical = 4.dp),
                shape = RoundedCornerShape(20.dp)
            ) {
                Icon(Icons.Filled.Payment, null, modifier = Modifier.size(14.dp))
                Spacer(Modifier.width(4.dp))
                Text(if (isOverdue) "دفع فوري" else "دفع", fontSize = 13.sp)
            }
        }
    }
}
