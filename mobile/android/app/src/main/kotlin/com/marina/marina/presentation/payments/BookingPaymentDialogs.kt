package com.marina.marina.presentation.payments

import androidx.compose.material3.MaterialTheme

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.AttachMoney
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.Discount
import androidx.compose.material.icons.filled.Info
import androidx.compose.material.icons.filled.MoneyOff
import androidx.compose.material.icons.filled.RemoveCircleOutline
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material.icons.filled.CurrencyExchange
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Checkbox
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import com.marina.marina.presentation.common.MarinaOutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.BookingNight
import com.marina.marina.domain.model.BookingPriceAdjustment
import com.marina.marina.domain.util.BookingFinancials
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.HotelDayCommitGuard
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.presentation.common.HotelDayCrossingNotice
import com.marina.marina.presentation.common.rememberCurrentUser
import com.marina.marina.presentation.common.rememberHotelDayCrossing
import com.marina.marina.presentation.common.rememberHotelDayKey
import com.marina.marina.ui.components.MarinaCard
import com.marina.marina.ui.components.MarinaCardVariant
import com.marina.marina.ui.theme.AppColors
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Date
import java.util.Locale
import java.util.TimeZone


@OptIn(ExperimentalMaterial3Api::class)

@Composable
internal fun PaymentDialog(
    request: PayDialogRequest,
    isSaving: Boolean,
    onDismiss: () -> Unit,
    onConfirm: (
        amount: Double, notes: String?,
        previewHotelDayKey: String, crossingAcknowledged: Boolean
    ) -> Unit
) {
    val currentHotelDayKey = rememberHotelDayKey()
    val crossing = rememberHotelDayCrossing(currentHotelDayKey)
    val canCreateLive = rememberCurrentUser()
        ?.canPerform("payments", "create") == true
    var amount by remember { mutableStateOf(request.presetAmount?.let { BookingFinancials.wholeAmount(it).toLong().toString() } ?: "") }
    var amountError by remember { mutableStateOf<String?>(null) }
    var notes by remember { mutableStateOf(request.presetNotes ?: "") }
    var reference by remember { mutableStateOf("") }
    var cardDigits by remember { mutableStateOf("") }
    var bank by remember { mutableStateOf("") }

    AlertDialog(
        onDismissRequest = { if (!isSaving) onDismiss() },
        title = {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(request.method.icon, null, tint = request.method.colorForTheme())
                Spacer(Modifier.width(8.dp))
                Text("دفع ${request.method.label}")
            }
        },
        text = {
            Column(
                modifier = Modifier.verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(6.dp)
            ) {
                MarinaOutlinedTextField(
                    textStyle = PaymentInputTextStyle,
                    value = amount,
                    onValueChange = { amount = CurrencyFormatter.normalizeAmountInput(it); amountError = null },
                    modifier = Modifier.fillMaxWidth(),
                    label = { Text("المبلغ*", style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.Bold) },
                    isError = amountError != null,
                    supportingText = amountError?.let { { Text(it, style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.Bold) } },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                    singleLine = true
                )
                if (request.method == PayMethodUi.CARD) {
                    MarinaOutlinedTextField(
                        textStyle = PaymentInputTextStyle,
                        value = cardDigits,
                        onValueChange = { cardDigits = CurrencyFormatter.normalizeAmountInput(it).take(4) },
                        modifier = Modifier.fillMaxWidth(),
                        label = { Text("آخر 4 أرقام من البطاقة", style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.Bold) },
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                        singleLine = true
                    )
                }
                if (request.method == PayMethodUi.TRANSFER) {
                    MarinaOutlinedTextField(
                        textStyle = PaymentInputTextStyle,
                        value = bank,
                        onValueChange = { bank = it },
                        modifier = Modifier.fillMaxWidth(),
                        label = { Text("اسم البنك", style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.Bold) },
                        singleLine = true
                    )
                }
                if (request.method == PayMethodUi.TRANSFER || request.method == PayMethodUi.CHECK) {
                    MarinaOutlinedTextField(
                        textStyle = PaymentInputTextStyle,
                        value = reference,
                        onValueChange = { reference = CurrencyFormatter.normalizeDigits(it) },
                        modifier = Modifier.fillMaxWidth(),
                        label = { Text("رقم المرجع/الشيك", style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.Bold) },
                        singleLine = true
                    )
                }
                HotelDayCrossingNotice(
                    crossing = crossing,
                    currentHotelDayKey = currentHotelDayKey
                )
                if (!canCreateLive) {
                    Text(
                        "سُحبت صلاحية تسجيل دفعة — التأكيد معطّل",
                        color = AppColors.DangerColor,
                        style = MaterialTheme.typography.bodySmall,
                        fontWeight = FontWeight.Bold
                    )
                }
                MarinaOutlinedTextField(
                    textStyle = PaymentInputTextStyle,
                    value = notes,
                    onValueChange = { notes = it },
                    modifier = Modifier.fillMaxWidth(),
                    label = { Text("ملاحظات (اختياري)", style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.Bold) },
                    minLines = 2, maxLines = 2
                )
            }
        },
        confirmButton = {
            Button(
                onClick = {
                    val parsed = CurrencyFormatter.parseAmount(amount)
                    if (parsed == null || parsed <= 0) {
                        amountError = "أدخل مبلغاً صحيحاً أكبر من صفر (ريالات كاملة)"
                        return@Button
                    }
                    onConfirm(
                        parsed, notes.ifBlank { null },
                        crossing.openedHotelDayKey,
                        !crossing.needsAcknowledgement(currentHotelDayKey)
                    )
                },
                enabled = !isSaving && canCreateLive &&
                    !crossing.needsAcknowledgement(currentHotelDayKey)
            ) {
                if (isSaving) {
                    CircularProgressIndicator(modifier = Modifier.size(20.dp), strokeWidth = 2.dp)
                } else {
                    Text("تسجيل الدفعة")
                }
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("إلغاء") }
        }
    )
}

// ---------------------------------------------------------------------------
// حوار التفاوض على سعر الغرفة — Dart `_promptNegotiatedRateIncrease`
// (l.2259-2396): معاينة لحظية بالكامل في الذاكرة (لا استدعاء ViewModel عند
// كل حرف) — نفس المعادلات الحسابية البحتة التي تُحدَّث عند كل تغيير.
// ---------------------------------------------------------------------------

private const val MAX_NEGOTIATED_PER_NIGHT_INCREASE = 5000

@Composable
internal fun NegotiatedRateDialog(
    prompt: NegotiatedRatePrompt,
    isSaving: Boolean,
    onDismiss: () -> Unit,
    onConfirm: (
        increasePerNight: Int, effectiveHotelDay: String, reason: String,
        overlapAcknowledged: Boolean, legacyAcknowledged: Boolean,
        previewHotelDayKey: String, crossingAcknowledged: Boolean
    ) -> Unit
) {
    // اليوم التفاعلي الواحد: عبور 14:01 والحوار مفتوح يُعيد
    // المعاينة ويعطّل التأكيد حتى الإقرار، بلا ضياع الإدخال.
    val currentHotelDayKey = rememberHotelDayKey()
    val crossing = rememberHotelDayCrossing(
        prompt.todayHotelDay.ifBlank { currentHotelDayKey }
    )
    val currentUser = rememberCurrentUser()
    val canRetroactive = currentUser?.canRetroactivePriceCorrection == true
    val canNegotiate = currentUser?.canDiscountPayments == true
    var increaseText by remember {
        mutableStateOf(prompt.draftIncreaseText)
    }
    // سريان التفاوض من اليوم الفندقي الحالي افتراضياً — لا من يوم
    // الدخول صامتاً؛ الرجعي اختيار صريح بمعاينة فرقه أدناه.
    // الافتراضي غير الملموس يتبع اليوم الجديد عند العبور،
    // والاختيار اليدوي لا يُستبدل صامتاً.
    var effectiveDayManual by remember {
        mutableStateOf(prompt.draftEffectiveDay.isNotBlank())
    }
    var effectiveDay by remember {
        mutableStateOf(
            prompt.draftEffectiveDay.ifBlank {
                prompt.todayHotelDay.ifBlank { currentHotelDayKey }
            }
        )
    }
    androidx.compose.runtime.LaunchedEffect(currentHotelDayKey) {
        if (!effectiveDayManual) effectiveDay = currentHotelDayKey
    }
    var showDayPicker by remember { mutableStateOf(false) }
    var reason by remember { mutableStateOf(prompt.draftReason) }
    var overlapAck by remember {
        mutableStateOf(prompt.draftOverlapAcknowledged)
    }
    var legacyAck by remember {
        mutableStateOf(prompt.draftLegacyAcknowledged)
    }

    val increase = CurrencyFormatter.parseWholeInt(increaseText)
    val errorText = when {
        increaseText.isBlank() -> null
        increase == null -> "أدخل رقماً صحيحاً"
        increase < 1 -> "أدخل زيادة أكبر من صفر"
        increase > MAX_NEGOTIATED_PER_NIGHT_INCREASE ->
            "الحد الأقصى للزيادة ${CurrencyFormatter.formatAmount(MAX_NEGOTIATED_PER_NIGHT_INCREASE.toDouble())} ريال لليلة"
        else -> null
    }
    val retroactiveChosen = HotelDayCommitGuard.isRetroactive(
        effectiveDay, currentHotelDayKey
    )
    val valid = increase != null && errorText == null &&
        reason.isNotBlank() && canNegotiate &&
        !crossing.needsAcknowledgement(currentHotelDayKey) &&
        !(retroactiveChosen && !canRetroactive) &&
        (!prompt.hasOverlappingSurcharge || overlapAck) &&
        (!prompt.hasLegacyDiscount || legacyAck)

    // معاينة لحظية بحتة بالسعر الفعلي الصافي وريالات صحيحة،
    // والرصيد بعد الدفعة موقّع: السالب رصيد دائن لا يُقصّ صفراً.
    val checkinDay = com.marina.marina.domain.util.GuestSettlementEngine
        .parseDay(prompt.checkinHotelDay)
    val effectiveLocalDay = com.marina.marina.domain.util.GuestSettlementEngine
        .parseDay(effectiveDay)
    val todayLocalDay = com.marina.marina.domain.util.GuestSettlementEngine
        .parseDay(currentHotelDayKey)
    val affectedNights = if (checkinDay != null && effectiveLocalDay != null) {
        val offset = (effectiveLocalDay.toEpochDay() - checkinDay.toEpochDay())
            .toInt()
        (prompt.nightsCount - offset).coerceIn(0, prompt.nightsCount)
    } else {
        prompt.nightsCount
    }
    val retroactiveNights = if (
        effectiveLocalDay != null && todayLocalDay != null &&
        effectiveLocalDay.isBefore(todayLocalDay)
    ) {
        minOf(
            affectedNights,
            (todayLocalDay.toEpochDay() - effectiveLocalDay.toEpochDay()).toInt()
        )
    } else {
        0
    }
    val preview = BookingFinancials.negotiatedRatePreview(
        stayTotal = prompt.stayTotal,
        nightsCount = prompt.nightsCount,
        remaining = prompt.remaining,
        amount = prompt.amount,
        increasePerNight = if (valid) increase!! else 0,
        affectedNights = affectedNights
    )
    val newNightlyRate = preview.newEffectiveRate
    val newStayTotal = preview.newStayTotal
    val remainingAfter = preview.remainingAfter

    AlertDialog(
        onDismissRequest = { if (!isSaving) onDismiss() },
        title = {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.Filled.AttachMoney, null, tint = IndigoPrimary)
                Spacer(Modifier.width(8.dp))
                Text("التفاوض على سعر الغرفة")
            }
        },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Text("أدخل قيمة الزيادة المتفق عليها لكل ليلة:")
                Spacer(Modifier.height(4.dp))
                MarinaOutlinedTextField(
                    textStyle = PaymentInputTextStyle,
                    value = increaseText,
                    onValueChange = { increaseText = CurrencyFormatter.normalizeAmountInput(it) },
                    modifier = Modifier.fillMaxWidth(),
                    label = { Text("الزيادة لكل ليلة (ريال)", style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.Bold) },
                    isError = errorText != null,
                    supportingText = errorText?.let { { Text(it, style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.Bold) } },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                    singleLine = true
                )
                Spacer(Modifier.height(8.dp))
                MarinaOutlinedTextField(
                    textStyle = PaymentInputTextStyle,
                    value = effectiveDay,
                    onValueChange = {},
                    readOnly = true,
                    modifier = Modifier.fillMaxWidth(),
                    label = {
                        Text(
                            "اعتباراً من أي يوم فندقي؟",
                            style = MaterialTheme.typography.bodySmall,
                            fontWeight = FontWeight.Bold
                        )
                    },
                    supportingText = {
                        Text(
                            "الافتراضي اليوم الفندقي الحالي (يبدأ 14:01 عدن)",
                            style = MaterialTheme.typography.bodySmall
                        )
                    },
                    trailingIcon = {
                        TextButton(onClick = { showDayPicker = true }) {
                            Text("اختيار")
                        }
                    },
                    singleLine = true
                )
                if (valid) {
                    Spacer(Modifier.height(6.dp))
                    Text("سعر الليلة الفعلي الحالي: ${CurrencyFormatter.formatAmount(prompt.effectiveNightlyRate)}")
                    Text("الزيادة: ${CurrencyFormatter.formatAmount(increase!!.toDouble())}")
                    Text(
                        "السعر الجديد لليلة: ${CurrencyFormatter.formatAmount(newNightlyRate)}",
                        fontWeight = FontWeight.Bold, color = IndigoPrimary
                    )
                    Text("عدد الليالي: ${prompt.nightsCount}")
                    Text("ليالٍ تتأثر بالزيادة من $effectiveDay: $affectedNights")
                    if (retroactiveNights > 0) {
                        Text(
                            "تحذير أثر رجعي: $retroactiveNights ليلة ماضية " +
                                "ستزيد بمجموع " +
                                CurrencyFormatter.formatAmount(
                                    (increase * retroactiveNights).toDouble()
                                ) + " ريال",
                            fontWeight = FontWeight.Bold,
                            color = AppColors.DangerActionColor
                        )
                    }
                    Text(
                        "إجمالي الإقامة بعد التعديل: ${CurrencyFormatter.formatAmount(newStayTotal)}",
                        fontWeight = FontWeight.Bold
                    )
                    if (remainingAfter < 0) {
                        Text(
                            "رصيد دائن للنزيل بعد هذه الدفعة: " +
                                CurrencyFormatter.formatAmount(-remainingAfter),
                            fontWeight = FontWeight.Bold, color = GreenPrimary
                        )
                    } else {
                        Text("المتبقي بعد هذه الدفعة: ${CurrencyFormatter.formatAmount(remainingAfter)}")
                    }
                    Spacer(Modifier.height(8.dp))
                    Text(
                        "التعديل مالي فقط — لا يتغير تاريخ المغادرة ولا عدد الليالي",
                        color = AppColors.TextSecondary, style = MaterialTheme.typography.bodySmall
                    )
                }
                Spacer(Modifier.height(8.dp))
                HotelDayCrossingNotice(
                    crossing = crossing,
                    currentHotelDayKey = currentHotelDayKey,
                    retroactiveWarning = retroactiveChosen &&
                        effectiveDayManual,
                    canAcknowledgeRetroactive = canRetroactive
                )
                if (!canNegotiate) {
                    Text(
                        "سُحبت صلاحية التفاوض على السعر — التأكيد معطّل",
                        color = AppColors.DangerActionColor,
                        style = MaterialTheme.typography.bodySmall,
                        fontWeight = FontWeight.Bold
                    )
                }
                MarinaOutlinedTextField(
                    textStyle = PaymentInputTextStyle,
                    value = reason,
                    onValueChange = { reason = it },
                    modifier = Modifier.fillMaxWidth(),
                    label = { Text("سبب التفاوض (إلزامي)") },
                    singleLine = true
                )
                if (prompt.hasOverlappingSurcharge) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Checkbox(
                            checked = overlapAck,
                            onCheckedChange = { overlapAck = it }
                        )
                        Text(
                            "أقرّ جمع هذه الزيادة مع فترات متداخلة قائمة " +
                                "كما في المعاينة",
                            style = MaterialTheme.typography.bodySmall
                        )
                    }
                }
                if (prompt.hasLegacyDiscount) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Checkbox(
                            checked = legacyAck,
                            onCheckedChange = { legacyAck = it }
                        )
                        Text(
                            "أقرّ أن الخصم الإرثي القائم يبقى محسوباً " +
                                "ولا يُستبدل بهذه الزيادة",
                            style = MaterialTheme.typography.bodySmall
                        )
                    }
                }
            }
        },
        confirmButton = {
            Button(
                onClick = {
                    if (valid) onConfirm(
                        increase!!, effectiveDay, reason.trim(),
                        overlapAck, legacyAck,
                        crossing.openedHotelDayKey,
                        !crossing.needsAcknowledgement(currentHotelDayKey)
                    )
                },
                enabled = valid && !isSaving,
                colors = ButtonDefaults.buttonColors(containerColor = IndigoPrimary, contentColor = Color.White)
            ) {
                Icon(Icons.Filled.CheckCircle, null)
                Spacer(Modifier.width(4.dp))
                Text("اعتماد السعر الجديد والدفع")
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss, enabled = !isSaving) {
                Text("إلغاء")
            }
        }
    )
    if (showDayPicker) {
        com.marina.marina.presentation.guests.GuestDatePickerDialog(
            initialDateOnly = effectiveDay,
            onDismiss = { showDayPicker = false },
            onPicked = { picked ->
                effectiveDay = picked
                effectiveDayManual = true
                showDayPicker = false
            }
        )
    }
}

/** إيصال نجاح الدفعة — Dart `_showReceiptDialog` (l.1832-1864). */
@Composable
internal fun ReceiptDialog(
    receipt: PaymentReceiptUi,
    onDismiss: () -> Unit,
    onPrint: () -> Unit,
    onShare: () -> Unit
) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("تم تسجيل الدفعة بنجاح") },
        text = {
            Column(horizontalAlignment = Alignment.CenterHorizontally) {
                Icon(Icons.Filled.CheckCircle, null, modifier = Modifier.size(64.dp), tint = GreenPrimary)
                Spacer(Modifier.height(16.dp))
                Text("المبلغ: ${CurrencyFormatter.formatAmount(BookingFinancials.wholeAmount(receipt.amount))}")
                Text("طريقة الدفع: ${receipt.methodLabel}")
                if (receipt.remaining < 0) {
                    Text(
                        "رصيد دائن للنزيل: ${CurrencyFormatter.formatAmount(-receipt.remaining)}",
                        fontWeight = FontWeight.Bold, color = GreenPrimary
                    )
                } else {
                    Text("المتبقي: ${CurrencyFormatter.formatAmount(receipt.remaining)}")
                }
            }
        },
        confirmButton = {
            // طباعة فعلية عبر PrintManager، والمشاركة خيار مستقل باسمه.
            Button(onClick = onPrint) { Text("طباعة إيصال") }
        },
        dismissButton = {
            Row {
                TextButton(onClick = onShare) { Text("مشاركة PDF") }
                TextButton(onClick = onDismiss) { Text("إغلاق") }
            }
        }
    )
}

// ---------------------------------------------------------------------------
// حوار تأكيد المغادرة — Dart `_showCheckoutConfirmation` (l.1936-2039)
// ---------------------------------------------------------------------------

/** مغادرة فعلية لم تحدث بعد تُرفض — لا تُقصّ صامتاً إلى الآن. */
internal fun isFutureCheckoutMillis(selectedMillis: Long, nowMillis: Long): Boolean =
    selectedMillis > nowMillis

/**
 * مستحق حوار المغادرة عند اختيار مغادرة أبكر من الليالي المعروضة:
 * جمع أسعار الليالي الباقية فعلاً ليلةً ليلة من الدفتر/التعديلات
 * ([BookingFinancials.nightRateAtIndex]) لا نسبة تناسبية من الإجمالي
 * — ليلتان 20,000 ثم 10,000 ومدفوع 25,000 ومغادرة بعد الأولى:
 * المستحق 20,000 والرد 5,000، لا مستحق تناسبي 15,000 ورد 10,000.
 * الخصم الكلي يتجمد كاملاً كما في المغادرة المبكرة
 * ([BookingFinancials.earlyCheckout]) بحدّ ريال لكل ليلة موجبة.
 * بلا تقصير لليالي يبقى مستحق الملخص نفسه حرفياً.
 */
internal fun checkoutDialogEffectiveDue(
    booking: Booking?,
    roomPrice: Double,
    nights: List<BookingNight>,
    adjustments: List<BookingPriceAdjustment>,
    summaryTotalAmount: Double,
    baseNights: Int,
    selectedNights: Int?
): Double {
    val summaryWhole = BookingFinancials.wholeAmount(summaryTotalAmount)
    if (booking == null || selectedNights == null ||
        selectedNights >= baseNights
    ) {
        return summaryWhole
    }
    val rates = (0 until selectedNights.coerceAtLeast(0)).map { index ->
        BookingFinancials.nightRateAtIndex(
            booking, roomPrice, nights, index, adjustments
        )
    }
    val gross = BookingFinancials.wholeAmount(rates.sum())
    val frozenTotalDiscount =
        if (booking.discount > 0 && booking.discountType == "total") {
            BookingFinancials.wholeAmount(booking.discount)
                .coerceAtLeast(0.0)
        } else {
            0.0
        }
    if (frozenTotalDiscount <= 0) return gross
    return BookingFinancials.wholeAmount(
        (gross - frozenTotalDiscount).coerceIn(
            BookingFinancials.minNetTotal(rates).coerceAtMost(gross),
            gross
        )
    )
}

@Composable
internal fun CheckoutConfirmDialog(
    state: BookingPaymentUiState,
    onDismiss: () -> Unit,
    onConfirm: (String, Boolean, Long) -> Unit
) {
    val currentHotelDayKey = rememberHotelDayKey()
    val crossing = rememberHotelDayCrossing(currentHotelDayKey)
    val context = LocalContext.current
    val hotelTimeZone = remember { TimeZone.getTimeZone(HotelTimeEngine.zone) }
    val checkinMillis = remember(state.booking?.checkinDate) {
        state.booking?.checkinDate?.let { HotelTimeEngine.parseDate(it) }
    }
    var selectedCheckoutMillis by remember { mutableStateOf(System.currentTimeMillis()) }
    val checkoutTimeDisplay = HotelTimeEngine.formatDisplay(selectedCheckoutMillis)
    val selectedHotelDayKey = HotelTimeEngine.hotelDayKey(selectedCheckoutMillis)
    val selectedNights = checkinMillis?.let {
        BookingFinancials.billableNightCount(
            it, maxOf(selectedCheckoutMillis, it + 60_000L), state.nights
        )
    }
    val canCheckoutLive = rememberCurrentUser()
        ?.canCheckoutBookings == true
    val summary = state.summary ?: return
    val baseNights = summary.nightsCount.coerceAtLeast(1)
    // جمع أسعار الليالي الباقية فعلاً لا نسبة تناسبية من الإجمالي:
    // أسعار الليالي متفاوتة، والتناسب يخترع رداً/متبقياً وهمياً.
    val effectiveDue = checkoutDialogEffectiveDue(
        booking = state.booking,
        roomPrice = state.roomPrice,
        nights = state.nights,
        adjustments = state.adjustments,
        summaryTotalAmount = summary.totalAmount,
        baseNights = baseNights,
        selectedNights = selectedNights
    )
    val isFutureCheckout = isFutureCheckoutMillis(
        selectedCheckoutMillis, System.currentTimeMillis()
    )
    val paidWhole = BookingFinancials.wholeAmount(summary.paidAmount)
    // متبقي الملخص نفسه: يشمل الخصم الكلي والليلي والزيادة والصفر
    // الحقيقي — لا مجموع دفتر خام يتجاهل الخصم الكلي فيحذّر خطأً.
    val effectiveRemaining = (effectiveDue - paidWhole).coerceAtLeast(0.0)
    val hasRemaining = effectiveRemaining > 0
    // قرار المالك: الرصيد الدائن يُرد نقداً عند المغادرة بتأكيد صريح.
    val creditRefund = (paidWhole - effectiveDue).coerceAtLeast(0.0)

    AlertDialog(
        onDismissRequest = onDismiss,
        title = {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(
                    if (hasRemaining) Icons.Filled.Warning else Icons.Filled.CheckCircle,
                    null,
                    tint = if (hasRemaining) RedPrimary else GreenPrimary
                )
                Spacer(Modifier.width(8.dp))
                Text(
                    if (hasRemaining) "تحذير!" else "تأكيد المغادرة",
                    color = if (hasRemaining) RedPrimary else AppColors.TextPrimary
                )
            }
        },
        text = {
            Column {
                if (hasRemaining) {
                    MarinaCard(
                        modifier = Modifier.fillMaxWidth(),
                        variant = MarinaCardVariant.Cell,
                        containerColor = Red50,
                        borderColor = Red200
                    ) {
                        Column(modifier = Modifier.padding(12.dp)) {
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                Icon(Icons.Filled.MoneyOff, null, tint = RedPrimary)
                                Spacer(Modifier.width(8.dp))
                                Text(
                                    "المبلغ المتبقي: ${CurrencyFormatter.formatAmount(effectiveRemaining)}",
                                    fontWeight = FontWeight.Bold, color = RedPrimary, style = MaterialTheme.typography.bodyLarge
                                )
                            }
                            Spacer(Modifier.height(12.dp))
                            Text(
                                "⚠️ سيتم خصم المبلغ من راتبكم",
                                fontWeight = FontWeight.Bold, color = RedPrimary, style = MaterialTheme.typography.bodyMedium
                            )
                        }
                    }
                    Spacer(Modifier.height(16.dp))
                }
                if (creditRefund > 0) {
                    MarinaCard(
                        modifier = Modifier.fillMaxWidth(),
                        variant = MarinaCardVariant.Cell,
                        containerColor = Green50,
                        borderColor = Green300
                    ) {
                        Column(modifier = Modifier.padding(12.dp)) {
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                Icon(Icons.Filled.MoneyOff, null, tint = GreenPrimary)
                                Spacer(Modifier.width(8.dp))
                                Text(
                                    "رصيد دائن يُرد نقداً: " +
                                        CurrencyFormatter.formatAmount(creditRefund),
                                    fontWeight = FontWeight.Bold,
                                    color = GreenPrimary, style = MaterialTheme.typography.bodyLarge
                                )
                            }
                            Spacer(Modifier.height(8.dp))
                            Text(
                                "سيُسلَّم المبلغ للنزيل نقداً ويُسجَّل حركة سالبة " +
                                    "مرتبطة بالحجز تخصم من مقبوضات الصندوق، " +
                                    "فيصبح الرصيد صفراً.",
                                fontSize = 13.sp
                            )
                        }
                    }
                    Spacer(Modifier.height(16.dp))
                }
                MarinaCard(
                    modifier = Modifier.fillMaxWidth(),
                    variant = MarinaCardVariant.Cell,
                    containerColor = AppColors.SurfaceColor
                ) {
                    Column(
                        modifier = Modifier.padding(12.dp),
                        verticalArrangement = Arrangement.spacedBy(4.dp)
                    ) {
                        Text(
                            "تاريخ ووقت المغادرة: $checkoutTimeDisplay",
                            fontWeight = FontWeight.SemiBold,
                            color = AppColors.TextPrimary,
                            style = MaterialTheme.typography.bodyMedium
                        )
                        Text(
                            buildString {
                                append("اليوم الفندقي: ")
                                append(selectedHotelDayKey)
                                if (selectedNights != null) {
                                    append(" • ")
                                    append(selectedNights)
                                    append(" ليلة")
                                }
                            },
                            color = AppColors.TextSecondary,
                            style = MaterialTheme.typography.bodySmall
                        )
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.spacedBy(8.dp)
                        ) {
                            TextButton(
                                onClick = {
                                    val cal = Calendar.getInstance(hotelTimeZone).apply {
                                        timeInMillis = selectedCheckoutMillis
                                    }
                                    android.app.DatePickerDialog(
                                        context,
                                        { _, year, month, dayOfMonth ->
                                            val updated = Calendar.getInstance(hotelTimeZone).apply {
                                                timeInMillis = selectedCheckoutMillis
                                                set(Calendar.YEAR, year)
                                                set(Calendar.MONTH, month)
                                                set(Calendar.DAY_OF_MONTH, dayOfMonth)
                                            }.timeInMillis
                                            selectedCheckoutMillis = checkinMillis?.let {
                                                maxOf(updated, it + 60_000L)
                                            } ?: updated
                                        },
                                        cal.get(Calendar.YEAR),
                                        cal.get(Calendar.MONTH),
                                        cal.get(Calendar.DAY_OF_MONTH)
                                    ).show()
                                }
                            ) { Text("تغيير التاريخ") }
                            TextButton(
                                onClick = {
                                    val cal = Calendar.getInstance(hotelTimeZone).apply {
                                        timeInMillis = selectedCheckoutMillis
                                    }
                                    android.app.TimePickerDialog(
                                        context,
                                        { _, hourOfDay, minute ->
                                            val updated = Calendar.getInstance(hotelTimeZone).apply {
                                                timeInMillis = selectedCheckoutMillis
                                                set(Calendar.HOUR_OF_DAY, hourOfDay)
                                                set(Calendar.MINUTE, minute)
                                                set(Calendar.SECOND, 0)
                                                set(Calendar.MILLISECOND, 0)
                                            }.timeInMillis
                                            selectedCheckoutMillis = checkinMillis?.let {
                                                maxOf(updated, it + 60_000L)
                                            } ?: updated
                                        },
                                        cal.get(Calendar.HOUR_OF_DAY),
                                        cal.get(Calendar.MINUTE),
                                        false
                                    ).show()
                                }
                            ) { Text("تغيير الساعة") }
                        }
                        TextButton(
                            onClick = {
                                val beforeHotelDay = Calendar.getInstance(hotelTimeZone).apply {
                                    timeInMillis = selectedCheckoutMillis
                                    set(Calendar.HOUR_OF_DAY, 14)
                                    set(Calendar.MINUTE, 0)
                                    set(Calendar.SECOND, 0)
                                    set(Calendar.MILLISECOND, 0)
                                }.timeInMillis
                                selectedCheckoutMillis = checkinMillis?.let {
                                    maxOf(beforeHotelDay, it + 60_000L)
                                } ?: beforeHotelDay
                            }
                        ) {
                            Text("اختيار 14:00 — قبل بداية اليوم الفندقي 14:01")
                        }
                    }
                }
                Spacer(Modifier.height(12.dp))
                Text("هل تريد تسجيل مغادرة العميل وتحرير الغرفة؟")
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
                if (isFutureCheckout) {
                    Text(
                        "لا يمكن تسجيل مغادرة بتاريخ مستقبلي — " +
                            "اختر وقت المغادرة الفعلي",
                        color = AppColors.DangerColor,
                        fontWeight = FontWeight.Bold
                    )
                }
            }
        },
        confirmButton = {
            Button(
                onClick = {
                    onConfirm(
                        crossing.openedHotelDayKey,
                        !crossing.needsAcknowledgement(currentHotelDayKey),
                        selectedCheckoutMillis
                    )
                },
                enabled = canCheckoutLive && !isFutureCheckout &&
                    !crossing.needsAcknowledgement(currentHotelDayKey),
                colors = ButtonDefaults.buttonColors(
                    containerColor = if (hasRemaining) AppColors.DangerActionColor else AppColors.SuccessActionColor,
                    contentColor = Color.White
                )
            ) {
                Text(
                    when {
                        hasRemaining -> "متابعة رغم ذلك"
                        creditRefund > 0 -> "تأكيد المغادرة والرد النقدي"
                        else -> "تأكيد المغادرة"
                    }
                )
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("إلغاء") }
        }
    )
}

// ---------------------------------------------------------------------------
// حوار المغادرة المبكرة — Dart `_showEarlyCheckoutDialog` (l.2041-2232)
// ---------------------------------------------------------------------------

@Composable
internal fun EarlyCheckoutDialog(
    state: BookingPaymentUiState,
    onDismiss: () -> Unit,
    onConfirmRefund: (
        refund: Double, unused: Int, actual: Int,
        previewHotelDayKey: String, crossingAcknowledged: Boolean
    ) -> Unit,
    onCheckoutOnly: (String, Boolean) -> Unit
) {
    val currentHotelDayKey = rememberHotelDayKey()
    val crossing = rememberHotelDayCrossing(currentHotelDayKey)
    val canCheckoutLive = rememberCurrentUser()
        ?.canCheckoutBookings == true
    val booking = state.booking ?: return
    val summary = state.summary ?: return
    val early = BookingFinancials.earlyCheckout(
        booking, state.roomPrice, summary.paidAmount, state.nights,
        adjustments = state.adjustments
    ) ?: return
    val dateFmt = remember {
        SimpleDateFormat("dd/MM/yyyy", Locale.US).apply {
            timeZone = java.util.TimeZone.getTimeZone(HotelTimeEngine.zone)
        }
    }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.Filled.CurrencyExchange, null, tint = Amber700)
                Spacer(Modifier.width(8.dp))
                Text("مغادرة مبكرة — حساب المردود")
            }
        },
        text = {
            Column(modifier = Modifier.verticalScroll(rememberScrollState())) {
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
                RefundInfoRow("الوصول", dateFmt.format(Date(HotelTimeEngine.parseDate(booking.checkinDate) ?: 0L)))
                HotelTimeEngine.parseDate(booking.checkoutDate)?.let {
                    RefundInfoRow("المغادرة المخططة", dateFmt.format(Date(it)))
                }
                RefundInfoRow("تاريخ المغادرة الفعلي", dateFmt.format(Date(System.currentTimeMillis())))
                HorizontalDivider(modifier = Modifier.padding(vertical = 8.dp))
                RefundInfoRow("الليالي المدفوعة", "${early.plannedNights} ليلة")
                RefundInfoRow("الليالي المستخدمة", "${early.actualNights} ليلة")
                RefundInfoRow("الليالي غير المستخدمة", "${early.unusedNights} ليلة", Orange700)
                HorizontalDivider(modifier = Modifier.padding(vertical = 8.dp))
                RefundInfoRow("إجمالي المدفوع", CurrencyFormatter.formatAmount(summary.paidAmount))
                RefundInfoRow("تكلفة الليالي المستخدمة", CurrencyFormatter.formatAmount(early.actualNightsCost))
                if (early.refundAmount > 0) {
                    Spacer(Modifier.height(12.dp))
                    MarinaCard(
                        modifier = Modifier.fillMaxWidth(),
                        variant = MarinaCardVariant.Cell,
                        containerColor = Green50,
                        borderColor = Green300
                    ) {
                        Row(
                            modifier = Modifier.padding(12.dp),
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            Icon(Icons.Filled.MoneyOff, null, tint = GreenPrimary)
                            Spacer(Modifier.width(8.dp))
                            Text(
                                "المبلغ المردود: ${CurrencyFormatter.formatAmount(BookingFinancials.wholeAmount(early.refundAmount))}",
                                fontWeight = FontWeight.Bold, color = GreenPrimary, style = MaterialTheme.typography.bodyLarge
                            )
                        }
                    }
                } else {
                    Spacer(Modifier.height(12.dp))
                    MarinaCard(
                        modifier = Modifier.fillMaxWidth(),
                        variant = MarinaCardVariant.Cell,
                        containerColor = Orange50,
                        borderColor = Orange300
                    ) {
                        Text(
                            "لا يوجد مردود — المدفوع يساوي تكلفة الليالي المستخدمة",
                            fontWeight = FontWeight.Bold, color = OrangePrimary, fontSize = 13.sp,
                            modifier = Modifier.padding(12.dp)
                        )
                    }
                }
            }
        },
        confirmButton = {
            if (early.refundAmount > 0) {
                Button(
                    onClick = {
                        onConfirmRefund(
                            BookingFinancials.wholeAmount(early.refundAmount),
                            early.unusedNights,
                            early.actualNights,
                            crossing.openedHotelDayKey,
                            !crossing.needsAcknowledgement(
                                currentHotelDayKey
                            )
                        )
                    },
                    enabled = canCheckoutLive &&
                        !crossing.needsAcknowledgement(currentHotelDayKey),
                    colors = ButtonDefaults.buttonColors(containerColor = AppColors.SuccessActionColor, contentColor = Color.White)
                ) {
                    Icon(Icons.Filled.CheckCircle, null, modifier = Modifier.size(18.dp))
                    Spacer(Modifier.width(4.dp))
                    Text("تأكيد المغادرة والمردود")
                }
            } else {
                Button(
                    onClick = {
                        onCheckoutOnly(
                            crossing.openedHotelDayKey,
                            !crossing.needsAcknowledgement(
                                currentHotelDayKey
                            )
                        )
                    },
                    enabled = canCheckoutLive &&
                        !crossing.needsAcknowledgement(currentHotelDayKey),
                    colors = ButtonDefaults.buttonColors(containerColor = AppColors.WarningActionColor, contentColor = Color.White)
                ) {
                    Icon(Icons.Filled.CheckCircle, null, modifier = Modifier.size(18.dp))
                    Spacer(Modifier.width(4.dp))
                    Text("تأكيد المغادرة فقط")
                }
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("إلغاء") }
        }
    )
}

@Composable
internal fun RefundInfoRow(label: String, value: String, valueColor: Color? = null) {
    Row(
        modifier = Modifier.fillMaxWidth().padding(vertical = 3.dp),
        horizontalArrangement = Arrangement.SpaceBetween
    ) {
        Text(label, color = Grey600, fontSize = 13.sp)
        Text(value, fontWeight = FontWeight.Bold, fontSize = 13.sp, color = valueColor ?: AppColors.TextPrimary)
    }
}

// ---------------------------------------------------------------------------
// حوار إلغاء دفعة اليوم الفندقي — Dart l.2800-2965
// ---------------------------------------------------------------------------

@Composable
internal fun CancelTodayDialog(
    state: BookingPaymentUiState,
    onDismiss: () -> Unit,
    onConfirm: (String, Boolean) -> Unit
) {
    // اليوم تفاعلي: بعد العبور تُعاد قائمة «اليوم» لليوم الجديد
    // ولا تُلغى دفعات الأمس بمعاينة قديمة.
    val hotelDay = rememberHotelDayKey()
    val crossing = rememberHotelDayCrossing(hotelDay)
    val canVoidLive = rememberCurrentUser()?.canVoidPayments == true
    // بمفتاح اليوم الفندقي المحلول لا ببادئة التاريخ التقويمي.
    val todays = BookingFinancials.paymentsForHotelDay(state.payments, hotelDay)
        .filter { it.amount > 0 }

    if (todays.isEmpty()) {
        AlertDialog(
            onDismissRequest = onDismiss,
            title = {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Icon(Icons.Filled.Info, null, tint = BluePrimary)
                    Spacer(Modifier.width(8.dp))
                    Text("لا توجد دفعات اليوم")
                }
            },
            text = { Text("لا توجد مدفوعات مسجلة في اليوم الفندقي الحالي لإلغائها.") },
            confirmButton = {
                TextButton(onClick = onDismiss) { Text("إغلاق") }
            }
        )
        return
    }

    val todayTotal = BookingFinancials.wholeAmount(todays.sumOf { BookingFinancials.wholeAmount(it.amount) })
    AlertDialog(
        onDismissRequest = onDismiss,
        title = {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.Filled.RemoveCircleOutline, null, tint = RedPrimary)
                Spacer(Modifier.width(8.dp))
                Text("إلغاء دفعة اليوم الفندقي")
            }
        },
        text = {
            Column(modifier = Modifier.verticalScroll(rememberScrollState())) {
                MarinaCard(
                    modifier = Modifier.fillMaxWidth(),
                    variant = MarinaCardVariant.Cell,
                    containerColor = Red50,
                    borderColor = Red200
                ) {
                    Column(modifier = Modifier.padding(12.dp)) {
                        Text("اليوم الفندقي: $hotelDay", fontWeight = FontWeight.Bold, fontSize = 13.sp)
                        Spacer(Modifier.height(8.dp))
                        Text("عدد المدفوعات المراد إلغاؤها: ${todays.size}", fontSize = 13.sp)
                        Spacer(Modifier.height(4.dp))
                        Text(
                            "إجمالي المبلغ المراد إلغاؤه: ${CurrencyFormatter.formatAmount(todayTotal)}",
                            fontWeight = FontWeight.Bold, style = MaterialTheme.typography.bodyMedium, color = RedPrimary
                        )
                    }
                }
                Spacer(Modifier.height(12.dp))
                Text(
                    "⚠️ سيتم حذف دفعات اليوم الفندقي فقط. سجل خروج النزيل منفصل عبر زر \"تسجيل المغادرة\".",
                    style = MaterialTheme.typography.bodySmall, color = Grey600
                )
                Spacer(Modifier.height(12.dp))
                Text("تفاصيل المدفوعات المراد إلغاؤها:", fontWeight = FontWeight.Bold, style = MaterialTheme.typography.bodySmall)
                Spacer(Modifier.height(8.dp))
                HotelDayCrossingNotice(
                    crossing = crossing,
                    currentHotelDayKey = hotelDay
                )
                if (!canVoidLive) {
                    Text(
                        "سُحبت صلاحية إلغاء الدفعات — التأكيد معطّل",
                        color = AppColors.DangerColor,
                        fontWeight = FontWeight.Bold
                    )
                }
                todays.forEach { p ->
                    Row(
                        modifier = Modifier.fillMaxWidth().padding(vertical = 2.dp),
                        horizontalArrangement = Arrangement.SpaceBetween
                    ) {
                        Text(
                            p.notes ?: p.paymentMethod,
                            fontSize = 11.sp,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.weight(1f)
                        )
                        Text(
                            CurrencyFormatter.formatAmount(BookingFinancials.wholeAmount(p.amount)),
                            fontWeight = FontWeight.Bold, style = MaterialTheme.typography.labelSmall, color = RedPrimary
                        )
                    }
                }
            }
        },
        confirmButton = {
            Button(
                onClick = {
                    onConfirm(
                        crossing.openedHotelDayKey,
                        !crossing.needsAcknowledgement(hotelDay)
                    )
                },
                enabled = canVoidLive &&
                    !crossing.needsAcknowledgement(hotelDay),
                colors = ButtonDefaults.buttonColors(containerColor = AppColors.DangerActionColor, contentColor = Color.White)
            ) {
                Icon(Icons.Filled.CheckCircle, null, modifier = Modifier.size(18.dp))
                Spacer(Modifier.width(4.dp))
                Text("تأكيد إلغاء الدفعات")
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("إلغاء") }
        }
    )
}

// ---------------------------------------------------------------------------
// حوار الخصم (صلاحية payments.discount أو المدير) — Dart `_showDiscountAmountDialog` (l.2521-2695)
// ---------------------------------------------------------------------------

@Composable
internal fun DiscountDialog(
    state: BookingPaymentUiState,
    onDismiss: () -> Unit,
    onApply: (
        amount: Double, reason: String,
        overlapAcknowledged: Boolean, legacyAcknowledged: Boolean,
        previewHotelDayKey: String, crossingAcknowledged: Boolean
    ) -> Unit
) {
    val currentHotelDayKey = rememberHotelDayKey()
    val crossing = rememberHotelDayCrossing(currentHotelDayKey)
    val canDiscount = rememberCurrentUser()?.canDiscountPayments == true
    val booking = state.booking ?: return
    val summary = state.summary ?: return
    var amountText by remember { mutableStateOf("") }
    var reason by remember { mutableStateOf("") }
    var overlapAck by remember { mutableStateOf(false) }
    var legacyAck by remember { mutableStateOf(false) }
    val hasOverlappingDiscount =
        com.marina.marina.domain.util.GuestSettlementEngine
            .overlaps(state.adjustments).isNotEmpty()
    // لا كسور: 100.5 (أو ١٠٠٫٥) تُرفض صراحة لا تُقتطع إلى 100 بصمت،
    // والمشوّه يُرفض بنفس الرسالة بدل أن يصبح صفراً.
    val parsedAmount = CurrencyFormatter.parseWholeAmount(amountText)
    val hasFraction = amountText.isNotBlank() && parsedAmount == null
    // قاعدة «لا ليالٍ مجانية»: سقف الخصم الإضافي يبقي ريالاً واحداً
    // على الأقل لكل ليلة؛ فوقه خطأ فوري وزر معطّل (وViewModel يرفض
    // دفاعياً أيضاً إن وصلته قيمة فوق السقف).
    val maxDiscount = BookingFinancials.maxAdditionalAdminDiscount(summary, state.nights)
    val exceedsCap = parsedAmount != null &&
        BookingFinancials.isWholeAmount(parsedAmount) && parsedAmount > maxDiscount

    AlertDialog(
        onDismissRequest = onDismiss,
        title = {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.Filled.Discount, null, tint = GreenPrimary)
                Spacer(Modifier.width(8.dp))
                Text("خصم مبلغ من الليالي الفعلية")
            }
        },
        text = {
            Column(modifier = Modifier.verticalScroll(rememberScrollState())) {
                Text(
                    "النزيل: ${booking.guestName} (غرفة ${booking.roomNumber})",
                    fontWeight = FontWeight.Bold
                )
                Spacer(Modifier.height(8.dp))
                DialogInfoRow("إجمالي الفاتورة", CurrencyFormatter.formatAmount(summary.totalAmount))
                DialogInfoRow("المدفوع", CurrencyFormatter.formatAmount(summary.paidAmount))
                DialogInfoRow("المتبقي", CurrencyFormatter.formatAmount(summary.displayRemainingAmount))
                if (summary.creditAmount > 0) {
                    DialogInfoRow("رصيد دائن للنزيل", CurrencyFormatter.formatAmount(summary.creditAmount))
                }
                if (booking.discount > 0) {
                    DialogInfoRow("خصم حالي", CurrencyFormatter.formatAmount(BookingFinancials.wholeAmount(booking.discount)))
                }
                DialogInfoRow(
                    "أقصى خصم (لا ليالٍ مجانية)",
                    CurrencyFormatter.formatAmount(maxDiscount)
                )
                HorizontalDivider(modifier = Modifier.padding(vertical = 6.dp))
                Text("مبلغ الخصم الجديد:", style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.Bold)
                Spacer(Modifier.height(4.dp))
                MarinaOutlinedTextField(
                    textStyle = PaymentInputTextStyle,
                    value = amountText,
                    onValueChange = { amountText = CurrencyFormatter.normalizeAmountInput(it) },
                    modifier = Modifier.fillMaxWidth(),
                    placeholder = { Text("0", style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.Bold) },
                    suffix = { Text("ريال", style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.Bold) },
                    leadingIcon = { Icon(Icons.Filled.AttachMoney, null, modifier = Modifier.size(18.dp)) },
                    isError = hasFraction || exceedsCap,
                    supportingText = when {
                        hasFraction -> {
                            { Text("مبلغ الخصم يجب أن يكون بدون كسور", style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.Bold) }
                        }
                        exceedsCap -> {
                            {
                                Text(
                                    "لا ليالٍ مجانية: أقصى خصم ${CurrencyFormatter.formatAmount(maxDiscount)} ريال (ريال واحد على الأقل لكل ليلة)",
                                    style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.Bold
                                )
                            }
                        }
                        else -> null
                    },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                    singleLine = true
                )
                Spacer(Modifier.height(8.dp))
                MarinaOutlinedTextField(
                    textStyle = PaymentInputTextStyle,
                    value = reason,
                    onValueChange = { reason = it },
                    modifier = Modifier.fillMaxWidth(),
                    label = { Text("سبب الخصم (إلزامي)") },
                    singleLine = true
                )
                if (parsedAmount != null && parsedAmount > 0) {
                    Spacer(Modifier.height(8.dp))
                    // معاينة قبل الحفظ على أفق الليالي المنقضية نفسه.
                    DialogInfoRow(
                        "المستحق قبل الخصم",
                        CurrencyFormatter.formatAmount(summary.totalAmount)
                    )
                    DialogInfoRow(
                        "المستحق بعد الخصم",
                        CurrencyFormatter.formatAmount(
                            (summary.totalAmount - parsedAmount)
                                .coerceAtLeast(0.0)
                        )
                    )
                    DialogInfoRow(
                        "المتبقي بعد الخصم",
                        CurrencyFormatter.formatAmount(
                            (summary.remainingAmount - parsedAmount)
                                .coerceAtLeast(0.0)
                        )
                    )
                    if (summary.excessDiscountAmount > 0) {
                        DialogInfoRow(
                            "فائض خصم قائم محفوظ",
                            CurrencyFormatter.formatAmount(
                                summary.excessDiscountAmount
                            )
                        )
                    }
                }
                if (hasOverlappingDiscount) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Checkbox(
                            checked = overlapAck,
                            onCheckedChange = { overlapAck = it }
                        )
                        Text(
                            "أقرّ جمع هذا الخصم مع فترات متداخلة قائمة",
                            style = MaterialTheme.typography.bodySmall
                        )
                    }
                }
                if (booking.discount > 0) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Checkbox(
                            checked = legacyAck,
                            onCheckedChange = { legacyAck = it }
                        )
                        Text(
                            "أقرّ أن الخصم الإرثي القائم يبقى محسوباً " +
                                "ولا يُستبدل ولا يُحوَّل صامتاً",
                            style = MaterialTheme.typography.bodySmall
                        )
                    }
                }
                HotelDayCrossingNotice(
                    crossing = crossing,
                    currentHotelDayKey = currentHotelDayKey
                )
                if (!canDiscount) {
                    Text(
                        "سُحبت صلاحية الخصم — التأكيد معطّل",
                        color = AppColors.DangerActionColor,
                        style = MaterialTheme.typography.bodySmall,
                        fontWeight = FontWeight.Bold
                    )
                }
                Spacer(Modifier.height(4.dp))
                Text(
                    "يُسجَّل تعديلاً مؤرخاً على الليالي المنقضية، " +
                        "لا خصماً إرثياً جديداً.",
                    fontSize = 11.sp, color = Grey700
                )
            }
        },
        confirmButton = {
            Button(
                onClick = {
                    // قيمة خام بلا اقتطاع: الكسري لا يصل هنا أصلاً (معطّل)،
                    // وViewModel يرفضه دفاعياً إن وصل.
                    parsedAmount?.takeIf { BookingFinancials.isWholeAmount(it) }
                        ?.let {
                            onApply(
                                it, reason.trim(), overlapAck, legacyAck,
                                crossing.openedHotelDayKey,
                                !crossing.needsAcknowledgement(
                                    currentHotelDayKey
                                )
                            )
                        }
                },
                enabled = parsedAmount != null && !hasFraction &&
                    !exceedsCap && parsedAmount > 0 && canDiscount &&
                    !crossing.needsAcknowledgement(currentHotelDayKey) &&
                    reason.isNotBlank() &&
                    (!hasOverlappingDiscount || overlapAck) &&
                    (booking.discount <= 0 || legacyAck),
                colors = ButtonDefaults.buttonColors(containerColor = AppColors.SuccessActionColor, contentColor = Color.White)
            ) { Text("تطبيق الخصم") }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("إلغاء") }
        }
    )
}

@Composable
internal fun DialogInfoRow(label: String, value: String) {
    Row(
        modifier = Modifier.fillMaxWidth().padding(vertical = 2.dp),
        horizontalArrangement = Arrangement.SpaceBetween
    ) {
        Text(label, style = MaterialTheme.typography.bodySmall)
        Text(value, style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.Bold)
    }
}

// ---------------------------------------------------------------------------
// حوار كشف الحساب — Dart `_sendAccountStatement` (l.3007-3224)
// ---------------------------------------------------------------------------
