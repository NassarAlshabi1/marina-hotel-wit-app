package com.marina.marina.presentation.rooms

import androidx.compose.material3.MaterialTheme

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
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
import com.marina.marina.domain.model.Room
import com.marina.marina.domain.model.RoomWithPaymentStatus
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.StatusUtils
import com.marina.marina.ui.components.MarinaSearchTextField
import com.marina.marina.ui.theme.AppColors
import com.marina.marina.ui.theme.AppTypography
import com.marina.marina.ui.theme.MarinaTheme
import com.marina.marina.ui.components.MarinaRoomTile
import com.marina.marina.ui.components.MarinaStatCard
import com.marina.marina.ui.components.MarinaTone
import com.marina.marina.components.SidebarMenuButton
import com.marina.marina.components.MarinaTopAppBar
import com.marina.marina.presentation.common.can
import com.marina.marina.presentation.common.rememberCurrentUser
import com.marina.marina.presentation.common.CollectUiEvents

@Composable
fun RoomsListScreen(
    onNewBooking: (roomNumber: String) -> Unit = {},
    onOpenBookingPayment: (bookingId: Long) -> Unit = {},
    viewModel: RoomsViewModel = hiltViewModel()
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    // بوابات الغرف: إضافة/تعديل (ومعه تبديل الحالة)/حذف بصلاحيات rooms.*
    val currentUser = rememberCurrentUser()
    val canCreateRoom = currentUser.can("rooms", "create")
    val canUpdateRoom = currentUser.can("rooms", "update")
    val canDeleteRoom = currentUser.can("rooms", "delete")
    var showAddDialog by remember { mutableStateOf(false) }
    var editingRoom by remember { mutableStateOf<Room?>(null) }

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
                    title = { Text("إدارة الغرف", style = AppTypography.titleLarge) },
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
                    contentDescription = "إضافة غرفة جديدة",
                    enabled = canCreateRoom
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
                    placeholder = "بحث برقم الغرفة أو النوع..."
                )

                Spacer(modifier = Modifier.height(12.dp))

                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    MarinaStatCard("الإجمالي", state.total.toString(), Modifier.weight(1f), MarinaTone.Primary)
                    MarinaStatCard("شاغرة", state.availableCount.toString(), Modifier.weight(1f), MarinaTone.Success)
                    MarinaStatCard("مشغولة", state.occupiedCount.toString(), Modifier.weight(1f), MarinaTone.Danger)
                    MarinaStatCard("صيانة", state.maintenanceCount.toString(), Modifier.weight(1f), MarinaTone.Warning)
                }

                Spacer(modifier = Modifier.height(12.dp))

                MarinaPullToRefresh(
                    isRefreshing = state.isLoading && state.rooms.isNotEmpty(),
                    onRefresh = viewModel::refresh,
                    modifier = Modifier.weight(1f)
                ) {
                when {
                    state.isLoading && state.rooms.isEmpty() -> LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
                    state.error != null -> Text(
                        "تعذر تحميل الغرف: ${state.error}",
                        style = AppTypography.bodyMedium,
                        color = AppColors.DangerColor,
                        modifier = Modifier.padding(16.dp)
                    )
                    state.filtered.isEmpty() -> LazyColumn(modifier = Modifier.fillMaxSize()) {
                        item {
                            Box(
                                modifier = Modifier.fillParentMaxSize().padding(32.dp),
                                contentAlignment = Alignment.Center
                            ) {
                                Text("لا توجد غرف", style = AppTypography.bodyLarge, color = AppColors.TextSecondary)
                            }
                        }
                    }
                    else -> RoomFloorsView(
                        state = state,
                        onRoomClick = { room ->
                            // Dart rooms_dashboard l.159-273 — click routing:
                            // maintenance -> details dialog; occupied (active
                            // booking) -> payment screen (or the 'no booking'
                            // snackbar); available -> new booking prefilled.
                            when {
                                StatusUtils.isRoomUnderMaintenance(room.status) -> {
                                    editingRoom = room
                                }
                                room.roomNumber in state.activeBookingRooms -> {
                                    val booking = state.activeBookingByRoom[room.roomNumber]
                                    if (booking != null) {
                                        onOpenBookingPayment(booking.id)
                                    } else {
                                        viewModel.onRoomWithoutBooking(room)
                                    }
                                }
                                else -> onNewBooking(room.roomNumber)
                            }
                        }
                    )
                }
                }
            }
        }
    }

    if (showAddDialog) {
        RoomDialog(
            room = null,
            onDismiss = { showAddDialog = false },
            onSave = { viewModel.saveRoom(it); showAddDialog = false }
        )
    }

    state.pendingPriceChange?.let { pending ->
        AlertDialog(
            onDismissRequest = { viewModel.dismissPriceChange() },
            title = { Text("تطبيق السعر الجديد؟", style = AppTypography.titleLarge) },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    DetailRow(
                        "السعر القديم",
                        "${CurrencyFormatter.formatAmount(pending.oldPrice)} ريال"
                    )
                    DetailRow(
                        "السعر الجديد",
                        "${CurrencyFormatter.formatAmount(pending.newPrice)} ريال"
                    )
                    DetailRow("الحجوزات المتأثرة", pending.preview.bookingsAffected.toString())
                    DetailRow("الليالي المتأثرة", pending.preview.totalNightsAffected.toString())
                    DetailRow(
                        "الفرق الإجمالي",
                        "${if (pending.preview.totalDifference >= 0) "+" else ""}" +
                            "${CurrencyFormatter.formatAmount(pending.preview.totalDifference.toDouble())} ريال"
                    )
                }
            },
            confirmButton = {
                TextButton(onClick = { viewModel.confirmPriceChange() }) {
                    Text("تطبيق على الحجوزات", color = AppColors.PrimaryColor)
                }
            },
            dismissButton = {
                TextButton(onClick = { viewModel.dismissPriceChange() }) {
                    Text("إلغاء")
                }
            }
        )
    }

    editingRoom?.let { room ->
        RoomDetailsDialog(
            room = room,
            hasActiveBooking = room.roomNumber in state.activeBookingRooms,
            canUpdate = canUpdateRoom,
            canDelete = canDeleteRoom,
            onToggleStatus = { viewModel.toggleStatus(room) },
            onSaveEdit = { edited ->
                // FIX: the edited Room was previously DISCARDED here — the
                // dialog re-opened with the unchanged copy (rooms audit gap #2).
                viewModel.saveRoom(edited)
            },
            onDelete = { viewModel.deleteRoom(room); editingRoom = null }
        )
    }
}

@Composable
private fun RoomFloorsView(
    state: RoomsUiState,
    onRoomClick: (Room) -> Unit
) {
    val activeBookingRooms = state.activeBookingRooms
    LazyVerticalGrid(
        columns = GridCells.Fixed(4),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp),
        contentPadding = PaddingValues(bottom = 88.dp)
    ) {
        state.floors.forEach { (floorKey, roomsOnFloor) ->
            // Full-width header row: without the span it occupied a single
            // grid cell and its counts wrapped over the room tiles
            // (owner screenshot 2026-12-22, Cairo build 1.0.0.267).
            item(key = "floor_$floorKey", span = { GridItemSpan(maxLineSpan) }) {
                // Dart floor header chips (room_widgets l.199-273): per-floor
                // occupied / available / total counts.
                val occupied = roomsOnFloor.count { it.roomNumber in activeBookingRooms }
                val available = roomsOnFloor.count {
                    it.roomNumber !in activeBookingRooms && !StatusUtils.isRoomUnderMaintenance(it.status)
                }
                Column(modifier = Modifier.fillMaxWidth()) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp)
                    ) {
                        Text(
                            "الطابق $floorKey",
                            style = AppTypography.titleSmall,
                            fontSize = 12.sp,
                            lineHeight = 18.sp,
                            maxLines = 1,
                            color = AppColors.PrimaryColor
                        )
                        Text(
                            "محجوزة: $occupied",
                            style = AppTypography.labelSmall,
                            fontSize = 10.sp,
                            lineHeight = 15.sp,
                            maxLines = 1,
                            color = AppColors.DangerColor
                        )
                        Text(
                            "شاغرة: $available",
                            style = AppTypography.labelSmall,
                            fontSize = 10.sp,
                            lineHeight = 15.sp,
                            maxLines = 1,
                            color = AppColors.SuccessColor
                        )
                        Text(
                            "المجموع: ${roomsOnFloor.size}",
                            style = AppTypography.labelSmall,
                            fontSize = 10.sp,
                            lineHeight = 15.sp,
                            maxLines = 1,
                            color = AppColors.InfoColor
                        )
                    }
                    Spacer(modifier = Modifier.height(6.dp))
                    HorizontalDivider(color = AppColors.DividerColor)
                    Spacer(modifier = Modifier.height(8.dp))
                }
            }
            items(roomsOnFloor, key = { it.id }) { room ->
                RoomTile(room = room, hasActiveBooking = room.roomNumber in activeBookingRooms, onClick = { onRoomClick(room) })
            }
        }
    }
}

@Composable
private fun RoomTile(room: Room, hasActiveBooking: Boolean, onClick: () -> Unit) {
    // Dart room_payment_status_provider l.59-89 — priority: maintenance (orange)
    // FIRST, then active-booking occupancy (red), else available (green). A
    // stale stored 'محجوزة' with no active booking shows GREEN.
    // Room-status colors are the owner's originals and must not change:
    // maintenance #FB8C00, occupied #E53935, vacant #43A047 — via
    // RoomWithPaymentStatus (same source as the Dashboard), never
    // MarinaTone / strong Marina values.
    val backgroundColor = when {
        StatusUtils.isRoomUnderMaintenance(room.status) -> RoomWithPaymentStatus.MaintenanceColor
        hasActiveBooking -> RoomWithPaymentStatus.OccupiedColor
        else -> RoomWithPaymentStatus.VacantColor
    }
    val displayStatus = when {
        StatusUtils.isRoomUnderMaintenance(room.status) -> "صيانة"
        hasActiveBooking -> "محجوزة"
        else -> "شاغرة"
    }
    // Price flows inside the tile under the status; the old bottom
    // overlay collided with the status text once Cairo's taller line
    // box landed (owner screenshot 2026-12-22).
    MarinaRoomTile(
        roomNumber = room.roomNumber,
        containerColor = backgroundColor,
        modifier = Modifier.aspectRatio(1f),
        statusLabel = displayStatus,
        priceLabel = if (room.price > 0) CurrencyFormatter.formatAmount(room.price) else null,
        onClick = onClick
    )
}

@Composable
private fun RoomDetailsDialog(
    room: Room,
    hasActiveBooking: Boolean,
    canUpdate: Boolean,
    canDelete: Boolean,
    onToggleStatus: () -> Unit,
    onSaveEdit: (Room) -> Unit,
    onDelete: () -> Unit
) {
    var showEdit by remember { mutableStateOf(false) }
    var confirmDelete by remember { mutableStateOf(false) }

    if (showEdit) {
        RoomDialog(
            room = room,
            onDismiss = { showEdit = false },
            onSave = { edited ->
                onSaveEdit(edited)
                showEdit = false
            }
        )
        return
    }

    AlertDialog(
        onDismissRequest = {},
        title = { Text("غرفة ${room.roomNumber}", style = AppTypography.titleLarge) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                DetailRow("النوع", room.type)
                DetailRow("السعر / الليلة", if (room.price > 0) "${CurrencyFormatter.formatAmount(room.price)} ريال" else "—")
                DetailRow("الحالة", room.status)
                if (hasActiveBooking) {
                    Text(
                        "⚠ يوجد حجز نشط على هذه الغرفة",
                        style = AppTypography.bodySmall,
                        color = AppColors.WarningColor
                    )
                }
            }
        },
        confirmButton = {
            if (canUpdate) {
                TextButton(onClick = onToggleStatus) {
                    Text(if (StatusUtils.isRoomAvailable(room.status)) "تعيين كمحجوزة" else "تعيين كشاغرة", color = AppColors.PrimaryColor)
                }
            }
        },
        dismissButton = {
            Row {
                if (canUpdate) {
                    TextButton(onClick = { showEdit = true }) { Text("تعديل", color = AppColors.InfoColor) }
                }
                if (canDelete) {
                    TextButton(onClick = { confirmDelete = true }) { Text("حذف", color = AppColors.DangerColor) }
                }
            }
        }
    )

    if (confirmDelete) {
        AlertDialog(
            onDismissRequest = { confirmDelete = false },
            title = { Text("تأكيد الحذف") },
            text = { Text("هل أنت متأكد من حذف الغرفة ${room.roomNumber}؟") },
            confirmButton = {
                TextButton(onClick = { onDelete() }) { Text("حذف", color = AppColors.DangerColor) }
            },
            dismissButton = {
                TextButton(onClick = { confirmDelete = false }) { Text("إلغاء") }
            }
        )
    }
}

@Composable
private fun DetailRow(label: String, value: String) {
    Row(
        modifier = Modifier.fillMaxWidth(),
        horizontalArrangement = Arrangement.SpaceBetween
    ) {
        Text(label, style = AppTypography.bodyMedium, color = AppColors.TextSecondary)
        Text(value, style = AppTypography.bodyMedium, fontWeight = FontWeight.SemiBold, color = AppColors.TextPrimary)
    }
}

@Composable
private fun RoomDialog(
    room: Room?,
    onDismiss: () -> Unit,
    onSave: (Room) -> Unit
) {
    val isEdit = room != null
    var number by remember { mutableStateOf(room?.roomNumber ?: "") }
    var type by remember { mutableStateOf(room?.type ?: "غرفة عادية") }
    var price by remember { mutableStateOf(if ((room?.price ?: 0.0) > 0) room!!.price.toInt().toString() else "") }
    var priceError by remember { mutableStateOf<String?>(null) }
    var status by remember { mutableStateOf(room?.status ?: "شاغرة") }

    val roomTypes = listOf("غرفة عادية", "غرفة مزدوجة", "غرفة كبيرة", "جناح")
    val statuses = listOf("شاغرة", "محجوزة", "صيانة")

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(if (isEdit) "تعديل الغرفة" else "إضافة غرفة جديدة", style = AppTypography.titleLarge) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                MarinaOutlinedTextField(
                    value = number,
                    onValueChange = {
                        if (!isEdit) number = CurrencyFormatter.normalizeDigits(it).filter { c -> c.isLetterOrDigit() }
                    },
                    label = { Text("رقم الغرفة") },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                    enabled = !isEdit,
                    singleLine = true
                )
                MarinaOutlinedTextField(
                    value = type,
                    onValueChange = { type = it },
                    label = { Text("النوع") },
                    singleLine = true
                )
                MarinaOutlinedTextField(
                    value = price,
                    onValueChange = { price = CurrencyFormatter.normalizeAmountInput(it); priceError = null },
                    label = { Text("السعر / الليلة (ريال)") },
                    isError = priceError != null,
                    supportingText = priceError?.let { { Text(it) } },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                    singleLine = true
                )
                Text("الحالة", style = AppTypography.labelLarge)
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    statuses.forEach { s ->
                        FilterChip(
                            selected = status == s,
                            onClick = { status = s },
                            label = { Text(s) }
                        )
                    }
                }
                Text("النوع:", style = AppTypography.labelLarge)
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    roomTypes.forEach { t ->
                        FilterChip(
                            selected = type == t,
                            onClick = { type = t },
                            label = { Text(t) }
                        )
                    }
                }
            }
        },
        confirmButton = {
            TextButton(
                onClick = {
                    val priceValue = if (price.isBlank()) 0.0
                        else CurrencyFormatter.parseAmount(price)
                    if (priceValue == null) {
                        priceError = "أدخل سعراً صحيحاً (ريالات كاملة) أو اتركه فارغاً"
                        return@TextButton
                    }
                    if (number.isBlank()) return@TextButton
                    onSave(
                        (room ?: Room()).copy(
                            roomNumber = number.trim(),
                            type = type.trim(),
                            price = priceValue,
                            status = status
                        )
                    )
                }
            ) { Text("حفظ", color = AppColors.PrimaryColor) }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("إلغاء") }
        }
    )
}
