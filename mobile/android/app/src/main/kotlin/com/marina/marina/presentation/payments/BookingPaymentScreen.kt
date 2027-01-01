package com.marina.marina.presentation.payments

import androidx.compose.material3.MaterialTheme

import androidx.compose.material.icons.automirrored.filled.TrendingUp
import androidx.compose.material.icons.automirrored.filled.TrendingDown
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.AccountBalanceWallet
import androidx.compose.material.icons.filled.AddCircle
import androidx.compose.material.icons.filled.AttachMoney
import androidx.compose.material.icons.filled.Discount
import androidx.compose.material.icons.filled.History
import androidx.compose.material.icons.filled.Info
import androidx.compose.material.icons.filled.NightsStay
import androidx.compose.material.icons.filled.Schedule
import androidx.compose.material.icons.filled.TaskAlt
import androidx.compose.material.icons.filled.Update
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarDuration
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.SnackbarResult
import androidx.compose.material3.Tab
import androidx.compose.material3.TabRow
import androidx.compose.material3.TabRowDefaults.tabIndicatorOffset
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.setValue
import androidx.compose.runtime.getValue
import androidx.compose.runtime.LaunchedEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.hilt.navigation.compose.hiltViewModel
import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.util.BookingFinancials
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.presentation.common.CollectUiEvents
import com.marina.marina.presentation.common.HotelDayCrossingNotice
import com.marina.marina.presentation.common.rememberHotelDayCrossing
import com.marina.marina.presentation.common.rememberHotelDayKey
import com.marina.marina.ui.components.MarinaCard
import com.marina.marina.ui.components.MarinaCardVariant
import com.marina.marina.ui.components.MarinaStatusChip
import com.marina.marina.ui.components.MarinaTone
import com.marina.marina.ui.theme.AppColors
import com.marina.marina.ui.theme.AppTypography
import com.marina.marina.ui.theme.MarinaTheme
import com.marina.marina.util.PdfExporter
import com.marina.marina.components.MarinaBackButton
import com.marina.marina.components.MarinaTopAppBar
import com.marina.marina.components.MarinaToolbarActionButton
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

// ─── Theme-aware semantic shades used by payment and booking surfaces. ───
internal val GreenPrimary: Color
    @Composable get() = AppColors.SuccessColor
internal val Green50: Color
    @Composable get() = AppColors.SuccessContainerColor
internal val Green100: Color
    @Composable get() = AppColors.SuccessContainerColor
internal val Green200: Color
    @Composable get() = AppColors.SuccessContainerColor
internal val Green300: Color
    @Composable get() = AppColors.SuccessColor
internal val Green800: Color
    @Composable get() = AppColors.SuccessColor
internal val BluePrimary: Color
    @Composable get() = AppColors.InfoColor
internal val Blue50: Color
    @Composable get() = AppColors.InfoContainerColor
internal val Blue200: Color
    @Composable get() = AppColors.DividerColor
internal val OrangePrimary: Color
    @Composable get() = AppColors.WarningColor
internal val Orange50: Color
    @Composable get() = AppColors.WarningContainerColor
internal val Orange300: Color
    @Composable get() = AppColors.WarningContainerColor
internal val Orange700: Color
    @Composable get() = AppColors.WarningColor
internal val RedPrimary: Color
    @Composable get() = AppColors.DangerColor
internal val Red50: Color
    @Composable get() = AppColors.DangerContainerColor
internal val Red200: Color
    @Composable get() = AppColors.DangerContainerColor
internal val Red300: Color
    @Composable get() = AppColors.DangerContainerColor
internal val Red700: Color
    @Composable get() = AppColors.DangerColor
internal val Red900: Color
    @Composable get() = AppColors.DangerColor
internal val Amber700: Color
    @Composable get() = AppColors.WarningColor
internal val PurplePrimary: Color
    @Composable get() = AppColors.InfoColor
internal val TealPrimary: Color
    @Composable get() = AppColors.PrimaryColor
internal val Teal700 = AppColors.PrimaryActionColor
internal val IndigoPrimary: Color
    @Composable get() = AppColors.PrimaryColor
internal val BlueGrey: Color
    @Composable get() = AppColors.TextSecondary
internal val Grey300: Color
    @Composable get() = AppColors.DividerColor
internal val Grey50: Color
    @Composable get() = AppColors.LightGray
internal val Grey100: Color
    @Composable get() = AppColors.BackgroundColor
internal val Grey600: Color
    @Composable get() = AppColors.TextSecondary
internal val Grey700: Color
    @Composable get() = AppColors.TextPrimary

/** توجيه المالك 2026-12-16: حقول إدخال شاشة المدفوعات بخط 11 عريض. */
internal val PaymentInputTextStyle = AppTypography.bodySmall.copy(fontWeight = FontWeight.Bold)

/**
 * تراجع المالك 2026-12-23 عن تكبير خط شاشة معالجة المدفوعات: مقياس خط
 * محلي 0.9 لهذه الشاشة فقط، وباقي الشاشات والتحسينات كما هي. يُضرب في
 * مقياس خط النظام فتبقى إعدادات إمكانية الوصول للمستخدم محفوظة نسبيًا.
 */
@Composable
private fun PaymentProcessingTheme(content: @Composable () -> Unit) {
    MarinaTheme {
        val density = LocalDensity.current
        CompositionLocalProvider(
            LocalDensity provides Density(density.density, density.fontScale * 0.9f),
            content = content
        )
    }
}

/** طلب فتح حوار الدفع (Dart `_showPaymentDialog` arguments). */
internal data class PayDialogRequest(
    val method: PayMethodUi,
    val presetAmount: Double?,
    val presetNotes: String?,
    val isPendingBalance: Boolean,
    val isCumulativeBalance: Boolean = false
)

/**
 * معالجة المدفوعات — نقل 1:1 لـ booking_payment_screen.dart
 * (فرع feat/cloudflare-sync-execution):
 *
 *  • PaymentSummaryCard (بطاقة الملخص الملوّنة) + بطاقة «آخر مبلغ مدفوع».
 *  • تبويب «دفعة جديدة»: بطاقتا نقدي/تحويل + دفعات سريعة 25/50/75/100%.
 *  • تبويب «الإجراءات» (ActionsTab): 6 بطاقات إجراءات + شريط المتبقي/الدين +
 *    إنشاء دين + خصم المدير + معلومات الحجز.
 *  • حوارات: الدفع، التمديد التلقائي، تأكيد المغادرة، المغادرة المبكرة
 *    والمردود، إلغاء دفعة اليوم الفندقي، كشف الحساب (جدول + معاينة WhatsApp).
 */
@OptIn(ExperimentalMaterial3Api::class)

@Composable
fun BookingPaymentScreen(
    onBack: () -> Unit = {},
    onOpenPaymentHistory: () -> Unit = {},
    onOpenDebts: () -> Unit = {},
    isAdmin: Boolean = false,
    canVoidPayments: Boolean = false,
    canDiscountPayments: Boolean = false,
    canCreatePayment: Boolean = false,
    canCheckoutBookings: Boolean = false,
    canCreateDebt: Boolean = false,
    viewModel: BookingPaymentViewModel = hiltViewModel()
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val snackbarHostState = remember { SnackbarHostState() }
    var snackbarTone by remember { mutableStateOf(MsgTone.INFO) }

    var selectedTab by remember { mutableIntStateOf(0) }
    var payRequest by remember { mutableStateOf<PayDialogRequest?>(null) }
    var showCheckoutConfirm by remember { mutableStateOf(false) }
    var showEarlyCheckout by remember { mutableStateOf(false) }
    var showCancelToday by remember { mutableStateOf(false) }
    var showCreateDebt by remember { mutableStateOf(false) }
    var showDiscount by remember { mutableStateOf(false) }
    var showStatement by remember { mutableStateOf(false) }
    var isGeneratingInvoice by remember { mutableStateOf(false) }
    var showSavingBlock by remember { mutableStateOf(false) }

    LaunchedEffect(Unit) { viewModel.setAdmin(isAdmin) }

    // الحوارات المالية تبقى حتى نتيجة الحفظ: عند انتقال
    // isSaving من true إلى false تُغلق كلها وحوار الحفظ معاً —
    // لا فخ حوار بلا زر بعد انتهاء العملية.
    var wasSaving by remember { mutableStateOf(false) }
    LaunchedEffect(state.isSaving) {
        if (state.isSaving) {
            wasSaving = true
        } else if (wasSaving) {
            wasSaving = false
            showSavingBlock = false
            payRequest = null
            showCheckoutConfirm = false
            showEarlyCheckout = false
            showCancelToday = false
            showCreateDebt = false
            showDiscount = false
        }
    }

    // أحداث ما بعد الحفظ تسلسليًا وبالهوية: رسالة النتيجة، ثم واتساب،
    // ثم التنقل. الاستهلاك عند بدء كل حدث يمنع التكرار عند التدوير،
    // ولا يمسح حدثًا أحدث وصل أثناء عرض Snackbar.
    CollectUiEvents(
        state = viewModel.state,
        queue = { it.events },
        consume = viewModel::consumeEvent
    ) { event ->
        when (event) {
            is BookingPaymentEvent.Message -> {
                snackbarTone = event.tone
                val result = snackbarHostState.showSnackbar(
                    message = event.text,
                    actionLabel = event.action,
                    duration = if (event.action != null) {
                        SnackbarDuration.Long
                    } else {
                        SnackbarDuration.Short
                    }
                )
                if (result == SnackbarResult.ActionPerformed &&
                    event.action == "عرض الديون"
                ) {
                    onOpenDebts()
                }
            }
            is BookingPaymentEvent.WhatsApp -> {
                // Dart يرسل واتساب تلقائياً؛ لا خدمة واتساب في Kotlin —
                // يُعرض كإجراء سناك-بار.
                val send = snackbarHostState.showSnackbar(
                    message = "تم التسجيل — إرسال رسالة واتساب للنزيل؟",
                    actionLabel = "إرسال",
                    duration = SnackbarDuration.Short
                ) == SnackbarResult.ActionPerformed
                if (send) {
                    PdfExporter.openWhatsAppText(
                        context,
                        event.phone,
                        event.message
                    )
                }
            }
            BookingPaymentEvent.Finished -> onBack()
        }
    }

    // Dart PopScope(canPop: !_isSaving) — منع الرجوع أثناء الحفظ.
    BackHandler(enabled = state.isSaving) { showSavingBlock = true }

    // Dart `_showEarlyCheckoutDialog` guards (l.2041-2074): snackbars بدل الحوار.
    fun guardEarlyCheckout() {
        val booking = state.booking ?: return
        val early = BookingFinancials.earlyCheckout(
            booking, state.roomPrice, state.summary?.paidAmount ?: 0.0, state.nights,
            adjustments = state.adjustments
        )
        when {
            early == null -> {
                snackbarTone = MsgTone.INFO
                scope.launch {
                    snackbarHostState.showSnackbar(
                        "لا يوجد مغادرة مبكرة — الحجز انتهى أو لا يوجد تاريخ مغادرة مخطط"
                    )
                }
            }
            early.unusedNights <= 0 -> {
                snackbarTone = MsgTone.INFO
                scope.launch { snackbarHostState.showSnackbar("لا توجد ليالي غير مستخدمة للرد") }
            }
            else -> showEarlyCheckout = true
        }
    }

    // «عرض الفاتورة الشاملة»: توليد ومشاركة مباشران بـ scope.launch ككشف
    // الحساب والإيصال. لا LaunchedEffect مشروط بعلم يُطفأ داخل الأثر نفسه:
    // إطفاء العلم كان يزيل الأثر من التركيب فيُلغي كوروتينه قبل اكتمال
    // توليد PDF على IO، ويبتلع catch الإلغاء فلا يظهر شيء إطلاقاً.
    fun shareInvoice() {
        if (isGeneratingInvoice) return
        val invoiceState = state
        val booking = invoiceState.booking
        if (booking == null || invoiceState.summary == null) {
            snackbarTone = MsgTone.ERROR
            scope.launch {
                snackbarHostState.showSnackbar(
                    "خطأ في إنشاء الفاتورة: بيانات الحجز غير مكتملة"
                )
            }
            return
        }
        // يُرفع العلم تزامنياً قبل الإطلاق حتى لا يمر نقر ثانٍ قبل بدء الكوروتين.
        isGeneratingInvoice = true
        scope.launch {
            val error = runInvoiceGeneration(
                build = {
                    withContext(Dispatchers.IO) {
                        buildInvoiceFile(context, invoiceState)
                    }
                },
                share = { file ->
                    PdfExporter.sharePdf(
                        context, file,
                        "فاتورة - ${booking.guestName} - غرفة ${booking.roomNumber}"
                    )
                },
                onGeneratingChange = { isGeneratingInvoice = it }
            )
            if (error != null) {
                snackbarTone = MsgTone.ERROR
                snackbarHostState.showSnackbar(error)
            }
        }
    }

    PaymentProcessingTheme {
        Scaffold(
            containerColor = AppColors.BackgroundColor,
            // بلا شريط تقدم مزامنة: الرفع التلقائي صامت لا يهز الشاشة.
            snackbarHost = { PaymentSnackbarHost(snackbarHostState, snackbarTone) },
            topBar = {
                MarinaTopAppBar(
                    title = { Text("معالجة المدفوعات", style = AppTypography.titleLarge) },
                    navigationIcon = {
                        // زر الرجوع يمر بنفس حارس الحفظ كرجوع النظام.
                        MarinaBackButton(onClick = {
                            if (state.isSaving) showSavingBlock = true else onBack()
                        })
                    },
                    // Dart actions: IconButton(Icons.history, tooltip: 'سجل المدفوعات').
                    actions = {
                        MarinaToolbarActionButton(onClick = onOpenPaymentHistory) {
                            Icon(Icons.Filled.History, contentDescription = "سجل المدفوعات")
                        }
                    },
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

                state.booking == null -> Box(
                    modifier = Modifier.fillMaxSize().padding(padding),
                    contentAlignment = Alignment.Center
                ) { Text("الحجز غير موجود", style = AppTypography.bodyLarge, color = AppColors.TextSecondary) }

                HotelTimeEngine.parseDate(state.booking!!.checkinDate) == null -> Box(
                    modifier = Modifier.fillMaxSize().padding(padding),
                    contentAlignment = Alignment.Center
                ) { Text("خطأ: تاريخ الوصول للحجز غير صالح.") }

                else -> {
                    val booking = state.booking!!
                    Column(modifier = Modifier.fillMaxSize().padding(padding)) {
                        PaymentSummaryCard(
                            state = state,
                            onAddBalancePayment = {
                                if (canCreatePayment) {
                                    payRequest = PayDialogRequest(
                                        PayMethodUi.CASH, null, "رصيد تراكمي للنزيل",
                                        isPendingBalance = false,
                                        isCumulativeBalance = true
                                    )
                                } else {
                                    snackbarTone = MsgTone.ERROR
                                    scope.launch {
                                        snackbarHostState.showSnackbar(
                                            "⚠️ ليست لديك صلاحية تسجيل دفعة"
                                        )
                                    }
                                }
                            }
                        )
                        state.summary?.lastPayment?.let { LastPaymentCard(it) }
                        Spacer(Modifier.height(8.dp))
                        // شريط التبويبات الدائري (Dart l.539-561).
                        Box(
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(horizontal = 12.dp)
                                .background(
                                    androidx.compose.material3.MaterialTheme.colorScheme.surfaceVariant,
                                    RoundedCornerShape(25.dp)
                                )
                        ) {
                            TabRow(
                                selectedTabIndex = selectedTab,
                                containerColor = Color.Transparent,
                                indicator = { positions ->
                                    if (selectedTab < positions.size) {
                                        Box(
                                            Modifier
                                                .tabIndicatorOffset(positions[selectedTab])
                                                .fillMaxHeight()
                                                .padding(4.dp)
                                                .background(
                                                    AppColors.PrimaryActionColor,
                                                    RoundedCornerShape(25.dp)
                                                )
                                        )
                                    }
                                },
                                divider = {}
                            ) {
                                Tab(
                                    selected = selectedTab == 0,
                                    onClick = { selectedTab = 0 },
                                    // لون النص المحدد الافتراضي = primary وهو لون
                                    // خلفية المؤشر نفسه، فكان النص مختفيًا داخل
                                    // التبويب؛ يُثبَّت أبيض ناصعًا فوق المؤشر.
                                    selectedContentColor = Color.White,
                                    unselectedContentColor = AppColors.TextPrimary,
                                    text = {
                                        Text(
                                            "دفعة جديدة", fontSize = 13.sp, lineHeight = 16.sp,
                                            fontWeight = if (selectedTab == 0) FontWeight.Bold else FontWeight.Normal
                                        )
                                    }
                                )
                                Tab(
                                    selected = selectedTab == 1,
                                    onClick = { selectedTab = 1 },
                                    selectedContentColor = Color.White,
                                    unselectedContentColor = AppColors.TextPrimary,
                                    text = {
                                        Text(
                                            "الإجراءات", fontSize = 13.sp, lineHeight = 16.sp,
                                            fontWeight = if (selectedTab == 1) FontWeight.Bold else FontWeight.Normal
                                        )
                                    }
                                )
                            }
                        }
                        Box(modifier = Modifier.weight(1f)) {
                            when (selectedTab) {
                                0 -> NewPaymentTab(
                                    state = state,
                                    onPay = { method, preset, notes ->
                                        if (canCreatePayment) {
                                            payRequest = PayDialogRequest(method, preset, notes, false)
                                        } else {
                                            snackbarTone = MsgTone.ERROR
                                            scope.launch {
                                                snackbarHostState.showSnackbar(
                                                    "⚠️ ليست لديك صلاحية تسجيل دفعة"
                                                )
                                            }
                                        }
                                    }
                                )
                                1 -> ActionsTab(
                                    state = state,
                                    canDiscountPayments = canDiscountPayments,
                                    canVoidPayments = canVoidPayments,
                                    canCheckoutBookings = canCheckoutBookings,
                                    canCreateDebt = canCreateDebt,
                                    onCheckout = { showCheckoutConfirm = true },
                                    onEarlyCheckout = { guardEarlyCheckout() },
                                    onCancelToday = { showCancelToday = true },
                                    onCreateDebt = { showCreateDebt = true },
                                    onDiscount = {
                                        if (canDiscountPayments) {
                                            showDiscount = true
                                        } else {
                                            snackbarTone = MsgTone.ERROR
                                            scope.launch {
                                                snackbarHostState.showSnackbar(
                                                    "⚠️ ليست لديك صلاحية الخصم — راجع مدير النظام"
                                                )
                                            }
                                        }
                                    },
                                    onStatement = {
                                        if (booking.guestPhone.isBlank()) {
                                            snackbarTone = MsgTone.ERROR
                                            scope.launch {
                                                snackbarHostState.showSnackbar("لا يوجد رقم هاتف للعميل")
                                            }
                                        } else {
                                            showStatement = true
                                        }
                                    },
                                    onInvoice = { shareInvoice() },
                                    onPaymentHistory = onOpenPaymentHistory
                                )
                            }
                        }
                    }
                }
            }
        }
    }

    // -------------------------------------------------------------------------
    // الحوارات
    // -------------------------------------------------------------------------

    payRequest?.let { request ->
        PaymentDialog(
            request = request,
            isSaving = state.isSaving,
            onDismiss = { payRequest = null },
            onConfirm = { amount, notes, previewDay, crossingAck ->
                viewModel.processPayment(
                    amount = amount,
                    method = request.method.db,
                    notes = notes,
                    isPendingBalance = request.isPendingBalance,
                    isCumulativeBalance = request.isCumulativeBalance,
                    previewHotelDayKey = previewDay,
                    crossingAcknowledged = crossingAck
                )
            }
        )
    }

    state.receipt?.let { receipt ->
        ReceiptDialog(
            receipt = receipt,
            onDismiss = { viewModel.consumeReceipt() },
            onPrint = {
                viewModel.consumeReceipt()
                scope.launch {
                    try {
                        val file = withContext(Dispatchers.IO) {
                            buildReceiptFile(context, state, receipt)
                        }
                        PdfExporter.printPdf(context, file, "إيصال استلام")
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        snackbarHostState.showSnackbar(
                            "خطأ في طباعة الإيصال: ${e.message ?: "تعذر توليد PDF"}"
                        )
                    }
                }
            },
            onShare = {
                viewModel.consumeReceipt()
                scope.launch {
                    try {
                        val file = withContext(Dispatchers.IO) {
                            buildReceiptFile(context, state, receipt)
                        }
                        PdfExporter.sharePdf(context, file, "إيصال استلام")
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        snackbarHostState.showSnackbar(
                            "خطأ في إنشاء الإيصال: ${e.message ?: "تعذر توليد PDF"}"
                        )
                    }
                }
            }
        )
    }

    state.extensionProposal?.let { proposal ->
        val currentHotelDayKey = rememberHotelDayKey()
        val crossing = rememberHotelDayCrossing(
            proposal.previewHotelDayKey.ifBlank { currentHotelDayKey }
        )
        // Dart l.1615-1706: حوار تسجيل دفعة مع تمديد.
        AlertDialog(
            onDismissRequest = { viewModel.dismissExtensionProposal() },
            title = {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Icon(Icons.Filled.Update, null, tint = IndigoPrimary)
                    Spacer(Modifier.width(8.dp))
                    Text("تسجيل دفعة مع تمديد")
                }
            },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    Text("المبلغ يتجاوز المتبقي. سيتم تمديد الحجز تلقائياً:")
                    Spacer(Modifier.height(12.dp))
                    Text("المبلغ المتبقي الحالي: ${CurrencyFormatter.formatAmount(proposal.remaining)}")
                    Text("المبلغ الفائض: ${CurrencyFormatter.formatAmount(proposal.surplus)}")
                    Text(
                        "سيتم إضافة: ${proposal.extraNights} " +
                            "${if (proposal.extraNights == 1) "ليلة" else "ليالي"} قادمة",
                        fontWeight = FontWeight.Bold,
                        color = IndigoPrimary
                    )
                    Spacer(Modifier.height(8.dp))
                    Text(
                        "سيتم تحديث تاريخ المغادرة وإضافة الليالي الجديدة",
                        color = AppColors.TextSecondary,
                        style = MaterialTheme.typography.bodySmall
                    )
                    HotelDayCrossingNotice(
                        crossing = crossing,
                        currentHotelDayKey = currentHotelDayKey
                    )
                }
            },
            confirmButton = {
                Button(
                    onClick = {
                        viewModel.confirmExtensionAndPay(
                            previewHotelDayKey =
                                crossing.openedHotelDayKey,
                            crossingAcknowledged =
                                !crossing.needsAcknowledgement(
                                    currentHotelDayKey
                                )
                        )
                    },
                    enabled = !state.isSaving &&
                        !crossing.needsAcknowledgement(
                            currentHotelDayKey
                        ),
                    colors = ButtonDefaults.buttonColors(containerColor = AppColors.PrimaryActionColor, contentColor = Color.White)
                ) { Text("تأكيد التمديد والدفع", color = Color.White) }
            },
            dismissButton = {
                TextButton(onClick = { viewModel.dismissExtensionProposal() }) { Text("إلغاء") }
            }
        )
    }

    state.surplusChoice?.let { choice ->
        val currentHotelDayKey = rememberHotelDayKey()
        val crossing = rememberHotelDayCrossing(
            choice.previewHotelDayKey.ifBlank { currentHotelDayKey }
        )
        val crossingBlocked =
            crossing.needsAcknowledgement(currentHotelDayKey)
        // المبلغ يتجاوز متبقياً موجباً — المستخدم يختار المعالجة:
        // تفاوض، تمديد، أو إبقاؤه رصيداً تراكمياً دائناً.
        AlertDialog(
            onDismissRequest = { viewModel.dismissSurplusChoice() },
            title = {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Icon(Icons.Filled.Info, null, tint = IndigoPrimary)
                    Spacer(Modifier.width(8.dp))
                    Text("المبلغ يتجاوز المتبقي")
                }
            },
            text = {
                Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    Text("المبلغ المتبقي الحالي: ${CurrencyFormatter.formatAmount(choice.remaining)}")
                    Text("المبلغ الفائض: ${CurrencyFormatter.formatAmount(choice.surplus)}")
                    Spacer(Modifier.height(8.dp))
                    Text("كيف تريد معالجة المبلغ الفائض؟", fontWeight = FontWeight.Bold)
                    Spacer(Modifier.height(8.dp))
                    // توجيه المالك: الدفع التراكمي رصيد حقيقي — خيار ثالث
                    // يقبل الدفعة رصيداً دائناً بلا تمديد ولا تفاوض.
                    HotelDayCrossingNotice(
                        crossing = crossing,
                        currentHotelDayKey = currentHotelDayKey
                    )
                    OutlinedButton(
                        onClick = { viewModel.chooseKeepAsCumulativeBalance() },
                        enabled = !crossingBlocked,
                        modifier = Modifier.fillMaxWidth()
                    ) {
                        Icon(Icons.Filled.AccountBalanceWallet, null)
                        Spacer(Modifier.width(4.dp))
                        Text("إبقاؤه رصيداً تراكمياً")
                    }
                    Text(
                        "سيُسجَّل رصيداً دائناً للنزيل يُخصم من ليالٍ قادمة",
                        color = AppColors.TextSecondary,
                        style = MaterialTheme.typography.bodySmall
                    )
                }
            },
            confirmButton = {
                Button(
                    onClick = { viewModel.chooseNegotiateRate() },
                    enabled = !crossingBlocked,
                    colors = ButtonDefaults.buttonColors(containerColor = IndigoPrimary, contentColor = Color.White)
                ) {
                    Icon(Icons.Filled.AttachMoney, null)
                    Spacer(Modifier.width(4.dp))
                    Text("التفاوض على سعر الغرفة")
                }
            },
            dismissButton = {
                Row {
                    TextButton(onClick = { viewModel.dismissSurplusChoice() }) { Text("إلغاء") }
                    OutlinedButton(
                        onClick = { viewModel.chooseExtendStay() },
                        enabled = !crossingBlocked
                    ) {
                        Icon(Icons.Filled.Update, null)
                        Spacer(Modifier.width(4.dp))
                        Text("تمديد الإقامة")
                    }
                }
            }
        )
    }

    state.negotiatedRatePrompt?.let { prompt ->
        NegotiatedRateDialog(
            prompt = prompt,
            isSaving = state.isSaving,
            onDismiss = { viewModel.dismissNegotiatedRatePrompt() },
            onConfirm = { increase, day, reason, overlapAck, legacyAck,
                previewDay, crossingAck ->
                viewModel.confirmNegotiatedRateAndPay(
                    increase, day, reason, overlapAck, legacyAck,
                    previewDay, crossingAck
                )
            }
        )
    }

    if (showSavingBlock && state.isSaving) {
        // Dart PopScope dialog: 'جاري الحفظ'.
        AlertDialog(
            onDismissRequest = {},
            title = {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    CircularProgressIndicator(modifier = Modifier.size(20.dp), strokeWidth = 2.dp)
                    Spacer(Modifier.width(12.dp))
                    Text("جاري الحفظ")
                }
            },
            text = { Text("يرجى الانتظار حتى يتم حفظ الدفعة...") },
            confirmButton = {}
        )
    }

    if (showCheckoutConfirm) {
        CheckoutConfirmDialog(
            state = state,
            onDismiss = { showCheckoutConfirm = false },
            onConfirm = { previewDay, crossingAck, checkoutAtMillis ->
                viewModel.completeCheckout(previewDay, crossingAck, checkoutAtMillis)
            }
        )
    }

    if (showEarlyCheckout) {
        EarlyCheckoutDialog(
            state = state,
            onDismiss = { showEarlyCheckout = false },
            onConfirmRefund = { refund, unused, actual,
                previewDay, crossingAck ->
                viewModel.processEarlyCheckout(
                    refund, unused, actual, previewDay, crossingAck
                )
            },
            onCheckoutOnly = { previewDay, crossingAck ->
                viewModel.completeCheckout(previewDay, crossingAck)
            }
        )
    }

    if (showCancelToday) {
        CancelTodayDialog(
            state = state,
            onDismiss = { showCancelToday = false },
            onConfirm = { previewDay, crossingAck ->
                viewModel.cancelTodayPayments(previewDay, crossingAck)
            }
        )
    }

    if (showCreateDebt) {
        val currentHotelDayKey = rememberHotelDayKey()
        val crossing = rememberHotelDayCrossing(currentHotelDayKey)
        val remaining = state.summary?.remainingAmount ?: 0.0
        if (remaining > 0) {
            AlertDialog(
                onDismissRequest = { showCreateDebt = false },
                title = {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Icon(Icons.Filled.AddCircle, null, tint = OrangePrimary)
                        Spacer(Modifier.width(8.dp))
                        Text("إنشاء دين بالمبلغ المتبقي")
                    }
                },
                text = {
                    Column {
                    Text(
                        "سيتم إنشاء دين بقيمة ${CurrencyFormatter.formatAmount(remaining)} " +
                            "للنزيل ${state.booking?.guestName ?: ""} (غرفة ${state.booking?.roomNumber ?: ""}).\n\n" +
                            "الدين سيُضاف تلقائياً إلى قائمة الديون ويمكن متابعته " +
                            "وسداد لاحقاً.\n\nهل تريد المتابعة؟"
                    )
                    HotelDayCrossingNotice(
                        crossing = crossing,
                        currentHotelDayKey = currentHotelDayKey
                    )
                    }
                },
                confirmButton = {
                    Button(
                        onClick = {
                            viewModel.createDebtFromRemainingBalance(
                                previewHotelDayKey =
                                    crossing.openedHotelDayKey,
                                crossingAcknowledged =
                                    !crossing.needsAcknowledgement(
                                        currentHotelDayKey
                                    )
                            )
                        },
                        enabled = !crossing.needsAcknowledgement(
                            currentHotelDayKey
                        ),
                        colors = ButtonDefaults.buttonColors(
                            containerColor = AppColors.WarningActionColor,
                            contentColor = Color.White
                        )
                    ) { Text("إنشاء الدين", color = Color.White) }
                },
                dismissButton = {
                    TextButton(onClick = { showCreateDebt = false }) { Text("إلغاء") }
                }
            )
        } else {
            showCreateDebt = false
        }
    }

    if (showDiscount) {
        DiscountDialog(
            state = state,
            onDismiss = { showDiscount = false },
            onApply = { amount, reason, overlapAck, legacyAck,
                previewDay, crossingAck ->
                viewModel.applyAdminDiscount(
                    amount, reason, overlapAck, legacyAck,
                    previewDay, crossingAck
                )
            }
        )
    }

    if (showStatement) {
        StatementDialog(
            state = state,
            onBuildStatement = { viewModel.buildAccountStatement() },
            onShareText = { message ->
                val phone = BookingFinancials.cleanAndFormatPhone(state.booking?.guestPhone ?: "")
                PdfExporter.openWhatsAppText(context, phone.ifBlank { null }, message)
            },
            onSharePdf = {
                val booking = state.booking ?: return@StatementDialog
                scope.launch {
                    try {
                        val file = withContext(Dispatchers.IO) {
                            buildGuestStatementFile(context, state)
                        }
                        PdfExporter.sharePdf(
                            context, file,
                            "كشف حساب - ${booking.guestName} - غرفة ${booking.roomNumber}"
                        )
                    } catch (e: CancellationException) {
                        throw e
                    } catch (e: Exception) {
                        snackbarHostState.showSnackbar(
                            "خطأ في إنشاء كشف الحساب: ${e.message ?: "تعذر توليد PDF"}"
                        )
                    }
                }
            },
            onDismiss = { showStatement = false }
        )
    }

    if (isGeneratingInvoice) {
        AlertDialog(
            onDismissRequest = {},
            title = {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    CircularProgressIndicator(modifier = Modifier.size(20.dp), strokeWidth = 2.dp)
                    Spacer(Modifier.width(12.dp))
                    Text("جاري توليد الفاتورة")
                }
            },
            text = { Text("يرجى الانتظار حتى يتم إنشاء الفاتورة الشاملة...") },
            confirmButton = {}
        )
    }
}

// ---------------------------------------------------------------------------
// بطاقة الملخص — Dart widgets/payment_summary_card.dart
// ---------------------------------------------------------------------------

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun PaymentSummaryCard(
    state: BookingPaymentUiState,
    onAddBalancePayment: () -> Unit
) {
    val booking = state.booking ?: return
    val summary = state.summary ?: return
    val fullyPaid = summary.isFullyPaid

    val borderColor = if (fullyPaid) Green200 else Blue200

    MarinaCard(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 12.dp, vertical = 4.dp),
        variant = MarinaCardVariant.Section,
        containerColor = if (fullyPaid) Green50 else Blue50,
        borderColor = borderColor,
        // توجيه المالك 2026-12-16: رفع مستوى بطاقات الشاشة (ظل/ارتفاع).
        elevationDp = 4
    ) {
        Column(modifier = Modifier.padding(horizontal = 14.dp, vertical = 10.dp)) {
            // صف معلومات النزيل.
            Row(verticalAlignment = Alignment.Top) {
                Box(
                    modifier = Modifier.size(36.dp).background(AppColors.PrimaryActionColor, CircleShape),
                    contentAlignment = Alignment.Center
                ) {
                    Text(booking.roomNumber, color = Color.White, fontWeight = FontWeight.Bold, fontSize = 13.sp)
                }
                Spacer(Modifier.width(12.dp))
                Column(modifier = Modifier.weight(1f)) {
                    Text(booking.guestName, style = MaterialTheme.typography.bodyMedium, lineHeight = 18.sp, fontWeight = FontWeight.Bold, color = AppColors.TextPrimary)
                    Text(
                        "غرفة ${booking.roomNumber}${if (booking.guestPhone.isNotBlank()) " • ${booking.guestPhone}" else ""}",
                        style = MaterialTheme.typography.labelSmall, lineHeight = 15.sp, fontWeight = FontWeight.Bold, color = Grey600
                    )
                    // توجيه المالك 2026-12-13: نص نوع الهوية («بطاقة شخصية») أُزيل —
                    // يُعرض رقم الهوية فقط إن وُجد، وسطر الجنسية أُزيل بالكامل.
                    if (booking.guestIdNumber.isNotEmpty()) {
                        Text(booking.guestIdNumber, fontSize = 11.sp, lineHeight = 15.sp, color = Grey600)
                    }
                    val checkin = HotelTimeEngine.parseDate(booking.checkinDate)
                    // توجيه المالك 2026-12-16: نص تاريخ الوصول بحجم 10،
                    // وسطرا «المغادرة المخططة» و«المغادرة التلقائية» بتاريخيهما
                    // غير مرئيين في بطاقة الملخص (عرض فقط — منطق الحساب كما هو).
                    Text(
                        "الوصول: ${checkin?.let { HotelTimeEngine.formatDisplay(it) } ?: "—"}",
                        fontSize = 11.sp, lineHeight = 14.sp, color = Grey600
                    )
                    booking.actualCheckout?.let { raw ->
                        HotelTimeEngine.parseDate(raw)?.let {
                            Text(
                                "المغادرة الفعلي: ${HotelTimeEngine.formatDisplay(it)}",
                                fontSize = 11.sp, lineHeight = 15.sp, color = GreenPrimary
                            )
                        }
                    }
                }
                Spacer(Modifier.width(8.dp))
                // شارة الحالة.
                MarinaStatusChip(
                    text = if (fullyPaid) "مكتمل الدفع" else "دفع جزئي",
                    tone = if (fullyPaid) MarinaTone.Success else MarinaTone.Warning
                )
            }

            Spacer(Modifier.height(8.dp))

            // صف الرقائق التفصيلية (Dart l.264-329). كان Row بتمرير أفقي
            // فتُقصّ الرقائق الزائدة عند الحافة اليسرى؛ FlowRow يلفّها
            // إلى سطر تالٍ داخل البطاقة دون قصّ.
            FlowRow(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(6.dp),
                verticalArrangement = Arrangement.spacedBy(6.dp)
            ) {
                SummaryDetailChip(Icons.Filled.AttachMoney, "سعر الليلة", CurrencyFormatter.formatAmount(summary.roomRate), BlueGrey)
                SummaryDetailChip(
                    Icons.Filled.TaskAlt, "الليالي الفعلية", "${summary.nightsCount}",
                    if (summary.nightsCount > summary.expectedNights) OrangePrimary else GreenPrimary
                )
                val hasNotCheckedOut = booking.actualCheckout == null
                val nowIsAfterCutoff = HotelTimeEngine.isAfterCutoff(System.currentTimeMillis())
                if (hasNotCheckedOut && nowIsAfterCutoff &&
                    summary.nightsCount > summary.expectedNights
                ) {
                    MarinaStatusChip(
                        text = "+${summary.nightsCount - summary.expectedNights} ليلة بعد 14:00",
                        tone = MarinaTone.Warning,
                        icon = Icons.Filled.Schedule
                    )
                }
                if (summary.debtAmount > 0) {
                    MarinaStatusChip(
                        text = "يوجد دين ${CurrencyFormatter.formatAmount(summary.debtAmount)}",
                        tone = MarinaTone.Danger,
                        icon = Icons.Filled.Warning
                    )
                }
                // التخفيض/الزيادة لكل المستخدمين بلا استثناء.
                if (booking.discount > 0) {
                    SummaryDetailChip(Icons.Filled.Discount, "التخفيض", CurrencyFormatter.formatAmount(BookingFinancials.wholeAmount(booking.discount)), PurplePrimary)
                }
                if (summary.normalNights > 0) {
                    SummaryDetailChip(Icons.Filled.NightsStay, "ليالي عادية", "${summary.normalNights}", BlueGrey)
                }
                if (summary.discountedNights > 0) {
                    SummaryDetailChip(
                        Icons.AutoMirrored.Filled.TrendingDown, "ليالي مخفضة",
                        "${summary.discountedNights} (-${CurrencyFormatter.formatAmount(summary.totalDiscount)})",
                        PurplePrimary
                    )
                }
                if (summary.surchargeNights > 0) {
                    SummaryDetailChip(
                        Icons.AutoMirrored.Filled.TrendingUp, "ليالي مزادة",
                        "${summary.surchargeNights} (+${CurrencyFormatter.formatAmount(summary.totalSurcharge)})",
                        TealPrimary
                    )
                }
            }

            // فوق سقف الليالي: تجميد معلن على الدفتر المخزن —
            // الرقم المعروض دفتري لا نمو جديد ولا صفر مضلل.
            if (summary.nightCountResult is
                    HotelTimeEngine.NightCountResult.OverCap
            ) {
                Spacer(Modifier.height(8.dp))
                Text(
                    "تجاوزت الإقامة سقف 366 ليلة — المستحق مجمّد على " +
                        "دفتر الليالي المخزن، راجع تاريخ الدخول",
                    style = MaterialTheme.typography.bodySmall,
                    color = AppColors.WarningColor
                )
            }

            if (state.unknownBaseDays.isNotEmpty()) {
                Spacer(Modifier.height(8.dp))
                Text(
                    com.marina.marina.domain.util.GuestSettlementEngine
                        .unknownBaseMessage(state.unknownBaseDays),
                    style = MaterialTheme.typography.bodySmall,
                    color = AppColors.WarningColor
                )
            }

            Spacer(Modifier.height(8.dp))

            // شريط تقدم الدفع (Dart l.332-356).
            Column {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween
                ) {
                    Text("تقدم الدفع", fontWeight = FontWeight.Bold, style = MaterialTheme.typography.labelSmall, lineHeight = 15.sp)
                    Text("${summary.paidPercentage.toInt()}%", fontWeight = FontWeight.Bold, style = MaterialTheme.typography.labelSmall, lineHeight = 15.sp)
                }
                Spacer(Modifier.height(4.dp))
                LinearProgressIndicator(
                    progress = { (summary.paidPercentage / 100.0).coerceIn(0.0, 1.0).toFloat() },
                    modifier = Modifier.fillMaxWidth().height(2.dp),
                    color = if (fullyPaid) GreenPrimary else BluePrimary,
                    trackColor = Grey300
                )
            }

            Spacer(Modifier.height(8.dp))

            // رقائق المبالغ الأربع (Dart l.358-377).
            Row(modifier = Modifier.fillMaxWidth()) {
                SummaryAmountChip("الإجمالي", summary.totalAmount, BluePrimary, Modifier.weight(1f))
                Spacer(Modifier.width(6.dp))
                SummaryAmountChip("المدفوع", summary.paidAmount, GreenPrimary, Modifier.weight(1f))
                Spacer(Modifier.width(6.dp))
                SummaryAmountChip(
                    "المتبقي", summary.displayRemainingAmount,
                    if (summary.remainingAmount > 0) RedPrimary else GreenPrimary,
                    Modifier.weight(1f)
                )
                Spacer(Modifier.width(6.dp))
                SummaryAmountChip("مدفوع اليوم", summary.todayPaidAmount, IndigoPrimary, Modifier.weight(1f))
            }

            // الرصيد الدائن: الزيادة عن الإجمالي تظهر كاملة العرض برقمها
            // الكامل، لا متبقياً سالباً مقصوصاً داخل رقاقة ضيقة. يُرد
            // نقداً عند المغادرة (قرار المالك) ولا يُلغى من الحساب.
            if (summary.creditAmount > 0) {
                Spacer(Modifier.height(8.dp))
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .background(GreenPrimary.copy(alpha = 0.15f), RoundedCornerShape(10.dp))
                        .border(1.dp, GreenPrimary.copy(alpha = 0.4f), RoundedCornerShape(10.dp))
                        .padding(horizontal = 12.dp, vertical = 8.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween
                ) {
                    Text(
                        "رصيد دائن للنزيل",
                        style = MaterialTheme.typography.bodyMedium,
                        fontWeight = FontWeight.Bold, color = GreenPrimary, maxLines = 1
                    )
                    Text(
                        CurrencyFormatter.formatAmount(summary.creditAmount),
                        style = MaterialTheme.typography.bodyMedium,
                        fontWeight = FontWeight.Bold, color = GreenPrimary, maxLines = 1
                    )
                }
            }

            Spacer(Modifier.height(8.dp))

            // زر الرصيد التراكمي (Dart l.380-399).
            // توجيه المالك 2026-12-13: زر أصغر (ارتفاع 30dp، خط 8sp، أيقونة 10dp).
            Button(
                onClick = onAddBalancePayment,
                modifier = Modifier.fillMaxWidth().height(30.dp),
                colors = ButtonDefaults.buttonColors(containerColor = AppColors.PrimaryActionColor, contentColor = Color.White),
                contentPadding = PaddingValues(vertical = 2.dp),
                shape = RoundedCornerShape(10.dp)
            ) {
                Icon(Icons.Filled.AccountBalanceWallet, null, modifier = Modifier.size(10.dp))
                Spacer(Modifier.width(4.dp))
                Text("إضافة دفعة رصيد تراكمي", fontWeight = FontWeight.Bold, style = MaterialTheme.typography.labelSmall)
            }
        }
    }
}

@Composable
private fun SummaryDetailChip(icon: androidx.compose.ui.graphics.vector.ImageVector, label: String, value: String, color: Color) {
    Row(
        modifier = Modifier
            .background(color.copy(alpha = 0.1f), RoundedCornerShape(6.dp))
            .border(1.dp, color.copy(alpha = 0.3f), RoundedCornerShape(6.dp))
            .padding(horizontal = 8.dp, vertical = 4.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Icon(icon, null, modifier = Modifier.size(12.dp), tint = color)
        Spacer(Modifier.width(4.dp))
        Text("$label: ", style = MaterialTheme.typography.labelSmall, lineHeight = 15.sp, color = color, fontWeight = FontWeight.Bold)
        Text(value, style = MaterialTheme.typography.labelSmall, lineHeight = 15.sp, color = color, fontWeight = FontWeight.Bold)
    }
}

@Composable
private fun SummaryAmountChip(label: String, amount: Double, color: Color, modifier: Modifier = Modifier) {
    MarinaCard(
        modifier = modifier,
        variant = MarinaCardVariant.Cell,
        containerColor = color.copy(alpha = 0.1f),
        borderColor = color.copy(alpha = 0.3f),
        elevationDp = 2
    ) {
        Column(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 6.dp, vertical = 6.dp),
            horizontalAlignment = Alignment.CenterHorizontally
        ) {
            Text(label, style = MaterialTheme.typography.labelSmall, lineHeight = 15.sp, color = color, fontWeight = FontWeight.Bold, maxLines = 1)
            Spacer(Modifier.height(2.dp))
            // رقم طويل يُصغَّر خطه بدل قصّ أرقامه عند حافة الرقاقة.
            val amountText = CurrencyFormatter.formatAmount(amount)
            Text(
                amountText,
                style = MaterialTheme.typography.labelSmall,
                fontSize = when {
                    amountText.length <= 7 -> 11.sp
                    amountText.length <= 9 -> 10.sp
                    else -> 9.sp
                },
                lineHeight = 14.sp, color = color, fontWeight = FontWeight.Bold,
                maxLines = 1, softWrap = false
            )
        }
    }
}

/**
 * Dart `_buildLastPaymentCard` (l.609-641) — المبلغ مع تاريخ الدفع
 * (توجيه المالك 2026-12-13: الشريط يعرض تاريخ الدفع أيضاً)، بالتنسيق
 * نفسه المستعمل في سجل المدفوعات المفصّل (yyyy/MM/dd) وبصمته على
 * `payment.paymentDate` كي لا يُعاد الحساب عند كل إعادة تركيب.
 * توجيه المالك 2026-12-13: ارتفاع أصغر — حشو رأسي 8→4dp والمبلغ 13→12sp.
 */
@Composable
private fun LastPaymentCard(payment: Payment) {
    // التاريخ المعروض هو اليوم الفندقي المحسوم لا التقويمي: دفعة
    // 2026-12-25 01:00 تُعرض 2026/12/24 (حدّ 14:01)، والمفتاح
    // المخزّن يغلب التاريخ كما في كل تصنيف دفعات اليوم.
    val dateText = remember(payment.hotelDayKey, payment.paymentDate) {
        HotelTimeEngine.resolvePaymentHotelDayKey(payment.hotelDayKey, payment.paymentDate)
            ?.replace('-', '/')
            ?: payment.paymentDate.take(10).replace('-', '/')
    }
    MarinaCard(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 12.dp),
        containerColor = Green50,
        borderColor = Green200,
        elevationDp = 4
    ) {
        // توجيه المالك 2026-12-16: النص والمبلغ على نفس المستوى،
        // والتاريخ تحت المبلغ مباشرة، بهوامش ارتفاع أقل.
        Row(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 14.dp, vertical = 8.dp),
            verticalAlignment = Alignment.Top
        ) {
            Text(
                "آخر مبلغ مدفوع",
                style = MaterialTheme.typography.labelSmall, lineHeight = 15.sp, fontWeight = FontWeight.Bold,
                color = Grey700,
                modifier = Modifier.weight(1f)
            )
            Spacer(Modifier.width(12.dp))
            Column(horizontalAlignment = Alignment.End) {
                Text(
                    CurrencyFormatter.formatAmount(BookingFinancials.wholeAmount(payment.amount)),
                    style = MaterialTheme.typography.bodySmall, lineHeight = 15.sp,
                    fontWeight = FontWeight.Bold, color = Green800
                )
                Spacer(Modifier.height(2.dp))
                Text(
                    dateText,
                    fontSize = 11.sp, lineHeight = 15.sp,
                    color = Grey600
                )
            }
        }
    }
}

// ---------------------------------------------------------------------------
// تبويب دفعة جديدة (Dart _buildNewPaymentTab + _buildPaymentForm)
// ---------------------------------------------------------------------------
