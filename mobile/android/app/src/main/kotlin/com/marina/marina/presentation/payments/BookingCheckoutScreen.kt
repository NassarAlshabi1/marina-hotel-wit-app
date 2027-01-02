package com.marina.marina.presentation.payments

import androidx.compose.material3.MaterialTheme

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import com.marina.marina.presentation.common.MarinaOutlinedTextField
import com.marina.marina.ui.components.MarinaSnackbarHost
import androidx.compose.runtime.*
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.hilt.navigation.compose.hiltViewModel
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.presentation.common.CollectUiEvents
import com.marina.marina.presentation.common.HotelDayCrossingNotice
import com.marina.marina.presentation.common.rememberCurrentUser
import com.marina.marina.presentation.common.rememberHotelDayCrossing
import com.marina.marina.presentation.common.rememberHotelDayKey
import com.marina.marina.ui.components.MarinaCard
import com.marina.marina.ui.components.MarinaCardVariant
import com.marina.marina.ui.components.MarinaStatCard
import com.marina.marina.ui.components.MarinaStatusChip
import com.marina.marina.ui.components.MarinaTone
import com.marina.marina.ui.theme.AppColors
import com.marina.marina.ui.theme.AppTypography
import com.marina.marina.ui.theme.MarinaTheme
import com.marina.marina.components.MarinaBackButton
import com.marina.marina.components.MarinaTopAppBar

/**
 * دفع الحجز — 1:1 port of `booking_checkout_screen.dart`:
 * booking info card (with the "+N ليلة بعد 14:00" notice), payments section
 * with per-payment tiles, add-payment dialog (نقدي/تحويل + 4 revenue types),
 * and the hard-gated إتمام الحجز button.
 */
@Composable
fun BookingCheckoutScreen(
    onBack: () -> Unit = {},
    onCheckedOut: () -> Unit = {},
    viewModel: BookingCheckoutViewModel = hiltViewModel()
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    // إتمام الحجز (مغادرة) ببوابة bookings.checkout/bookings.update —
    // نفس شاشة مدفوعات الحجز؛ الحارس في BookingCheckoutViewModel.
    val currentUser = rememberCurrentUser()
    val canCheckoutBookings = currentUser?.canCheckoutBookings == true
    // عرض التخفيض/الزيادة لكل المستخدمين بلا استثناء.
    var showAddPayment by remember { mutableStateOf(false) }
    var showCompleteConfirm by remember { mutableStateOf(false) }

    val snackbarHostState = remember { SnackbarHostState() }
    CollectUiEvents(
        state = viewModel.state,
        queue = { it.events },
        consume = viewModel::consumeEvent
    ) { event ->
        when (event) {
            is BookingCheckoutEvent.Message ->
                snackbarHostState.showSnackbar(event.text)
            BookingCheckoutEvent.CheckedOut -> onCheckedOut()
        }
    }

    MarinaTheme {
        Scaffold(
            containerColor = AppColors.BackgroundColor,
            snackbarHost = { MarinaSnackbarHost(snackbarHostState) },
            topBar = {
                MarinaTopAppBar(
                    title = { Text("دفع الحجز", style = AppTypography.titleLarge) },
                    navigationIcon = {
                        MarinaBackButton(onClick = onBack)
                    },
                    colors = TopAppBarDefaults.topAppBarColors(
                        containerColor = AppColors.SurfaceColor,
                        titleContentColor = AppColors.TextPrimary
                    )
                )
            },
            bottomBar = {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(16.dp),
                    horizontalArrangement = Arrangement.spacedBy(10.dp)
                ) {
                    Button(
                        onClick = { showAddPayment = true },
                        enabled = !state.isProcessing,
                        modifier = Modifier.weight(1f).height(52.dp),
                        colors = ButtonDefaults.buttonColors(
                            containerColor = AppColors.SuccessActionColor,
                            contentColor = Color.White
                        ),
                        shape = RoundedCornerShape(12.dp)
                    ) { Text("إضافة دفعة جديدة", color = Color.White, fontWeight = FontWeight.Bold) }
                    Button(
                        onClick = { showCompleteConfirm = true },
                        enabled = !state.isProcessing && state.remaining <= 0.0 &&
                            canCheckoutBookings,
                        modifier = Modifier.weight(1f).height(52.dp),
                        colors = ButtonDefaults.buttonColors(
                            containerColor = AppColors.PrimaryActionColor,
                            contentColor = Color.White,
                            disabledContainerColor = AppColors.LightGray
                        ),
                        shape = RoundedCornerShape(12.dp)
                    ) { Text("إتمام الحجز", color = Color.White, fontWeight = FontWeight.Bold) }
                }
            }
        ) { padding ->
            when {
                state.isLoading -> Box(
                    modifier = Modifier.fillMaxSize().padding(padding),
                    contentAlignment = Alignment.Center
                ) { CircularProgressIndicator() }

                state.booking == null -> Box(
                    modifier = Modifier.fillMaxSize().padding(padding),
                    contentAlignment = Alignment.Center
                ) { Text("الحجز غير موجود", style = AppTypography.bodyLarge, color = AppColors.TextSecondary) }

                else -> LazyColumn(
                    modifier = Modifier.fillMaxSize().padding(padding),
                    contentPadding = PaddingValues(16.dp),
                    verticalArrangement = Arrangement.spacedBy(12.dp)
                ) {
                    val booking = state.booking!!

                    // Booking info card (Dart l.196-278).
                    item {
                        MarinaCard(
                            variant = MarinaCardVariant.Section,
                            containerColor = AppColors.SurfaceColor,
                            modifier = Modifier.fillMaxWidth()
                        ) {
                            Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    horizontalArrangement = Arrangement.SpaceBetween
                                ) {
                                    Text(booking.guestName.ifBlank { "ضيف" }, style = AppTypography.titleMedium, fontWeight = FontWeight.Bold)
                                    Text("غرفة ${booking.roomNumber}", color = AppColors.PrimaryColor, fontWeight = FontWeight.Bold)
                                }
                                CheckoutDetailRow("الهاتف", booking.guestPhone.ifBlank { "غير متوفر" })
                                CheckoutDetailRow("نوع الهوية", booking.guestIdType)
                                CheckoutDetailRow("رقم الهوية", booking.guestIdNumber)
                                CheckoutDetailRow("الجنسية", booking.guestNationality)
                                CheckoutDetailRow(
                                    "تاريخ الدخول",
                                    HotelTimeEngine.parseDate(booking.checkinDate)?.let { HotelTimeEngine.formatDisplay(it) } ?: "—"
                                )
                                CheckoutDetailRow(
                                    "تاريخ المغادرة المخطط",
                                    HotelTimeEngine.parseDate(booking.checkoutDate)?.let { HotelTimeEngine.formatDisplay(it) } ?: "—"
                                )
                                if (booking.actualCheckout != null) {
                                    CheckoutDetailRow(
                                        "المغادرة الفعلي",
                                        HotelTimeEngine.parseDate(booking.actualCheckout)?.let { d -> HotelTimeEngine.formatDisplay(d) } ?: "—"
                                    )
                                } else {
                                    CheckoutDetailRow(
                                        "تاريخ ووقت المغادرة",
                                        HotelTimeEngine.formatDisplay(System.currentTimeMillis())
                                    )
                                }
                                CheckoutDetailRow("الليالي المتوقعة", "${state.expectedNights}")
                                // Dart يعرض nightsCount (المخزّن النظيف أو الحي).
                                CheckoutDetailRow("الليالي الفعلية", "${state.nightsCount}")
                                if (state.hasExtraNightsAfterCutoff) {
                                    val extra = state.actualNights - state.expectedNights
                                    Text(
                                        "تمت إضافة $extra ليلة بعد الساعة 14:00 (لم يسجل النزيل خروج)",
                                        color = AppColors.WarningColor, fontSize = 11.sp
                                    )
                                }
                                CheckoutDetailRow("سعر الليلة", CurrencyFormatter.formatAmount(state.roomPrice))
                                if (booking.discount > 0) {
                                    CheckoutDetailRow("التخفيض", CurrencyFormatter.formatAmount(booking.discount), AppColors.PrimaryColor)
                                }
                                if (state.unknownBaseDays.isNotEmpty()) {
                                    Text(
                                        com.marina.marina.domain.util
                                            .GuestSettlementEngine
                                            .unknownBaseMessage(
                                                state.unknownBaseDays
                                            ),
                                        color = AppColors.WarningColor,
                                        fontSize = 11.sp
                                    )
                                }
                                CheckoutDetailRow("المبلغ المستحق", CurrencyFormatter.formatAmount(state.totalDue), AppColors.PrimaryColor)
                                CheckoutDetailRow("الحالة", booking.status)
                            }
                        }
                    }

                    // Payments summary (Dart l.280-386).
                    item {
                        Row(horizontalArrangement = Arrangement.spacedBy(10.dp), modifier = Modifier.fillMaxWidth()) {
                            MarinaStatCard(
                                label = "المبلغ المستحق",
                                value = CurrencyFormatter.formatAmount(state.totalDue),
                                modifier = Modifier.weight(1f),
                                tone = MarinaTone.Primary
                            )
                            MarinaStatCard(
                                label = "إجمالي المدفوع",
                                value = CurrencyFormatter.formatAmount(state.totalPaid),
                                modifier = Modifier.weight(1f),
                                tone = MarinaTone.Success
                            )
                            MarinaStatCard(
                                label = if (state.creditRefund > 0) {
                                    "رصيد دائن يُرد نقداً"
                                } else "المتبقي",
                                value = CurrencyFormatter.formatAmount(
                                    if (state.creditRefund > 0) state.creditRefund
                                    else state.remaining
                                ),
                                modifier = Modifier.weight(1f),
                                tone = if (state.remaining > 0) MarinaTone.Danger else MarinaTone.Success
                            )
                        }
                    }

                    item {
                        Text("سجل دفعات الحجز (${state.payments.size})", style = AppTypography.titleMedium, fontWeight = FontWeight.Bold)
                    }

                    if (state.payments.isEmpty()) {
                        item {
                            MarinaCard(containerColor = AppColors.SurfaceColor) {
                                Box(modifier = Modifier.padding(20.dp).fillMaxWidth(), contentAlignment = Alignment.Center) {
                                    Text("لا توجد دفعات سابقة", style = AppTypography.bodyMedium, color = AppColors.TextSecondary)
                                }
                            }
                        }
                    } else {
                        items(state.payments.size) { index ->
                            val p = state.payments[index]
                            MarinaCard(
                                containerColor = AppColors.SurfaceColor,
                                modifier = Modifier.fillMaxWidth()
                            ) {
                                Row(
                                    modifier = Modifier.padding(12.dp).fillMaxWidth(),
                                    horizontalArrangement = Arrangement.SpaceBetween,
                                    verticalAlignment = Alignment.CenterVertically
                                ) {
                                    Column {
                                        Text(
                                            "${CurrencyFormatter.formatAmount(p.amount)} ريال",
                                            fontWeight = FontWeight.Bold, color = if (p.amount >= 0) AppColors.SuccessColor else AppColors.DangerColor
                                        )
                                        Text("${p.paymentMethod} • ${p.paymentDate.take(16).replace("T", " ")}", fontSize = 11.sp, color = AppColors.TextSecondary)
                                        p.notes?.let { if (it.isNotBlank()) Text(it, fontSize = 11.sp, color = AppColors.TextSecondary) }
                                    }
                                    MarinaStatusChip(
                                        text = revenueLabelShort(p.revenueType),
                                        tone = MarinaTone.Warning
                                    )
                                }
                            }
                        }
                    }

                    if (state.remaining > 0) {
                        item {
                            Text(
                                "لا يمكن إتمام الحجز قبل سداد المبلغ المتبقي",
                                color = AppColors.DangerColor, style = MaterialTheme.typography.bodySmall
                            )
                        }
                    }
                }
            }
        }
    }

    if (showAddPayment) {
        CheckoutAddPaymentDialog(
            onDismiss = { showAddPayment = false },
            onConfirm = { amount, method, revenueType, notes,
                previewDay, crossingAck ->
                viewModel.addPayment(
                    amount, method, revenueType, notes,
                    previewDay, crossingAck
                )
                showAddPayment = false
            }
        )
    }

    if (showCompleteConfirm) {
        val currentHotelDayKey = rememberHotelDayKey()
        val crossing = rememberHotelDayCrossing(currentHotelDayKey)
        val canCheckoutLive = rememberCurrentUser()
            ?.canCheckoutBookings == true
        AlertDialog(
            onDismissRequest = { showCompleteConfirm = false },
            title = { Text("تأكيد إتمام الحجز") },
            text = {
                Column {
                Text(
                    if (state.creditRefund > 0) {
                        "للنزيل رصيد دائن ${CurrencyFormatter.formatAmount(state.creditRefund)} ريال. " +
                            "سيُسلَّم له نقداً عند المغادرة ويُسجَّل حركة سالبة مرتبطة " +
                            "بالحجز تخصم من مقبوضات الصندوق فيصبح الرصيد صفراً، " +
                            "وتُحدَّث حالة الحجز إلى 'مكتمل' والغرفة إلى 'شاغرة'."
                    } else {
                        "هل أنت متأكد من إتمام هذا الحجز؟ سيتم تحديث حالة الحجز إلى 'مكتمل' وحالة الغرفة إلى 'شاغرة'."
                    }
                )
                HotelDayCrossingNotice(
                    crossing = crossing,
                    currentHotelDayKey = currentHotelDayKey
                )
                if (!canCheckoutLive) {
                    Text(
                        "سُحبت صلاحية تسجيل المغادرة — التأكيد معطّل",
                        color = AppColors.DangerColor,
                        fontWeight = FontWeight.Bold
                    )
                }
                }
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        viewModel.completeCheckout(
                            crossing.openedHotelDayKey,
                            !crossing.needsAcknowledgement(
                                currentHotelDayKey
                            )
                        )
                        showCompleteConfirm = false
                    },
                    enabled = canCheckoutLive &&
                        !crossing.needsAcknowledgement(currentHotelDayKey)
                ) {
                    Text(
                        if (state.creditRefund > 0) "إتمام والرد النقدي" else "إتمام",
                        color = AppColors.SuccessColor, fontWeight = FontWeight.Bold
                    )
                }
            },
            dismissButton = {
                TextButton(onClick = { showCompleteConfirm = false }) { Text("إلغاء") }
            }
        )
    }
}

private fun revenueLabelShort(revenueType: String): String = when (revenueType.lowercase()) {
    "room" -> "إيراد غرفة"
    "service" -> "خدمات إضافية"
    "deposit" -> "عربون"
    else -> "أخرى"
}

@Composable
private fun CheckoutDetailRow(label: String, value: String, valueColor: Color? = null) {
    Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
        Text(label, style = AppTypography.bodySmall, color = AppColors.TextSecondary)
        Text(value, style = AppTypography.bodySmall, color = valueColor ?: AppColors.TextPrimary, fontWeight = FontWeight.SemiBold)
    }
}

/** Dart `_addPayment` dialog (l.442-654): نقدي/تحويل + 4 revenue types + notes. */
@Composable
private fun CheckoutAddPaymentDialog(
    onDismiss: () -> Unit,
    onConfirm: (
        amount: Double, method: String, revenueType: String,
        notes: String?, previewHotelDayKey: String,
        crossingAcknowledged: Boolean
    ) -> Unit
) {
    val currentHotelDayKey = rememberHotelDayKey()
    val crossing = rememberHotelDayCrossing(currentHotelDayKey)
    val canCreateLive = rememberCurrentUser()
        ?.canPerform("payments", "create") == true
    var amount by remember { mutableStateOf("") }
    var amountError by remember { mutableStateOf<String?>(null) }
    var method by remember { mutableStateOf("نقدي") }
    var revenueType by remember { mutableStateOf("room") }
    var notes by remember { mutableStateOf("") }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("إضافة دفعة جديدة", style = AppTypography.titleLarge) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                MarinaOutlinedTextField(
                    value = amount,
                    onValueChange = { amount = CurrencyFormatter.normalizeAmountInput(it); amountError = null },
                    label = { Text("المبلغ *") },
                    prefix = { Text("ر.ي ") },
                    isError = amountError != null,
                    supportingText = amountError?.let { { Text(it) } },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                    singleLine = true
                )
                Text("طريقة الدفع", style = AppTypography.labelLarge)
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    listOf("نقدي" to "نقدي", "تحويل" to "تحويل بنكي").forEach { (key, label) ->
                        FilterChip(
                            selected = method == key,
                            onClick = { method = key },
                            label = { Text(label, style = MaterialTheme.typography.bodySmall) }
                        )
                    }
                }
                Text("نوع الإيراد", style = AppTypography.labelLarge)
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    listOf("room" to "إيراد غرفة", "service" to "خدمات إضافية").forEach { (key, label) ->
                        FilterChip(
                            selected = revenueType == key,
                            onClick = { revenueType = key },
                            label = { Text(label, style = MaterialTheme.typography.bodySmall) }
                        )
                    }
                }
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    listOf("deposit" to "عربون", "other" to "أخرى").forEach { (key, label) ->
                        FilterChip(
                            selected = revenueType == key,
                            onClick = { revenueType = key },
                            label = { Text(label, style = MaterialTheme.typography.bodySmall) }
                        )
                    }
                }
                HotelDayCrossingNotice(
                    crossing = crossing,
                    currentHotelDayKey = currentHotelDayKey
                )
                if (!canCreateLive) {
                    Text(
                        "سُحبت صلاحية تسجيل دفعة — التأكيد معطّل",
                        color = AppColors.DangerColor,
                        fontWeight = FontWeight.Bold
                    )
                }
                MarinaOutlinedTextField(
                    value = notes,
                    onValueChange = { notes = it },
                    label = { Text("ملاحظات") },
                    singleLine = true
                )
            }
        },
        confirmButton = {
            TextButton(
                onClick = {
                    val value = CurrencyFormatter.parseAmount(amount)
                    if (value == null || value <= 0) {
                        amountError = "أدخل مبلغاً صحيحاً أكبر من صفر (ريالات كاملة)"
                    } else {
                        onConfirm(
                            value, method, revenueType,
                            notes.ifBlank { null },
                            crossing.openedHotelDayKey,
                            !crossing.needsAcknowledgement(
                                currentHotelDayKey
                            )
                        )
                    }
                },
                enabled = canCreateLive &&
                    !crossing.needsAcknowledgement(currentHotelDayKey)
            ) { Text("حفظ", color = AppColors.SuccessColor, fontWeight = FontWeight.Bold) }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("إلغاء") }
        }
    )
}
