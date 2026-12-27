package com.marina.marina.presentation.guests

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.CalendarToday
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.Checkbox
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExposedDropdownMenuBox
import androidx.compose.material3.ExposedDropdownMenuDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.MenuAnchorType
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import com.marina.marina.data.repository.GuestPriceAdjustmentService
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.BookingPriceAdjustment
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.GuestSettlementEngine
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.StatusUtils
import com.marina.marina.presentation.common.HotelDayCrossingNotice
import com.marina.marina.presentation.common.rememberCurrentUser
import com.marina.marina.presentation.common.rememberHotelDayCrossing
import com.marina.marina.ui.theme.AppColors
import java.time.LocalDate
import kotlinx.coroutines.CancellationException

/**
 * قسم تعديلات السعر والتسوية في إدارة الضيوف (خطة التسوية مراحل
 * 2 و4): بطاقة فترات/تسوية، إضافة زيادة/تخفيض مؤرخة بمنتقي يوم
 * فندقي وسبب ومعاينة قبل الحفظ، تغيير من تاريخ (إغلاق + فتح)،
 * إيقاف من اليوم، تخفيض من السعر الجاري بتفسيره الصريح، وتصحيح/
 * إلغاء رجعي للمدير فقط محذّر. النصوص بألوان السمة (أبيض ناصع
 * داكناً) والأرقام إنجليزية بريال كامل.
 */
private enum class SettlementActionKind {
    ADD, CHANGE_FROM, STOP, REDUCE, CORRECT, RETRO_CANCEL
}

private data class SettlementAction(
    val kind: SettlementActionKind,
    val adjustment: BookingPriceAdjustment? = null
)

@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun PriceAdjustmentSettlementSection(
    booking: Booking,
    adjustments: List<BookingPriceAdjustment>,
    canDiscountPayments: Boolean,
    canRetroactive: Boolean,
    /**
     * مفتاح اليوم الفندقي التفاعلي الحالي (`yyyy-MM-dd`) من
     * `GuestsViewModel.hotelDayKey` — يتغير عند حدّ 14:01 وعند
     * استئناف الشاشة، فتُعاد المعاينة والتحقق بدل لقطة `remember`
     * الثابتة التي تبقى قديمة طوال عمر التركيب.
     */
    hotelDayKey: String,
    previewProvider: suspend (Long, List<BookingPriceAdjustment>) ->
        GuestSettlementEngine.Preview,
    currentProvider: suspend (Long) -> GuestSettlementEngine.Settlement,
    onAdd: (
        GuestPriceAdjustmentService.Draft, Boolean, Boolean, String, Boolean
    ) -> Unit,
    onChangeFrom: (
        BookingPriceAdjustment, LocalDate,
        GuestPriceAdjustmentService.Draft, Boolean, Boolean, String, Boolean
    ) -> Unit,
    onStop: (
        BookingPriceAdjustment, LocalDate, String?, String, Boolean
    ) -> Unit,
    onReduce: (
        BookingPriceAdjustment, Long, LocalDate,
        GuestSettlementEngine.ReductionMeaning, LocalDate?, String,
        Boolean, Boolean, String, Boolean
    ) -> Unit,
    onCorrect: (
        BookingPriceAdjustment, GuestPriceAdjustmentService.Draft,
        Boolean, Boolean, String, Boolean
    ) -> Unit,
    onRetroCancel: (
        BookingPriceAdjustment, String, String, Boolean
    ) -> Unit,
    /** نتيجة إرسال التسوية: الفشل يُبقي الحوار بإدخاله. */
    submitNonce: Long = 0L,
    submitFailed: Boolean = false,
    isBusy: Boolean = false
) {
    var action by remember { mutableStateOf<SettlementAction?>(null) }
    var awaitingSubmit by remember { mutableStateOf(false) }
    var submittedNonce by remember { mutableLongStateOf(submitNonce) }
    LaunchedEffect(submitNonce) {
        if (awaitingSubmit && submitNonce != submittedNonce) {
            awaitingSubmit = false
            if (!submitFailed) action = null
        }
    }
    var settlement by remember {
        mutableStateOf<GuestSettlementEngine.Settlement?>(null)
    }
    var settlementError by remember { mutableStateOf<String?>(null) }
    // اليوم ضمن مفتاح التأثير: تغيّره عند 14:01 يُعيد حساب التسوية
    // (الأفق والأساس المجهول يعتمدان على «اليوم»)، وتصفير الخطأ قبل
    // المحاولة يمنع بقاء رسالة فشل قديمة بعد نجاح لاحق.
    LaunchedEffect(booking.id, adjustments, booking.discount, hotelDayKey) {
        settlement = null
        settlementError = null
        settlement = runCatching { currentProvider(booking.id) }
            .onFailure { settlementError = it.message }
            .getOrNull()
    }

    val checkoutMillis = HotelTimeEngine.parseDate(booking.actualCheckout)
    val completed = StatusUtils.isBookingCompleted(booking.status) ||
        (checkoutMillis != null &&
            checkoutMillis <= System.currentTimeMillis())
    // مشتق من المفتاح التفاعلي في كل تركيب — لا `remember` ثابت:
    // عند عبور 14:01 يتغير hotelDayKey فيتحدث هذا اليوم فوراً.
    val todayHotelDay = LocalDate.parse(hotelDayKey)
    // فترة منتهية قبل اليوم: إيقافها/تخفيضها/تغييرها من اليوم
    // لا أثر له وترفضه الخدمة — لا تُعرض أزرار عادية لها، ويبقى
    // تصحيح/إلغاء المدير الرجعي وحده.
    fun isEnded(adj: BookingPriceAdjustment): Boolean =
        GuestSettlementEngine.parseDay(adj.endHotelDay)
            ?.isBefore(todayHotelDay) == true
    Text(
        "تعديلات السعر والتسوية",
        fontWeight = FontWeight.Bold,
        color = AppColors.TextPrimary
    )
    Spacer(Modifier.height(8.dp))
    if (completed) {
        SettlementWarning(
            "حجز مكتمل ومجمّد: لا إضافة/تغيير/إيقاف عادي. أي " +
                "تصحيح بمسار المدير المنفصل فقط (تصحيح خطأ سابق أو " +
                "إلغاء بأثر رجعي) بمعاينة فرق وسبب وتدقيق."
        )
        Spacer(Modifier.height(8.dp))
    }
    settlement?.let { SettlementCard(it, booking) }
        ?: Text(
            settlementError?.let { "تعذر حساب التسوية: $it" }
                ?: "جارٍ حساب التسوية بالفترات…",
            style = MaterialTheme.typography.bodySmall,
            color = AppColors.TextSecondary
        )
    // حسم تعارض فترات متداخلة مرئياً: كل تعارض بفترتيه ومبلغيه،
    // ومسارات الحسم القائمة (إيقاف اللاحق من اليوم، أو تصحيح/
    // إلغاء رجعي للمدير) — لا جمع صامت ولا حذف.
    settlement?.overlaps?.takeIf { it.isNotEmpty() }?.let { overlaps ->
        Spacer(Modifier.height(12.dp))
        Text(
            "حسم تعارض فترات متداخلة",
            fontWeight = FontWeight.Bold,
            color = AppColors.TextPrimary
        )
        for (overlap in overlaps) {
            val first = adjustments.firstOrNull {
                it.localUuid == overlap.firstUuid
            }
            val second = adjustments.firstOrNull {
                it.localUuid == overlap.secondUuid
            }
            Text(
                "تداخل من ${overlap.fromDay}" +
                    (overlap.toDay?.let { " إلى $it" } ?: " (مفتوح)") +
                    ": أسبق ${fmt(first?.amount?.toLong() ?: 0)} ريال" +
                    " • لاحق ${fmt(second?.amount?.toLong() ?: 0)} ريال" +
                    " — اللاحق لا يُجمع في أيام التداخل حتى يُحسم " +
                    "أو يُقرّ جمعه عند إنشائه.",
                style = MaterialTheme.typography.bodySmall,
                color = AppColors.TextSecondary
            )
            if (canDiscountPayments && second != null && !completed) {
                FlowRow(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                    if (!isEnded(second)) {
                        TextButton(onClick = {
                            action = SettlementAction(
                                SettlementActionKind.STOP, second
                            )
                        }) { Text("إيقاف اللاحق من اليوم") }
                    }
                    if (canRetroactive) {
                        TextButton(onClick = {
                            action = SettlementAction(
                                SettlementActionKind.CORRECT, second
                            )
                        }) { Text("تصحيح اللاحق (مدير)") }
                        TextButton(onClick = {
                            action = SettlementAction(
                                SettlementActionKind.RETRO_CANCEL, second
                            )
                        }) {
                            Text(
                                "إلغاء اللاحق بأثر رجعي (مدير)",
                                color = AppColors.DangerActionColor
                            )
                        }
                    }
                }
            }
        }
    }
    Spacer(Modifier.height(12.dp))
    if (adjustments.isEmpty()) {
        Text(
            "لا تعديلات سعر نشطة",
            style = MaterialTheme.typography.bodySmall,
            color = AppColors.TextSecondary
        )
    }
    for (adj in adjustments) {
        val isSurcharge = adj.adjustmentType == 1
        val isDiscount = adj.adjustmentType == 0
        val range = if (adj.endHotelDay.isNullOrBlank()) {
            "من ${adj.effectiveHotelDay} (مفتوحة)"
        } else {
            "من ${adj.effectiveHotelDay} إلى ${adj.endHotelDay}"
        }
        Column(modifier = Modifier.padding(vertical = 6.dp)) {
            Text(
                (when {
                    isSurcharge -> "زيادة "
                    isDiscount -> "تخفيض "
                    // نوع وارد غير 0/1 لا يُسمّى تخفيضاً صامتاً.
                    else -> "تعديل سعر "
                }) +
                    "${fmt(adj.amount.toLong())} ريال • " +
                    if (adj.adjustmentMode == "total") {
                        "مبلغ مقطوع على الفترة"
                    } else {
                        "لكل ليلة"
                    },
                fontWeight = FontWeight.Bold,
                color = AppColors.TextPrimary
            )
            Text(
                range +
                    (adj.roomNumber?.takeIf { it.isNotBlank() }
                        ?.let { " • غرفة $it" } ?: "") +
                    (adj.reason?.takeIf { it.isNotBlank() }
                        ?.let { " • $it" } ?: ""),
                style = MaterialTheme.typography.bodySmall,
                color = AppColors.TextSecondary
            )
            if (canDiscountPayments) {
                FlowRow(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                    if (!completed && !isEnded(adj)) {
                        TextButton(onClick = {
                            action = SettlementAction(
                                SettlementActionKind.CHANGE_FROM, adj
                            )
                        }) { Text("تغيير من تاريخ") }
                        // التخفيض من الجاري لزيادة لكل ليلة فقط كما
                        // في الخدمة؛ مقطوع الزيادة يُوقف/يُغيَّر.
                        if (isSurcharge && adj.adjustmentMode != "total") {
                            TextButton(onClick = {
                                action = SettlementAction(
                                    SettlementActionKind.REDUCE, adj
                                )
                            }) { Text("تخفيض من السعر الجاري") }
                        }
                        TextButton(onClick = {
                            action = SettlementAction(
                                SettlementActionKind.STOP, adj
                            )
                        }) { Text("إيقاف من اليوم") }
                    }
                    if (canRetroactive) {
                        TextButton(onClick = {
                            action = SettlementAction(
                                SettlementActionKind.CORRECT, adj
                            )
                        }) { Text("تصحيح خطأ سابق") }
                        TextButton(onClick = {
                            action = SettlementAction(
                                SettlementActionKind.RETRO_CANCEL, adj
                            )
                        }) {
                            Text(
                                "إلغاء بأثر رجعي",
                                color = AppColors.DangerActionColor
                            )
                        }
                    }
                }
            }
        }
    }
    if (canDiscountPayments && !completed) {
        Spacer(Modifier.height(8.dp))
        OutlinedButton(
            onClick = { action = SettlementAction(SettlementActionKind.ADD) },
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = 48.dp)
        ) { Text("إضافة زيادة / تخفيض مؤرخة") }
    } else if (!canDiscountPayments) {
        Spacer(Modifier.height(4.dp))
        Text(
            "العرض بحسب الصلاحية؛ التعديل بصلاحية الخصم فقط",
            style = MaterialTheme.typography.bodySmall,
            color = AppColors.TextSecondary
        )
    }

    action?.let { current ->
        SettlementActionDialog(
            booking = booking,
            adjustments = adjustments,
            settlement = settlement,
            action = current,
            canRetroactive = canRetroactive,
            hotelDayKey = hotelDayKey,
            previewProvider = previewProvider,
            isBusy = isBusy,
            onDismiss = { if (!isBusy) action = null },
            onConfirm = { draft, meaning, lumpTo, overlapAck, legacyAck,
                previewDay, crossingAck ->
                val adj = current.adjustment
                when (current.kind) {
                    SettlementActionKind.ADD ->
                        onAdd(draft, overlapAck, legacyAck, previewDay, crossingAck)
                    SettlementActionKind.CHANGE_FROM ->
                        if (adj != null) {
                            onChangeFrom(
                                adj, draft.fromDay, draft, overlapAck,
                                legacyAck, previewDay, crossingAck
                            )
                        }
                    SettlementActionKind.STOP ->
                        if (adj != null) onStop(adj, draft.fromDay, draft.reason, previewDay, crossingAck)
                    SettlementActionKind.REDUCE ->
                        if (adj != null && meaning != null) {
                            onReduce(
                                adj, draft.amount, draft.fromDay, meaning,
                                lumpTo, draft.reason.orEmpty(),
                                overlapAck, legacyAck, previewDay, crossingAck
                            )
                        }
                    SettlementActionKind.CORRECT ->
                        if (adj != null) {
                            onCorrect(adj, draft, overlapAck, legacyAck, previewDay, crossingAck)
                        }
                    SettlementActionKind.RETRO_CANCEL ->
                        if (adj != null) {
                            onRetroCancel(adj, draft.reason.orEmpty(), previewDay, crossingAck)
                        }
                }
                // لا إغلاق قبل نتيجة التنفيذ: رفض عبور/صلاحية
                // يُبقي الحوار وكل إدخاله للمراجعة وإعادة التأكيد.
                submittedNonce = submitNonce
                awaitingSubmit = true
            }
        )
    }
}

@Composable
private fun SettlementCard(
    settlement: GuestSettlementEngine.Settlement,
    booking: Booking
) {
    Column {
        for (period in settlement.periods) {
            Text(
                "${period.fromDay} ← ${period.toDay} • غرفة " +
                    (if (period.roomKnown) {
                        period.roomNumber
                    } else {
                        "غير مؤكدة (تعارض نسب)"
                    }) +
                    " • ${period.nights} ليلة" +
                    if (!period.baseKnown) {
                        " • أساس ماضٍ غير مخزن"
                    } else {
                        ""
                    },
                fontWeight = FontWeight.Bold,
                style = MaterialTheme.typography.bodySmall,
                color = AppColors.TextPrimary
            )
            Text(
                "أساسي ${fmt(period.basePerNight)}" +
                    (if (period.surchargePerNight > 0) {
                        " + زيادة ${fmt(period.surchargePerNight)}"
                    } else {
                        ""
                    }) +
                    (if (period.discountPerNight > 0) {
                        " − تخفيض ${fmt(period.discountPerNight)}"
                    } else {
                        ""
                    }) +
                    " = ${fmt(period.netPerNight)} ريال/ليلة • " +
                    "مستحق ${fmt(period.due)} • مدفوع مخصص " +
                    "${fmt(period.paidAllocated)} • متبقي " +
                    fmt(period.remaining),
                style = MaterialTheme.typography.bodySmall,
                color = AppColors.TextSecondary
            )
            Spacer(Modifier.height(4.dp))
        }
        if (settlement.legacyTotalApplied > 0) {
            Text(
                "خصم إرثي كلي مطبق: −${fmt(settlement.legacyTotalApplied)} ريال",
                style = MaterialTheme.typography.bodySmall,
                color = AppColors.TextPrimary
            )
        }
        Text(
            "المستحق حتى ${settlement.horizonDay ?: "-"}: " +
                "${fmt(settlement.totalDue)} ريال • المدفوع المحسوب: " +
                "${fmt(settlement.paid)} ريال",
            fontWeight = FontWeight.Bold,
            color = AppColors.TextPrimary
        )
        if (settlement.credit > 0) {
            Text(
                "رصيد دائن للنزيل: ${fmt(settlement.credit)} ريال" +
                    (settlement.coveredFutureNights?.let {
                        " • يغطي $it ليلة قادمة" +
                            (settlement.coverageEndDay?.let { end ->
                                " حتى $end"
                            } ?: "")
                    } ?: " • يبقى رصيداً تراكمياً"),
                fontWeight = FontWeight.Bold,
                color = AppColors.SuccessColor
            )
            Text(
                "لا رد نقدي أثناء الإقامة؛ يُرد عند المغادرة فقط",
                style = MaterialTheme.typography.bodySmall,
                color = AppColors.TextSecondary
            )
        } else {
            Text(
                "المتبقي على النزيل: ${fmt(settlement.remaining)} ريال",
                fontWeight = FontWeight.Bold,
                color = if (settlement.remaining > 0) {
                    AppColors.DangerColor
                } else {
                    AppColors.SuccessColor
                }
            )
        }
        if (booking.discount > 0) {
            val legacyAmount = fmt(booking.discount.toLong())
            val legacyStart = booking.discountStartDate
                ?.trim()?.take(10)?.takeIf { it.isNotEmpty() }
            SettlementWarning(
                "خصم إداري إرثي قائم: $legacyAmount ريال " +
                    if (booking.discountType == "total") {
                        "على الإجمالي" +
                            (settlement.legacyTotalApplied.takeIf { it > 0 }
                                ?.let {
                                    " (المطبق فعلاً ${fmt(it)} ريال بعد " +
                                        "حدّ ريال لكل ليلة)"
                                } ?: "")
                    } else {
                        "لكل ليلة" +
                            (legacyStart?.let { " من $it" }
                                ?: " من بداية الإقامة")
                    } +
                    " — يُجمع مع تعديلات السعر المؤرخة ولا يُستبدل " +
                    "صامتاً، والجديد من زر الإضافة."
            )
        }
        if (settlement.excessDiscount > 0) {
            SettlementWarning(
                "فائض خصم محفوظ: ${fmt(settlement.excessDiscount)} ريال " +
                    "تجاوز صافي ليالٍ — مرئي ولا يُقصّ صامتاً، وليس " +
                    "رصيداً نقدياً يُردّ بلا مدفوع فعلي."
            )
        }
        if (settlement.unknownBaseDays.isNotEmpty()) {
            SettlementWarning(
                GuestSettlementEngine.unknownBaseMessage(
                    settlement.unknownBaseDays
                )
            )
        }
        if (settlement.overlaps.isNotEmpty()) {
            SettlementWarning(
                "تعارض فترات متداخلة من نفس النوع والنمط: اللاحق لا " +
                    "يُجمع فوق الأسبق في أيام التداخل ما لم يُقرّ " +
                    "الجمع صراحة عند إنشائه — التعارض باقٍ مرئياً " +
                    "للحسم بلا فقدان بيانات."
            )
        }
        if (settlement.freeNightViolations.isNotEmpty()) {
            SettlementWarning(
                "تنبيه: صافي ليالٍ قائمة أقل من ريال واحد " +
                    "(${settlement.freeNightViolations.first()}) — " +
                    "بيانات تاريخية لا تُعاد كتابتها صامتاً."
            )
        }
    }
}

@Composable
private fun SettlementWarning(text: String) {
    Spacer(Modifier.height(6.dp))
    Row(verticalAlignment = Alignment.CenterVertically) {
        Icon(
            Icons.Filled.Warning,
            contentDescription = null,
            tint = AppColors.WarningColor,
            modifier = Modifier.height(18.dp)
        )
        Spacer(Modifier.height(0.dp))
        Text(
            text,
            style = MaterialTheme.typography.bodySmall,
            color = AppColors.TextPrimary,
            modifier = Modifier.padding(start = 8.dp)
        )
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun SettlementActionDialog(
    booking: Booking,
    adjustments: List<BookingPriceAdjustment>,
    settlement: GuestSettlementEngine.Settlement?,
    action: SettlementAction,
    canRetroactive: Boolean,
    /** مفتاح اليوم الفندقي التفاعلي — مصدر `today` أدناه. */
    hotelDayKey: String,
    previewProvider: suspend (Long, List<BookingPriceAdjustment>) ->
        GuestSettlementEngine.Preview,
    isBusy: Boolean = false,
    onDismiss: () -> Unit,
    onConfirm: (
        GuestPriceAdjustmentService.Draft,
        GuestSettlementEngine.ReductionMeaning?,
        LocalDate?,
        Boolean,
        Boolean,
        String,
        Boolean
    ) -> Unit
) {
    // عبور 14:01 والحوار مفتوح: المعاينة تُعاد أعلاه بمفتاح
    // اليوم، والتأكيد يُعطّل حتى إقرارها؛ صلاحية حية من الجلسة
    // فالسحب أثناء الحوار يعطّل التأكيد فوراً.
    val crossing = rememberHotelDayCrossing(hotelDayKey)
    val liveUser = rememberCurrentUser()
    val liveCanDiscount = liveUser?.canDiscountPayments ?: true
    val liveCanRetroactive = liveUser?.canRetroactivePriceCorrection
        ?: canRetroactive
    val adj = action.adjustment
    // مشتق من المفتاح التفاعلي في كل تركيب — لا `remember` ثابت:
    // إن بقي الحوار مفتوحاً عبر حدّ 14:01 يتحدث `today` فوراً
    // فتُعاد تقييمات الرجعية والسبب والأساس المجهول والمعاينة.
    val today = LocalDate.parse(hotelDayKey)
    var amountText by remember(action) {
        mutableStateOf(
            when (action.kind) {
                SettlementActionKind.ADD -> ""
                // الافتراضي إيقاف الزيادة كاملة، فالمبلغ الافتراضي
                // مبلغها كاملاً لا فارغاً يوحي بتخفيض جزئي.
                else -> adj?.amount?.toLong()?.toString().orEmpty()
            }
        )
    }
    var type by remember(action) {
        mutableStateOf((adj?.adjustmentType ?: 1).toString())
    }
    var mode by remember(action) {
        mutableStateOf(adj?.adjustmentMode ?: "per_night")
    }
    var fromDay by remember(action) {
        mutableStateOf(
            when (action.kind) {
                SettlementActionKind.CORRECT ->
                    GuestSettlementEngine.parseDay(adj?.effectiveHotelDay) ?: today
                else -> today
            }
        )
    }
    // هل اختار المستخدم يوم السريان يدوياً بالمنتقي؟ عند عبور حدّ
    // 14:01 يُتبع الافتراضيُّ غيرُ اليدوي اليومَ الجديد، أما الاختيار
    // اليدوي فلا يُستبدل بصمت — يُعاد فحصه فقط مقابل اليوم الجديد
    // (needsReason/retroBlocked/unknownTouched أدناه).
    var fromDayManual by remember(action) { mutableStateOf(false) }
    LaunchedEffect(hotelDayKey) {
        if (!fromDayManual &&
            action.kind != SettlementActionKind.CORRECT &&
            fromDay.isBefore(today)
        ) {
            fromDay = today
        }
    }
    var toDay by remember(action) {
        mutableStateOf(
            when (action.kind) {
                SettlementActionKind.CORRECT, SettlementActionKind.CHANGE_FROM ->
                    GuestSettlementEngine.parseDay(adj?.endHotelDay)
                        // مقطوع وارد بلا نهاية: الحقل يعرض يوم
                        // السريان، فاجعله قيمة فعلية صريحة لا
                        // عرضاً بلا قيمة ترفضه الخدمة عند الحفظ.
                        ?: if (adj?.adjustmentMode == "total") {
                            if (action.kind ==
                                SettlementActionKind.CORRECT
                            ) {
                                GuestSettlementEngine
                                    .parseDay(adj?.effectiveHotelDay) ?: today
                            } else {
                                today
                            }
                        } else {
                            null
                        }
                else -> null
            }
        )
    }
    var reason by remember(action) { mutableStateOf("") }
    // نطاق الغرفة/المقطع صراحة: غرف فترات التسوية + الحالية.
    var scopeRoom by remember(action) {
        mutableStateOf(adj?.roomNumber?.takeIf { it.isNotBlank() }
            ?: booking.roomNumber)
    }
    var meaning by remember(action) {
        mutableStateOf(
            GuestSettlementEngine.ReductionMeaning.STOP_INCREASE_TO_BASE
        )
    }
    var lumpToDay by remember(action) { mutableStateOf<LocalDate?>(null) }
    var overlapAck by remember(action) { mutableStateOf(false) }
    var legacyAck by remember(action) { mutableStateOf(false) }
    var dateTarget by remember { mutableStateOf<String?>(null) }
    var preview by remember {
        mutableStateOf<GuestSettlementEngine.Preview?>(null)
    }
    var previewError by remember { mutableStateOf<String?>(null) }

    val amount = CurrencyFormatter.parseWholeAmount(amountText)
        ?.toLong()?.takeIf { it > 0 }
    val checkinDay = remember(booking.checkinDate) {
        val raw = booking.checkinDate.trim()
        if (raw.length == 10) {
            GuestSettlementEngine.parseDay(raw)
        } else {
            HotelTimeEngine.parseDate(raw)?.let {
                LocalDate.parse(HotelTimeEngine.hotelDayKey(it))
            }
        }
    }
    // غرفة مقطع سابق لا تُنسب لليلة اليوم/المستقبل: السريان
    // الحالي أو القادم في غرفة الحجز الحالية حتماً، والماضي
    // وحده يحتفظ بنطاق مقطعه التاريخي.
    val effectiveScopeRoom = if (fromDay.isBefore(today)) {
        scopeRoom
    } else {
        booking.roomNumber
    }
    val draft = GuestPriceAdjustmentService.Draft(
        amount = amount ?: 0,
        type = type.toIntOrNull() ?: 1,
        mode = mode,
        fromDay = fromDay,
        toDay = toDay,
        reason = reason.trim().takeIf { it.isNotEmpty() },
        roomNumber = effectiveScopeRoom
    )
    val after = remember(
        action, amount, type, mode, fromDay, toDay, reason, meaning,
        lumpToDay, overlapAck, effectiveScopeRoom, hotelDayKey
    ) {
        buildAfterAdjustments(
            booking, adjustments, action, draft, meaning, lumpToDay,
            overlapAck
        )
    }
    // hotelDayKey ضمن المفتاح صراحة: تغيّر اليوم وحده (دون تغير
    // المسودة) يعيد حساب المعاينة من الخدمة بأفق اليوم الجديد.
    LaunchedEffect(after, hotelDayKey) {
        preview = null
        previewError = null
        if (after != null) {
            try {
                preview = previewProvider(booking.id, after)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                previewError = e.message
            }
        }
    }

    val dialogCheckoutMillis =
        HotelTimeEngine.parseDate(booking.actualCheckout)
    val dialogCompleted =
        StatusUtils.isBookingCompleted(booking.status) ||
            (dialogCheckoutMillis != null &&
                dialogCheckoutMillis <= System.currentTimeMillis())
    val ordinaryKind = action.kind != SettlementActionKind.CORRECT &&
        action.kind != SettlementActionKind.RETRO_CANCEL
    val title = when (action.kind) {
        SettlementActionKind.ADD -> "إضافة زيادة / تخفيض مؤرخة"
        SettlementActionKind.CHANGE_FROM -> "تغيير السعر اعتباراً من تاريخ"
        SettlementActionKind.STOP -> "إيقاف تعديل السعر"
        SettlementActionKind.REDUCE -> "تخفيض من السعر الجاري"
        SettlementActionKind.CORRECT -> "تصحيح خطأ سابق (أثر رجعي)"
        SettlementActionKind.RETRO_CANCEL -> "إلغاء بأثر رجعي (مدير فقط)"
    }
    val needsReason = action.kind == SettlementActionKind.REDUCE ||
        action.kind == SettlementActionKind.CORRECT ||
        action.kind == SettlementActionKind.RETRO_CANCEL ||
        (draft.type == 0 && action.kind != SettlementActionKind.STOP) ||
        fromDay.isBefore(today)
    // نفس أفق حارس الخدمة: تداخل/ليلة مجانية في فترة مستقبلية
    // مقترحة يجب أن يظهرا هنا وإلا رفض الحفظ بعد معاينة سليمة.
    val newOverlaps = preview?.projectedAfter?.overlaps?.filter { overlap ->
        preview?.projectedBefore?.overlaps?.none {
            it.firstUuid == overlap.firstUuid &&
                it.secondUuid == overlap.secondUuid
        } == true
    }.orEmpty()
    // نفس مرشّح حارس الخدمة: من يوم السريان (وللإلغاء الرجعي من
    // بداية الفترة) فصاعداً، وأي ليلة مجانية جديدة قبل ذلك.
    val guardFromDay = if (action.kind ==
        SettlementActionKind.RETRO_CANCEL
    ) {
        GuestSettlementEngine.parseDay(adj?.effectiveHotelDay) ?: fromDay
    } else {
        fromDay
    }
    val beforeViolations = preview?.projectedBefore
        ?.freeNightViolations?.toSet().orEmpty()
    val violations = preview?.projectedAfter?.freeNightViolations
        ?.filter {
            !it.isBefore(guardFromDay) || it !in beforeViolations
        }.orEmpty()
    // أساس ماضٍ مجهول يمسّه التغيير ترفضه الخدمة — لا تأكيد
    // بعد معاينة تحذّر فقط.
    val unknownTouched = preview?.after?.unknownBaseDays?.any {
        it.isBefore(today) && !it.isBefore(guardFromDay)
    } == true
    val periodOrdered = (toDay == null || !toDay!!.isBefore(fromDay)) &&
        (lumpToDay == null || !lumpToDay!!.isBefore(fromDay))
    // سريان عادي قبل اليوم الفندقي أثر رجعي للمدير فقط كما في
    // الخدمة؛ صاحب مفتاح الخصم وحده من اليوم/المستقبل.
    val retroBlocked = ordinaryKind && fromDay.isBefore(today) &&
        !liveCanRetroactive
    // إيقاف الزيادة بمعناه الافتراضي بمبلغها الكامل فقط؛ الجزئي
    // نزولٌ تحت الأساس أو مقطوع باختيار صريح.
    val stopAmountMismatch = action.kind ==
        SettlementActionKind.REDUCE &&
        meaning == GuestSettlementEngine.ReductionMeaning
            .STOP_INCREASE_TO_BASE &&
        amount != adj?.let {
            GuestSettlementEngine.wholeAmount(it.amount)
        }
    val valid = !isBusy && after != null && preview != null &&
        violations.isEmpty() &&
        liveCanDiscount &&
        (ordinaryKind || liveCanRetroactive) &&
        !crossing.needsAcknowledgement(hotelDayKey) &&
        !unknownTouched && periodOrdered && !retroBlocked &&
        !stopAmountMismatch &&
        (checkinDay == null || !fromDay.isBefore(checkinDay)) &&
        !(dialogCompleted && ordinaryKind) &&
        (action.kind == SettlementActionKind.STOP ||
            action.kind == SettlementActionKind.RETRO_CANCEL || amount != null) &&
        (!needsReason || reason.isNotBlank()) &&
        (mode != "total" || toDay != null ||
            action.kind == SettlementActionKind.REDUCE ||
            action.kind == SettlementActionKind.STOP ||
            action.kind == SettlementActionKind.RETRO_CANCEL) &&
        (newOverlaps.isEmpty() || overlapAck) &&
        (booking.discount <= 0 || legacyAck ||
            action.kind == SettlementActionKind.STOP ||
            action.kind == SettlementActionKind.RETRO_CANCEL)

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(title, color = AppColors.TextPrimary) },
        text = {
            Column(
                modifier = Modifier
                    .heightIn(max = 560.dp)
                    .verticalScroll(rememberScrollState())
            ) {
                when (action.kind) {
                    SettlementActionKind.STOP -> Text(
                        "يُغلق التعديل عند اليوم السابق ليوم الإيقاف، " +
                            "فلا يتغير الماضي. الافتراضي اليوم الفندقي الحالي.",
                        color = AppColors.TextPrimary
                    )
                    SettlementActionKind.RETRO_CANCEL -> Text(
                        "تحذير: سيُلغى التعديل من بدايته فيتغير مستحق " +
                            "ليالٍ مضت. تعطيل موثّق لا حذف، وللمدير فقط.",
                        color = AppColors.DangerActionColor,
                        fontWeight = FontWeight.Bold
                    )
                    SettlementActionKind.CORRECT -> Text(
                        "تحذير: تصحيح الصف نفسه يعيد حساب فترته السابقة. " +
                            "لتغيير مستقبلي استخدم «تغيير من تاريخ».",
                        color = AppColors.DangerActionColor,
                        fontWeight = FontWeight.Bold
                    )
                    SettlementActionKind.CHANGE_FROM -> Text(
                        "تُغلق الفترة الحالية في اليوم السابق وتُفتح فترة " +
                            "جديدة من اليوم المختار — الماضي لا يتغير.",
                        color = AppColors.TextPrimary
                    )
                    else -> Unit
                }
                HotelDayCrossingNotice(
                    crossing = crossing,
                    currentHotelDayKey = hotelDayKey,
                    retroactiveWarning = fromDayManual &&
                        fromDay.isBefore(today),
                    canAcknowledgeRetroactive = liveCanRetroactive
                )
                if (!liveCanDiscount) {
                    Text(
                        "سُحبت صلاحية الخصم/الزيادة — التأكيد معطّل",
                        color = AppColors.DangerActionColor,
                        fontWeight = FontWeight.Bold,
                        style = MaterialTheme.typography.bodySmall
                    )
                }
                Spacer(Modifier.height(12.dp))
                if (action.kind != SettlementActionKind.STOP &&
                    action.kind != SettlementActionKind.RETRO_CANCEL
                ) {
                    OutlinedTextField(
                        value = amountText,
                        onValueChange = {
                            amountText = CurrencyFormatter.normalizeAmountInput(it)
                        },
                        label = { Text("المبلغ بالريال (صحيح)") },
                        keyboardOptions = KeyboardOptions(
                            keyboardType = KeyboardType.Number
                        ),
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth()
                    )
                    Spacer(Modifier.height(12.dp))
                }
                if (action.kind == SettlementActionKind.ADD ||
                    action.kind == SettlementActionKind.CHANGE_FROM ||
                    action.kind == SettlementActionKind.CORRECT
                ) {
                    SettlementDropdown(
                        label = "النوع",
                        value = type,
                        options = listOf("1" to "زيادة", "0" to "تخفيض"),
                        onSelect = { type = it }
                    )
                    Spacer(Modifier.height(12.dp))
                    SettlementDropdown(
                        label = "النمط",
                        value = mode,
                        options = listOf(
                            "per_night" to "لكل ليلة",
                            "total" to "مبلغ مقطوع على فترة"
                        ),
                        onSelect = {
                            mode = it
                            // الحقل يعرض يوم السريان نهايةً افتراضية؛
                            // اجعلها قيمة فعلية لا عرضاً بلا قيمة
                            // يبقي التأكيد معطلاً حتى إعادة الاختيار.
                            if (it == "total" && toDay == null) {
                                toDay = fromDay
                            }
                            // رجوعٌ لكل ليلة بعد تجربة مقطوع: نهاية
                            // المقطوع المؤقتة لا تبقى مخفية فتغلق
                            // الفترة الجديدة بعد يوم واحد صامتاً،
                            // ما لم تكن نهاية الفترة الأصلية نفسها.
                            if (it == "per_night" &&
                                action.kind != SettlementActionKind.ADD &&
                                adj?.endHotelDay.isNullOrBlank()
                            ) {
                                toDay = null
                            }
                        }
                    )
                    Spacer(Modifier.height(12.dp))
                }
                if (action.kind == SettlementActionKind.ADD ||
                    action.kind == SettlementActionKind.CHANGE_FROM
                ) {
                    val scopeOptions = if (fromDay.isBefore(today)) {
                        (
                            listOf(booking.roomNumber) +
                                settlement?.periods?.map { it.roomNumber }
                                    .orEmpty() +
                                adjustments.mapNotNull { it.roomNumber }
                            ).filter { it.isNotBlank() }.distinct()
                    } else {
                        listOf(booking.roomNumber)
                    }
                    SettlementDropdown(
                        label = "نطاق الغرفة / مقطع الإقامة",
                        value = effectiveScopeRoom,
                        options = scopeOptions.map {
                            it to if (it == booking.roomNumber) {
                                "غرفة $it (الحالية)"
                            } else {
                                "غرفة $it (مقطع سابق)"
                            }
                        },
                        onSelect = { scopeRoom = it }
                    )
                    Spacer(Modifier.height(12.dp))
                }
                if (dialogCompleted && ordinaryKind) {
                    SettlementWarning(
                        "حجز مكتمل ومجمّد: هذا المسار العادي مرفوض. " +
                            "التصحيح بمسار المدير المنفصل فقط بمعاينة " +
                            "فرق وسبب وتدقيق."
                    )
                    Spacer(Modifier.height(12.dp))
                }
                if (checkinDay != null && fromDay.isBefore(checkinDay)) {
                    SettlementWarning(
                        "يوم السريان قبل يوم دخول النزيل الفندقي " +
                            "($checkinDay) — اختر يوم الدخول أو بعده."
                    )
                    Spacer(Modifier.height(12.dp))
                }
                if (retroBlocked) {
                    SettlementWarning(
                        "سريان قبل اليوم الفندقي الحالي أثر رجعي " +
                            "للمدير فقط — اختر اليوم أو المستقبل، أو " +
                            "اطلب المدير."
                    )
                    Spacer(Modifier.height(12.dp))
                }
                if (!periodOrdered) {
                    SettlementWarning(
                        "يوم نهاية الفترة قبل يوم بدايتها — صحّح " +
                            "الفترة قبل الحفظ."
                    )
                    Spacer(Modifier.height(12.dp))
                }
                if (stopAmountMismatch) {
                    SettlementWarning(
                        "إيقاف الزيادة يكون بمبلغها الكامل " +
                            "${fmt(adj?.amount?.toLong() ?: 0)} ريال " +
                            "لليلة — لتخفيض جزئي اختر النزول تحت " +
                            "الأساس أو الخصم المقطوع."
                    )
                    Spacer(Modifier.height(12.dp))
                }
                if (action.kind == SettlementActionKind.REDUCE) {
                    Text(
                        "ماذا تقصد بالتخفيض؟ الافتراضي العودة إلى السعر " +
                            "الأصلي بإيقاف الزيادة، لا النزول تحته.",
                        fontWeight = FontWeight.Bold,
                        color = AppColors.TextPrimary
                    )
                    // الصافي رقمياً من فترة التسوية الفعلية لا تخمين:
                    // الجاري شامل الزيادة، والأساس بعد إيقافها.
                    val period = settlement?.periods?.lastOrNull {
                        !fromDay.isBefore(it.fromDay) &&
                            !fromDay.isAfter(it.toDay)
                    } ?: settlement?.periods?.lastOrNull()
                    val adjShare = adj?.let {
                        GuestSettlementEngine.shareForDay(it, fromDay)
                    } ?: 0L
                    val currentNet = period?.netPerNight
                    val baseNet = currentNet?.minus(adjShare)
                    if (currentNet != null && baseNet != null) {
                        Text(
                            "الصافي الجاري ${fmt(currentNet)} ريال/ليلة • " +
                                "الأساس بعد إيقاف الزيادة " +
                                "${fmt(baseNet)} ريال/ليلة",
                            style = MaterialTheme.typography.bodySmall,
                            color = AppColors.TextSecondary
                        )
                    }
                    val options = if (
                        amount != null && amount > 0 &&
                        currentNet != null && baseNet != null
                    ) {
                        GuestSettlementEngine.reductionOptions(
                            currentNet, baseNet, amount
                        )
                    } else {
                        emptyList()
                    }
                    for (meaningOption in
                        GuestSettlementEngine.ReductionMeaning.values()) {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            RadioButton(
                                selected = meaning == meaningOption,
                                onClick = { meaning = meaningOption }
                            )
                            Text(
                                options.firstOrNull {
                                    it.meaning == meaningOption
                                }?.label ?: when (meaningOption) {
                                    GuestSettlementEngine.ReductionMeaning
                                        .STOP_INCREASE_TO_BASE ->
                                        "إيقاف الزيادة والعودة إلى السعر الأصلي"
                                    GuestSettlementEngine.ReductionMeaning
                                        .BELOW_BASE ->
                                        "تخفيض تحت السعر الأصلي بالمبلغ نفسه"
                                    GuestSettlementEngine.ReductionMeaning
                                        .LUMP_SUM ->
                                        "خصم مقطوع مرة واحدة مع إيقاف الزيادة"
                                },
                                color = AppColors.TextPrimary
                            )
                        }
                    }
                    if (meaning ==
                        GuestSettlementEngine.ReductionMeaning.LUMP_SUM
                    ) {
                        HotelDayField(
                            label = "نهاية فترة الخصم المقطوع",
                            day = lumpToDay ?: fromDay,
                            onPick = { dateTarget = "lumpTo" }
                        )
                        Spacer(Modifier.height(12.dp))
                    }
                }
                if (action.kind != SettlementActionKind.RETRO_CANCEL) {
                    HotelDayField(
                        label = when (action.kind) {
                            SettlementActionKind.STOP -> "الإيقاف اعتباراً من يوم فندقي"
                            SettlementActionKind.CORRECT -> "من يوم فندقي (تصحيح)"
                            else -> "اعتباراً من يوم فندقي"
                        },
                        day = fromDay,
                        onPick = { dateTarget = "from" }
                    )
                    Spacer(Modifier.height(12.dp))
                }
                if ((action.kind == SettlementActionKind.ADD ||
                        action.kind == SettlementActionKind.CHANGE_FROM ||
                        action.kind == SettlementActionKind.CORRECT) &&
                    mode == "total"
                ) {
                    HotelDayField(
                        label = "إلى يوم فندقي (فترة المبلغ المقطوع)",
                        day = toDay ?: fromDay,
                        onPick = { dateTarget = "to" }
                    )
                    Spacer(Modifier.height(12.dp))
                } else if (action.kind == SettlementActionKind.ADD) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Checkbox(
                            checked = toDay != null,
                            onCheckedChange = {
                                toDay = if (it) fromDay else null
                            }
                        )
                        Text(
                            "فترة مغلقة بيوم نهاية (وإلا مفتوحة)",
                            color = AppColors.TextPrimary
                        )
                    }
                    if (toDay != null) {
                        HotelDayField(
                            label = "إلى يوم فندقي",
                            day = toDay ?: fromDay,
                            onPick = { dateTarget = "to" }
                        )
                        Spacer(Modifier.height(12.dp))
                    }
                }
                OutlinedTextField(
                    value = reason,
                    onValueChange = { reason = it },
                    label = {
                        Text(
                            if (needsReason) "السبب (إلزامي)" else "السبب"
                        )
                    },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth()
                )
                Spacer(Modifier.height(12.dp))
                // معاينة قبل الحفظ: لا حفظ قبل تأكيدها.
                when {
                    after == null && amount == null &&
                        action.kind != SettlementActionKind.STOP &&
                        action.kind != SettlementActionKind.RETRO_CANCEL ->
                        Text(
                            "أدخل مبلغاً صحيحاً أكبر من صفر لتظهر معاينة " +
                                "التسوية قبل الحفظ.",
                            color = AppColors.TextSecondary
                        )
                    after == null -> SettlementWarning(
                        "هذا المسار لا يصلح هنا: تغيير/إيقاف عند أو قبل " +
                            "بداية الفترة أثر رجعي بمسار المدير فقط."
                    )
                    previewError != null -> SettlementWarning(
                        "تعذرت المعاينة: $previewError"
                    )
                    preview == null -> Text(
                        "جارٍ حساب المعاينة بالفترات…",
                        color = AppColors.TextSecondary
                    )
                    else -> {
                        val p = preview!!
                        Text(
                            "معاينة التسوية حتى ${p.after.horizonDay ?: "-"}",
                            fontWeight = FontWeight.Bold,
                            color = AppColors.TextPrimary
                        )
                        Text(
                            "المستحق قبل: ${fmt(p.before.totalDue)} ريال • " +
                                "بعد: ${fmt(p.after.totalDue)} ريال • " +
                                "الفرق: ${fmtSigned(p.dueDifference)} ريال",
                            color = AppColors.TextPrimary
                        )
                        Text(
                            "المدفوع المحسوب: ${fmt(p.after.paid)} ريال • " +
                                if (p.after.credit > 0) {
                                    "رصيد دائن بعد: ${fmt(p.after.credit)} ريال" +
                                        (p.after.coveredFutureNights?.let {
                                            " يغطي $it ليلة قادمة"
                                        } ?: "")
                                } else {
                                    "المتبقي بعد: ${fmt(p.after.remaining)} ريال"
                                },
                            color = AppColors.TextPrimary
                        )
                        Text(
                            "ليالٍ متأثرة: ${p.affectedNights}",
                            color = AppColors.TextSecondary
                        )
                        if (p.projectedAfter.horizonDay !=
                            p.after.horizonDay
                        ) {
                            Text(
                                "توقّع منفصل حتى " +
                                    "${p.projectedAfter.horizonDay ?: "-"}: " +
                                    "قبل ${fmt(p.projectedBefore.totalDue)}" +
                                    " ← بعد " +
                                    "${fmt(p.projectedAfter.totalDue)} ريال" +
                                    " (ليس مستحقاً حالياً)",
                                color = AppColors.TextSecondary
                            )
                        }
                        if (p.after.excessDiscount > 0) {
                            SettlementWarning(
                                "فائض خصم بعد: " +
                                    "${fmt(p.after.excessDiscount)} ريال " +
                                    "محفوظ ومرئي، لا رصيد نقدي بلا مدفوع."
                            )
                        }
                        if (p.after.unknownBaseDays.isNotEmpty()) {
                            SettlementWarning(
                                GuestSettlementEngine.unknownBaseMessage(
                                    p.after.unknownBaseDays
                                )
                            )
                        }
                        Spacer(Modifier.height(8.dp))
                        Text(
                            "جدول فترات ما بعد التغيير (أفق التوقّع)",
                            fontWeight = FontWeight.Bold,
                            color = AppColors.TextPrimary
                        )
                        for (period in p.projectedAfter.periods) {
                            Text(
                                "${period.fromDay} ← ${period.toDay} • " +
                                    "غرفة " + (if (period.roomKnown) {
                                        period.roomNumber
                                    } else {
                                        "غير مؤكدة"
                                    }) +
                                    " • ${period.nights} ليلة • أساسي " +
                                    "${fmt(period.basePerNight)}" +
                                    (if (period.surchargePerNight > 0) {
                                        " +${fmt(period.surchargePerNight)}"
                                    } else {
                                        ""
                                    }) +
                                    (if (period.discountPerNight > 0) {
                                        " −${fmt(period.discountPerNight)}"
                                    } else {
                                        ""
                                    }) +
                                    " = ${fmt(period.netPerNight)}" +
                                    " ريال/ليلة • مستحق " +
                                    fmt(period.due),
                                style = MaterialTheme.typography.bodySmall,
                                color = AppColors.TextSecondary
                            )
                        }
                        if (p.isRetroactive) {
                            SettlementWarning(
                                "تحذير أثر رجعي: يتغير مستحق ليالٍ قبل " +
                                    "اليوم الفندقي الحالي — للمدير فقط وبسبب."
                            )
                        }
                        if (dialogCompleted) {
                            SettlementWarning(
                                "تحذير: حجز مكتمل — أي تغيير يمسّ " +
                                    "تسوية مغلقة ومساره المدير فقط."
                            )
                        }
                        if (p.before.paid > 0 &&
                            p.before.remaining == 0L &&
                            p.before.credit == 0L
                        ) {
                            SettlementWarning(
                                "تحذير: الحجز مدفوع بالكامل حتى " +
                                    "${p.before.horizonDay ?: "-"} — " +
                                    "أي زيادة ستولّد متبقياً جديداً وأي " +
                                    "تخفيض سيولّد رصيداً دائناً يبقى " +
                                    "أثناء الإقامة ويُرد عند المغادرة."
                            )
                        }
                        if (p.after.credit > 0) {
                            SettlementWarning(
                                "تغطية الرصيد الدائن بعد التغيير: " +
                                    "${fmt(p.after.credit)} ريال" +
                                    (p.after.coveredFutureNights?.let {
                                        " يغطي $it ليلة قادمة" +
                                            (p.after.coverageEndDay?.let {
                                                end -> " حتى $end"
                                            } ?: "")
                                    } ?: " يبقى رصيداً تراكمياً") +
                                    " — لا رد نقدي أثناء الإقامة."
                            )
                        }
                        if (violations.isNotEmpty()) {
                            SettlementWarning(
                                "لا ليالٍ مجانية: صافي ليلة " +
                                    "${violations.first()} أقل من ريال واحد — " +
                                    "قلّل التخفيض قبل الحفظ."
                            )
                        }
                    }
                }
                if (newOverlaps.isNotEmpty()) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Checkbox(
                            checked = overlapAck,
                            onCheckedChange = { overlapAck = it }
                        )
                        Text(
                            "أقرّ جمع الفترات المتداخلة صراحة؛ بلا إقرار " +
                                "لا يُجمع اللاحق في أيام التداخل",
                            color = AppColors.TextPrimary
                        )
                    }
                }
                if (booking.discount > 0 &&
                    action.kind != SettlementActionKind.STOP &&
                    action.kind != SettlementActionKind.RETRO_CANCEL
                ) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Checkbox(
                            checked = legacyAck,
                            onCheckedChange = { legacyAck = it }
                        )
                        Text(
                            "أقرّ أن الخصم الإرثي القائم سيُجمع مع هذا " +
                                "التعديل ولا يُستبدل",
                            color = AppColors.TextPrimary
                        )
                    }
                }
            }
        },
        confirmButton = {
            Button(
                enabled = valid,
                onClick = {
                    onConfirm(
                        draft, meaning, lumpToDay, overlapAck, legacyAck,
                        crossing.openedHotelDayKey,
                        !crossing.needsAcknowledgement(hotelDayKey)
                    )
                }
            ) { Text("تأكيد المعاينة والحفظ") }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("إلغاء") }
        }
    )

    dateTarget?.let { target ->
        GuestDatePickerDialog(
            initialDateOnly = when (target) {
                "to" -> (toDay ?: fromDay).toString()
                "lumpTo" -> (lumpToDay ?: fromDay).toString()
                else -> fromDay.toString()
            },
            onDismiss = { dateTarget = null },
            onPicked = { picked ->
                val day = GuestSettlementEngine.parseDay(picked)
                if (day != null) {
                    when (target) {
                        "to" -> toDay = day
                        "lumpTo" -> lumpToDay = day
                        else -> {
                            fromDay = day
                            // اختيار يدوي صريح: عبور 14:01 لاحقاً
                            // لا يستبدله بصمت (يُعاد فحصه فقط).
                            fromDayManual = true
                        }
                    }
                }
                dateTarget = null
            }
        )
    }
}

@Composable
private fun HotelDayField(label: String, day: LocalDate, onPick: () -> Unit) {
    OutlinedTextField(
        value = day.toString(),
        onValueChange = {},
        readOnly = true,
        label = { Text(label) },
        supportingText = { Text("يوم فندقي يبدأ 14:01 بتوقيت عدن") },
        trailingIcon = {
            IconButton(onClick = onPick) {
                Icon(
                    Icons.Filled.CalendarToday,
                    contentDescription = "اختيار اليوم الفندقي"
                )
            }
        },
        modifier = Modifier.fillMaxWidth()
    )
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun SettlementDropdown(
    label: String,
    value: String,
    options: List<Pair<String, String>>,
    onSelect: (String) -> Unit
) {
    var expanded by remember { mutableStateOf(false) }
    ExposedDropdownMenuBox(
        expanded = expanded,
        onExpandedChange = { expanded = it }
    ) {
        OutlinedTextField(
            value = options.firstOrNull { it.first == value }?.second ?: value,
            onValueChange = {},
            readOnly = true,
            label = { Text(label) },
            trailingIcon = {
                ExposedDropdownMenuDefaults.TrailingIcon(expanded = expanded)
            },
            modifier = Modifier
                .fillMaxWidth()
                .menuAnchor(MenuAnchorType.PrimaryNotEditable)
        )
        ExposedDropdownMenu(
            expanded = expanded,
            onDismissRequest = { expanded = false }
        ) {
            for ((optionValue, optionLabel) in options) {
                DropdownMenuItem(
                    text = { Text(optionLabel, color = AppColors.TextPrimary) },
                    onClick = {
                        expanded = false
                        onSelect(optionValue)
                    }
                )
            }
        }
    }
}

/** قائمة «بعد» للمعاينة بنفس تحويلات الخدمة عند التنفيذ. */
private fun buildAfterAdjustments(
    booking: Booking,
    adjustments: List<BookingPriceAdjustment>,
    action: SettlementAction,
    draft: GuestPriceAdjustmentService.Draft,
    meaning: GuestSettlementEngine.ReductionMeaning,
    lumpToDay: LocalDate?,
    overlapAcknowledged: Boolean = false
): List<BookingPriceAdjustment>? {
    val adj = action.adjustment
    fun draftAdjustment(uuid: String) = BookingPriceAdjustment(
        bookingLocalUuid = booking.localUuid,
        bookingLocalId = booking.id,
        bookingUuid = booking.localUuid,
        roomNumber = draft.roomNumber?.takeIf { it.isNotBlank() }
            ?: booking.roomNumber,
        amount = draft.amount.toDouble(),
        effectiveHotelDay = draft.fromDay.toString(),
        endHotelDay = draft.toDay?.toString(),
        isActive = true,
        reason = if (overlapAcknowledged) {
            GuestSettlementEngine.withStackAcknowledgement(draft.reason)
        } else {
            draft.reason
        },
        adjustmentType = draft.type,
        adjustmentMode = draft.mode,
        localUuid = uuid
    )
    return when (action.kind) {
        SettlementActionKind.ADD ->
            if (draft.amount <= 0) null
            else adjustments + draftAdjustment("preview-add")
        SettlementActionKind.CHANGE_FROM -> {
            if (adj == null || draft.amount <= 0) return null
            val pair = GuestSettlementEngine.closeAndOpen(
                adj, draft.fromDay, draft.amount, draft.type, draft.mode,
                draft.reason, "preview-open",
                draft.roomNumber?.takeIf { it.isNotBlank() }
                    ?: booking.roomNumber, null
            ) ?: return null
            adjustments.map {
                if (it.localUuid == adj.localUuid) pair.first else it
            } + pair.second.copy(
                endHotelDay = draft.toDay?.toString()
                    ?: pair.second.endHotelDay,
                reason = if (overlapAcknowledged) {
                    GuestSettlementEngine.withStackAcknowledgement(
                        pair.second.reason
                    )
                } else {
                    pair.second.reason
                }
            )
        }
        SettlementActionKind.STOP -> {
            if (adj == null) return null
            val closed = GuestSettlementEngine.stopFrom(adj, draft.fromDay)
                ?: return null
            adjustments.map {
                if (it.localUuid == adj.localUuid) closed else it
            }
        }
        SettlementActionKind.REDUCE -> {
            if (adj == null || draft.amount <= 0) return null
            val closed = GuestSettlementEngine.stopFrom(adj, draft.fromDay)
                ?: return null
            val opened = when (meaning) {
                GuestSettlementEngine.ReductionMeaning
                    .STOP_INCREASE_TO_BASE -> null
                // غرفة التخفيض المفتوح غرفة الحجز الحالية كما
                // تكتبه الخدمة، لا نطاق مقطع الزيادة الماضي.
                GuestSettlementEngine.ReductionMeaning.BELOW_BASE ->
                    draftAdjustment("preview-reduce").copy(
                        adjustmentType = 0,
                        adjustmentMode = "per_night",
                        endHotelDay = adj.endHotelDay,
                        roomNumber = booking.roomNumber
                    )
                GuestSettlementEngine.ReductionMeaning.LUMP_SUM ->
                    draftAdjustment("preview-reduce").copy(
                        adjustmentType = 0,
                        adjustmentMode = "total",
                        endHotelDay = (lumpToDay ?: draft.fromDay).toString(),
                        roomNumber = booking.roomNumber
                    )
            }
            adjustments.map {
                if (it.localUuid == adj.localUuid) closed else it
            } + listOfNotNull(opened)
        }
        SettlementActionKind.CORRECT -> {
            if (adj == null || draft.amount <= 0) return null
            adjustments.map {
                if (it.localUuid == adj.localUuid) {
                    // التصحيح لا يغيّر غرفة الفترة في الخدمة.
                    draftAdjustment(adj.localUuid)
                        .copy(roomNumber = adj.roomNumber)
                } else {
                    it
                }
            }
        }
        SettlementActionKind.RETRO_CANCEL ->
            if (adj == null) null
            else adjustments.filter { it.localUuid != adj.localUuid }
    }
}


private fun fmt(amount: Long): String =
    CurrencyFormatter.formatAmount(amount.toDouble())

private fun fmtSigned(amount: Long): String =
    if (amount > 0) "+${fmt(amount)}" else fmt(amount)
