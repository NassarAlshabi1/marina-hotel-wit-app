package com.marina.marina.presentation.payments

import androidx.compose.material.icons.automirrored.filled.TrendingUp
import androidx.compose.material.icons.automirrored.filled.TrendingDown
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.automirrored.filled.Chat
import androidx.compose.material.icons.automirrored.filled.Logout
import androidx.compose.material.icons.automirrored.filled.ReceiptLong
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
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.AccountBalanceWallet
import androidx.compose.material.icons.filled.AddCircle
import androidx.compose.material.icons.filled.AttachMoney
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.Discount
import androidx.compose.material.icons.filled.ErrorOutline
import androidx.compose.material.icons.filled.History
import androidx.compose.material.icons.filled.Info
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material.icons.filled.MoneyOff
import androidx.compose.material.icons.filled.NightsStay
import androidx.compose.material.icons.filled.RemoveCircleOutline
import androidx.compose.material.icons.filled.Schedule
import androidx.compose.material.icons.filled.Share
import androidx.compose.material.icons.filled.TaskAlt
import androidx.compose.material.icons.filled.Update
import androidx.compose.material.icons.filled.Visibility
import androidx.compose.material.icons.filled.VisibilityOff
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material.icons.filled.WarningAmber
import androidx.compose.material.icons.filled.CurrencyExchange
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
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
import androidx.compose.runtime.LaunchedEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.marina.marina.ui.components.SyncProgressBanner
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.hilt.navigation.compose.hiltViewModel
import com.marina.marina.domain.model.Payment
import com.marina.marina.domain.util.BookingFinancials
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.HotelTimeEngine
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
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

// ─── Theme-aware semantic shades used by payment and booking surfaces. ───
private val GreenPrimary: Color
    @Composable get() = AppColors.SuccessColor
private val Green50: Color
    @Composable get() = AppColors.SuccessContainerColor
private val Green100: Color
    @Composable get() = AppColors.SuccessContainerColor
private val Green200: Color
    @Composable get() = AppColors.SuccessContainerColor
private val Green300: Color
    @Composable get() = AppColors.SuccessColor
private val Green800: Color
    @Composable get() = AppColors.SuccessColor
private val BluePrimary: Color
    @Composable get() = AppColors.InfoColor
private val Blue50: Color
    @Composable get() = AppColors.InfoContainerColor
private val Blue200: Color
    @Composable get() = AppColors.DividerColor
private val OrangePrimary: Color
    @Composable get() = AppColors.WarningColor
private val Orange50: Color
    @Composable get() = AppColors.WarningContainerColor
private val Orange300: Color
    @Composable get() = AppColors.WarningContainerColor
private val Orange700: Color
    @Composable get() = AppColors.WarningColor
private val RedPrimary: Color
    @Composable get() = AppColors.DangerColor
private val Red50: Color
    @Composable get() = AppColors.DangerContainerColor
private val Red200: Color
    @Composable get() = AppColors.DangerContainerColor
private val Red300: Color
    @Composable get() = AppColors.DangerContainerColor
private val Red700: Color
    @Composable get() = AppColors.DangerColor
private val Red900: Color
    @Composable get() = AppColors.DangerColor
private val Amber700: Color
    @Composable get() = AppColors.WarningColor
private val PurplePrimary: Color
    @Composable get() = AppColors.InfoColor
private val TealPrimary: Color
    @Composable get() = AppColors.PrimaryColor
private val Teal700 = AppColors.PrimaryActionColor
private val IndigoPrimary: Color
    @Composable get() = AppColors.PrimaryColor
private val BlueGrey: Color
    @Composable get() = AppColors.TextSecondary
private val Grey300: Color
    @Composable get() = AppColors.DividerColor
private val Grey50: Color
    @Composable get() = AppColors.LightGray
private val Grey100: Color
    @Composable get() = AppColors.BackgroundColor
private val Grey600: Color
    @Composable get() = AppColors.TextSecondary
private val Grey700: Color
    @Composable get() = AppColors.TextPrimary

/** توجيه المالك 2026-12-16: حقول إدخال شاشة المدفوعات بخط 11 عريض. */
private val PaymentInputTextStyle = TextStyle(fontSize = 12.sp, fontWeight = FontWeight.Bold)

/** طلب فتح حوار الدفع (Dart `_showPaymentDialog` arguments). */
private data class PayDialogRequest(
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

    // سناك-بار النتائج — ألوان Dart (أخضر/أحمر/برتقالي) + إجراء اختياري.
    LaunchedEffect(state.message, state.error) {
        val msg = state.error ?: state.message ?: return@LaunchedEffect
        snackbarTone = state.tone
        val result = snackbarHostState.showSnackbar(
            message = msg,
            actionLabel = state.action,
            duration = if (state.action != null) SnackbarDuration.Long else SnackbarDuration.Short
        )
        if (result == SnackbarResult.ActionPerformed && state.action == "عرض الديون") {
            onOpenDebts()
        }
        viewModel.consumeMessage()
    }

    // Dart يرسل واتساب تلقائياً؛ لا خدمة واتساب في Kotlin — يُعرض كإجراء سناك-بار.
    LaunchedEffect(state.whatsappMessage) {
        state.whatsappMessage?.let { msg ->
            val phone = state.booking?.let { BookingFinancials.cleanAndFormatPhone(it.guestPhone) }
            if (phone.isNullOrBlank()) {
                viewModel.consumeMessage()
            } else {
                val send = snackbarHostState.showSnackbar(
                    message = "تم التسجيل — إرسال رسالة واتساب للنزيل؟",
                    actionLabel = "إرسال",
                    duration = SnackbarDuration.Short
                ) == SnackbarResult.ActionPerformed
                if (send) PdfExporter.openWhatsAppText(context, phone, msg)
                viewModel.consumeMessage()
            }
        }
    }
    LaunchedEffect(state.finished) { if (state.finished) onBack() }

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

    MarinaTheme {
        Scaffold(
            containerColor = AppColors.BackgroundColor,
            snackbarHost = {
                Column {
                    PaymentSnackbarHost(snackbarHostState, snackbarTone)
                    SyncProgressBanner(viewModel.syncState)
                }
            },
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
            onConfirm = { amount, notes ->
                viewModel.processPayment(
                    amount = amount,
                    method = request.method.db,
                    notes = notes,
                    isPendingBalance = request.isPendingBalance,
                    isCumulativeBalance = request.isCumulativeBalance
                )
                payRequest = null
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
                        PdfExporter.sharePdf(context, file, "إيصال استلام")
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
                        fontSize = 12.sp
                    )
                }
            },
            confirmButton = {
                Button(
                    onClick = { viewModel.confirmExtensionAndPay() },
                    colors = ButtonDefaults.buttonColors(containerColor = AppColors.PrimaryActionColor, contentColor = Color.White)
                ) { Text("تأكيد التمديد والدفع", color = Color.White) }
            },
            dismissButton = {
                TextButton(onClick = { viewModel.dismissExtensionProposal() }) { Text("إلغاء") }
            }
        )
    }

    state.surplusChoice?.let { choice ->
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
                    OutlinedButton(
                        onClick = { viewModel.chooseKeepAsCumulativeBalance() },
                        modifier = Modifier.fillMaxWidth()
                    ) {
                        Icon(Icons.Filled.AccountBalanceWallet, null)
                        Spacer(Modifier.width(4.dp))
                        Text("إبقاؤه رصيداً تراكمياً")
                    }
                    Text(
                        "سيُسجَّل رصيداً دائناً للنزيل يُخصم من ليالٍ قادمة",
                        color = AppColors.TextSecondary,
                        fontSize = 12.sp
                    )
                }
            },
            confirmButton = {
                Button(
                    onClick = { viewModel.chooseNegotiateRate() },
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
                    OutlinedButton(onClick = { viewModel.chooseExtendStay() }) {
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
            onDismiss = { viewModel.dismissNegotiatedRatePrompt() },
            onConfirm = { increase -> viewModel.confirmNegotiatedRateAndPay(increase) }
        )
    }

    if (showSavingBlock) {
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
            onConfirm = {
                viewModel.completeCheckout()
                showCheckoutConfirm = false
            }
        )
    }

    if (showEarlyCheckout) {
        EarlyCheckoutDialog(
            state = state,
            onDismiss = { showEarlyCheckout = false },
            onConfirmRefund = { refund, unused, actual ->
                viewModel.processEarlyCheckout(refund, unused, actual)
                showEarlyCheckout = false
            },
            onCheckoutOnly = {
                viewModel.completeCheckout()
                showEarlyCheckout = false
            }
        )
    }

    if (showCancelToday) {
        CancelTodayDialog(
            state = state,
            onDismiss = { showCancelToday = false },
            onConfirm = {
                viewModel.cancelTodayPayments()
                showCancelToday = false
            }
        )
    }

    if (showCreateDebt) {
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
                    Text(
                        "سيتم إنشاء دين بقيمة ${CurrencyFormatter.formatAmount(remaining)} " +
                            "للنزيل ${state.booking?.guestName ?: ""} (غرفة ${state.booking?.roomNumber ?: ""}).\n\n" +
                            "الدين سيُضاف تلقائياً إلى قائمة الديون ويمكن متابعته " +
                            "وسداد لاحقاً.\n\nهل تريد المتابعة؟"
                    )
                },
                confirmButton = {
                    Button(
                        onClick = {
                            viewModel.createDebtFromRemainingBalance()
                            showCreateDebt = false
                        },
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
            onApply = {
                viewModel.applyAdminDiscount(it)
                showDiscount = false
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
private fun PaymentSummaryCard(state: BookingPaymentUiState, onAddBalancePayment: () -> Unit) {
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
                    Text(booking.guestName, fontSize = 14.sp, lineHeight = 18.sp, fontWeight = FontWeight.Bold, color = AppColors.TextPrimary)
                    Text(
                        "غرفة ${booking.roomNumber}${if (booking.guestPhone.isNotBlank()) " • ${booking.guestPhone}" else ""}",
                        fontSize = 11.sp, lineHeight = 15.sp, fontWeight = FontWeight.Bold, color = Grey600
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

            Spacer(Modifier.height(8.dp))

            // شريط تقدم الدفع (Dart l.332-356).
            Column {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween
                ) {
                    Text("تقدم الدفع", fontWeight = FontWeight.Bold, fontSize = 11.sp, lineHeight = 15.sp)
                    Text("${summary.paidPercentage.toInt()}%", fontWeight = FontWeight.Bold, fontSize = 11.sp, lineHeight = 15.sp)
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
                SummaryAmountChip("المتبقي", summary.remainingAmount, RedPrimary, Modifier.weight(1f))
                Spacer(Modifier.width(6.dp))
                SummaryAmountChip("مدفوع اليوم", summary.todayPaidAmount, IndigoPrimary, Modifier.weight(1f))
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
                Text("إضافة دفعة رصيد تراكمي", fontWeight = FontWeight.Bold, fontSize = 11.sp)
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
        Text("$label: ", fontSize = 11.sp, lineHeight = 15.sp, color = color, fontWeight = FontWeight.Bold)
        Text(value, fontSize = 11.sp, lineHeight = 15.sp, color = color, fontWeight = FontWeight.Bold)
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
            Text(label, fontSize = 11.sp, lineHeight = 15.sp, color = color, fontWeight = FontWeight.Bold, maxLines = 1)
            Spacer(Modifier.height(2.dp))
            Text(CurrencyFormatter.formatAmount(amount), fontSize = 11.sp, lineHeight = 14.sp, color = color, fontWeight = FontWeight.Bold, maxLines = 1)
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
    val dateText = remember(payment.paymentDate) {
        val millis = HotelTimeEngine.parseDate(payment.paymentDate)
        if (millis != null) {
            SimpleDateFormat("yyyy/MM/dd", Locale.US).format(Date(millis))
        } else {
            payment.paymentDate.take(10)
        }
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
                fontSize = 11.sp, lineHeight = 15.sp, fontWeight = FontWeight.Bold,
                color = Grey700,
                modifier = Modifier.weight(1f)
            )
            Spacer(Modifier.width(12.dp))
            Column(horizontalAlignment = Alignment.End) {
                Text(
                    CurrencyFormatter.formatAmount(BookingFinancials.wholeAmount(payment.amount)),
                    fontSize = 12.sp, lineHeight = 15.sp,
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

@Composable
private fun NewPaymentTab(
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
                Text("تم سداد المبلغ كاملاً", fontSize = 14.sp, fontWeight = FontWeight.Bold)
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
        Text("إضافة دفعة جديدة", fontSize = 12.sp, lineHeight = 16.sp, fontWeight = FontWeight.Bold)
        Spacer(Modifier.height(8.dp))

        // بطاقتا الطريقة (نقدي/تحويل فقط — Dart l.771-794).
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            PayMethodCard(PayMethodUi.CASH, Modifier.weight(1f)) { onPay(PayMethodUi.CASH, null, null) }
            PayMethodCard(PayMethodUi.TRANSFER, Modifier.weight(1f)) { onPay(PayMethodUi.TRANSFER, null, null) }
        }

        Spacer(Modifier.height(10.dp))
        Text("دفعات سريعة", fontSize = 12.sp, lineHeight = 16.sp, fontWeight = FontWeight.Bold, modifier = Modifier.fillMaxWidth())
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
private fun PayMethodCard(method: PayMethodUi, modifier: Modifier = Modifier, onClick: () -> Unit) {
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
                fontWeight = FontWeight.Bold, color = method.colorForTheme(), fontSize = 11.sp, lineHeight = 15.sp,
                textAlign = TextAlign.Center
            )
        }
    }
}

@Composable
private fun QuickPaymentButton(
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
            Text(label, fontWeight = FontWeight.Bold, fontSize = 11.sp, lineHeight = 15.sp)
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
private fun ActionsTab(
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
                            "دين سابق: ${CurrencyFormatter.formatAmount(summary.debtAmount)} • متبقي: ${CurrencyFormatter.formatAmount(summary.remainingAmount)}"
                        } else {
                            "متبقي: ${CurrencyFormatter.formatAmount(summary.remainingAmount)}"
                        },
                        fontSize = 11.sp, lineHeight = 15.sp, fontWeight = FontWeight.Bold,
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
                        Text("إنشاء دين", fontSize = 11.sp, fontWeight = FontWeight.Bold)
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
                        Text("خصم مبلغ", fontSize = 11.sp, fontWeight = FontWeight.Bold)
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
                        Text("خصم (مقيد)", fontSize = 11.sp, fontWeight = FontWeight.Bold)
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
                Text("معلومات الحجز", fontSize = 12.sp, lineHeight = 16.sp, fontWeight = FontWeight.Bold)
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
private fun ActionCard(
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
                title, fontSize = 11.sp, lineHeight = 14.sp, fontWeight = FontWeight.Bold, color = color,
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
private fun InfoRow(label: String, value: String) {
    Row(modifier = Modifier.fillMaxWidth().padding(vertical = 3.dp)) {
        Text(label, fontSize = 11.sp, lineHeight = 15.sp, color = Grey600)
        Spacer(Modifier.width(12.dp))
        Text(value, fontSize = 11.sp, lineHeight = 15.sp, fontWeight = FontWeight.Bold, modifier = Modifier.weight(1f))
    }
}

// ---------------------------------------------------------------------------
// حوار الدفع — Dart `_showPaymentDialog` (l.992-1125)
// ---------------------------------------------------------------------------

@Composable
private fun PaymentDialog(
    request: PayDialogRequest,
    isSaving: Boolean,
    onDismiss: () -> Unit,
    onConfirm: (amount: Double, notes: String?) -> Unit
) {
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
                OutlinedTextField(
                    textStyle = PaymentInputTextStyle,
                    value = amount,
                    onValueChange = { amount = CurrencyFormatter.normalizeAmountInput(it); amountError = null },
                    modifier = Modifier.fillMaxWidth(),
                    label = { Text("المبلغ*", fontSize = 12.sp, fontWeight = FontWeight.Bold) },
                    isError = amountError != null,
                    supportingText = amountError?.let { { Text(it, fontSize = 12.sp, fontWeight = FontWeight.Bold) } },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                    singleLine = true
                )
                if (request.method == PayMethodUi.CARD) {
                    OutlinedTextField(
                        textStyle = PaymentInputTextStyle,
                        value = cardDigits,
                        onValueChange = { cardDigits = CurrencyFormatter.normalizeAmountInput(it).take(4) },
                        modifier = Modifier.fillMaxWidth(),
                        label = { Text("آخر 4 أرقام من البطاقة", fontSize = 12.sp, fontWeight = FontWeight.Bold) },
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                        singleLine = true
                    )
                }
                if (request.method == PayMethodUi.TRANSFER) {
                    OutlinedTextField(
                        textStyle = PaymentInputTextStyle,
                        value = bank,
                        onValueChange = { bank = it },
                        modifier = Modifier.fillMaxWidth(),
                        label = { Text("اسم البنك", fontSize = 12.sp, fontWeight = FontWeight.Bold) },
                        singleLine = true
                    )
                }
                if (request.method == PayMethodUi.TRANSFER || request.method == PayMethodUi.CHECK) {
                    OutlinedTextField(
                        textStyle = PaymentInputTextStyle,
                        value = reference,
                        onValueChange = { reference = CurrencyFormatter.normalizeDigits(it) },
                        modifier = Modifier.fillMaxWidth(),
                        label = { Text("رقم المرجع/الشيك", fontSize = 12.sp, fontWeight = FontWeight.Bold) },
                        singleLine = true
                    )
                }
                OutlinedTextField(
                    textStyle = PaymentInputTextStyle,
                    value = notes,
                    onValueChange = { notes = it },
                    modifier = Modifier.fillMaxWidth(),
                    label = { Text("ملاحظات (اختياري)", fontSize = 12.sp, fontWeight = FontWeight.Bold) },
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
                    onConfirm(parsed, notes.ifBlank { null })
                },
                enabled = !isSaving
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
private fun NegotiatedRateDialog(
    prompt: NegotiatedRatePrompt,
    onDismiss: () -> Unit,
    onConfirm: (increasePerNight: Int) -> Unit
) {
    var increaseText by remember { mutableStateOf("") }

    val increase = CurrencyFormatter.parseWholeInt(increaseText)
    val errorText = when {
        increaseText.isBlank() -> null
        increase == null -> "أدخل رقماً صحيحاً"
        increase < 1 -> "أدخل زيادة أكبر من صفر"
        increase > MAX_NEGOTIATED_PER_NIGHT_INCREASE ->
            "الحد الأقصى للزيادة ${CurrencyFormatter.formatAmount(MAX_NEGOTIATED_PER_NIGHT_INCREASE.toDouble())} ريال لليلة"
        else -> null
    }
    val valid = increase != null && errorText == null

    // معاينة لحظية بحتة بالسعر الفعلي الصافي وريالات صحيحة،
    // والرصيد بعد الدفعة موقّع: السالب رصيد دائن لا يُقصّ صفراً.
    val preview = BookingFinancials.negotiatedRatePreview(
        stayTotal = prompt.stayTotal,
        nightsCount = prompt.nightsCount,
        remaining = prompt.remaining,
        amount = prompt.amount,
        increasePerNight = if (valid) increase!! else 0
    )
    val newNightlyRate = preview.newEffectiveRate
    val newStayTotal = preview.newStayTotal
    val remainingAfter = preview.remainingAfter

    AlertDialog(
        onDismissRequest = onDismiss,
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
                OutlinedTextField(
                    textStyle = PaymentInputTextStyle,
                    value = increaseText,
                    onValueChange = { increaseText = CurrencyFormatter.normalizeAmountInput(it) },
                    modifier = Modifier.fillMaxWidth(),
                    label = { Text("الزيادة لكل ليلة (ريال)", fontSize = 12.sp, fontWeight = FontWeight.Bold) },
                    isError = errorText != null,
                    supportingText = errorText?.let { { Text(it, fontSize = 12.sp, fontWeight = FontWeight.Bold) } },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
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
                        color = AppColors.TextSecondary, fontSize = 12.sp
                    )
                }
            }
        },
        confirmButton = {
            Button(
                onClick = { if (valid) onConfirm(increase!!) },
                enabled = valid,
                colors = ButtonDefaults.buttonColors(containerColor = IndigoPrimary, contentColor = Color.White)
            ) {
                Icon(Icons.Filled.CheckCircle, null)
                Spacer(Modifier.width(4.dp))
                Text("اعتماد السعر الجديد والدفع")
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("إلغاء") }
        }
    )
}

/** إيصال نجاح الدفعة — Dart `_showReceiptDialog` (l.1832-1864). */
@Composable
private fun ReceiptDialog(
    receipt: PaymentReceiptUi,
    onDismiss: () -> Unit,
    onPrint: () -> Unit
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
            Button(onClick = onPrint) { Text("طباعة إيصال") }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("إغلاق") }
        }
    )
}

// ---------------------------------------------------------------------------
// حوار تأكيد المغادرة — Dart `_showCheckoutConfirmation` (l.1936-2039)
// ---------------------------------------------------------------------------

@Composable
private fun CheckoutConfirmDialog(
    state: BookingPaymentUiState,
    onDismiss: () -> Unit,
    onConfirm: () -> Unit
) {
    val summary = state.summary ?: return
    // متبقي الملخص نفسه: يشمل الخصم الكلي والليلي والزيادة والصفر
    // الحقيقي — لا مجموع دفتر خام يتجاهل الخصم الكلي فيحذّر خطأً.
    val effectiveRemaining = summary.remainingAmount
    val hasRemaining = effectiveRemaining > 0
    // قرار المالك: الرصيد الدائن يُرد نقداً عند المغادرة بتأكيد صريح.
    val creditRefund = summary.creditAmount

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
                                    fontWeight = FontWeight.Bold, color = RedPrimary, fontSize = 16.sp
                                )
                            }
                            Spacer(Modifier.height(12.dp))
                            Text(
                                "⚠️ سيتم خصم المبلغ من راتبكم",
                                fontWeight = FontWeight.Bold, color = RedPrimary, fontSize = 14.sp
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
                                    color = GreenPrimary, fontSize = 16.sp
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
                Text("هل تريد تسجيل مغادرة العميل وتحرير الغرفة؟")
            }
        },
        confirmButton = {
            Button(
                onClick = onConfirm,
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
private fun EarlyCheckoutDialog(
    state: BookingPaymentUiState,
    onDismiss: () -> Unit,
    onConfirmRefund: (refund: Double, unused: Int, actual: Int) -> Unit,
    onCheckoutOnly: () -> Unit
) {
    val booking = state.booking ?: return
    val summary = state.summary ?: return
    val early = BookingFinancials.earlyCheckout(
        booking, state.roomPrice, summary.paidAmount, state.nights,
        adjustments = state.adjustments
    ) ?: return
    val dateFmt = remember { SimpleDateFormat("dd/MM/yyyy", Locale.US) }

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
                                fontWeight = FontWeight.Bold, color = GreenPrimary, fontSize = 16.sp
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
                            early.actualNights
                        )
                    },
                    colors = ButtonDefaults.buttonColors(containerColor = AppColors.SuccessActionColor, contentColor = Color.White)
                ) {
                    Icon(Icons.Filled.CheckCircle, null, modifier = Modifier.size(18.dp))
                    Spacer(Modifier.width(4.dp))
                    Text("تأكيد المغادرة والمردود")
                }
            } else {
                Button(
                    onClick = onCheckoutOnly,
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
private fun RefundInfoRow(label: String, value: String, valueColor: Color? = null) {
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
private fun CancelTodayDialog(
    state: BookingPaymentUiState,
    onDismiss: () -> Unit,
    onConfirm: () -> Unit
) {
    val hotelDay = HotelTimeEngine.currentHotelDayKey()
    // بمفتاح اليوم الفندقي المحلول لا ببادئة التاريخ التقويمي.
    val todays = BookingFinancials.paymentsForHotelDay(state.payments, hotelDay)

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
                            fontWeight = FontWeight.Bold, fontSize = 14.sp, color = RedPrimary
                        )
                    }
                }
                Spacer(Modifier.height(12.dp))
                Text(
                    "⚠️ سيتم حذف دفعات اليوم الفندقي فقط. سجل خروج النزيل منفصل عبر زر \"تسجيل المغادرة\".",
                    fontSize = 12.sp, color = Grey600
                )
                Spacer(Modifier.height(12.dp))
                Text("تفاصيل المدفوعات المراد إلغاؤها:", fontWeight = FontWeight.Bold, fontSize = 12.sp)
                Spacer(Modifier.height(8.dp))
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
                            fontWeight = FontWeight.Bold, fontSize = 11.sp, color = RedPrimary
                        )
                    }
                }
            }
        },
        confirmButton = {
            Button(
                onClick = onConfirm,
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
private fun DiscountDialog(
    state: BookingPaymentUiState,
    onDismiss: () -> Unit,
    onApply: (Double) -> Unit
) {
    val booking = state.booking ?: return
    val summary = state.summary ?: return
    var amountText by remember { mutableStateOf("") }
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
                DialogInfoRow("المتبقي", CurrencyFormatter.formatAmount(summary.remainingAmount))
                if (booking.discount > 0) {
                    DialogInfoRow("خصم حالي", CurrencyFormatter.formatAmount(BookingFinancials.wholeAmount(booking.discount)))
                }
                DialogInfoRow(
                    "أقصى خصم (لا ليالٍ مجانية)",
                    CurrencyFormatter.formatAmount(maxDiscount)
                )
                HorizontalDivider(modifier = Modifier.padding(vertical = 6.dp))
                Text("مبلغ الخصم الجديد:", fontSize = 12.sp, fontWeight = FontWeight.Bold)
                Spacer(Modifier.height(4.dp))
                OutlinedTextField(
                    textStyle = PaymentInputTextStyle,
                    value = amountText,
                    onValueChange = { amountText = CurrencyFormatter.normalizeAmountInput(it) },
                    modifier = Modifier.fillMaxWidth(),
                    placeholder = { Text("0", fontSize = 12.sp, fontWeight = FontWeight.Bold) },
                    suffix = { Text("ريال", fontSize = 12.sp, fontWeight = FontWeight.Bold) },
                    leadingIcon = { Icon(Icons.Filled.AttachMoney, null, modifier = Modifier.size(18.dp)) },
                    isError = hasFraction || exceedsCap,
                    supportingText = when {
                        hasFraction -> {
                            { Text("مبلغ الخصم يجب أن يكون بدون كسور", fontSize = 11.sp, fontWeight = FontWeight.Bold) }
                        }
                        exceedsCap -> {
                            {
                                Text(
                                    "لا ليالٍ مجانية: أقصى خصم ${CurrencyFormatter.formatAmount(maxDiscount)} ريال (ريال واحد على الأقل لكل ليلة)",
                                    fontSize = 11.sp, fontWeight = FontWeight.Bold
                                )
                            }
                        }
                        else -> null
                    },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                    singleLine = true
                )
                Spacer(Modifier.height(4.dp))
                Text(
                    "سيتم إضافة هذا المبلغ إلى الخصم الحالي وتقليل المتبقي.",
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
                        ?.let { onApply(it) }
                },
                enabled = parsedAmount != null && !hasFraction && !exceedsCap && parsedAmount > 0,
                colors = ButtonDefaults.buttonColors(containerColor = AppColors.SuccessActionColor, contentColor = Color.White)
            ) { Text("تطبيق الخصم") }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("إلغاء") }
        }
    )
}

@Composable
private fun DialogInfoRow(label: String, value: String) {
    Row(
        modifier = Modifier.fillMaxWidth().padding(vertical = 2.dp),
        horizontalArrangement = Arrangement.SpaceBetween
    ) {
        Text(label, fontSize = 12.sp)
        Text(value, fontSize = 12.sp, fontWeight = FontWeight.Bold)
    }
}

// ---------------------------------------------------------------------------
// حوار كشف الحساب — Dart `_sendAccountStatement` (l.3007-3224)
// ---------------------------------------------------------------------------

@Composable
private fun StatementDialog(
    state: BookingPaymentUiState,
    onBuildStatement: () -> String?,
    onShareText: (String) -> Unit,
    onSharePdf: () -> Unit,
    onDismiss: () -> Unit
) {
    val booking = state.booking ?: return
    val summary = state.summary ?: return
    var showFullPreview by remember { mutableStateOf(false) }
    val message = remember(state.summary?.paidAmount) { onBuildStatement() }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(Icons.AutoMirrored.Filled.ReceiptLong, null, tint = OrangePrimary)
                Spacer(Modifier.width(8.dp))
                Text("إرسال كشف حساب", maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        },
        text = {
            Column(modifier = Modifier.verticalScroll(rememberScrollState())) {
                // 1) بطاقة معلومات العميل (Dart l.3069-3109).
                MarinaCard(
                    modifier = Modifier.fillMaxWidth(),
                    variant = MarinaCardVariant.Cell,
                    containerColor = Orange50,
                    borderColor = AppColors.WarningColor
                ) {
                    Column(modifier = Modifier.padding(12.dp)) {
                        StatementPreviewRow("العميل", booking.guestName)
                        StatementPreviewRow("الغرفة", booking.roomNumber)
                        StatementPreviewRow("الهاتف", booking.guestPhone)
                        StatementPreviewRow(
                            "الإجمالي",
                            "${CurrencyFormatter.formatAmount(summary.totalAmount)} ريال"
                        )
                        StatementPreviewRow(
                            "المدفوع",
                            "${CurrencyFormatter.formatAmount(summary.paidAmount)} ريال",
                            GreenPrimary
                        )
                        StatementPreviewRow(
                            "المتبقي",
                            "${CurrencyFormatter.formatAmount(summary.remainingAmount)} ريال",
                            if (summary.remainingAmount > 0) RedPrimary else GreenPrimary
                        )
                    }
                }
                Spacer(Modifier.height(12.dp))

                // 2) جدول المدفوعات المفصّل (Dart l.3230-3478).
                DialogPaymentsTable(state)

                Spacer(Modifier.height(12.dp))

                // 3) زر معاينة رسالة WhatsApp (Dart l.3121-3145).
                OutlinedButton(
                    onClick = { showFullPreview = !showFullPreview },
                    border = androidx.compose.foundation.BorderStroke(1.dp, TealPrimary)
                ) {
                    Icon(
                        if (showFullPreview) Icons.Filled.VisibilityOff else Icons.Filled.Visibility,
                        null, modifier = Modifier.size(16.dp), tint = TealPrimary
                    )
                    Spacer(Modifier.width(4.dp))
                    Text(
                        if (showFullPreview) "إخفاء المعاينة" else "معاينة رسالة WhatsApp",
                        fontSize = 13.sp, color = TealPrimary
                    )
                }

                if (showFullPreview && message != null) {
                    Spacer(Modifier.height(8.dp))
                    MarinaCard(
                        modifier = Modifier.fillMaxWidth(),
                        variant = MarinaCardVariant.Cell,
                        containerColor = AppColors.SuccessContainerColor,
                        borderColor = Green300
                    ) {
                        Box(
                            modifier = Modifier
                                .fillMaxWidth()
                                .heightIn(max = 260.dp)
                                .padding(10.dp)
                                .verticalScroll(rememberScrollState())
                        ) {
                            Text(
                                message,
                                fontSize = 12.sp,
                                lineHeight = 19.sp,
                                fontFamily = FontFamily.Monospace,
                                textAlign = TextAlign.End
                            )
                        }
                    }
                    Spacer(Modifier.height(4.dp))
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.Start,
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Text(
                            "${message.length}/1000 حرف",
                            fontSize = 11.sp, fontWeight = FontWeight.Bold,
                            color = when {
                                message.length > 1000 -> RedPrimary
                                message.length > 900 -> OrangePrimary
                                else -> Grey600
                            }
                        )
                        if (message.length > 1000) {
                            Spacer(Modifier.width(6.dp))
                            Icon(Icons.Filled.Warning, null, modifier = Modifier.size(12.dp), tint = RedPrimary)
                        }
                    }
                }
            }
        },
        confirmButton = {
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                FilledTonalButton(
                    onClick = {
                        val msg = message ?: onBuildStatement() ?: return@FilledTonalButton
                        onDismiss()
                        onShareText(msg)
                    },
                    colors = androidx.compose.material3.ButtonDefaults.filledTonalButtonColors(
                        containerColor = Green100
                    )
                ) {
                    Icon(Icons.AutoMirrored.Filled.Chat, null, modifier = Modifier.size(18.dp))
                    Spacer(Modifier.width(4.dp))
                    Text("إرسال كنص")
                }
                Button(
                    onClick = {
                        onDismiss()
                        onSharePdf()
                    },
                    colors = ButtonDefaults.buttonColors(containerColor = AppColors.WarningActionColor, contentColor = Color.White)
                ) {
                    Icon(Icons.Filled.Share, null, modifier = Modifier.size(18.dp))
                    Spacer(Modifier.width(4.dp))
                    Text("مشاركة PDF")
                }
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("إلغاء") }
        }
    )
}

/** جدول المدفوعات داخل الحوار — Dart `_buildDialogPaymentsTable` (l.3230-3478). */
@Composable
private fun DialogPaymentsTable(state: BookingPaymentUiState) {
    if (state.payments.isEmpty()) {
        MarinaCard(
            modifier = Modifier.fillMaxWidth(),
            variant = MarinaCardVariant.Cell,
            containerColor = Grey100,
            borderColor = Grey300
        ) {
            Row(
                modifier = Modifier.padding(horizontal = 12.dp, vertical = 12.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Icon(Icons.Filled.Info, null, modifier = Modifier.size(18.dp), tint = Grey600)
                Spacer(Modifier.width(8.dp))
                Text("لا توجد دفعات مسجّلة بعد", fontSize = 13.sp, color = Grey600)
            }
        }
        return
    }

    val sorted = remember(state.payments) {
        state.payments.sortedBy { HotelTimeEngine.parseDate(it.paymentDate) ?: 0L }
    }
    val dateFmt = remember { SimpleDateFormat("yyyy/MM/dd", Locale.US) }
    val timeFmt = remember { SimpleDateFormat("HH:mm", Locale.US) }

    Column {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Box(
                modifier = Modifier
                    .width(4.dp)
                    .height(14.dp)
                    .background(TealPrimary, RoundedCornerShape(2.dp))
            )
            Spacer(Modifier.width(6.dp))
            Text(
                "سجل المدفوعات المفصّل (${sorted.size} دفعة)",
                fontWeight = FontWeight.Bold, fontSize = 13.sp, color = TealPrimary
            )
        }
        Spacer(Modifier.height(3.dp))
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .border(1.dp, Grey300, RoundedCornerShape(8.dp))
        ) {
            // رأس الجدول.
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(Teal700)
                    .padding(horizontal = 8.dp, vertical = 8.dp)
            ) {
                Text("#", textAlign = TextAlign.Center, style = TableHeaderStyle, modifier = Modifier.weight(1f))
                Text("التاريخ", textAlign = TextAlign.Center, style = TableHeaderStyle, modifier = Modifier.weight(3f))
                Text("طريقة الدفع", textAlign = TextAlign.Center, style = TableHeaderStyle, modifier = Modifier.weight(2f))
                Text("المبلغ", textAlign = TextAlign.Center, style = TableHeaderStyle, modifier = Modifier.weight(2f))
            }
            // صفوف الدفعات (تظليل متبادل).
            sorted.forEachIndexed { index, p ->
                val millis = HotelTimeEngine.parseDate(p.paymentDate)
                val method = PayMethodUi.fromDb(p.paymentMethod)
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .background(if (index % 2 == 0) AppColors.SurfaceColor else Grey50)
                        .padding(horizontal = 8.dp, vertical = 8.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text(
                        "${index + 1}",
                        textAlign = TextAlign.Center, fontSize = 11.sp, color = Grey600,
                        modifier = Modifier.weight(1f)
                    )
                    Column(modifier = Modifier.weight(3f), horizontalAlignment = Alignment.CenterHorizontally) {
                        Text(
                            millis?.let { dateFmt.format(Date(it)) } ?: p.paymentDate.take(10),
                            fontSize = 11.sp, fontWeight = FontWeight.Bold
                        )
                        Text(
                            millis?.let { timeFmt.format(Date(it)) } ?: "",
                            fontSize = 11.sp, lineHeight = 15.sp, color = Grey600
                        )
                    }
                    Row(
                        modifier = Modifier.weight(2f),
                        horizontalArrangement = Arrangement.Center,
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Icon(method.icon, null, modifier = Modifier.size(12.dp), tint = method.colorForTheme())
                        Spacer(Modifier.width(3.dp))
                        Text(method.label, fontSize = 11.sp)
                    }
                    Text(
                        "${CurrencyFormatter.formatAmount(BookingFinancials.wholeAmount(p.amount))} ريال",
                        textAlign = TextAlign.Center,
                        fontSize = 11.sp, fontWeight = FontWeight.Bold, color = GreenPrimary,
                        modifier = Modifier.weight(2f)
                    )
                }
            }
            // صف الإجمالي.
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(Orange50)
                    .border(1.dp, AppColors.WarningColor)
                    .padding(horizontal = 8.dp, vertical = 10.dp)
            ) {
                Spacer(Modifier.weight(1f))
                Text(
                    "الإجمالي المدفوع",
                    textAlign = TextAlign.Center, fontSize = 11.sp,
                    fontWeight = FontWeight.Bold, color = OrangePrimary,
                    modifier = Modifier.weight(3f)
                )
                Spacer(Modifier.weight(2f))
                Text(
                    "${CurrencyFormatter.formatAmount(state.summary?.paidAmount ?: 0.0)} ريال",
                    textAlign = TextAlign.Center, fontSize = 12.sp,
                    fontWeight = FontWeight.Bold, color = GreenPrimary,
                    modifier = Modifier.weight(2f)
                )
            }
        }
    }
}

private val TableHeaderStyle = androidx.compose.ui.text.TextStyle(
    color = Color.White,
    fontWeight = FontWeight.Bold,
    fontSize = 11.sp
)

@Composable
private fun StatementPreviewRow(label: String, value: String, valueColor: Color? = null) {
    Row(
        modifier = Modifier.fillMaxWidth().padding(vertical = 2.dp),
        horizontalArrangement = Arrangement.SpaceBetween
    ) {
        Text(label, color = Grey600, fontSize = 13.sp)
        Text(
            value,
            fontWeight = FontWeight.Bold, color = valueColor ?: AppColors.TextPrimary, fontSize = 13.sp,
            textAlign = TextAlign.End,
            modifier = Modifier.weight(1f, fill = false)
        )
    }
}

// مساعدات صغيرة

// ---------------------------------------------------------------------------
// توليد PDF الإيصال/الكشف/الفاتورة — بنى Dart، يعمل على IO عند المستدعي.
// ---------------------------------------------------------------------------

private fun pdfDateTimeText(raw: String): String =
    raw.take(16).replace("T", " ").replace('-', '/')

/** إيصال A5 نظير Receipt.generatePDF في Dart. */
private fun buildReceiptFile(
    context: android.content.Context,
    state: BookingPaymentUiState,
    receipt: PaymentReceiptUi
): java.io.File {
    val booking = state.booking
    // الدفعة صاحبة مبلغ الإيصال بهويتها، لا آخر دفعة بالتاريخ قد
    // تكون دفعة أخرى (مؤرخة مستقبلاً/متزامنة) بمبلغ مختلف.
    val lastPayment = receipt.paymentId?.let { id ->
        state.payments.firstOrNull { it.id == id }
    }
    val stampFmt = java.text.SimpleDateFormat("yyyy/MM/dd HH:mm", java.util.Locale.US)
        .apply { timeZone = java.util.TimeZone.getTimeZone("Asia/Aden") }
    val now = java.util.Date()
    return PdfExporter.buildReceipt(
        context = context,
        data = PdfExporter.ReceiptData(
            receiptNumber = "REC${System.currentTimeMillis()}",
            guestName = booking?.guestName ?: "غير متوفر",
            guestPhone = booking?.guestPhone?.ifBlank { "غير متوفر" } ?: "غير متوفر",
            roomNumber = booking?.roomNumber ?: "-",
            amount = BookingFinancials.wholeAmount(receipt.amount),
            amountText = "${CurrencyFormatter.formatAmount(BookingFinancials.wholeAmount(receipt.amount))} ريال",
            methodLabel = receipt.methodLabel,
            purpose = receipt.notes?.takeIf { it.isNotBlank() }
                ?: lastPayment?.notes?.takeIf { it.isNotBlank() }
                ?: booking?.let { "حجز رقم ${it.id}" } ?: "دفعة",
            reference = lastPayment?.referenceNumber?.takeIf { it.isNotBlank() },
            receivedBy = receipt.receivedBy?.takeIf { it.isNotBlank() }
                ?: lastPayment?.receivedByName?.takeIf { it.isNotBlank() }
                ?: "غير محدد",
            generatedAtText = stampFmt.format(now),
            paymentDateText = receipt.paymentDateText?.takeIf { it.isNotBlank() }
                ?.let { pdfDateTimeText(it) }
                ?: lastPayment?.paymentDate?.takeIf { it.isNotBlank() }
                    ?.let { pdfDateTimeText(it) } ?: stampFmt.format(now)
        ),
        fileName = PdfExporter.generateFileName("إيصال استلام")
    )
}

/**
 * كشف نزيل نظير GuestStatementPdf في Dart: بطاقة ملخص حساب ومدة،
 * بطاقة مغادرة مخططة، جدول مدفوعات، وملاحظات/توقيع.
 */
private fun buildGuestStatementFile(
    context: android.content.Context,
    state: BookingPaymentUiState
): java.io.File {
    val booking = requireNotNull(state.booking)
    val summary = requireNotNull(state.summary)
    fun fmt(v: Double) = CurrencyFormatter.formatAmount(BookingFinancials.wholeAmount(v))
    val spentDays = summary.actualNights
    val remainingDays = (summary.expectedNights - spentDays).coerceAtLeast(0)
    val remaining = summary.remainingAmount
    // ليالٍ مدفوعة بسعر كل ليلة الفعلي ثم الحدي — لا قسمة على متوسط.
    val paidNights = state.stayBalance?.totalPaidNights ?: 0
    val plannedCheckout = booking.checkoutDate?.take(10)?.replace('-', '/')
        ?: "غير محددة يدوياً"
    val consumedCost = summary.nightTotal
    val actualBalance = summary.paidAmount - consumedCost
    val surplus = if (actualBalance > 0) actualBalance else 0.0
    val extensionDays = (spentDays - summary.expectedNights).coerceAtLeast(0)
    // تكلفة أيام التمديد المستحقة بسعر كل ليلة الفعلي/الحدي لا المتوسط.
    val extensionCost = BookingFinancials.nightCostsTotal(
        booking, state.roomPrice, state.nights,
        startNightIndex = summary.expectedNights.coerceAtLeast(0),
        count = extensionDays,
        adjustments = state.adjustments
    )

    val plannedRows = buildList {
        add(PdfExporter.InfoRow.KeyValue("إجمالي المدفوع", fmt(summary.paidAmount)))
        add(PdfExporter.InfoRow.KeyValue("سعر الليلة", fmt(summary.effectiveNightlyRate)))
        add(PdfExporter.InfoRow.KeyValue("الليالي المدفوعة", "$paidNights"))
        add(PdfExporter.InfoRow.KeyValue("المغادرة المخططة", plannedCheckout))
        add(PdfExporter.InfoRow.KeyValue("تكلفة الإقامة المستهلكة", fmt(consumedCost)))
        add(
            PdfExporter.InfoRow.Amount(
                "الرصيد الفعلي", fmt(actualBalance),
                if (actualBalance >= 0) PdfExporter.SUCCESS else PdfExporter.DANGER
            )
        )
        if (extensionDays > 0) {
            add(PdfExporter.InfoRow.KeyValue("أيام التمديد التلقائي", "$extensionDays"))
            add(PdfExporter.InfoRow.KeyValue("تكلفة التمديد", fmt(extensionCost)))
            add(
                PdfExporter.InfoRow.TextLine(
                    "المغادرة يدوية فقط — التمديد تلقائي ما دام النزيل مقيماً"
                )
            )
        }
        if (surplus > 0) {
            add(PdfExporter.InfoRow.Amount("الفائض", fmt(surplus), PdfExporter.INFO))
        }
    }

    return PdfExporter.buildReport(
        context = context,
        reportTitle = "كشف حساب نزيل تفصيلي",
        periodText = "الفترة من تاريخ غير محدد إلى تاريخ غير محدد",
        compactHeader = true,
        extraHeaderLine = "النزيل: ${booking.guestName} | غرفة: ${booking.roomNumber}",
        blocks = listOf(
            PdfExporter.PdfBlock.InfoCard(
                title = "ملخص الحساب والمدة الزمانية",
                rows = listOf(
                    PdfExporter.InfoRow.KeyValue(
                        "تاريخ الوصول", booking.checkinDate.take(10).replace('-', '/')
                    ),
                    PdfExporter.InfoRow.KeyValue("المغادرة المتوقعة يدوياً", plannedCheckout),
                    PdfExporter.InfoRow.KeyValue("الأيام المقضية", "$spentDays يوم"),
                    PdfExporter.InfoRow.KeyValue("الأيام المتبقية", "$remainingDays يوم"),
                    PdfExporter.InfoRow.KeyValue(
                        "سعر الليلة", fmt(summary.effectiveNightlyRate)
                    ),
                    PdfExporter.InfoRow.Divider(),
                    PdfExporter.InfoRow.KeyValue(
                        "إجمالي تكلفة الإقامة", fmt(summary.totalAmount)
                    ),
                    PdfExporter.InfoRow.Amount(
                        if (remaining < 0) "المتبقي له" else "المتبقي عليه",
                        fmt(kotlin.math.abs(remaining)),
                        if (remaining > 0) PdfExporter.DANGER else PdfExporter.SUCCESS
                    ),
                    PdfExporter.InfoRow.Divider(),
                    PdfExporter.InfoRow.Amount(
                        "إجمالي المدفوع", fmt(summary.paidAmount), PdfExporter.SUCCESS
                    )
                )
            ),
            PdfExporter.PdfBlock.Spacer(16f),
            PdfExporter.PdfBlock.InfoCard(
                title = "المغادرة المخططة والرصيد الفعلي",
                rows = plannedRows
            ),
            PdfExporter.PdfBlock.Spacer(20f),
            PdfExporter.PdfBlock.SectionTitle("سجل المدفوعات التفصيلي"),
            PdfExporter.PdfBlock.Spacer(10f),
            PdfExporter.PdfBlock.Table(
                PdfExporter.PdfTable(
                    headers = listOf(
                        "التاريخ", "المبلغ", "طريقة الدفع", "رقم المرجع", "ملاحظات"
                    ),
                    rows = state.payments.filter { !it.isVoided && !it.isPendingBalance }
                        .sortedBy { it.paymentDate }.map { p ->
                        listOf(
                            pdfDateTimeText(p.paymentDate),
                            fmt(p.amount),
                            p.paymentMethod,
                            p.referenceNumber?.takeIf { it.isNotBlank() } ?: "-",
                            p.notes?.takeIf { it.isNotBlank() } ?: "-"
                        )
                    },
                    columnWeights = listOf(80f, 80f, 70f, 70f, 120f)
                )
            ),
            PdfExporter.PdfBlock.Spacer(30f),
            PdfExporter.PdfBlock.SignatureNotes
        ),
        fileName = PdfExporter.generateFileName(
            "كشف_حساب_${booking.guestName}_${booking.roomNumber}"
        )
    )
}

/**
 * توليد الفاتورة ثم مشاركتها، مستخرجاً للاختبار.
 *
 * يعيد رسالة خطأ مرئية عند فشل التوليد أو المشاركة، و`null` عند النجاح.
 * الإلغاء لا يُبتلع: يُعاد رميه كما هو حتى لا يتحول إلغاء حقيقي إلى
 * «خطأ» مضلل أو يختفي بصمت، وحالة التوليد تُصفَّر في كل المسارات.
 * أرقام رسالة الخطأ إنجليزية دائماً (normalizeDigits)؛ مبالغ الفاتورة
 * نفسها ريالات كاملة عبر CurrencyFormatter في [buildInvoiceFile].
 */
internal suspend fun <T> runInvoiceGeneration(
    build: suspend () -> T,
    share: (T) -> Unit,
    onGeneratingChange: (Boolean) -> Unit
): String? {
    onGeneratingChange(true)
    return try {
        share(build())
        null
    } catch (e: CancellationException) {
        throw e
    } catch (e: Exception) {
        val detail = e.message?.takeIf { it.isNotBlank() } ?: "تعذر توليد PDF"
        "خطأ في إنشاء الفاتورة: ${CurrencyFormatter.normalizeDigits(detail)}"
    } finally {
        onGeneratingChange(false)
    }
}

/** فاتورة A4 نظير Invoice.generatePDF في Dart. */
private fun buildInvoiceFile(
    context: android.content.Context,
    state: BookingPaymentUiState
): java.io.File {
    val booking = requireNotNull(state.booking)
    val summary = requireNotNull(state.summary)
    fun fmt(v: Double) = CurrencyFormatter.formatAmount(BookingFinancials.wholeAmount(v))
    val checkin = HotelTimeEngine.parseDate(booking.checkinDate)
    val actualCheckout = HotelTimeEngine.parseDate(booking.actualCheckout)
    val plannedCheckout = HotelTimeEngine.parseDate(booking.checkoutDate)
    val now = System.currentTimeMillis()
    val checkout = when {
        actualCheckout != null && actualCheckout <= now -> actualCheckout
        booking.actualCheckout == null -> now
        else -> plannedCheckout ?: checkin ?: now
    }
    val nights = if (checkin != null) {
        HotelTimeEngine.nightsWithCutoff(checkin, checkout)
    } else summary.nightsCount
    val generated = java.util.Calendar.getInstance()
    val generatedText = "${generated.get(java.util.Calendar.DAY_OF_MONTH)}/" +
        "${generated.get(java.util.Calendar.MONTH) + 1}/" +
        "${generated.get(java.util.Calendar.YEAR)}"
    return PdfExporter.buildInvoice(
        context = context,
        data = PdfExporter.InvoiceData(
            invoiceNumber = "INV${System.currentTimeMillis()}",
            guestName = booking.guestName,
            guestPhone = booking.guestPhone.ifBlank { "غير متوفر" },
            roomNumber = booking.roomNumber,
            checkinText = checkin?.let { HotelTimeEngine.formatDisplay(it) } ?: "—",
            checkoutText = HotelTimeEngine.formatDisplay(checkout),
            nights = nights,
            roomRateText = "${fmt(state.roomPrice)} ريال",
            totalText = "${fmt(summary.totalAmount)} ريال",
            paidText = "${fmt(summary.paidAmount)} ريال",
            remainingAmount = BookingFinancials.wholeAmount(summary.remainingAmount),
            remainingText = "${fmt(kotlin.math.abs(summary.remainingAmount))} ريال",
            payments = state.payments.filter { !it.isVoided && !it.isPendingBalance }
                .sortedBy { it.paymentDate }.map { p ->
                val reference = p.referenceNumber?.takeIf { it.isNotBlank() }
                    ?: p.notes?.takeIf { it.isNotBlank() } ?: "—"
                PdfExporter.InvoicePayment(
                    dateText = pdfDateTimeText(p.paymentDate),
                    method = p.paymentMethod,
                    reference = if (reference.length > 22) {
                        reference.take(21) + "…"
                    } else reference,
                    amountText = "${fmt(p.amount)} ريال",
                    statusText = when {
                        p.isVoided -> "ملغي"
                        p.isPendingBalance -> "معلّق"
                        else -> "مكتمل"
                    },
                    statusColor = when {
                        p.isVoided -> PdfExporter.DANGER
                        p.isPendingBalance -> PdfExporter.WARNING
                        else -> PdfExporter.SUCCESS
                    }
                )
            },
            generatedDateText = generatedText
        ),
        fileName = PdfExporter.generateFileName(
            "فاتورة-${booking.guestName}-${booking.roomNumber}"
        )
    )
}
