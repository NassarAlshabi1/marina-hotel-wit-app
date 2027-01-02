package com.marina.marina.presentation.debts

import com.marina.marina.ui.theme.AppTypography

import androidx.compose.material.icons.automirrored.filled.Note
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.AttachMoney
import androidx.compose.material.icons.filled.Calculate
import androidx.compose.material.icons.filled.CalendarToday
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DatePicker
import androidx.compose.material3.DatePickerDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExposedDropdownMenuBox
import androidx.compose.material3.MenuAnchorType
import androidx.compose.material3.ExposedDropdownMenuDefaults
import androidx.compose.material3.Icon
import com.marina.marina.presentation.common.MarinaOutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarDuration
import com.marina.marina.ui.components.MarinaSnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.rememberDatePickerState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.hilt.navigation.compose.hiltViewModel
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.presentation.common.CollectUiEvents
import com.marina.marina.presentation.common.can
import com.marina.marina.presentation.common.HotelDayCrossingNotice
import com.marina.marina.presentation.common.rememberCurrentUser
import com.marina.marina.presentation.common.rememberHotelDayCrossing
import com.marina.marina.presentation.common.rememberHotelDayKey
import com.marina.marina.ui.components.MarinaCard
import com.marina.marina.ui.components.MarinaCardVariant
import com.marina.marina.ui.theme.AppColors
import com.marina.marina.components.MarinaBackButton
import com.marina.marina.components.MarinaTopAppBar
import java.util.Calendar

// ─── Flutter shade constants used by create_debt_from_booking.dart ───
private val FlutterOrange = AppColors.WarningActionColor
private val FlutterGreen = AppColors.SuccessActionColor
private val FlutterRed = AppColors.DangerActionColor
private val FlutterGrey: Color
    @Composable get() = AppColors.TextSecondary
private val TitleStyle = AppTypography.bodyMedium.copy(fontWeight = FontWeight.Bold)
private val LabelStyle = TextStyle(fontSize = 13.sp, fontWeight = FontWeight.Bold)
private val FieldStyle = AppTypography.bodySmall.copy(fontWeight = FontWeight.Bold)

/** yyyy-MM-dd of a DatePicker selection (UTC millis — formatted in UTC). */
private fun cdUtcDateText(millis: Long): String {
    val cal = Calendar.getInstance(java.util.TimeZone.getTimeZone("UTC"))
    cal.timeInMillis = millis
    return "%04d-%02d-%02d".format(java.util.Locale.US, cal.get(Calendar.YEAR), cal.get(Calendar.MONTH) + 1, cal.get(Calendar.DAY_OF_MONTH))
}

/**
 * شاشة «إنشاء دين من حجز» — نقل 1:1 لـ create_debt_from_booking.dart:
 * اختيار حجز نشط → معلومات الحجز → فترة الدين (من/إلى) → احسب الدين →
 * ملخص الدين → المبلغ والملاحظات → إنشاء الدين + حوار تأكيد المغادرة.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun CreateDebtFromBookingScreen(
    viewModel: CreateDebtFromBookingViewModel = hiltViewModel(),
    bookingId: Long = 0L,
    onBack: () -> Unit = {},
    onSaved: () -> Unit = {}
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    // إنشاء الدين ببوابة debts.create (نفس شاشة الديون والمدفوعات).
    val canCreateDebt = rememberCurrentUser().can("debts", "create")
    val snackbarHostState = remember { SnackbarHostState() }
    var snackbarColor by remember { mutableStateOf<Color?>(null) }
    var showDiscardDialog by remember { mutableStateOf(false) }

    LaunchedEffect(bookingId) { viewModel.load(bookingId) }

    CollectUiEvents(
        state = viewModel.state,
        queue = { it.events },
        consume = viewModel::consumeEvent
    ) { event ->
        when (event) {
            is CreateDebtEvent.Error -> {
                snackbarColor = FlutterRed
                snackbarHostState.showSnackbar(
                    event.text,
                    duration = SnackbarDuration.Short
                )
            }
            is CreateDebtEvent.SavedMessage -> {
                snackbarColor = FlutterGreen
                snackbarHostState.showSnackbar(
                    "تم إنشاء الدين بمبلغ ${CurrencyFormatter.formatAmount(event.amount)}"
                )
            }
            CreateDebtEvent.Saved -> onSaved()
        }
    }

    // ✅ PopScope: منع الرجوع مع تغييرات غير محفوظة + حوار التأكيد.
    BackHandler(enabled = state.hasUnsavedChanges && !state.saved) {
        showDiscardDialog = true
    }

    Scaffold(
        containerColor = AppColors.BackgroundColor,
        snackbarHost = {
            MarinaSnackbarHost(snackbarHostState, containerColor = snackbarColor)
        },
        topBar = {
            MarinaTopAppBar(
                title = { Text("إنشاء دين من حجز") },
                navigationIcon = {
                    MarinaBackButton(
                        onClick = {
                            if (state.hasUnsavedChanges && !state.saved) {
                                showDiscardDialog = true
                            } else {
                                onBack()
                            }
                        }
                    )
                },
                colors = TopAppBarDefaults.topAppBarColors(
                    containerColor = AppColors.SurfaceColor,
                    titleContentColor = AppColors.TextPrimary
                )
            )
        }
    ) { padding ->
        if (state.isLoading) {
            Box(
                modifier = Modifier.fillMaxSize().padding(padding),
                contentAlignment = Alignment.Center
            ) { CircularProgressIndicator() }
            return@Scaffold
        }

        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(padding)
                .verticalScroll(rememberScrollState())
                .padding(16.dp)
        ) {
            BookingSelector(
                bookings = state.selectableBookings,
                selectedBooking = state.selectedBooking,
                onSelect = viewModel::selectBooking
            )

            state.selectedBooking?.let { booking ->
                Spacer(Modifier.height(16.dp))
                BookingInfo(booking, state.computation)
                Spacer(Modifier.height(16.dp))
                DateRangeSelector(
                    fromDate = state.fromDate,
                    toDate = state.toDate,
                    onFrom = viewModel::setFromDate,
                    onTo = viewModel::setToDate
                )
                Spacer(Modifier.height(16.dp))
                Button(
                    onClick = viewModel::computeDebt,
                    enabled = !state.isComputing,
                    modifier = Modifier.fillMaxWidth()
                ) {
                    if (state.isComputing) {
                        CircularProgressIndicator(
                            strokeWidth = 2.dp,
                            modifier = Modifier.size(20.dp)
                        )
                    } else {
                        Icon(Icons.Filled.Calculate, contentDescription = null)
                    }
                    Spacer(Modifier.width(8.dp))
                    Text(if (state.isComputing) "جاري الحساب..." else "احسب الدين")
                }

                state.computation?.let { data ->
                    val currentHotelDayKey = rememberHotelDayKey()
                    val crossing = rememberHotelDayCrossing(
                        state.computationHotelDayKey ?: currentHotelDayKey,
                        resetKey = state.computationHotelDayKey
                    )
                    Spacer(Modifier.height(16.dp))
                    DebtSummary(data)
                    Spacer(Modifier.height(16.dp))
                    MarinaOutlinedTextField(
                        value = state.amountText,
                        onValueChange = { viewModel.setAmountText(CurrencyFormatter.normalizeAmountInput(it)) },
                        label = { Text("مبلغ الدين", style = LabelStyle) },
                        leadingIcon = { Icon(Icons.Filled.AttachMoney, contentDescription = null) },
                        textStyle = FieldStyle,
                        shape = RoundedCornerShape(12.dp),
                        singleLine = true,
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                        modifier = Modifier.fillMaxWidth()
                    )
                    Spacer(Modifier.height(16.dp))
                    MarinaOutlinedTextField(
                        value = state.notes,
                        onValueChange = viewModel::setNotes,
                        label = { Text("ملاحظات", style = LabelStyle) },
                        leadingIcon = { Icon(Icons.AutoMirrored.Filled.Note, contentDescription = null) },
                        textStyle = FieldStyle,
                        shape = RoundedCornerShape(12.dp),
                        minLines = 3,
                        modifier = Modifier.fillMaxWidth()
                    )
                    HotelDayCrossingNotice(
                        crossing = crossing,
                        currentHotelDayKey = currentHotelDayKey
                    )
                    Spacer(Modifier.height(24.dp))
                    Button(
                        onClick = {
                            viewModel.createDebt(
                                previewHotelDayKey =
                                    crossing.openedHotelDayKey,
                                crossingAcknowledged =
                                    !crossing.needsAcknowledgement(
                                        currentHotelDayKey
                                    )
                            )
                        },
                        enabled = !state.isProcessing && canCreateDebt &&
                            !crossing.needsAcknowledgement(
                                currentHotelDayKey
                            ),
                        modifier = Modifier.fillMaxWidth().height(48.dp),
                        colors = ButtonDefaults.buttonColors(
                            containerColor = FlutterOrange,
                            contentColor = Color.White
                        ),
                        contentPadding = androidx.compose.foundation.layout.PaddingValues(vertical = 16.dp)
                    ) {
                        if (state.isProcessing) {
                            CircularProgressIndicator(
                                strokeWidth = 2.dp,
                                color = Color.White,
                                modifier = Modifier.size(20.dp)
                            )
                        } else {
                            Icon(Icons.Filled.Add, contentDescription = null)
                        }
                        Spacer(Modifier.width(8.dp))
                        Text(if (state.isProcessing) "جاري الإنشاء..." else "إنشاء الدين")
                    }
                }
            }
        }
    }

    // ─── حوار تأكيد المغادرة (Dart _showDiscardDialog) ───
    if (showDiscardDialog) {
        AlertDialog(
            onDismissRequest = { showDiscardDialog = false },
            title = { Text("تأكيد") },
            text = { Text("هل تريد المغادرة بدون حفظ التغييرات؟") },
            confirmButton = {
                TextButton(onClick = {
                    showDiscardDialog = false
                    onBack()
                }) { Text("نعم") }
            },
            dismissButton = {
                TextButton(onClick = { showDiscardDialog = false }) { Text("لا") }
            }
        )
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun BookingSelector(
    bookings: List<Booking>,
    selectedBooking: Booking?,
    onSelect: (Long) -> Unit
) {
    if (bookings.isEmpty()) {
        MarinaCard(modifier = Modifier.fillMaxWidth()) {
            Text("لا توجد حجوزات نشطة", modifier = Modifier.padding(16.dp))
        }
        return
    }
    var expanded by remember { mutableStateOf(false) }
    MarinaCard(variant = MarinaCardVariant.Section, modifier = Modifier.fillMaxWidth()) {
        Column(modifier = Modifier.padding(16.dp)) {
            Text("اختر الحجز", style = TitleStyle)
            Spacer(Modifier.height(8.dp))
            ExposedDropdownMenuBox(
                expanded = expanded,
                onExpandedChange = { expanded = it }
            ) {
                MarinaOutlinedTextField(
                    value = selectedBooking?.let { "${it.roomNumber} - ${it.guestName}" } ?: "",
                    onValueChange = {},
                    readOnly = true,
                    enabled = false,
                    shape = RoundedCornerShape(12.dp),
                    modifier = Modifier.fillMaxWidth().menuAnchor(MenuAnchorType.PrimaryNotEditable),
                    textStyle = AppTypography.bodySmall.copy(fontWeight = FontWeight.Bold,
                        color = AppColors.TextPrimary),
                    colors = ExposedDropdownMenuDefaults.outlinedTextFieldColors(
                        disabledTextColor = AppColors.TextPrimary,
                        disabledContainerColor = Color.Transparent,
                        disabledBorderColor = AppColors.DividerColor
                    ),
                    singleLine = true
                )
                ExposedDropdownMenu(expanded = expanded, onDismissRequest = { expanded = false }) {
                    bookings.forEach { booking ->
                        androidx.compose.material3.DropdownMenuItem(
                            text = {
                                Text(
                                    "${booking.roomNumber} - ${booking.guestName}",
                                    style = AppTypography.bodySmall.copy(fontWeight = FontWeight.Bold,
                                        color = AppColors.TextPrimary),
                                    maxLines = 1
                                )
                            },
                            onClick = {
                                onSelect(booking.id)
                                expanded = false
                            }
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun BookingInfo(booking: Booking, computation: DebtComputation? = null) {
    MarinaCard(modifier = Modifier.fillMaxWidth()) {
        Column(modifier = Modifier.padding(12.dp)) {
            Text("معلومات الحجز", style = TitleStyle)
            Spacer(Modifier.height(8.dp))
            InfoLine("الغرفة", booking.roomNumber)
            InfoLine("الضيف", booking.guestName)
            InfoLine("الهوية", booking.guestIdNumber)
            InfoLine("تاريخ الدخول", booking.checkinDate.split(" ").firstOrNull() ?: "")
            if (!booking.checkoutDate.isNullOrEmpty()) {
                InfoLine("تاريخ الخروج", booking.checkoutDate.split(" ").firstOrNull() ?: "")
            }
            InfoLine("الحالة", booking.status)
            val totalDisplay = computation?.takeIf { it.total > 0.0 }?.total ?: booking.totalDueCached
            val paidDisplay = computation?.paid ?: booking.totalPaidCached
            val remainingDisplay = computation?.takeIf { it.total > 0.0 }?.remaining ?: booking.remainingBalanceCached
            InfoLine("الإجمالي المستحق", CurrencyFormatter.formatAmount(totalDisplay))
            InfoLine("المدفوع", CurrencyFormatter.formatAmount(paidDisplay))
            InfoLine("المتبقي", CurrencyFormatter.formatAmount(remainingDisplay))
        }
    }
}

@Composable
private fun InfoLine(label: String, value: String) {
    Row(modifier = Modifier.padding(vertical = 3.dp)) {
        Text(
            "$label:",
            style = TextStyle(color = FlutterGrey, fontSize = 13.sp, fontWeight = FontWeight.Bold),
            modifier = Modifier.width(110.dp)
        )
        Text(value, style = FieldStyle, modifier = Modifier.weight(1f))
    }
}

@Composable
private fun DateRangeSelector(
    fromDate: String,
    toDate: String,
    onFrom: (String) -> Unit,
    onTo: (String) -> Unit
) {
    var pickField by remember { mutableStateOf<String?>(null) }
    if (pickField != null) {
        val initialRaw = if (pickField == "from") fromDate else toDate
        val initial = com.marina.marina.domain.util.HotelTimeEngine.parseDate(initialRaw)
            ?: System.currentTimeMillis()
        val pickerState = rememberDatePickerState(initialSelectedDateMillis = initial)
        DatePickerDialog(
            onDismissRequest = { pickField = null },
            confirmButton = {
                TextButton(onClick = {
                    pickerState.selectedDateMillis?.let { picked ->
                        val text = cdUtcDateText(picked)
                        if (pickField == "from") onFrom(text) else onTo(text)
                    }
                    pickField = null
                }) { Text("موافق") }
            },
            dismissButton = {
                TextButton(onClick = { pickField = null }) { Text("إلغاء") }
            }
        ) {
            DatePicker(state = pickerState, showModeToggle = false)
        }
    }

    MarinaCard(modifier = Modifier.fillMaxWidth()) {
        Column(modifier = Modifier.padding(12.dp)) {
            Text("فترة الدين", style = TitleStyle)
            Spacer(Modifier.height(8.dp))
            Row {
                Box(modifier = Modifier.weight(1f).clickable { pickField = "from" }) {
                    DateField("من", fromDate)
                }
                Spacer(Modifier.width(16.dp))
                Box(modifier = Modifier.weight(1f).clickable { pickField = "to" }) {
                    DateField("إلى", toDate)
                }
            }
        }
    }
}

@Composable
private fun DateField(label: String, value: String) {
    MarinaOutlinedTextField(
        value = value,
        onValueChange = {},
        readOnly = true,
        enabled = false,
        shape = RoundedCornerShape(12.dp),
        label = { Text(label, style = LabelStyle) },
        textStyle = AppTypography.bodySmall.copy(fontWeight = FontWeight.Bold, color = AppColors.TextPrimary),
        modifier = Modifier.fillMaxWidth(),
        suffix = { Icon(Icons.Filled.CalendarToday, contentDescription = null, modifier = Modifier.size(18.dp)) },
        singleLine = true,
        colors = androidx.compose.material3.OutlinedTextFieldDefaults.colors(
            disabledContainerColor = Color.Transparent,
            disabledTextColor = AppColors.TextPrimary,
            disabledBorderColor = AppColors.DividerColor,
            disabledLabelColor = AppColors.TextPrimary,
            disabledSuffixColor = AppColors.TextPrimary
        )
    )
}

@Composable
private fun DebtSummary(data: DebtComputation) {
    MarinaCard(
        modifier = Modifier.fillMaxWidth(),
        containerColor = AppColors.WarningContainerColor
    ) {
        Column(modifier = Modifier.padding(12.dp)) {
            Text("ملخص الدين", style = TitleStyle)
            Spacer(Modifier.height(8.dp))
            InfoLine("عدد الليالي", "${data.nights}")
            InfoLine("سعر الليلة", CurrencyFormatter.formatAmount(data.roomRate))
            InfoLine("الإجمالي", CurrencyFormatter.formatAmount(data.total))
            InfoLine("المدفوع", CurrencyFormatter.formatAmount(data.paid))
            androidx.compose.material3.HorizontalDivider()
            InfoLine("المتبقي (الدين)", CurrencyFormatter.formatAmount(data.remaining))
        }
    }
}
