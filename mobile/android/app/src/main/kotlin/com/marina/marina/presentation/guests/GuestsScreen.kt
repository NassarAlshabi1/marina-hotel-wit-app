package com.marina.marina.presentation.guests

import androidx.compose.material3.MaterialTheme

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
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
import androidx.compose.material.icons.filled.AccessTime
import androidx.compose.material.icons.filled.Book
import androidx.compose.material.icons.filled.CalendarToday
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material.icons.filled.Email
import androidx.compose.material.icons.filled.Error
import androidx.compose.material.icons.filled.EventAvailable
import androidx.compose.material.icons.filled.History
import androidx.compose.material.icons.filled.Hotel
import androidx.compose.material.icons.filled.HotelClass
import androidx.compose.material.icons.filled.Info
import androidx.compose.material.icons.filled.Login
import androidx.compose.material.icons.filled.PeopleOutline
import androidx.compose.material.icons.filled.Phone
import androidx.compose.material.icons.filled.Save
import androidx.compose.material.icons.filled.Star
import androidx.compose.material.icons.outlined.DeleteOutline
import androidx.compose.material.icons.outlined.Info
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import com.marina.marina.ui.components.MarinaCard
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TimePicker
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.material3.pulltorefresh.rememberPullToRefreshState
import androidx.compose.material3.rememberTimePickerState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.hilt.navigation.compose.hiltViewModel
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import com.marina.marina.components.MarinaTopAppBar
import com.marina.marina.components.SidebarMenuButton
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.StatusUtils
import com.marina.marina.presentation.common.AppBarSyncIconButton
import com.marina.marina.presentation.common.AppBarSyncViewModel
import com.marina.marina.ui.components.MarinaSnackbarHost
import com.marina.marina.presentation.common.rememberCurrentUser
import com.marina.marina.presentation.common.showAppSnackbar
import com.marina.marina.ui.components.MarinaSearchTextField
import com.marina.marina.ui.theme.AppColors
import com.marina.marina.ui.theme.AppTypography
import com.marina.marina.ui.theme.MarinaTheme
import com.marina.marina.presentation.common.CollectUiEvents

/**
 * إدارة الضيوف — نظير `settings_guests.dart` حرفياً: ضيوف الحجوزات
 * النشطة مجمعين بالاسم+الهاتف، بحث، بطاقة (غرفة/اسم/جنسية/هاتف/
 * بريد/سعر غرفة/إحصائيات)، وأزرار السجل وتاريخ الدخول وتعديل
 * وحذف وتفاصيل. أفعال التعديل بـ`bookings.update` والحذف
 * بـ`bookings.delete` مع حارس [GuestsViewModel] نفسه.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun GuestsScreen(
    onEditBooking: (Long) -> Unit = {},
    viewModel: GuestsViewModel = hiltViewModel(),
    syncViewModel: AppBarSyncViewModel = hiltViewModel()
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    // اليوم الفندقي التفاعلي: يتغير عند نبضة حدّ 14:01 من الـViewModel
    // وعند كل عودة للشاشة إلى RESUMED (إن كان التطبيق في الخلفية
    // لحظة الحدّ فلن تصل نبضة حيّة) — مصدر «اليوم» لقسم التسوية.
    val hotelDayKey by viewModel.hotelDayKey.collectAsStateWithLifecycle()
    val lifecycleOwner = androidx.lifecycle.compose.LocalLifecycleOwner.current
    androidx.compose.runtime.LaunchedEffect(lifecycleOwner) {
        lifecycleOwner.lifecycle.repeatOnLifecycle(
            androidx.lifecycle.Lifecycle.State.RESUMED
        ) {
            viewModel.refreshHotelDay()
        }
    }
    val currentUser = rememberCurrentUser()
    val canUpdate = currentUser?.canPerform("bookings", "update") == true
    val canDelete = currentUser?.canPerform("bookings", "delete") == true
    val canDiscount = currentUser?.canDiscountPayments == true

    val snackbarHostState = remember { SnackbarHostState() }
    CollectUiEvents(
        state = viewModel.state,
        queue = { it.events },
        consume = viewModel::consumeEvent
    ) { event ->
        snackbarHostState.showAppSnackbar(event)
    }

    var searchQuery by remember { mutableStateOf("") }
    var historyGuest by remember { mutableStateOf<GuestGroup?>(null) }
    var detailsGuest by remember { mutableStateOf<GuestGroup?>(null) }
    var checkinGuest by remember { mutableStateOf<GuestGroup?>(null) }
    var editGuest by remember { mutableStateOf<GuestGroup?>(null) }
    var deleteGuestTarget by remember { mutableStateOf<GuestGroup?>(null) }
    var deleteBookingTarget by remember {
        mutableStateOf<Pair<Booking, GuestGroup>?>(null)
    }

    // محرر الضيف شاشة كاملة كما Dart (Navigator.push) لا حوار:
    // رجوع النظام يغلق المحرر وحده (حارس التغييرات غير المحفوظة
    // داخل المحرر يتقدم عند وجودها).
    BackHandler(enabled = editGuest != null) { editGuest = null }
    editGuest?.let { guest ->
        GuestEditScreen(
            guest = guest,
            rooms = state.rooms,
            isSaving = state.isBusy,
            onBack = { editGuest = null },
            onSave = { fields, edits, transferDecision, onDone ->
                viewModel.saveGuestEdit(
                    guest, fields, edits, transferDecision, onDone
                )
            },
            onError = { viewModel.showMessage(it, isError = true) },
            canEditGuestFields = canUpdate,
            adjustmentsByBooking = state.adjustmentsByBooking,
            canDiscountPayments = canDiscount,
            adjustmentSubmitNonce = state.adjustmentSubmitNonce,
            adjustmentSubmitFailed = state.adjustmentSubmitFailed,
            canViewPriceAdjustments = currentUser?.canViewPriceAdjustments == true,
            canRetroactivePriceCorrection =
                currentUser?.canRetroactivePriceCorrection == true,
            onAddAdjustment = { booking, draft, overlapAck, legacyAck,
                previewDay, crossingAck ->
                viewModel.addAdjustment(
                    booking, draft, overlapAck, legacyAck,
                    previewDay, crossingAck
                )
            },
            onChangeAdjustmentFrom = { adj, day, draft, overlapAck,
                legacyAck, previewDay, crossingAck ->
                viewModel.changeAdjustmentFrom(
                    adj, day, draft, overlapAck, legacyAck,
                    previewDay, crossingAck
                )
            },
            onStopAdjustment = { adj, day, reason, previewDay, crossingAck ->
                viewModel.stopAdjustment(
                    adj, day, reason, previewDay, crossingAck
                )
            },
            onReduceAdjustment = {
                    adj, amount, day, meaning, lumpTo, reason,
                    overlapAck, legacyAck, previewDay, crossingAck ->
                viewModel.reduceAdjustment(
                    adj, amount, day, meaning, lumpTo, reason,
                    overlapAck, legacyAck, previewDay, crossingAck
                )
            },
            onCorrectAdjustment = { adj, draft, overlapAck, legacyAck,
                previewDay, crossingAck ->
                viewModel.correctAdjustment(
                    adj, draft, overlapAck, legacyAck,
                    previewDay, crossingAck
                )
            },
            onRetroCancelAdjustment = { adj, reason, previewDay, crossingAck ->
                viewModel.retroactiveCancelAdjustment(
                    adj, reason, previewDay, crossingAck
                )
            },
            previewSettlement = { bookingId, after ->
                viewModel.previewSettlement(bookingId, after)
            },
            currentSettlement = { bookingId ->
                viewModel.currentSettlement(bookingId)
            },
            hotelDayKey = hotelDayKey,
            lastTransferDecision = state.lastTransferDecision,
            snackbarHostState = snackbarHostState
        )
        return
    }

    MarinaTheme {
        Scaffold(
            containerColor = AppColors.BackgroundColor,
            snackbarHost = { MarinaSnackbarHost(snackbarHostState) },
            topBar = {
                MarinaTopAppBar(
                    title = {
                        Text("إدارة الضيوف", style = AppTypography.titleLarge)
                    },
                    navigationIcon = { SidebarMenuButton() },
                    actions = {
                        // نظير زر المزامنة في AppScaffold (Dart l.44-50).
                        AppBarSyncIconButton(syncViewModel, snackbarHostState)
                    },
                    colors = TopAppBarDefaults.topAppBarColors(
                        containerColor = AppColors.SurfaceColor,
                        titleContentColor = AppColors.TextPrimary
                    )
                )
            }
        ) { padding ->
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .padding(padding)
            ) {
                when {
                    state.isLoading && state.guests.isEmpty() -> Box(
                        modifier = Modifier.fillMaxSize(),
                        contentAlignment = Alignment.Center
                    ) { CircularProgressIndicator() }

                    state.loadError != null && state.guests.isEmpty() -> Column(
                        modifier = Modifier
                            .fillMaxSize()
                            .padding(16.dp),
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.Center
                    ) {
                        Icon(
                            Icons.Filled.Error,
                            contentDescription = null,
                            tint = AppColors.DangerActionColor,
                            modifier = Modifier.size(64.dp)
                        )
                        Spacer(Modifier.height(16.dp))
                        Text(
                            "خطأ: ${state.loadError}",
                            textAlign = TextAlign.Center,
                            color = AppColors.TextPrimary
                        )
                    }

                    state.guests.isEmpty() -> Column(
                        modifier = Modifier
                            .fillMaxSize()
                            .padding(16.dp),
                        horizontalAlignment = Alignment.CenterHorizontally,
                        verticalArrangement = Arrangement.Center
                    ) {
                        Icon(
                            Icons.Filled.PeopleOutline,
                            contentDescription = null,
                            tint = AppColors.TextSecondary,
                            modifier = Modifier.size(64.dp)
                        )
                        Spacer(Modifier.height(16.dp))
                        Text(
                            "لا يوجد ضيوف مسجلين",
                            fontSize = 18.sp,
                            color = AppColors.TextPrimary
                        )
                        Spacer(Modifier.height(8.dp))
                        Text(
                            "سيتم عرض الضيوف عند إضافة حجوزات",
                            color = AppColors.TextSecondary
                        )
                    }

                    else -> {
                        val filtered = GuestGrouping.filter(
                            state.guests,
                            searchQuery
                        )
                        Column(modifier = Modifier.fillMaxSize()) {
                            MarinaSearchTextField(
                                value = searchQuery,
                                onValueChange = {
                                    // أرقام إنجليزية فقط (قرار المالك).
                                    searchQuery =
                                        CurrencyFormatter.normalizeDigits(it)
                                },
                                placeholder = "البحث في الضيوف (الاسم، الهاتف، البريد، الجنسية)",
                                modifier = Modifier.padding(16.dp)
                            )
                            PullToRefreshBox(
                                isRefreshing = state.isLoading,
                                onRefresh = { viewModel.refresh() },
                                state = rememberPullToRefreshState(),
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .weight(1f)
                            ) {
                                LazyColumn(
                                    modifier = Modifier
                                        .fillMaxSize()
                                        .padding(horizontal = 16.dp)
                                ) {
                                    items(
                                        filtered,
                                        key = { it.key }
                                    ) { guest ->
                                        GuestCard(
                                            guest = guest,
                                            roomPrices = state.roomPrices,
                                            enabled = !state.isBusy,
                                            onHistory = { historyGuest = guest },
                                            onCheckin = {
                                                if (viewModel
                                                        .canPerformBookingAction(
                                                            "update"
                                                        )
                                                ) {
                                                    checkinGuest = guest
                                                }
                                            },
                                            onEdit = {
                                                // فتح المحرر لقسم
                                                // تعديلات السعر بصلاحية
                                                // الخصم/الزيادة ولو بلا
                                                // bookings.update؛ حقول
                                                // الضيف مقفلة عندها.
                                                if (canDiscount ||
                                                    viewModel
                                                        .canPerformBookingAction(
                                                            "update"
                                                        )
                                                ) {
                                                    editGuest = guest
                                                }
                                            },
                                            onDelete = {
                                                if (viewModel
                                                        .canPerformBookingAction(
                                                            "delete"
                                                        )
                                                ) {
                                                    deleteGuestTarget = guest
                                                }
                                            },
                                            onDetails = { detailsGuest = guest }
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
                if (state.isBusy) {
                    CircularProgressIndicator(
                        modifier = Modifier
                            .align(Alignment.TopCenter)
                            .padding(top = 8.dp)
                            .size(24.dp)
                    )
                }
            }
        }
    }

    historyGuest?.let { guest ->
        GuestHistoryDialog(
            guest = guest,
            canUpdate = canUpdate,
            canDelete = canDelete,
            onDismiss = { historyGuest = null },
            onEditBooking = { booking ->
                historyGuest = null
                if (viewModel.canPerformBookingAction("update")) {
                    onEditBooking(booking.id)
                }
            },
            onDeleteBooking = { booking ->
                historyGuest = null
                if (viewModel.canPerformBookingAction("delete")) {
                    deleteBookingTarget = booking to guest
                }
            }
        )
    }

    detailsGuest?.let { guest ->
        GuestDetailsDialog(guest = guest, onDismiss = { detailsGuest = null })
    }

    checkinGuest?.let { guest ->
        EditCheckinDialog(
            guest = guest,
            onDismiss = { checkinGuest = null },
            onSave = { newDates ->
                checkinGuest = null
                viewModel.updateCheckinDates(guest, newDates)
            }
        )
    }

    deleteGuestTarget?.let { guest ->
        val activeCount = guest.activeBookingsCount
        AlertDialog(
            onDismissRequest = { deleteGuestTarget = null },
            title = {
                Text(
                    "تأكيد حذف الضيف وكل البيانات المرتبطة",
                    color = AppColors.TextPrimary
                )
            },
            text = {
                Text(
                    "سيتم حذف جميع الحجوزات (${guest.bookings.size}) وكل ما " +
                        "يتعلق بها من مدفوعات وملاحظات وديون لهذا الضيف." +
                        if (activeCount > 0) {
                            "\n\nتحذير: هناك $activeCount حجوزات نشطة سيتم عمل " +
                                "checkout ثم حذفها."
                        } else {
                            ""
                        } +
                        "\n\nهل تريد المتابعة؟",
                    color = AppColors.TextPrimary
                )
            },
            confirmButton = {
                Button(
                    onClick = {
                        deleteGuestTarget = null
                        viewModel.deleteGuest(guest)
                    },
                    colors = ButtonDefaults.buttonColors(
                        containerColor = AppColors.DangerActionColor,
                        contentColor = Color.White
                    )
                ) { Text("حذف") }
            },
            dismissButton = {
                TextButton(onClick = { deleteGuestTarget = null }) {
                    Text("إلغاء")
                }
            }
        )
    }

    deleteBookingTarget?.let { (booking, guest) ->
        val isActive = StatusUtils.isBookingActive(booking.status)
        AlertDialog(
            onDismissRequest = { deleteBookingTarget = null },
            title = {
                Text("تأكيد حذف الحجز", color = AppColors.TextPrimary)
            },
            text = {
                Text(
                    "سيتم حذف الحجز رقم ${booking.id} " +
                        "(غرفة ${booking.roomNumber})\n" +
                        "للضيف: ${guest.name}.\n\n" +
                        "سيتم حذف جميع المدفوعات والملاحظات والديون المرتبطة " +
                        "بهذا الحجز." +
                        if (isActive) {
                            "\n\n⚠️ هذا حجز نشط — سيتم تحرير الغرفة."
                        } else {
                            ""
                        } +
                        "\n\nهل تريد المتابعة؟",
                    color = AppColors.TextPrimary
                )
            },
            confirmButton = {
                Button(
                    onClick = {
                        deleteBookingTarget = null
                        viewModel.deleteBooking(booking)
                    },
                    colors = ButtonDefaults.buttonColors(
                        containerColor = AppColors.DangerActionColor,
                        contentColor = Color.White
                    )
                ) { Text("حذف") }
            },
            dismissButton = {
                TextButton(onClick = { deleteBookingTarget = null }) {
                    Text("إلغاء")
                }
            }
        )
    }
}

/** بطاقة الضيف — نظير `_buildGuestCard` (settings_guests.dart l.260-491). */
@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun GuestCard(
    guest: GuestGroup,
    roomPrices: Map<String, Double>,
    enabled: Boolean,
    onHistory: () -> Unit,
    onCheckin: () -> Unit,
    onEdit: () -> Unit,
    onDelete: () -> Unit,
    onDetails: () -> Unit
) {
    val activeBookings = guest.activeBookingsCount
    val activeRoomNumbers = guest.activeRoomNumbers
    val latestBooking = guest.latestBooking
    val lastVisit = latestBooking?.checkinDate.orEmpty()

    MarinaCard(
        containerColor = AppColors.SurfaceColor,
        elevationDp = 2,
        modifier = Modifier
            .fillMaxWidth()
            .padding(bottom = 12.dp)
    ) {
        Column(modifier = Modifier.padding(16.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Box(
                    modifier = Modifier
                        .size(40.dp)
                        .clip(CircleShape)
                        .background(
                            if (activeBookings > 0) {
                                AppColors.SuccessActionColor
                            } else {
                                AppColors.TextSecondary
                            }
                        ),
                    contentAlignment = Alignment.Center
                ) {
                    Text(
                        if (activeRoomNumbers.size > 1) {
                            activeRoomNumbers.size.toString()
                        } else {
                            activeRoomNumbers.firstOrNull() ?: "—"
                        },
                        color = Color.White,
                        fontWeight = FontWeight.Bold,
                        style = MaterialTheme.typography.bodySmall
                    )
                }
                Spacer(Modifier.width(12.dp))
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        guest.name,
                        style = MaterialTheme.typography.bodyMedium,
                        fontWeight = FontWeight.Bold,
                        color = AppColors.TextPrimary
                    )
                    Text(
                        guest.nationality,
                        style = MaterialTheme.typography.bodyMedium,
                        color = AppColors.TextSecondary
                    )
                }
                if (guest.bookings.size > 1) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        modifier = Modifier
                            .border(
                                1.dp,
                                AppColors.PrimaryActionColor,
                                RoundedCornerShape(12.dp)
                            )
                            .background(
                                AppColors.PrimaryActionColor.copy(alpha = 0.1f),
                                RoundedCornerShape(12.dp)
                            )
                            .padding(horizontal = 8.dp, vertical = 4.dp)
                    ) {
                        Icon(
                            Icons.Filled.Star,
                            contentDescription = null,
                            tint = AppColors.PrimaryActionColor,
                            modifier = Modifier.size(12.dp)
                        )
                        Spacer(Modifier.width(2.dp))
                        Text(
                            "ضيف متكرر",
                            fontSize = 10.sp,
                            fontWeight = FontWeight.Bold,
                            color = AppColors.PrimaryActionColor
                        )
                    }
                }
                Spacer(Modifier.width(8.dp))
                IconButton(onClick = onDetails) {
                    Icon(
                        Icons.Outlined.Info,
                        contentDescription = "عرض التفاصيل",
                        tint = AppColors.TextPrimary
                    )
                }
            }

            Spacer(Modifier.height(12.dp))

            Row {
                Box(modifier = Modifier.weight(1f)) {
                    DetailRow("الهاتف", guest.phone, Icons.Filled.Phone)
                }
                if (guest.email.isNotEmpty()) {
                    Box(modifier = Modifier.weight(1f)) {
                        DetailRow("البريد", guest.email, Icons.Filled.Email)
                    }
                }
            }

            Spacer(Modifier.height(8.dp))

            if (activeRoomNumbers.isNotEmpty()) {
                Row {
                    Icon(
                        Icons.Filled.Hotel,
                        contentDescription = null,
                        tint = AppColors.SuccessColor,
                        modifier = Modifier
                            .padding(top = 4.dp)
                            .size(14.dp)
                    )
                    Spacer(Modifier.width(4.dp))
                    FlowRow(
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                        verticalArrangement = Arrangement.spacedBy(4.dp),
                        modifier = Modifier.weight(1f)
                    ) {
                        for (roomNumber in activeRoomNumbers) {
                            Text(
                                "غرفة $roomNumber",
                                fontSize = 10.sp,
                                fontWeight = FontWeight.SemiBold,
                                color = AppColors.TextPrimary,
                                modifier = Modifier
                                    .border(
                                        1.dp,
                                        AppColors.SuccessColor,
                                        RoundedCornerShape(12.dp)
                                    )
                                    .background(
                                        AppColors.SuccessColor.copy(alpha = 0.08f),
                                        RoundedCornerShape(12.dp)
                                    )
                                    .padding(horizontal = 8.dp, vertical = 4.dp)
                            )
                        }
                    }
                }
                Spacer(Modifier.height(8.dp))
            }

            if (latestBooking != null) {
                val basePrice = roomPrices[latestBooking.roomNumber]
                DetailRow(
                    "سعر الغرفة",
                    if (basePrice == null) {
                        "غير متوفر"
                    } else {
                        CurrencyFormatter.formatAmount(basePrice)
                    },
                    Icons.Filled.HotelClass
                )
                Spacer(Modifier.height(8.dp))
            }

            Row {
                Box(modifier = Modifier.weight(1f)) {
                    DetailRow(
                        "إجمالي الحجوزات",
                        guest.bookings.size.toString(),
                        Icons.Filled.Book
                    )
                }
                Box(modifier = Modifier.weight(1f)) {
                    DetailRow(
                        "حجوزات نشطة",
                        activeBookings.toString(),
                        Icons.Filled.EventAvailable
                    )
                }
                Box(modifier = Modifier.weight(1f)) {
                    DetailRow(
                        "آخر زيارة",
                        GuestGrouping.formatDate(lastVisit),
                        Icons.Filled.CalendarToday
                    )
                }
            }

            Spacer(Modifier.height(12.dp))

            // صف واحد بأربعة أزرار متناسقة كما طلب المالك: أيقونة
            // فوق النص وحشوة صغيرة وخط 11sp بسطر واحد، فلا ينكسر
            // النص عموديًا حرفًا حرفًا كما في لقطته.
            val guestActionPadding = PaddingValues(horizontal = 4.dp, vertical = 6.dp)
            Row {
                OutlinedButton(
                    onClick = onHistory,
                    enabled = enabled,
                    contentPadding = guestActionPadding,
                    modifier = Modifier
                        .weight(1f)
                        .heightIn(min = 52.dp)
                ) {
                    Column(horizontalAlignment = Alignment.CenterHorizontally) {
                        Icon(
                            Icons.Filled.History,
                            contentDescription = null,
                            modifier = Modifier.size(16.dp)
                        )
                        Text("السجل", fontSize = 11.sp, maxLines = 1, softWrap = false)
                    }
                }
                Spacer(Modifier.width(6.dp))
                Button(
                    onClick = onCheckin,
                    enabled = enabled,
                    colors = ButtonDefaults.buttonColors(
                        containerColor = AppColors.SuccessActionColor,
                        contentColor = Color.White
                    ),
                    contentPadding = guestActionPadding,
                    modifier = Modifier
                        .weight(1.4f)
                        .heightIn(min = 52.dp)
                ) {
                    Column(horizontalAlignment = Alignment.CenterHorizontally) {
                        Icon(
                            Icons.Filled.Login,
                            contentDescription = null,
                            modifier = Modifier.size(16.dp)
                        )
                        Text("تاريخ الدخول", fontSize = 11.sp, maxLines = 1, softWrap = false)
                    }
                }
                Spacer(Modifier.width(6.dp))
                Button(
                    onClick = onEdit,
                    enabled = enabled,
                    contentPadding = guestActionPadding,
                    modifier = Modifier
                        .weight(1f)
                        .heightIn(min = 52.dp)
                ) {
                    Column(horizontalAlignment = Alignment.CenterHorizontally) {
                        Icon(
                            Icons.Filled.Edit,
                            contentDescription = null,
                            modifier = Modifier.size(16.dp)
                        )
                        Text("تعديل", fontSize = 11.sp, maxLines = 1, softWrap = false)
                    }
                }
                Spacer(Modifier.width(6.dp))
                OutlinedButton(
                    onClick = onDelete,
                    enabled = enabled,
                    colors = ButtonDefaults.outlinedButtonColors(
                        contentColor = AppColors.DangerActionColor
                    ),
                    border = androidx.compose.foundation.BorderStroke(
                        1.dp,
                        AppColors.DangerActionColor
                    ),
                    contentPadding = guestActionPadding,
                    modifier = Modifier
                        .weight(1f)
                        .heightIn(min = 52.dp)
                ) {
                    Column(horizontalAlignment = Alignment.CenterHorizontally) {
                        Icon(
                            Icons.Outlined.DeleteOutline,
                            contentDescription = null,
                            tint = AppColors.DangerActionColor,
                            modifier = Modifier.size(16.dp)
                        )
                        Text("حذف", fontSize = 11.sp, maxLines = 1, softWrap = false)
                    }
                }
            }
        }
    }
}

/** نظير `_buildDetailRow` (l.531-554). */
@Composable
private fun DetailRow(label: String, value: String, icon: ImageVector) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        Icon(
            icon,
            contentDescription = null,
            tint = AppColors.TextSecondary,
            modifier = Modifier.size(14.dp)
        )
        Spacer(Modifier.width(4.dp))
        Column {
            Text(label, fontSize = 9.sp, color = AppColors.TextSecondary)
            Text(
                value,
                style = MaterialTheme.typography.labelSmall,
                fontWeight = FontWeight.Medium,
                color = AppColors.TextPrimary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis
            )
        }
    }
}

/** سجل حجوزات الضيف — نظير `_showGuestHistory` (l.584-677). */
@Composable
private fun GuestHistoryDialog(
    guest: GuestGroup,
    canUpdate: Boolean,
    canDelete: Boolean,
    onDismiss: () -> Unit,
    onEditBooking: (Booking) -> Unit,
    onDeleteBooking: (Booking) -> Unit
) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = {
            Text("تاريخ حجوزات ${guest.name}", color = AppColors.TextPrimary)
        },
        text = {
            LazyColumn(modifier = Modifier.heightIn(max = 480.dp)) {
                items(
                    guest.bookings.withIndex().toList(),
                    key = { it.value.id }
                ) { (index, booking) ->
                    MarinaCard(
                        containerColor = AppColors.SurfaceColor,
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(bottom = 8.dp)
                    ) {
                        Column(modifier = Modifier.padding(12.dp)) {
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                Box(
                                    modifier = Modifier
                                        .size(40.dp)
                                        .clip(CircleShape)
                                        .background(
                                            if (StatusUtils.isBookingActive(
                                                    booking.status
                                                )
                                            ) {
                                                AppColors.SuccessActionColor
                                            } else {
                                                AppColors.PrimaryActionColor
                                            }
                                        ),
                                    contentAlignment = Alignment.Center
                                ) {
                                    Text(
                                        (index + 1).toString(),
                                        color = Color.White
                                    )
                                }
                                Spacer(Modifier.width(12.dp))
                                Column(modifier = Modifier.weight(1f)) {
                                    Text(
                                        "غرفة ${booking.roomNumber}",
                                        color = AppColors.TextPrimary
                                    )
                                    Text(
                                        "من ${GuestGrouping.formatDate(booking.checkinDate)}\n" +
                                            "الحالة: ${booking.status}",
                                        color = AppColors.TextSecondary
                                    )
                                }
                                Text(
                                    "${booking.calculatedNights} ليلة",
                                    fontWeight = FontWeight.Bold,
                                    color = AppColors.TextPrimary
                                )
                            }
                            if (canUpdate || canDelete) {
                                Row(
                                    horizontalArrangement =
                                        Arrangement.SpaceEvenly,
                                    modifier = Modifier.fillMaxWidth()
                                ) {
                                    if (canUpdate) {
                                        TextButton(
                                            onClick = { onEditBooking(booking) }
                                        ) {
                                            Icon(
                                                Icons.Filled.Edit,
                                                contentDescription = null,
                                                modifier = Modifier.size(16.dp)
                                            )
                                            Spacer(Modifier.width(4.dp))
                                            Text("تعديل الحجز")
                                        }
                                    }
                                    if (canDelete) {
                                        TextButton(
                                            onClick = { onDeleteBooking(booking) },
                                            colors = ButtonDefaults
                                                .textButtonColors(
                                                    contentColor =
                                                        AppColors.DangerActionColor
                                                )
                                        ) {
                                            Icon(
                                                Icons.Outlined.DeleteOutline,
                                                contentDescription = null,
                                                modifier = Modifier.size(16.dp)
                                            )
                                            Spacer(Modifier.width(4.dp))
                                            Text("حذف الحجز")
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        },
        confirmButton = {
            TextButton(onClick = onDismiss) { Text("إغلاق") }
        }
    )
}

/** تفاصيل الضيف — نظير `_showGuestDetails` (l.810-858). */
@Composable
private fun GuestDetailsDialog(guest: GuestGroup, onDismiss: () -> Unit) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = {
            Text("تفاصيل الضيف - ${guest.name}", color = AppColors.TextPrimary)
        },
        text = {
            Column {
                InfoRow("الاسم:", guest.name)
                InfoRow("الهاتف:", guest.phone)
                if (guest.email.isNotEmpty()) InfoRow("البريد:", guest.email)
                InfoRow("الجنسية:", guest.nationality)
                Spacer(Modifier.height(8.dp))
                InfoRow("إجمالي الحجوزات:", guest.bookings.size.toString())
                InfoRow(
                    "الحجوزات النشطة:",
                    guest.activeBookingsCount.toString()
                )
                InfoRow(
                    "آخر زيارة:",
                    guest.bookings.firstOrNull()?.let {
                        GuestGrouping.formatDate(it.checkinDate)
                    } ?: "-"
                )
                if (guest.bookings.size > 1) {
                    InfoRow(
                        "أول زيارة:",
                        GuestGrouping.formatDate(
                            guest.bookings.last().checkinDate
                        )
                    )
                }
            }
        },
        confirmButton = {
            TextButton(onClick = onDismiss) { Text("إغلاق") }
        }
    )
}

/** نظير `_buildInfoRow` (l.1377-1397). */
@Composable
private fun InfoRow(label: String, value: String) {
    Row(
        modifier = Modifier.padding(vertical = 4.dp)
    ) {
        Text(
            label,
            fontWeight = FontWeight.Bold,
            color = AppColors.TextPrimary,
            modifier = Modifier.width(100.dp)
        )
        Text(value, color = AppColors.TextPrimary)
    }
}

/**
 * تعديل تاريخ دخول كل حجز (تاريخ + وقت) — نظير `_editCheckinDate`
 * (l.860-1124): الحفاظ على الوقت الأصلي عند تغيير التاريخ،
 * وعلامة تغيّر، والحفظ يعيد الحساب في المستودع.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun EditCheckinDialog(
    guest: GuestGroup,
    onDismiss: () -> Unit,
    onSave: (Map<Long, String>) -> Unit
) {
    val newDates = remember(guest.key) {
        mutableStateMapOf<Long, String>().apply {
            guest.bookings.forEach { put(it.id, it.checkinDate) }
        }
    }
    var dateTargetId by remember { mutableStateOf<Long?>(null) }
    var timeTargetId by remember { mutableStateOf<Long?>(null) }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = {
            Text(
                "تعديل تاريخ الدخول - ${guest.name}",
                color = AppColors.TextPrimary
            )
        },
        text = {
            Column(
                modifier = Modifier
                    .heightIn(max = 520.dp)
                    .verticalScroll(rememberScrollState())
            ) {
                Text(
                    "اختر التاريخ الجديد لكل حجز. سيتم إعادة حساب المبالغ تلقائياً.",
                    style = MaterialTheme.typography.bodySmall,
                    color = AppColors.TextSecondary
                )
                Spacer(Modifier.height(12.dp))
                for (booking in guest.bookings) {
                    val current = newDates[booking.id] ?: booking.checkinDate
                    val isChanged = current.substringBefore('T') !=
                        booking.checkinDate.substringBefore('T')
                    MarinaCard(
                        containerColor = AppColors.SurfaceColor,
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(bottom = 8.dp)
                    ) {
                        Column(modifier = Modifier.padding(10.dp)) {
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                Box(
                                    modifier = Modifier
                                        .size(32.dp)
                                        .clip(CircleShape)
                                        .background(
                                            if (StatusUtils.isBookingActive(
                                                    booking.status
                                                )
                                            ) {
                                                AppColors.SuccessActionColor
                                            } else {
                                                AppColors.TextSecondary
                                            }
                                        ),
                                    contentAlignment = Alignment.Center
                                ) {
                                    Text(
                                        booking.roomNumber,
                                        color = Color.White,
                                        fontWeight = FontWeight.Bold,
                                        fontSize = 10.sp
                                    )
                                }
                                Spacer(Modifier.width(8.dp))
                                Column {
                                    Text(
                                        "غرفة ${booking.roomNumber} - حجز #${booking.id}",
                                        fontWeight = FontWeight.Bold,
                                        fontSize = 13.sp,
                                        color = AppColors.TextPrimary
                                    )
                                    Text(
                                        "الحالة: ${booking.status} • " +
                                            "${booking.calculatedNights} ليلة",
                                        fontSize = 11.sp,
                                        color = AppColors.TextSecondary
                                    )
                                }
                            }
                            Spacer(Modifier.height(8.dp))
                            Row {
                                Row(
                                    verticalAlignment =
                                        Alignment.CenterVertically,
                                    modifier = Modifier
                                        .weight(1f)
                                        .border(
                                            1.dp,
                                            if (isChanged) {
                                                AppColors.SuccessColor
                                            } else {
                                                AppColors.TextSecondary
                                            },
                                            RoundedCornerShape(8.dp)
                                        )
                                        .clickable { dateTargetId = booking.id }
                                        .padding(
                                            horizontal = 12.dp,
                                            vertical = 10.dp
                                        )
                                ) {
                                    Icon(
                                        Icons.Filled.CalendarToday,
                                        contentDescription = "اختيار التاريخ",
                                        tint = if (isChanged) {
                                            AppColors.SuccessColor
                                        } else {
                                            AppColors.TextSecondary
                                        },
                                        modifier = Modifier.size(16.dp)
                                    )
                                    Spacer(Modifier.width(8.dp))
                                    Text(
                                        GuestGrouping.formatDate(current),
                                        fontWeight = if (isChanged) {
                                            FontWeight.Bold
                                        } else {
                                            FontWeight.Normal
                                        },
                                        color = AppColors.TextPrimary
                                    )
                                    Spacer(Modifier.weight(1f))
                                    if (isChanged) {
                                        Icon(
                                            Icons.Filled.CheckCircle,
                                            contentDescription = null,
                                            tint = AppColors.SuccessColor,
                                            modifier = Modifier.size(16.dp)
                                        )
                                    }
                                }
                                Spacer(Modifier.width(8.dp))
                                Row(
                                    verticalAlignment =
                                        Alignment.CenterVertically,
                                    modifier = Modifier
                                        .weight(1f)
                                        .border(
                                            1.dp,
                                            AppColors.TextSecondary,
                                            RoundedCornerShape(8.dp)
                                        )
                                        .clickable { timeTargetId = booking.id }
                                        .padding(
                                            horizontal = 12.dp,
                                            vertical = 10.dp
                                        )
                                ) {
                                    Icon(
                                        Icons.Filled.AccessTime,
                                        contentDescription = "اختيار الوقت",
                                        tint = AppColors.TextSecondary,
                                        modifier = Modifier.size(16.dp)
                                    )
                                    Spacer(Modifier.width(8.dp))
                                    Text(
                                        formatTime(current),
                                        fontSize = 13.sp,
                                        color = AppColors.TextPrimary
                                    )
                                }
                            }
                            if (isChanged) {
                                Spacer(Modifier.height(6.dp))
                                Row(
                                    verticalAlignment =
                                        Alignment.CenterVertically
                                ) {
                                    Icon(
                                        Icons.Outlined.Info,
                                        contentDescription = null,
                                        tint = AppColors.SuccessColor,
                                        modifier = Modifier.size(14.dp)
                                    )
                                    Spacer(Modifier.width(4.dp))
                                    Text(
                                        "القديم: " +
                                            "${GuestGrouping.formatDate(booking.checkinDate)}" +
                                            " → سيتم إعادة الحساب",
                                        fontSize = 11.sp,
                                        color = AppColors.TextPrimary
                                    )
                                }
                            }
                        }
                    }
                }
            }
        },
        confirmButton = {
            Button(
                onClick = { onSave(newDates.toMap()) },
                colors = ButtonDefaults.buttonColors(
                    containerColor = AppColors.SuccessActionColor,
                    contentColor = Color.White
                )
            ) {
                Icon(
                    Icons.Filled.Save,
                    contentDescription = null,
                    modifier = Modifier.size(18.dp)
                )
                Spacer(Modifier.width(8.dp))
                Text("حفظ")
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("إلغاء") }
        }
    )

    dateTargetId?.let { bookingId ->
        val booking = guest.bookings.first { it.id == bookingId }
        val current = newDates[bookingId] ?: booking.checkinDate
        GuestDatePickerDialog(
            initialDateOnly = current.substringBefore('T'),
            onDismiss = { dateTargetId = null },
            onPicked = { picked ->
                val oldTime = booking.checkinDate
                    .substringAfter('T', "00:00:00")
                newDates[bookingId] = "${picked}T$oldTime"
                dateTargetId = null
            }
        )
    }

    timeTargetId?.let { bookingId ->
        val current = newDates[bookingId].orEmpty()
        val timePart = current.substringAfter('T', "00:00:00")
        val hour = timePart.substringBefore(':').toIntOrNull() ?: 0
        val minute = timePart.split(':').getOrNull(1)
            ?.take(2)?.toIntOrNull() ?: 0
        val timeState = rememberTimePickerState(
            initialHour = hour,
            initialMinute = minute,
            is24Hour = true
        )
        AlertDialog(
            onDismissRequest = { timeTargetId = null },
            title = { Text("اختر الوقت", color = AppColors.TextPrimary) },
            text = { TimePicker(state = timeState) },
            confirmButton = {
                TextButton(onClick = {
                    val datePart = current.substringBefore('T')
                    newDates[bookingId] = "%sT%02d:%02d:00".format(
                        java.util.Locale.US,
                        datePart,
                        timeState.hour,
                        timeState.minute
                    )
                    timeTargetId = null
                }) { Text("موافق") }
            },
            dismissButton = {
                TextButton(onClick = { timeTargetId = null }) {
                    Text("إلغاء")
                }
            }
        )
    }
}

/** نظير `_formatTime` (l.1193-1200). */
private fun formatTime(dateStr: String): String {
    val timePart = dateStr.substringAfter('T', "")
    if (timePart.length < 5) return "--:--"
    val hour = timePart.substring(0, 2).toIntOrNull() ?: return "--:--"
    val minute = timePart.substring(3, 5).toIntOrNull() ?: return "--:--"
    return "%02d:%02d".format(java.util.Locale.US, hour, minute)
}
