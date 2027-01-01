package com.marina.marina.presentation.dashboard

import com.marina.marina.navigation.Screen
import androidx.compose.foundation.background
import androidx.compose.ui.draw.clip
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.CloudDownload
import androidx.compose.material.icons.filled.CloudUpload
import androidx.compose.material.icons.filled.ErrorOutline
import androidx.compose.material.icons.filled.Hotel
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material.icons.filled.WarningAmber
import androidx.compose.material.icons.outlined.CloudDone
import androidx.compose.material.icons.outlined.MoneyOff
import androidx.compose.material.icons.outlined.Payments
import androidx.compose.material.icons.outlined.Savings
import androidx.compose.material.icons.outlined.Groups2
import androidx.compose.material3.AlertDialog
import com.marina.marina.ui.components.MarinaElevatedButton as Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.SnackbarDuration
import androidx.compose.material3.Scaffold
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.AbsoluteAlignment
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.hilt.navigation.compose.hiltViewModel
import com.a.a.BuildConfig
import com.marina.marina.domain.model.Room
import com.marina.marina.domain.model.RoomWithPaymentStatus
import com.marina.marina.domain.util.StatusUtils
import com.marina.marina.ui.components.MarinaCard
import com.marina.marina.ui.components.MarinaCardVariant
import com.marina.marina.ui.components.MarinaRoomTile
import com.marina.marina.ui.components.roomTileContentColor
import com.marina.marina.ui.components.MarinaSnackbarHost
import com.marina.marina.ui.components.MarinaSnackbarType
import com.marina.marina.ui.components.MarinaSnackbarVisuals
import kotlinx.coroutines.launch

import com.marina.marina.ui.theme.AppColors
import com.marina.marina.ui.theme.MarinaPalette
import com.marina.marina.components.SidebarMenuButton
import com.marina.marina.presentation.common.CollectUiEvents
/** وجهة بطاقة «مدفوعات اليوم»: شاشة الصندوق والمالية. */
internal val DashboardTodayPaymentsRoute: String = Screen.Finance.route

/**
 * Dashboard — a reference-aligned Compose adaptation of the Flutter `DashboardScreen`
 * (`lib/screens/dashboard_screen.dart`):
 *
 * 1. Header: gradient hotel badge, "فندق مارينا" + "لوحة التحكم",
 *    APK version chip, live sync indicator and sync button.
 * 2. Three financial stat cards: المتبقي/عجز, مدفوعات اليوم, المصروفات
 *    (hotel-day scoped; payments card opens Finance, expenses card opens
 *    the expenses list).
 * 3. Room status board: the fixed 20-room grid (101..504) colored by
 *    status with no status text, long-press maintenance dialog and tap
 *    navigation (vacant → new booking,
 *    occupied → payment screen, maintenance → details dialog).
 * 4. "إجمالي استلاماتي خلال النوبة الحالية" session-receipts card.
 * 5. "استلامات المستخدمين" card — كل المستخدمين بمن فيهم الحالي
 *    (admin / manager / supervisor only, top 12 rows).
 */
@Composable
@OptIn(ExperimentalMaterial3Api::class)
fun DashboardScreen(
    onNavigate: (String) -> Unit = {},
    viewModel: DashboardViewModel = hiltViewModel()
) {
    val financialStats by viewModel.financialStats.collectAsStateWithLifecycle()
    val roomsWithStatus by viewModel.roomsWithStatus.collectAsStateWithLifecycle()
    val roomsLoaded by viewModel.roomsLoaded.collectAsStateWithLifecycle()
    val roomsError by viewModel.roomsError.collectAsStateWithLifecycle()
    val latestRoomReceipt by viewModel.latestRoomReceipt.collectAsStateWithLifecycle()
    val userReceiptSummaries by viewModel.userReceiptSummaries.collectAsStateWithLifecycle()
    val currentUser by viewModel.currentUser.collectAsStateWithLifecycle()
    val activeBookingByRoom by viewModel.activeBookingByRoom.collectAsStateWithLifecycle()
    val snackbarHostState = remember { SnackbarHostState() }
    val scope = rememberCoroutineScope()
    fun showRoomMessage(message: String) {
        scope.launch {
            snackbarHostState.showSnackbar(
                MarinaSnackbarVisuals(
                    message = message,
                    type = MarinaSnackbarType.INFO,
                    requestedDuration = SnackbarDuration.Short
                )
            )
        }
    }

    // Snackbar events — Arabic messages identical to the Flutter originals,
    // rendered through the typed Marina snackbar system (color-coded + icon).
    val canOpenConflicts by viewModel.canOpenConflicts.collectAsStateWithLifecycle()
    val latestCanOpenConflicts by rememberUpdatedState(canOpenConflicts)
    // طابور بهوية: حدث أثناء غياب المجمّع لا يضيع، ويُعالج تسلسليًا
    // فلا يلغي حدث لاحق تحذيرًا طويلًا جاريًا (#5).
    CollectUiEvents(
        state = viewModel.events,
        queue = { it },
        consume = viewModel::consumeEvent
    ) { event ->
        val message = dashboardSyncMessage(event, latestCanOpenConflicts)
        snackbarHostState.showSnackbar(
            MarinaSnackbarVisuals(
                message = message.text,
                type = when {
                    event is DashboardEvent.SyncFailed || event is DashboardEvent.Error ->
                        MarinaSnackbarType.ERROR
                    message.isWarning -> MarinaSnackbarType.WARNING
                    event is DashboardEvent.RoomStatusUpdated -> MarinaSnackbarType.INFO
                    else -> MarinaSnackbarType.SUCCESS
                },
                icon = if (event is DashboardEvent.AutoPullSucceeded) {
                    Icons.Filled.CloudDownload
                } else {
                    null
                },
                // رسائل التحذير الطويلة تحتاج وقت قراءة (#11).
                requestedDuration = if (message.isWarning) {
                    SnackbarDuration.Long
                } else {
                    SnackbarDuration.Short
                }
            )
        )
    }

    // ─── Dialog state ────────────────────────────────────────────────────────
    var roomOptionsDialog by remember { mutableStateOf<Room?>(null) }
    var roomDetailsDialog by remember { mutableStateOf<Room?>(null) }

    Scaffold(
        containerColor = AppColors.BackgroundColor,
        // بلا شريط تقدم مزامنة: الرفع التلقائي صامت لا يزاحم التخطيط
        // (كان ظهوره واختفاؤه يهز الشاشة)، ونتيجة اليدوي في بطاقة الرأس.
        snackbarHost = { MarinaSnackbarHost(snackbarHostState) }
    ) { insets ->
        Column(modifier = Modifier.fillMaxSize().padding(insets)) {
            Column(
                modifier = Modifier
                    .weight(1f)
                    .verticalScroll(rememberScrollState())
                    .padding(16.dp)
            ) {
                DashboardLiveHeader(viewModel, onNavigate)

                DomainRenewalReminderCard()

                // المسافات الدقيقة من Dart: header→stats 16 · stats→rooms 20
                // · rooms→الاستلامات 24 (بطاقة «إجمالي استلاماتي» أُزيلت
                // بالكامل في Dart مع الحفاظ على الفراغ البصري 24).
                Spacer(modifier = Modifier.height(16.dp))

                StatisticsCardsRow(
                    stats = financialStats,
                    onPaymentsClick = { onNavigate(DashboardTodayPaymentsRoute) },
                    onExpensesClick = { onNavigate("expenses") }
                )

                Spacer(modifier = Modifier.height(20.dp))

                RoomsSection(
                    roomsWithStatus = roomsWithStatus,
                    isLoading = !roomsLoaded,
                    loadError = roomsError,
                    latestRoomReceipt = latestRoomReceipt,
                    canViewLatestRoomReceipt = currentUser?.let {
                        it.isAdmin || it.userType == "manager" ||
                            it.userType == "supervisor"
                    } == true,
                    onRoomTap = { roomNumber, room ->
                        handleRoomTap(
                            roomNumber = roomNumber,
                            room = room,
                            activeBookingByRoom = activeBookingByRoom,
                            onUnregisteredRoom = { number ->
                                showRoomMessage("غرفة $number غير مسجلة في النظام")
                            },
                            onOccupiedWithoutBooking = { number ->
                                showRoomMessage("لا يوجد حجز محجوز للغرفة $number")
                            },
                            onNewBooking = { number ->
                                onNavigate(Screen.BookingEdit.createRoute(0L, number))
                            },
                            onOpenPayment = { bookingId ->
                                onNavigate("booking_payment/$bookingId")
                            },
                            onShowDetails = { roomDetailsDialog = it }
                        )
                    },
                    onRoomLongPress = { roomOptionsDialog = it }
                )

                // ✅ (2026-09-24) بطاقة «إجمالي استلاماتي خلال النوبة الحالية»
                // أُزيلت في Dart (dashboard_screen.dart l.24-28) مع الحفاظ على
                // نفس الفراغ البصري المرئي 24dp قبل استلامات المستخدمين الآخرين.
                Spacer(modifier = Modifier.height(24.dp))

                if (currentUser?.let { it.isAdmin || it.userType == "manager" || it.userType == "supervisor" } == true) {
                    UserReceiptsCard(summaries = userReceiptSummaries)
                }
            }
        }
    }

    roomOptionsDialog?.let { room ->
        // تغيير حالة الغرفة (صيانة/إعادة للخدمة) بصلاحية rooms.update.
        val canUpdateRooms = currentUser?.canPerform("rooms", "update") == true
        RoomOptionsDialog(
            room = room,
            canChangeStatus = canUpdateRooms,
            onDismiss = { roomOptionsDialog = null },
            onMaintenance = {
                roomOptionsDialog = null
                if (canUpdateRooms) viewModel.setRoomUnderMaintenance(room) { }
            },
            onReturnToService = {
                roomOptionsDialog = null
                if (canUpdateRooms) viewModel.returnRoomToService(room) { }
            }
        )
    }

    roomDetailsDialog?.let { room ->
        RoomDetailsDialog(
            room = room,
            onDismiss = { roomDetailsDialog = null },
            onNewBooking = {
                roomDetailsDialog = null
                onNavigate(Screen.BookingEdit.createRoute(0L, room.roomNumber))
            }
        )
    }
}

// -----------------------------------------------------------------------------
// Header
// -----------------------------------------------------------------------------

/** Sync progress invalidates only this small header, not the rooms/receipts. */
@Composable
private fun DashboardLiveHeader(viewModel: DashboardViewModel, onNavigate: (String) -> Unit) {
    val syncState by viewModel.syncState.collectAsStateWithLifecycle()
    val pendingChanges by viewModel.pendingChanges.collectAsStateWithLifecycle()
    val deadLetterChanges by viewModel.deadLetterChanges.collectAsStateWithLifecycle()
    val hasEscalatedOutboxWork by viewModel.hasEscalatedOutboxWork.collectAsStateWithLifecycle()
    val manualPushing by viewModel.manualPushing.collectAsStateWithLifecycle()
    val syncResult by viewModel.syncResult.collectAsStateWithLifecycle()
    val canPushChanges by viewModel.canPushChanges.collectAsStateWithLifecycle()
    val canOpenConflicts by viewModel.canOpenConflicts.collectAsStateWithLifecycle()
    val cloudflareSyncEnabled = viewModel.isCloudflareSyncEnabled()
    val automaticStatus by viewModel.automaticSyncStatus.collectAsStateWithLifecycle()
    val realtimeState by viewModel.realtimeState.collectAsStateWithLifecycle()
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        DashboardHeader(syncState, pendingChanges)
        Text(automaticStatus.message, style = MaterialTheme.typography.bodySmall)
        // مؤشر أوفلاين صادق: العمل المحلي مستمر والمحفوظ سيُرفع
        // تلقائياً عند عودة الإنترنت دون تدخل.
        if (pendingChanges > 0 &&
            automaticStatus.name in setOf("OFFLINE", "UNREACHABLE", "RETRY")
        ) {
            Text(
                text = "يعمل أوفلاين — $pendingChanges تغيير محفوظ محلياً وسيُرفع تلقائياً عند عودة الإنترنت",
                style = MaterialTheme.typography.bodySmall,
                color = AppColors.WarningColor
            )
        }
        // شارة Realtime: تغييرات وصلت من أجهزة أخرى وسُحب حدثها (السحب
        // التلقائي يجري خلال ثوانٍ — النص إعلامي لا زر إضافي).
        if (realtimeState.hasRemoteChanges && realtimeState.enabled) {
            Text(
                text = "⬇️ تغييرات جديدة من أجهزة أخرى (${realtimeState.pendingRemoteChanges}) — جارٍ السحب خلال ثوانٍ",
                style = MaterialTheme.typography.bodySmall,
                color = AppColors.PrimaryColor
            )
        }
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            DashboardSyncAction(
                text = if (manualPushing == false) "جارٍ السحب…" else "سحب التغييرات (Delta)",
                icon = Icons.Filled.CloudDownload,
                color = MarinaPalette.Ocean, enabled = !syncState.isSyncing,
                isRunning = manualPushing == false,
                onClick = viewModel::pullDeltaChanges, modifier = Modifier.weight(1f)
            )
            DashboardSyncAction(
                text = when {
                    manualPushing == true -> "جارٍ الرفع…"
                    pendingChanges < 0 -> "رفع التغييرات (جارٍ الفحص…)"
                    else -> "رفع التغييرات ($pendingChanges)"
                },
                icon = Icons.Filled.CloudUpload, color = MarinaPalette.OceanMid,
                // يبقى مفعّلًا عند الصفر للإداري: الضغط يردّ صراحة
                // «لا تغييرات معلّقة» بدل زر رمادي مجهول الاسم.
                // ولغير الإداري معطّل ببوابة الصلاحية (#4).
                enabled = !syncState.isSyncing && pendingChanges >= 0 && canPushChanges,
                isRunning = manualPushing == true,
                onClick = viewModel::pushChanges, modifier = Modifier.weight(1f)
            )
        }
        // الرفع التلقائي صامت: لا نص ولا تعطيل أزرار يزاحم التخطيط.
        if (!cloudflareSyncEnabled) {
            Text(
                text = "مزامنة Cloudflare معطّلة من الإعدادات — لن تُرفع التغييرات حتى تفعيلها",
                style = MaterialTheme.typography.bodySmall,
                color = AppColors.WarningColor
            )
        } else if (!canPushChanges) {
            Text(
                text = "الرفع اليدوي للمدير أو المشرف — تغييراتك تُرفع تلقائياً",
                style = MaterialTheme.typography.bodySmall,
                color = AppColors.TextSecondary
            )
        }
        if (deadLetterChanges > 0) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(
                    text = if (canOpenConflicts) {
                        "⚠️ $deadLetterChanges تغيير في dead-letter يحتاج مراجعة"
                    } else {
                        "⚠️ $deadLetterChanges تغيير في dead-letter يحتاج مراجعة — أبلغ المدير"
                    },
                    style = MaterialTheme.typography.bodySmall,
                    color = AppColors.WarningColor,
                    modifier = Modifier.weight(1f)
                )
                if (canOpenConflicts) {
                    TextButton(onClick = { onNavigate("conflict_resolution") }) {
                        Text("معالجة التعارضات")
                    }
                }
            }
        }
        // عامل الرفع الخلفي استنفد محاولاته وتوقف — تغييرات مالية
        // فعلية (دفعات/تعديلات/مغادرات) قد تكون لم تصل للسحابة بعد،
        // ولم يكن هذا مرئياً سابقاً إلا بفتح شاشة تشخيص المزامنة.
        if (hasEscalatedOutboxWork) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(
                    text = "⚠️ توقّف الرفع التلقائي في الخلفية وبقيت تغييرات لم تُرفع — " +
                        "اضغط «رفع التغييرات» أو تحقّق من الاتصال",
                    style = MaterialTheme.typography.bodySmall,
                    color = AppColors.WarningColor,
                    modifier = Modifier.weight(1f)
                )
            }
        }
        syncResult?.let { result ->
            // نتيجة دائمة لا تضيع بمغادرة الشاشة (#5) — تُغلق يدوياً.
            val message = dashboardSyncMessage(result, canOpenConflicts)
            Row(
                modifier = Modifier.fillMaxWidth()
                    .clip(RoundedCornerShape(10.dp))
                    .background(
                        if (message.isWarning) AppColors.WarningColor.copy(alpha = 0.15f)
                        else MarinaPalette.OceanMid.copy(alpha = 0.12f)
                    )
                    .padding(horizontal = 10.dp, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Text(
                    text = message.text,
                    style = MaterialTheme.typography.bodySmall,
                    color = AppColors.TextPrimary,
                    modifier = Modifier.weight(1f)
                )
                TextButton(onClick = viewModel::dismissSyncResult) { Text("إغلاق") }
            }
        }
    }
}

@Composable
private fun DashboardHeader(
    syncState: com.marina.marina.domain.model.SyncUiState,
    pendingChanges: Int
) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        // Phone layout: hamburger that opens the side-navigation drawer
        // (renders nothing on wide screens where the sidebar is permanent).
        SidebarMenuButton()

        // Gradient hotel badge (Marina Ocean → OceanMid).
        Box(
            modifier = Modifier
                .size(24.dp)
                .background(
                    brush = Brush.linearGradient(
                        listOf(MarinaPalette.Ocean, MarinaPalette.OceanMid)
                    ),
                    shape = RoundedCornerShape(9.dp)
                ),
            contentAlignment = Alignment.Center
        ) {
            Icon(
                imageVector = Icons.Filled.Hotel,
                contentDescription = null,
                tint = Color.White,
                modifier = Modifier.size(14.dp)
            )
        }
        Spacer(modifier = Modifier.width(10.dp))
        Column(modifier = Modifier.weight(1f)) {
            Text(
                text = "فندق مارينا",
                style = MaterialTheme.typography.labelSmall,
                lineHeight = 14.sp,
                fontWeight = FontWeight.Bold,
                color = AppColors.TextPrimary
            )
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(
                    text = "لوحة التحكم",
                    fontSize = 11.sp,
                    lineHeight = 14.sp,
                    color = AppColors.TextSecondary
                )
                Spacer(modifier = Modifier.width(6.dp))
                // APK version chip (Flutter: package_info_plus "version+build").
                VersionChip(version = DashboardVersion.label)
            }
        }

        // Live sync indicator: animated while syncing, cloud-done otherwise,
        // with the pending-changes count as a badge.
        SyncIndicatorIcon(
            isSyncing = syncState.isSyncing,
            isError = syncState.isError,
            pendingChanges = pendingChanges
        )

    }
}

@Composable
private fun DashboardSyncAction(
    text: String,
    icon: androidx.compose.ui.graphics.vector.ImageVector,
    color: Color,
    enabled: Boolean,
    isRunning: Boolean = false,
    onClick: () -> Unit,
    modifier: Modifier
) {
    val fill = if (enabled) color else MarinaPalette.Slate
    Row(
        modifier = modifier.heightIn(min = 48.dp).clip(RoundedCornerShape(10.dp))
            .background(Brush.linearGradient(listOf(fill.copy(alpha = 0.9f), fill)))
            .semantics {
                contentDescription = text
                stateDescription = when {
                    isRunning -> "جارٍ التنفيذ"
                    enabled -> "متاح"
                    else -> "معطّل"
                }
            }
            .clickable(enabled = enabled, role = Role.Button, onClick = onClick)
            .padding(horizontal = 10.dp, vertical = 6.dp),
        horizontalArrangement = Arrangement.Center,
        verticalAlignment = Alignment.CenterVertically
    ) {
        if (isRunning) {
            CircularProgressIndicator(
                color = Color.White, strokeWidth = 2.dp,
                modifier = Modifier.size(14.dp).semantics {
                    contentDescription = "جارٍ التنفيذ"
                }
            )
        } else {
            Icon(icon, contentDescription = null, tint = Color.White, modifier = Modifier.size(14.dp))
        }
        Spacer(Modifier.width(6.dp))
        Text(text, color = Color.White, style = MaterialTheme.typography.labelSmall, lineHeight = 16.sp,
            fontWeight = FontWeight.Bold, maxLines = 2)
    }
}

@Composable
private fun VersionChip(version: String) {
    Text(
        text = "v$version",
        style = MaterialTheme.typography.labelSmall,
        lineHeight = 14.sp,
        fontWeight = FontWeight.Bold,
        fontFamily = FontFamily.Monospace,
        color = AppColors.PrimaryColor,
        modifier = Modifier
            .background(
                color = AppColors.InfoContainerColor,
                shape = RoundedCornerShape(6.dp)
            )
            .border(
                width = 0.5.dp,
                color = MaterialTheme.colorScheme.outline,
                shape = RoundedCornerShape(6.dp)
            )
            .padding(horizontal = 6.dp, vertical = 1.dp)
    )
}

@Composable
private fun SyncIndicatorIcon(
    isSyncing: Boolean,
    isError: Boolean,
    pendingChanges: Int
) {
    when {
        isSyncing -> CircularProgressIndicator(
            strokeWidth = 2.5.dp,
            modifier = Modifier.size(20.dp)
        )
        isError -> Icon(
            imageVector = Icons.Filled.CloudUpload,
            contentDescription = "فشلت المزامنة",
            tint = AppColors.WarningColor,
            modifier = Modifier.size(22.dp)
        )
        pendingChanges > 0 -> Box {
            Icon(
                imageVector = Icons.Filled.CloudUpload,
                contentDescription = "$pendingChanges تغييراً معلقاً",
                tint = AppColors.PrimaryColor,
                modifier = Modifier.size(22.dp)
            )
            Text(
                text = "$pendingChanges",
                style = MaterialTheme.typography.labelSmall,
                fontWeight = FontWeight.Bold,
                color = Color.White,
                modifier = Modifier
                    .align(Alignment.TopEnd)
                    .background(AppColors.DangerActionColor, RoundedCornerShape(6.dp))
                    .padding(horizontal = 3.dp, vertical = 1.dp)
            )
        }
        else -> Icon(
            imageVector = Icons.Outlined.CloudDone,
            contentDescription = "تمت المزامنة",
            tint = AppColors.SuccessColor,
            modifier = Modifier.size(22.dp)
        )
    }
}

// -----------------------------------------------------------------------------
// Financial stat cards
// -----------------------------------------------------------------------------

@Composable
private fun StatisticsCardsRow(
    stats: FinancialStats?,
    onPaymentsClick: () -> Unit,
    onExpensesClick: () -> Unit
) {
    Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
        // Card 1: المتبقي / عجز = payments − expenses.
        val balance = stats?.balance
        StatCard(
            title = when {
                stats == null || balance == null -> "المتبقي"
                balance >= 0 -> "المتبقي"
                else -> "عجز"
            },
            value = when {
                stats == null || balance == null -> "…"
                else -> formatCurrency(kotlin.math.abs(balance))
            },
            icon = if (stats != null && stats.isDeficit) {
                Icons.Filled.WarningAmber
            } else {
                Icons.Outlined.Savings
            },
            color = if (stats != null && stats.isDeficit) {
                AppColors.WarningColor
            } else {
                AppColors.PrimaryColor
            },
            modifier = Modifier.weight(1f)
        )
        // Card 2: مدفوعات اليوم → الصندوق والمالية (Finance).
        StatCard(
            title = "مدفوعات اليوم",
            value = stats?.let { formatCurrency(it.todayPayments) } ?: "…",
            icon = Icons.Outlined.Payments,
            color = AppColors.SuccessColor,
            modifier = Modifier.weight(1f),
            onClick = onPaymentsClick
        )
        // Card 3: المصروفات → Expenses screen.
        StatCard(
            title = "المصروفات",
            value = stats?.let { formatCurrency(it.todayExpenses) } ?: "…",
            icon = Icons.Outlined.MoneyOff,
            color = AppColors.DangerColor,
            modifier = Modifier.weight(1f),
            onClick = onExpensesClick
        )
    }
}

/** Thousands-separated integer currency — the Dart `NumberFormat('#,##0')`. */
internal fun formatCurrency(amount: Double): String = DashboardFormatters.currency(amount)

@Composable
private fun StatCard(
    title: String,
    value: String,
    icon: androidx.compose.ui.graphics.vector.ImageVector,
    color: Color,
    modifier: Modifier = Modifier,
    onClick: (() -> Unit)? = null
) {
    // MarinaCard (List) rather than MarinaStatCard: this dense 3-up row is
    // start-aligned with 11sp value/label and two of the cards are
    // clickable, which MarinaStatCard (centered, titleMedium, no onClick)
    // does not match. Padding normalized to the 12dp list standard.
    MarinaCard(
        modifier = modifier,
        variant = MarinaCardVariant.List,
        onClick = onClick
    ) {
        Column(
            modifier = Modifier.padding(12.dp),
            horizontalAlignment = androidx.compose.ui.Alignment.Start
        ) {
            Icon(imageVector = icon, contentDescription = null, tint = color, modifier = Modifier.size(14.dp))
            Spacer(modifier = Modifier.height(6.dp))
            Text(
                text = value,
                style = MaterialTheme.typography.labelSmall, lineHeight = 14.sp,
                fontWeight = FontWeight.Bold,
                color = color,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis
            )
            Spacer(modifier = Modifier.height(1.dp))
            Text(
                text = title,
                fontSize = 11.sp, lineHeight = 14.sp,
                color = AppColors.TextSecondary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis
            )
        }
    }
}

// -----------------------------------------------------------------------------
// Room status board
// -----------------------------------------------------------------------------

/** The fixed 20-room board (101..504) — identical to the Dart constant. */
private val DashboardRoomNumbers: List<String> = listOf(
    "101", "102", "103", "104",
    "201", "202", "203", "204",
    "301", "302", "303", "304",
    "401", "402", "403", "404",
    "501", "502", "503", "504"
)

@Composable
private fun RoomsSection(
    roomsWithStatus: List<RoomWithPaymentStatus>,
    isLoading: Boolean = false,
    loadError: String? = null,
    latestRoomReceipt: LatestRoomReceiptState = LatestRoomReceiptState.Loading,
    canViewLatestRoomReceipt: Boolean = false,
    onRoomTap: (String, Room?) -> Unit,
    onRoomLongPress: (Room) -> Unit
) {
    MarinaCard(
        modifier = Modifier.fillMaxWidth(),
        variant = MarinaCardVariant.Section
    ) {
        Column(modifier = Modifier.padding(16.dp)) {
            // No status heading/legend text (owner request): status is
            // carried by the tile colors and corner icons alone.
            // أعمدة متكيفة كـDart adaptiveColumns: الهاتف 4 حرفياً،
            // والأعرض يتسع بحد أدنى 170dp للعمود حتى 8 — بلا تغيير
            // ألوان حالة الغرف أو نسبة البلاطة 1.2.
            // التحميل/الخطأ حالة صريحة لا بلاطات رمادية توحي بأن كل
            // الغرف «غير مسجلة» قبل وصول البيانات أو عند فشلها.
            if (loadError != null && roomsWithStatus.isEmpty()) {
                Column(
                    modifier = Modifier.fillMaxWidth().padding(vertical = 24.dp),
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    Icon(
                        imageVector = Icons.Filled.ErrorOutline,
                        contentDescription = null,
                        tint = AppColors.DangerColor,
                        modifier = Modifier.size(40.dp)
                    )
                    Text(
                        text = "تعذر تحميل الغرف",
                        style = MaterialTheme.typography.bodyMedium,
                        fontWeight = FontWeight.Bold,
                        color = AppColors.DangerColor
                    )
                    Text(
                        text = loadError,
                        style = MaterialTheme.typography.bodySmall,
                        color = AppColors.TextSecondary
                    )
                }
            } else if (isLoading && roomsWithStatus.isEmpty()) {
                Box(
                    modifier = Modifier.fillMaxWidth().padding(vertical = 40.dp),
                    contentAlignment = Alignment.Center
                ) {
                    CircularProgressIndicator(
                        modifier = Modifier.semantics {
                            contentDescription = "جارٍ تحميل الغرف"
                        }
                    )
                }
            } else {
            BoxWithConstraints(modifier = Modifier.fillMaxWidth()) {
                val columns = if (maxWidth < 600.dp) {
                    4
                } else {
                    (maxWidth.value / 170f).toInt().coerceIn(4, 8)
                }
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                DashboardRoomNumbers.chunked(columns).forEach { rowRooms ->
                    Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                        rowRooms.forEach { roomNumber ->
                            val rws = roomsWithStatus.firstOrNull { it.room.roomNumber == roomNumber }
                            RoomTile(
                                roomNumber = roomNumber,
                                rws = rws,
                                modifier = Modifier.weight(1f),
                                onTap = { onRoomTap(roomNumber, rws?.room) },
                                onLongPress = { rws?.room?.let(onRoomLongPress) }
                            )
                        }
                        // Pad incomplete rows (grid stays visually aligned).
                        repeat(columns - rowRooms.size) {
                            Spacer(modifier = Modifier.weight(1f))
                        }
                    }
                }
            }
            }
            }
            if (canViewLatestRoomReceipt) {
                Spacer(modifier = Modifier.height(12.dp))
                LatestRoomReceiptCard(latestRoomReceipt)
            }
        }
    }
}

/**
 * بطاقة «آخر استلام من الغرف» داخل بطاقة الغرف كـDart — للمدير/المشرف
 * فقط (الحارس في المستدعي). التحميل والخطأ لا يعرضان فراغاً مضللاً:
 * التحميل صامت كـDart، والخطأ نص صريح، والفراغ الحقيقي وحده يقول
 * «لا توجد استلامات».
 */
@Composable
private fun LatestRoomReceiptCard(state: LatestRoomReceiptState) {
    when (state) {
        LatestRoomReceiptState.Loading -> Unit
        LatestRoomReceiptState.Error -> Text(
            text = "تعذر تحميل آخر استلام من الغرف",
            style = MaterialTheme.typography.bodySmall,
            color = AppColors.DangerColor,
            modifier = Modifier
                .fillMaxWidth()
                .clip(RoundedCornerShape(10.dp))
                .background(AppColors.DangerColor.copy(alpha = 0.10f))
                .padding(horizontal = 12.dp, vertical = 10.dp)
        )
        LatestRoomReceiptState.Empty -> Text(
            text = "لا توجد استلامات مسجلة من الغرف حتى الآن",
            style = MaterialTheme.typography.bodySmall,
            color = AppColors.TextSecondary,
            modifier = Modifier
                .fillMaxWidth()
                .clip(RoundedCornerShape(10.dp))
                .background(AppColors.LightGray)
                .padding(horizontal = 12.dp, vertical = 10.dp)
        )
        is LatestRoomReceiptState.Data -> {
            val receipt = state.receipt
            val millis = com.marina.marina.domain.util.HotelTimeEngine
                .parseDate(receipt.paymentDate)
            val timeLabel = if (millis == null) {
                "الوقت غير متاح"
            } else {
                val cal = java.util.Calendar.getInstance(
                    java.util.TimeZone.getTimeZone(
                        com.marina.marina.domain.util.HotelTimeEngine.HOTEL_TIME_ZONE_ID
                    )
                ).apply { timeInMillis = millis }
                val hour24 = cal.get(java.util.Calendar.HOUR_OF_DAY)
                val hour = if (hour24 % 12 == 0) 12 else hour24 % 12
                val minute = cal.get(java.util.Calendar.MINUTE)
                    .toString().padStart(2, '0')
                val period = if (hour24 < 12) "صباحًا" else "مساءً"
                "الساعة $hour:$minute $period"
            }
            val dateLabel = receipt.hotelDayKey?.replace('-', '/').orEmpty()
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(10.dp))
                    .background(AppColors.InfoContainerColor)
                    .padding(horizontal = 12.dp, vertical = 10.dp),
                verticalArrangement = Arrangement.spacedBy(2.dp)
            ) {
                Text(
                    text = "آخر استلام من الغرف",
                    style = MaterialTheme.typography.labelSmall,
                    fontWeight = FontWeight.Bold,
                    color = AppColors.PrimaryColor
                )
                Text(
                    text = "استلم مبلغ ${formatCurrency(receipt.amount)} ريال " +
                        "من غرفة ${receipt.roomNumber}",
                    style = MaterialTheme.typography.bodySmall,
                    fontWeight = FontWeight.SemiBold,
                    color = AppColors.TextPrimary
                )
                Text(
                    text = timeLabel +
                        if (dateLabel.isEmpty()) "" else " • $dateLabel",
                    style = MaterialTheme.typography.labelSmall,
                    color = AppColors.TextSecondary
                )
            }
        }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun RoomTile(
    roomNumber: String,
    rws: RoomWithPaymentStatus?,
    modifier: Modifier = Modifier,
    onTap: () -> Unit,
    onLongPress: () -> Unit
) {
    val isOverdue = rws?.isPaymentOverdue == true
    val isLatePayment = rws?.isLatePayment == true

    // Room-status colors are the owner's originals and must not change:
    // vacant #43A047, occupied #E53935, maintenance #FB8C00, 22:00 late
    // #FF9800 (border #F57C00), overdue #C62828 (border #B71C1C),
    // unregistered #BDBDBD — all via RoomWithPaymentStatus, never
    // MarinaTone / strong Marina values. The outer Box keeps owning the
    // fill/gradient/border and the long-press (MarinaRoomTile supports
    // neither gradients nor long-press); the tile itself is transparent
    // so these exact colors show through unchanged. Corner radius follows
    // MarinaRoomTile (12dp, was 10dp).
    val decoration: (Modifier) -> Modifier = when {
        isOverdue -> { m ->
            m.border(width = 2.dp, color = RoomWithPaymentStatus.OverdueDark, shape = RoundedCornerShape(12.dp))
                .background(
                    brush = Brush.horizontalGradient(
                        listOf(Color(0xFFEF5350), RoomWithPaymentStatus.OccupiedColor,
                            RoomWithPaymentStatus.OverdueColor)
                    ),
                    shape = RoundedCornerShape(12.dp)
                )
        }
        isLatePayment -> { m ->
            m.border(width = 1.5.dp, color = Color(0xFFF57C00), shape = RoundedCornerShape(12.dp))
                .background(
                    // RTL split: 55% red on the right, 45% orange on the left.
                    brush = Brush.horizontalGradient(
                        colorStops = arrayOf(
                            0f to RoomWithPaymentStatus.LatePaymentColor,
                            0.45f to RoomWithPaymentStatus.LatePaymentColor,
                            0.45f to RoomWithPaymentStatus.OccupiedColor,
                            1f to RoomWithPaymentStatus.OccupiedColor
                        )
                    ),
                    shape = RoundedCornerShape(12.dp)
                )
        }
        else -> { m -> m.background(rws?.roomColor ?: RoomWithPaymentStatus.UnregisteredColor, RoundedCornerShape(12.dp)) }
    }

    Box(
        modifier = modifier
            .aspectRatio(1.2f)
            .let(decoration)
            .clip(RoundedCornerShape(12.dp))
            .semantics {
                stateDescription = when {
                    isOverdue -> "متأخر في السداد"
                    isLatePayment -> "تنبيه مبكر للسداد"
                    else -> rws?.displayStatus ?: "غير مسجلة"
                }
            }
            .combinedClickable(onClick = onTap, onLongClick = if (rws != null) onLongPress else null),
        contentAlignment = Alignment.Center
    ) {
        // No statusLabel here: at aspectRatio 1.2 a tile on a 360dp-wide
        // screen is ~55dp tall, while number + label + the tile's 10dp
        // vertical padding need ~60dp — the label would squeeze/clip.
        // Status stays available via the tile color, the corner icons
        // and the semantics stateDescription above.
        // نص البلاطة: داكن على التعبئات الفاتحة وأبيض على المتأخرة
        // الداكنة فقط — ألوان الحالة نفسها لا تُمس. التدرج المتأخر
        // يمر بـ#EF5350 فاتحاً عند الطرف، لكن الرقم وسط البلاطة حيث
        // التعبئة عند #E53935/#C62828 والأبيض هناك ≥4.23.
        val tileContentColor = when {
            isOverdue -> Color.White
            isLatePayment -> Color.Black
            else -> roomTileContentColor(
                rws?.roomColor ?: RoomWithPaymentStatus.UnregisteredColor
            )
        }
        MarinaRoomTile(
            roomNumber = roomNumber,
            containerColor = Color.Transparent,
            contentColor = tileContentColor,
            // Owner asked for slightly smaller room-status text on the
            // Dashboard board; status colors are untouched.
            roomNumberFontSize = 14.sp,
            modifier = Modifier.fillMaxWidth()
        )
        // Early-warning (22:00) corner icon.
        if (isLatePayment && !isOverdue) {
            Icon(
                imageVector = Icons.Filled.WarningAmber,
                contentDescription = null,
                tint = tileContentColor.copy(alpha = 0.9f),
                modifier = Modifier
                    .align(AbsoluteAlignment.TopLeft)
                    .padding(2.dp)
                    .size(10.dp)
            )
        }
        // Actual-overdue (23:00+) corner icon.
        if (isOverdue) {
            Icon(
                imageVector = Icons.Filled.ErrorOutline,
                contentDescription = null,
                tint = tileContentColor.copy(alpha = 0.95f),
                modifier = Modifier
                    .align(AbsoluteAlignment.TopLeft)
                    .padding(2.dp)
                    .size(11.dp)
            )
        }
    }
}

// -----------------------------------------------------------------------------
// Receipts cards
// -----------------------------------------------------------------------------

@Composable
private fun UserReceiptsCard(
    summaries: List<com.marina.marina.domain.model.PaymentUserHotelDaySummary>
) {
    // Main section panel, unified with the rooms section: Section (16dp)
    // shape and 16dp padding (was 12dp shape, 14/12dp padding).
    MarinaCard(
        modifier = Modifier.fillMaxWidth(),
        variant = MarinaCardVariant.Section,
        borderColor = AppColors.DividerColor
    ) {
        Column(modifier = Modifier.padding(16.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(
                    imageVector = Icons.Outlined.Groups2,
                    contentDescription = null,
                    tint = AppColors.PrimaryColor,
                    modifier = Modifier.size(19.dp)
                )
                Spacer(modifier = Modifier.width(8.dp))
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = "استلامات المستخدمين",
                        style = MaterialTheme.typography.labelSmall, lineHeight = 14.sp,
                        fontWeight = FontWeight.Bold,
                        color = AppColors.TextPrimary
                    )
                    Text(
                        text = "إجمالي اليوم الفندقي الحالي مهما كان عدد الجلسات",
                        fontSize = 11.sp, lineHeight = 14.sp,
                        color = AppColors.TextSecondary
                    )
                }
            }
            Spacer(modifier = Modifier.height(8.dp))
            when {
                summaries.isEmpty() -> Text(
                    text = "لا توجد استلامات في اليوم الفندقي الحالي بعد",
                    fontSize = 11.sp, lineHeight = 14.sp,
                    color = AppColors.TextSecondary
                )
                else -> {
                    summaries.forEach { summary ->
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        modifier = Modifier.padding(bottom = 6.dp)
                    ) {
                        Text(
                            text = "${summary.userName} استلم",
                            style = MaterialTheme.typography.labelSmall, lineHeight = 14.sp,
                            fontWeight = FontWeight.Bold,
                            color = AppColors.TextPrimary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.weight(1f)
                        )
                        Spacer(modifier = Modifier.width(8.dp))
                        Text(
                            text = "${summary.paymentCount} دفعة",
                            fontSize = 11.sp, lineHeight = 14.sp,
                            color = AppColors.TextSecondary
                        )
                        Spacer(modifier = Modifier.width(10.dp))
                        Text(
                            text = formatCurrency(summary.totalAmount),
                            style = MaterialTheme.typography.bodySmall,
                            fontWeight = FontWeight.Bold,
                            color = AppColors.PrimaryColor
                        )
                    }
                }
                    // إجمالي استلامات كل المستخدمين لليوم الفندقي.
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        modifier = Modifier.padding(top = 2.dp)
                    ) {
                        Text(
                            text = "الإجمالي",
                            style = MaterialTheme.typography.labelSmall, lineHeight = 14.sp,
                            fontWeight = FontWeight.Bold,
                            color = AppColors.TextPrimary,
                            modifier = Modifier.weight(1f)
                        )
                        Text(
                            text = "${summaries.sumOf { it.paymentCount }} دفعة",
                            fontSize = 11.sp, lineHeight = 14.sp,
                            color = AppColors.TextSecondary
                        )
                        Spacer(modifier = Modifier.width(10.dp))
                        Text(
                            text = formatCurrency(summaries.sumOf { it.totalAmount }),
                            style = MaterialTheme.typography.bodySmall,
                            fontWeight = FontWeight.Bold,
                            color = AppColors.PrimaryColor
                        )
                    }
                }
            }
        }
    }
}

// -----------------------------------------------------------------------------
// Dialogs
// -----------------------------------------------------------------------------

@Composable
private fun RoomOptionsDialog(
    room: Room,
    canChangeStatus: Boolean,
    onDismiss: () -> Unit,
    onMaintenance: () -> Unit,
    onReturnToService: () -> Unit
) {
    AlertDialog(
        onDismissRequest = onDismiss,
        confirmButton = {},
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("إلغاء") }
        },
        title = {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(
                    imageVector = Icons.Filled.Settings,
                    contentDescription = null,
                    tint = AppColors.PrimaryColor,
                    modifier = Modifier.size(20.dp)
                )
                Spacer(modifier = Modifier.width(8.dp))
                Text(text = "غرفة ${room.roomNumber}", fontWeight = FontWeight.Bold)
            }
        },
        text = {
            Column {
                Text(text = "الحالة الحالية: ${room.status}")
                Spacer(modifier = Modifier.height(16.dp))
                if (!canChangeStatus) {
                    Text(
                        text = "تغيير حالة الغرفة يتطلب صلاحية تعديل الغرف",
                        color = AppColors.TextSecondary
                    )
                } else if (room.status == "صيانة") {
                    Button(
                        onClick = onReturnToService,
                        colors = ButtonDefaults.buttonColors(
                            containerColor = AppColors.SuccessActionColor,
                            contentColor = Color.White
                        ),
                        modifier = Modifier.fillMaxWidth()
                    ) {
                        Text(text = "إعادة إلى الخدمة", color = Color.White)
                    }
                } else {
                    Button(
                        onClick = onMaintenance,
                        colors = ButtonDefaults.buttonColors(
                            containerColor = AppColors.WarningActionColor,
                            contentColor = Color.White
                        ),
                        modifier = Modifier.fillMaxWidth()
                    ) {
                        Text(text = "تحويل إلى صيانة", color = Color.White)
                    }
                }
            }
        }
    )
}

@Composable
private fun RoomDetailsDialog(
    room: Room,
    onDismiss: () -> Unit,
    onNewBooking: () -> Unit
) {
    AlertDialog(
        onDismissRequest = onDismiss,
        confirmButton = {
            if (!StatusUtils.isRoomOccupied(room.status)) {
                Button(onClick = onNewBooking) { Text("حجز جديد") }
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("إغلاق") }
        },
        title = { Text(text = "غرفة ${room.roomNumber}", fontWeight = FontWeight.Bold) },
        text = {
            Column {
                DetailRow("الحالة", room.status)
                DetailRow("النوع", room.type)
                DetailRow("السعر", "${formatCurrency(room.price)} ريال")
            }
        }
    )
}

@Composable
private fun DetailRow(label: String, value: String) {
    Row(
        modifier = Modifier.padding(vertical = 4.dp),
        horizontalArrangement = Arrangement.spacedBy(4.dp)
    ) {
        Text(text = "$label: ", fontWeight = FontWeight.Bold)
        Text(text = value)
    }
}

// -----------------------------------------------------------------------------
// Helpers
// -----------------------------------------------------------------------------

/** Room tap routing — identical semantics to the Dart `_handleRoomTap`. */
private fun handleRoomTap(
    roomNumber: String,
    room: Room?,
    activeBookingByRoom: Map<String, com.marina.marina.domain.model.Booking>,
    onUnregisteredRoom: (String) -> Unit,
    onOccupiedWithoutBooking: (String) -> Unit,
    onNewBooking: (String) -> Unit,
    onOpenPayment: (Long) -> Unit,
    onShowDetails: (Room) -> Unit
) {
    if (room == null) {
        onUnregisteredRoom(roomNumber)
        return
    }
    when {
        StatusUtils.isRoomAvailable(room.status) -> onNewBooking(roomNumber)
        StatusUtils.isRoomOccupied(room.status) -> {
            val activeBooking = activeBookingByRoom[roomNumber]
            if (activeBooking != null) {
                onOpenPayment(activeBooking.id)
            } else {
                // Dart: سناك-بار «لا يوجد حجز محجوز للغرفة» لا صمت.
                onOccupiedWithoutBooking(roomNumber)
            }
        }
        else -> onShowDetails(room)
    }
}

/** "HH:mm" — the Dart `DateFormat('HH:mm')`. */
internal fun formatHourMinute(epochMillis: Long): String = DashboardFormatters.hourMinute(epochMillis)

/** App version label — BuildConfig-driven, parity with package_info_plus. */
internal object DashboardVersion {
    val label: String get() = "${BuildConfig.VERSION_NAME}+${BuildConfig.VERSION_CODE}"
}
