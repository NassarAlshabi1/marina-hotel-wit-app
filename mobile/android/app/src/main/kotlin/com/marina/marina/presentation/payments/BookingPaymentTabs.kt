package com.marina.marina.presentation.payments

import androidx.compose.material3.MaterialTheme

import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.automirrored.filled.Logout
import androidx.compose.material.icons.automirrored.filled.ReceiptLong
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
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.AddCircle
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.Discount
import androidx.compose.material.icons.filled.ErrorOutline
import androidx.compose.material.icons.filled.History
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material.icons.filled.RemoveCircleOutline
import androidx.compose.material.icons.filled.WarningAmber
import androidx.compose.material.icons.filled.CurrencyExchange
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.marina.marina.domain.util.BookingFinancials
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.ui.components.MarinaCard
import com.marina.marina.ui.components.MarinaCardVariant
import com.marina.marina.ui.theme.AppColors


@OptIn(ExperimentalMaterial3Api::class)

@Composable
internal fun NewPaymentTab(
    state: BookingPaymentUiState,
    onPay: (method: PayMethodUi, presetAmount: Double?, presetNotes: String?) -> Unit
) {
    val summary = state.summary ?: return
    if (summary.isFullyPaid) {
        // Dart l.707-722.
        Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
            Column(horizontalAlignment = Alignment.CenterHorizontally) {
                Icon(Icons.Filled.CheckCircle, null, modifier = Modifier.size(80.dp), tint = GreenPrimary)
                Spacer(Modifier.height(16.dp))
                Text("تم سداد المبلغ كاملاً", style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Bold)
                Spacer(Modifier.height(8.dp))
                Text("يمكنك الآن تسجيل مغادرة العميل", color = Grey600)
            }
        }
        return
    }
    Column(
        modifier = Modifier
            .fillMaxSize()
            .verticalScroll(rememberScrollState())
            .padding(horizontal = 12.dp, vertical = 10.dp)
    ) {
        Text("إضافة دفعة جديدة", style = MaterialTheme.typography.bodySmall, lineHeight = 16.sp, fontWeight = FontWeight.Bold)
        Spacer(Modifier.height(8.dp))

        // بطاقتا الطريقة (نقدي/تحويل فقط — Dart l.771-794).
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            PayMethodCard(PayMethodUi.CASH, Modifier.weight(1f)) { onPay(PayMethodUi.CASH, null, null) }
            PayMethodCard(PayMethodUi.TRANSFER, Modifier.weight(1f)) { onPay(PayMethodUi.TRANSFER, null, null) }
        }

        Spacer(Modifier.height(10.dp))
        Text("دفعات سريعة", style = MaterialTheme.typography.bodySmall, lineHeight = 16.sp, fontWeight = FontWeight.Bold, modifier = Modifier.fillMaxWidth())
        Spacer(Modifier.height(8.dp))

        // دفعات سريعة 25/50/75/100% من المتبقي، مقربة لريال صحيح
        // (75% من 10001 = 7501 لا 7500 بالاقتطاع) وبلا كسور.
        val remaining = BookingFinancials.wholeAmount(summary.remainingAmount)
        val quick25 = BookingFinancials.wholePercentage(remaining, 25)
        val quick50 = BookingFinancials.wholePercentage(remaining, 50)
        val quick75 = BookingFinancials.wholePercentage(remaining, 75)
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            QuickPaymentButton("25%", quick25.toInt(), Modifier.weight(1f)) {
                onPay(PayMethodUi.CASH, quick25, null)
            }
            QuickPaymentButton("50%", quick50.toInt(), Modifier.weight(1f)) {
                onPay(PayMethodUi.CASH, quick50, null)
            }
            QuickPaymentButton("75%", quick75.toInt(), Modifier.weight(1f)) {
                onPay(PayMethodUi.CASH, quick75, null)
            }
            QuickPaymentButton("100%", remaining.toInt(), Modifier.weight(1f)) {
                onPay(PayMethodUi.CASH, remaining, null)
            }
        }
    }
}

@Composable
internal fun PayMethodCard(method: PayMethodUi, modifier: Modifier = Modifier, onClick: () -> Unit) {
    MarinaCard(
        modifier = modifier,
        variant = MarinaCardVariant.Cell,
        borderColor = method.colorForTheme().copy(alpha = 0.3f),
        elevationDp = 2,
        onClick = onClick
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 10.dp, vertical = 10.dp),
            horizontalArrangement = Arrangement.Center,
            verticalAlignment = Alignment.CenterVertically
        ) {
            Icon(method.icon, null, tint = method.colorForTheme(), modifier = Modifier.size(16.dp))
            Spacer(Modifier.width(6.dp))
            Text(
                method.label,
                fontWeight = FontWeight.Bold, color = method.colorForTheme(), style = MaterialTheme.typography.labelSmall, lineHeight = 15.sp,
                textAlign = TextAlign.Center
            )
        }
    }
}

@Composable
internal fun QuickPaymentButton(
    label: String,
    amount: Int,
    modifier: Modifier = Modifier,
    onClick: () -> Unit
) {
    Button(
        onClick = onClick,
        enabled = amount > 0,
        modifier = modifier,
        colors = ButtonDefaults.buttonColors(
            containerColor = AppColors.PrimaryActionColor,
            contentColor = Color.White,
            disabledContainerColor = AppColors.PrimaryActionColor.copy(alpha = 0.3f)
        ),
        contentPadding = PaddingValues(horizontal = 4.dp, vertical = 8.dp),
        shape = RoundedCornerShape(8.dp)
    ) {
        Column(horizontalAlignment = Alignment.CenterHorizontally) {
            Text(label, fontWeight = FontWeight.Bold, style = MaterialTheme.typography.labelSmall, lineHeight = 15.sp)
            Spacer(Modifier.height(2.dp))
            Text(
                CurrencyFormatter.formatAmount(amount.toDouble()),
                fontSize = 11.sp, lineHeight = 15.sp,
                maxLines = 1
            )
        }
    }
}

// ---------------------------------------------------------------------------
// تبويب الإجراءات — Dart widgets/actions_tab.dart
// ---------------------------------------------------------------------------

@Composable
internal fun ActionsTab(
    state: BookingPaymentUiState,
    canDiscountPayments: Boolean,
    canVoidPayments: Boolean,
    canCheckoutBookings: Boolean,
    canCreateDebt: Boolean,
    onCheckout: () -> Unit,
    onEarlyCheckout: () -> Unit,
    onCancelToday: () -> Unit,
    onCreateDebt: () -> Unit,
    onDiscount: () -> Unit,
    onStatement: () -> Unit,
    onInvoice: () -> Unit,
    onPaymentHistory: () -> Unit
) {
    val summary = state.summary ?: return
    val booking = state.booking ?: return
    val hasRemainingBalance = summary.remainingAmount > 0
    val hasUnsettledDebt = summary.debtAmount > 0

    Column(
        modifier = Modifier
            .fillMaxSize()
            .verticalScroll(rememberScrollState())
            .padding(horizontal = 12.dp, vertical = 10.dp)
    ) {
        // شريط المتبقي / الدين (Dart l.106-152).
        if (hasRemainingBalance || hasUnsettledDebt) {
            MarinaCard(
                modifier = Modifier.fillMaxWidth(),
                variant = MarinaCardVariant.Cell,
                containerColor = if (hasUnsettledDebt) Red50 else Orange50,
                borderColor = if (hasUnsettledDebt) Red300 else Orange300,
                elevationDp = 2
            ) {
                Row(
                    modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 8.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Icon(
                        if (hasUnsettledDebt) Icons.Filled.ErrorOutline else Icons.Filled.WarningAmber,
                        null,
                        tint = if (hasUnsettledDebt) Red700 else Orange700,
                        modifier = Modifier.size(16.dp)
                    )
                    Spacer(Modifier.width(8.dp))
                    Text(
                        if (hasUnsettledDebt) {
                            "دين سابق: ${CurrencyFormatter.formatAmount(summary.debtAmount)} • متبقي: ${CurrencyFormatter.formatAmount(summary.displayRemainingAmount)}"
                        } else {
                            "متبقي: ${CurrencyFormatter.formatAmount(summary.displayRemainingAmount)}"
                        },
                        style = MaterialTheme.typography.labelSmall, lineHeight = 15.sp, fontWeight = FontWeight.Bold,
                        color = if (hasUnsettledDebt) Red900 else AppColors.WarningColor
                    )
                }
            }
            Spacer(Modifier.height(8.dp))
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                if (hasRemainingBalance && canCreateDebt) {
                    Button(
                        onClick = onCreateDebt,
                        modifier = Modifier.weight(1f),
                        colors = ButtonDefaults.buttonColors(containerColor = AppColors.WarningActionColor, contentColor = Color.White),
                        contentPadding = PaddingValues(horizontal = 8.dp, vertical = 8.dp),
                        shape = RoundedCornerShape(6.dp)
                    ) {
                        Icon(Icons.Filled.AddCircle, null, modifier = Modifier.size(14.dp))
                        Spacer(Modifier.width(4.dp))
                        Text("إنشاء دين", style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.Bold)
                    }
                }
                if (canDiscountPayments) {
                    Button(
                        onClick = onDiscount,
                        modifier = Modifier.weight(1f),
                        colors = ButtonDefaults.buttonColors(containerColor = AppColors.SuccessActionColor, contentColor = Color.White),
                        contentPadding = PaddingValues(horizontal = 8.dp, vertical = 8.dp),
                        shape = RoundedCornerShape(6.dp)
                    ) {
                        Icon(Icons.Filled.Discount, null, modifier = Modifier.size(14.dp))
                        Spacer(Modifier.width(4.dp))
                        Text("خصم مبلغ", style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.Bold)
                    }
                } else {
                    Button(
                        onClick = onDiscount,
                        modifier = Modifier.weight(1f),
                        colors = ButtonDefaults.buttonColors(containerColor = AppColors.PrimaryActionColor, contentColor = Color.White),
                        contentPadding = PaddingValues(horizontal = 8.dp, vertical = 8.dp),
                        shape = RoundedCornerShape(6.dp)
                    ) {
                        Icon(Icons.Filled.Lock, null, modifier = Modifier.size(14.dp))
                        Spacer(Modifier.width(4.dp))
                        Text("خصم (مقيد)", style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.Bold)
                    }
                }
            }
            Spacer(Modifier.height(8.dp))
        }

        // شبكة بطاقات الإجراءات 2×3 (Dart l.153-163 + actions_tab.dart).
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            ActionCard(
                "عرض الفاتورة الشاملة", "عرض وطباعة الفاتورة التفصيلية",
                Icons.AutoMirrored.Filled.ReceiptLong, TealPrimary, Modifier.weight(1f), onInvoice
            )
            ActionCard(
                "سجل المدفوعات", "عرض تاريخ جميع المدفوعات",
                Icons.Filled.History, PurplePrimary, Modifier.weight(1f), onPaymentHistory
            )
        }
        // المغادرة (عادية/مبكرة بمردودها) ببوابة bookings.checkout
        // الصريح أو bookings.update الفعلي أو المدير — تختفي البطاقتان
        // عمّن لا يملكها، والحارس نفسه في BookingPaymentViewModel.
        if (canCheckoutBookings) {
            Spacer(Modifier.height(8.dp))
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                ActionCard(
                    "تسجيل المغادرة",
                    if (summary.isFullyPaid) "تسجيل مغادرة العميل" else "تحذير: يوجد مبلغ متبقي!",
                    Icons.AutoMirrored.Filled.Logout,
                    if (summary.isFullyPaid) GreenPrimary else RedPrimary,
                    Modifier.weight(1f), onCheckout
                )
                ActionCard(
                    "مغادرة مبكرة / مردود", "حساب المردود عند مغادرة قبل الموعد",
                    Icons.Filled.CurrencyExchange, Amber700, Modifier.weight(1f), onEarlyCheckout
                )
            }
        }
        Spacer(Modifier.height(8.dp))
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            if (canVoidPayments) {
                ActionCard(
                    "إلغاء يوم إضافي", "إلغاء دفعة اليوم الفندقي المحتسبة بالخطأ",
                    Icons.Filled.RemoveCircleOutline, Red700, Modifier.weight(1f), onCancelToday
                )
            }
            ActionCard(
                "إرسال كشف حساب", "إرسال ملخص المدفوعات للعميل",
                Icons.AutoMirrored.Filled.Send, OrangePrimary, Modifier.weight(1f), onStatement
            )
        }

        Spacer(Modifier.height(8.dp))

        // بطاقة معلومات الحجز (Dart l.166-199).
        MarinaCard(variant = MarinaCardVariant.Section, elevationDp = 4) {
            Column(modifier = Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 10.dp)) {
                Text("معلومات الحجز", style = MaterialTheme.typography.bodySmall, lineHeight = 16.sp, fontWeight = FontWeight.Bold)
                Spacer(Modifier.height(6.dp))
                InfoRow("رقم الحجز", booking.localUuid.ifBlank { "${booking.id}" })
                InfoRow("تاريخ الوصول", booking.checkinDate.split(" ").firstOrNull() ?: booking.checkinDate)
                booking.checkoutDate?.let {
                    InfoRow("تاريخ المغادرة", it.split(" ").firstOrNull() ?: it)
                }
                InfoRow("الحالة", booking.status)
                booking.notes?.takeIf { it.isNotEmpty() }?.let {
                    InfoRow("ملاحظات", it)
                }
            }
        }
    }
}

/** بطاقة إجراء — Dart `_buildActionCard` (actions_tab.dart l.211-251). */
@Composable
internal fun ActionCard(
    title: String,
    subtitle: String,
    icon: androidx.compose.ui.graphics.vector.ImageVector,
    color: Color,
    modifier: Modifier = Modifier,
    onClick: () -> Unit
) {
    MarinaCard(
        modifier = modifier,
        variant = MarinaCardVariant.Cell,
        elevationDp = 2,
        onClick = onClick
    ) {
        Column(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 10.dp, vertical = 10.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.Center
        ) {
            Box(
                modifier = Modifier.size(28.dp).background(color.copy(alpha = 0.15f), CircleShape),
                contentAlignment = Alignment.Center
            ) {
                Icon(icon, null, modifier = Modifier.size(16.dp), tint = color)
            }
            Spacer(Modifier.height(6.dp))
            Text(
                title, style = MaterialTheme.typography.labelSmall, lineHeight = 14.sp, fontWeight = FontWeight.Bold, color = color,
                textAlign = TextAlign.Center, maxLines = 2, overflow = TextOverflow.Ellipsis
            )
            Spacer(Modifier.height(3.dp))
            Text(
                subtitle, fontSize = 11.sp, lineHeight = 15.sp, color = Grey600,
                textAlign = TextAlign.Center, maxLines = 2, overflow = TextOverflow.Ellipsis
            )
        }
    }
}

@Composable
internal fun InfoRow(label: String, value: String) {
    Row(modifier = Modifier.fillMaxWidth().padding(vertical = 3.dp)) {
        Text(label, fontSize = 11.sp, lineHeight = 15.sp, color = Grey600)
        Spacer(Modifier.width(12.dp))
        Text(value, style = MaterialTheme.typography.labelSmall, lineHeight = 15.sp, fontWeight = FontWeight.Bold, modifier = Modifier.weight(1f))
    }
}

// ---------------------------------------------------------------------------
// حوار الدفع — Dart `_showPaymentDialog` (l.992-1125)
// ---------------------------------------------------------------------------
