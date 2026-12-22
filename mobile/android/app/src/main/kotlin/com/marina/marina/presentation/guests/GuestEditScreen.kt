package com.marina.marina.presentation.guests

import androidx.compose.material3.MaterialTheme

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Arrangement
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
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Badge
import androidx.compose.material.icons.filled.CalendarToday
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material.icons.filled.Email
import androidx.compose.material.icons.filled.Flag
import androidx.compose.material.icons.filled.Hotel
import androidx.compose.material.icons.filled.Info
import androidx.compose.material.icons.filled.LocationOn
import androidx.compose.material.icons.filled.Login
import androidx.compose.material.icons.filled.Numbers
import androidx.compose.material.icons.filled.Person
import androidx.compose.material.icons.filled.Phone
import androidx.compose.material.icons.filled.Save
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import com.marina.marina.ui.components.MarinaCard
import com.marina.marina.ui.components.MarinaCardVariant
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DatePicker
import androidx.compose.material3.DatePickerDialog
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExposedDropdownMenuBox
import androidx.compose.material3.ExposedDropdownMenuDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.ListItem
import androidx.compose.material3.MenuAnchorType
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.rememberDatePickerState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.marina.marina.components.MarinaToolbarActionButton
import com.marina.marina.components.MarinaTopAppBar
import com.marina.marina.components.SidebarMenuButton
import com.marina.marina.domain.model.Booking
import com.marina.marina.domain.model.BookingPriceAdjustment
import com.marina.marina.domain.model.Room
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.StatusUtils
import com.marina.marina.ui.theme.AppColors
import com.marina.marina.ui.theme.AppTypography
import com.marina.marina.ui.theme.MarinaTheme
import java.util.Calendar
import java.util.TimeZone

private val ID_TYPES = listOf(
    "بطاقة شخصية", "جواز سفر", "رخصة قيادة",
    "بطاقة عسكرية", "استبيان", "شهادة ميلاد"
)

/**
 * تعديل بيانات الضيف — نظير `guest_edit_screen.dart`: بيانات
 * أساسية/هوية/عنوان ثم بطاقة لكل حجز (غرفة من الشاغرة + الحالية،
 * تاريخ دخول، خصم إداري قديم بنوعه وبدايته)، تأكيد عند نقل غرفة،
 * وحوار تغييرات غير محفوظة عند المغادرة. الحفظ يحدّث كل حجوزات
 * الضيف عبر [GuestsViewModel.saveGuestEdit].
 *
 * قسم «تعديلات السعر» يعرض التعديلات النشطة (خصم/زيادة) مع
 * تعديل المبلغ والإلغاء بتعطيل، بصلاحية payments.discount.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun GuestEditScreen(
    guest: GuestGroup,
    rooms: List<Room>,
    isSaving: Boolean,
    onBack: () -> Unit,
    onSave: (GuestEditFields, List<GuestBookingEdit>, (Boolean) -> Unit) -> Unit,
    onError: (String) -> Unit,
    adjustmentsByBooking: Map<Long, List<BookingPriceAdjustment>> = emptyMap(),
    canDiscountPayments: Boolean = false,
    canViewPriceAdjustments: Boolean = false,
    onEditAdjustment: (BookingPriceAdjustment, PriceAdjustmentEdit) -> Unit = { _, _ -> },
    onCancelAdjustment: (BookingPriceAdjustment) -> Unit = {},
    snackbarHostState: androidx.compose.material3.SnackbarHostState =
        androidx.compose.runtime.remember {
            androidx.compose.material3.SnackbarHostState()
        }
) {
    var name by remember { mutableStateOf(guest.name) }
    var phone by remember { mutableStateOf(guest.phone) }
    var email by remember { mutableStateOf(guest.email) }
    var nationality by remember {
        mutableStateOf(guest.nationality.ifEmpty { "يمني" })
    }
    var idType by remember { mutableStateOf(guest.idType) }
    var idNumber by remember { mutableStateOf(guest.idNumber) }
    var idIssueDate by remember { mutableStateOf(guest.idIssueDate.orEmpty()) }
    var idIssuePlace by remember { mutableStateOf(guest.idIssuePlace.orEmpty()) }
    var address by remember { mutableStateOf(guest.address.orEmpty()) }

    val roomSelections = remember {
        mutableStateMapOf<Long, String>().apply {
            guest.bookings.forEach { put(it.id, it.roomNumber) }
        }
    }
    val checkinDates = remember {
        mutableStateMapOf<Long, String>().apply {
            guest.bookings.forEach {
                put(it.id, it.checkinDate.substringBefore('T'))
            }
        }
    }
    val discountTexts = remember {
        mutableStateMapOf<Long, String>().apply {
            guest.bookings.forEach {
                put(
                    it.id,
                    if (it.discount > 0) {
                        CurrencyFormatter.truncate(it.discount).toLong().toString()
                    } else {
                        ""
                    }
                )
            }
        }
    }
    val discountTypes = remember {
        mutableStateMapOf<Long, String>().apply {
            guest.bookings.forEach {
                put(it.id, if (it.discountType == "total") "total" else "per_night")
            }
        }
    }
    val discountStarts = remember {
        mutableStateMapOf<Long, String>().apply {
            guest.bookings.forEach { put(it.id, it.discountStartDate.orEmpty()) }
        }
    }

    var hasUnsavedChanges by remember { mutableStateOf(false) }
    var showDiscardDialog by remember { mutableStateOf(false) }
    var showRoomChangeConfirm by remember { mutableStateOf(false) }
    // منتقي تاريخ واحد: هدف = "idIssue" أو "checkin:<id>" أو "discountStart:<id>".
    var dateTarget by remember { mutableStateOf<String?>(null) }

    fun markUnsaved() {
        hasUnsavedChanges = true
    }

    fun validate(): String? {
        if (name.trim().isEmpty()) return "الاسم مطلوب"
        val trimmedEmail = email.trim()
        if (trimmedEmail.isNotEmpty() &&
            !Regex("^.+@.+\\..+$").matches(trimmedEmail)
        ) {
            return "صيغة بريد غير صحيحة"
        }
        if (nationality.trim().isEmpty()) return "الجنسية مطلوبة"
        val trimmedId = idNumber.trim()
        if (trimmedId.isNotEmpty() && !Regex("^[0-9]+$").matches(trimmedId)) {
            return "أرقام فقط"
        }
        for (booking in guest.bookings) {
            if (roomSelections[booking.id].isNullOrBlank()) return "مطلوب"
            val discountText = discountTexts[booking.id]?.trim().orEmpty()
            if (discountText.isNotEmpty() &&
                CurrencyFormatter.parseWholeAmount(discountText) == null
            ) {
                return "قيمة الخصم الإداري يجب أن تكون مبلغاً صحيحاً"
            }
        }
        return null
    }

    fun bookingEdits(): List<GuestBookingEdit> = guest.bookings.map { booking ->
        val amountText = discountTexts[booking.id]?.trim().orEmpty()
        val amount = if (amountText.isEmpty()) {
            0.0
        } else {
            CurrencyFormatter.parseWholeAmount(amountText) ?: 0.0
        }
        val type = discountTypes[booking.id] ?: "per_night"
        val startText = discountStarts[booking.id]?.trim().orEmpty()
        val originalAmount = CurrencyFormatter.truncate(booking.discount)
            .coerceAtLeast(0.0)
        val originalType =
            if (booking.discountType == "total") "total" else "per_night"
        val originalStart = booking.discountStartDate.orEmpty()
        val legacyChanged = amount != originalAmount ||
            type != originalType || startText != originalStart
        val checkinText = checkinDates[booking.id]?.trim().orEmpty()
        GuestBookingEdit(
            bookingId = booking.id,
            roomNumber = roomSelections[booking.id] ?: booking.roomNumber,
            checkinDateOnly = checkinText.takeIf {
                it.isNotEmpty() && it != booking.checkinDate.substringBefore('T')
            },
            legacyDiscount = if (legacyChanged) {
                LegacyDiscountEdit(
                    amount = amount,
                    type = type,
                    startDate = startText.ifEmpty { null }
                )
            } else {
                null
            }
        )
    }

    fun doSave() {
        val error = validate()
        if (error != null) {
            onError(error)
            return
        }
        onSave(
            GuestEditFields(
                name = name,
                phone = phone,
                email = email,
                nationality = nationality,
                idType = idType,
                idNumber = idNumber,
                idIssueDate = idIssueDate,
                idIssuePlace = idIssuePlace,
                address = address
            ),
            bookingEdits()
        ) { success ->
            if (success) {
                hasUnsavedChanges = false
                onBack()
            }
        }
    }

    fun requestSave() {
        if (isSaving) return
        val error = validate()
        if (error != null) {
            onError(error)
            return
        }
        val hasRoomChanges = guest.bookings.any {
            roomSelections[it.id] != it.roomNumber
        }
        if (hasRoomChanges) showRoomChangeConfirm = true else doSave()
    }

    BackHandler(enabled = hasUnsavedChanges && !isSaving) {
        showDiscardDialog = true
    }

    MarinaTheme {
        Scaffold(
            containerColor = AppColors.BackgroundColor,
            snackbarHost = {
                com.marina.marina.ui.components.MarinaSnackbarHost(
                    snackbarHostState
                )
            },
            topBar = {
                MarinaTopAppBar(
                    title = {
                        Text("تعديل بيانات الضيف", style = AppTypography.titleLarge)
                    },
                    navigationIcon = { SidebarMenuButton() },
                    actions = {
                        MarinaToolbarActionButton(
                            onClick = { requestSave() },
                            enabled = !isSaving
                        ) {
                            if (isSaving) {
                                CircularProgressIndicator(
                                    modifier = Modifier.size(16.dp),
                                    strokeWidth = 2.dp,
                                    color = Color.White
                                )
                            } else {
                                Text("حفظ", color = Color.White)
                            }
                        }
                    },
                    colors = TopAppBarDefaults.topAppBarColors(
                        containerColor = AppColors.SurfaceColor,
                        titleContentColor = AppColors.TextPrimary
                    )
                )
            }
        ) { padding ->
            Column(
                modifier = Modifier
                    .fillMaxSize()
                    .padding(padding)
                    .padding(16.dp)
                    .verticalScroll(rememberScrollState())
            ) {
                MarinaCard(
                    variant = MarinaCardVariant.Section,
                    containerColor = AppColors.SurfaceColor
                ) {
                    ListItem(
                        leadingContent = {
                            Icon(
                                Icons.Filled.Info,
                                contentDescription = null,
                                tint = AppColors.TextPrimary
                            )
                        },
                        headlineContent = {
                            Text(guest.name, color = AppColors.TextPrimary)
                        },
                        supportingContent = {
                            Text(
                                "عدد الحجوزات: ${guest.bookings.size}",
                                color = AppColors.TextSecondary
                            )
                        }
                    )
                }
                Spacer(Modifier.height(16.dp))

                SectionTitle("البيانات الأساسية")
                MarinaCard(
                    variant = MarinaCardVariant.Section,
                    containerColor = AppColors.SurfaceColor
                ) {
                    Column(modifier = Modifier.padding(16.dp)) {
                        GuestTextField(
                            value = name,
                            label = "اسم الضيف",
                            icon = Icons.Filled.Person,
                            enabled = !isSaving,
                            onValueChange = { name = it; markUnsaved() }
                        )
                        Spacer(Modifier.height(12.dp))
                        GuestTextField(
                            value = phone,
                            label = "رقم الهاتف (اختياري)",
                            icon = Icons.Filled.Phone,
                            keyboardType = KeyboardType.Phone,
                            enabled = !isSaving,
                            onValueChange = {
                                phone = CurrencyFormatter.normalizeDigits(it)
                                markUnsaved()
                            }
                        )
                        Spacer(Modifier.height(12.dp))
                        GuestTextField(
                            value = email,
                            label = "البريد الإلكتروني (اختياري)",
                            icon = Icons.Filled.Email,
                            keyboardType = KeyboardType.Email,
                            enabled = !isSaving,
                            onValueChange = { email = it; markUnsaved() }
                        )
                        Spacer(Modifier.height(12.dp))
                        GuestTextField(
                            value = nationality,
                            label = "الجنسية",
                            icon = Icons.Filled.Flag,
                            enabled = !isSaving,
                            onValueChange = { nationality = it; markUnsaved() }
                        )
                    }
                }
                Spacer(Modifier.height(20.dp))

                SectionTitle("تفاصيل الهوية")
                MarinaCard(
                    variant = MarinaCardVariant.Section,
                    containerColor = AppColors.SurfaceColor
                ) {
                    Column(modifier = Modifier.padding(16.dp)) {
                        GuestDropdown(
                            label = "نوع الهوية",
                            icon = Icons.Filled.Badge,
                            value = idType,
                            options = ID_TYPES.map { it to it },
                            enabled = !isSaving,
                            onSelect = { idType = it; markUnsaved() }
                        )
                        Spacer(Modifier.height(12.dp))
                        GuestTextField(
                            value = idNumber,
                            label = "رقم الهوية",
                            icon = Icons.Filled.Numbers,
                            keyboardType = KeyboardType.Number,
                            enabled = !isSaving,
                            onValueChange = {
                                idNumber = CurrencyFormatter.normalizeDigits(it)
                                markUnsaved()
                            }
                        )
                        Spacer(Modifier.height(12.dp))
                        Row {
                            OutlinedTextField(
                                value = idIssueDate,
                                onValueChange = {},
                                readOnly = true,
                                enabled = !isSaving,
                                label = { Text("تاريخ إصدار الهوية") },
                                trailingIcon = {
                                    androidx.compose.material3.IconButton(
                                        onClick = { dateTarget = "idIssue" }
                                    ) {
                                        Icon(
                                            Icons.Filled.CalendarToday,
                                            contentDescription = "اختيار التاريخ"
                                        )
                                    }
                                },
                                modifier = Modifier.weight(1f)
                            )
                            Spacer(Modifier.width(12.dp))
                            OutlinedTextField(
                                value = idIssuePlace,
                                onValueChange = {
                                    idIssuePlace = it
                                    markUnsaved()
                                },
                                enabled = !isSaving,
                                label = { Text("جهة الإصدار") },
                                singleLine = true,
                                modifier = Modifier.weight(1f)
                            )
                        }
                    }
                }
                Spacer(Modifier.height(20.dp))

                SectionTitle("معلومات إضافية")
                MarinaCard(
                    variant = MarinaCardVariant.Section,
                    containerColor = AppColors.SurfaceColor
                ) {
                    Column(modifier = Modifier.padding(16.dp)) {
                        GuestTextField(
                            value = address,
                            label = "العنوان (اختياري)",
                            icon = Icons.Filled.LocationOn,
                            enabled = !isSaving,
                            onValueChange = { address = it; markUnsaved() }
                        )
                    }
                }
                Spacer(Modifier.height(20.dp))

                SectionTitle("الحجوزات والغرف")
                for (booking in guest.bookings) {
                    BookingRoomCard(
                        booking = booking,
                        rooms = rooms,
                        roomSelection = roomSelections[booking.id]
                            ?: booking.roomNumber,
                        checkinDate = checkinDates[booking.id].orEmpty(),
                        discountText = discountTexts[booking.id].orEmpty(),
                        discountType = discountTypes[booking.id] ?: "per_night",
                        discountStart = discountStarts[booking.id].orEmpty(),
                        enabled = !isSaving,
                        onRoomSelect = {
                            roomSelections[booking.id] = it
                            markUnsaved()
                        },
                        onPickCheckin = { dateTarget = "checkin:${booking.id}" },
                        onDiscountChange = {
                            discountTexts[booking.id] =
                                CurrencyFormatter.normalizeAmountInput(it)
                            markUnsaved()
                        },
                        onDiscountTypeSelect = {
                            discountTypes[booking.id] = it
                            markUnsaved()
                        },
                        onPickDiscountStart = {
                            dateTarget = "discountStart:${booking.id}"
                        },
                        adjustments = adjustmentsByBooking[booking.id].orEmpty(),
                        canDiscountPayments = canDiscountPayments,
                        canViewPriceAdjustments = canViewPriceAdjustments,
                        onEditAdjustment = onEditAdjustment,
                        onCancelAdjustment = onCancelAdjustment
                    )
                }
                Spacer(Modifier.height(12.dp))
                Button(
                    onClick = { requestSave() },
                    enabled = !isSaving,
                    modifier = Modifier.fillMaxWidth()
                ) {
                    Icon(Icons.Filled.Save, contentDescription = null)
                    Spacer(Modifier.width(8.dp))
                    Text("حفظ التعديلات")
                }
            }
        }
    }

    dateTarget?.let { target ->
        val initialText = when {
            target == "idIssue" -> idIssueDate
            target.startsWith("checkin:") ->
                checkinDates[target.removePrefix("checkin:").toLong()].orEmpty()
            else ->
                discountStarts[target.removePrefix("discountStart:").toLong()]
                    .orEmpty()
        }
        GuestDatePickerDialog(
            initialDateOnly = initialText,
            onDismiss = { dateTarget = null },
            onPicked = { picked ->
                when {
                    target == "idIssue" -> idIssueDate = picked
                    target.startsWith("checkin:") ->
                        checkinDates[target.removePrefix("checkin:").toLong()] = picked
                    else ->
                        discountStarts[
                            target.removePrefix("discountStart:").toLong()
                        ] = picked
                }
                markUnsaved()
                dateTarget = null
            }
        )
    }

    if (showDiscardDialog) {
        AlertDialog(
            onDismissRequest = { showDiscardDialog = false },
            title = { Text("تغييرات غير محفوظة", color = AppColors.TextPrimary) },
            text = {
                Text(
                    "هل تريد المغادرة بدون حفظ التغييرات؟",
                    color = AppColors.TextPrimary
                )
            },
            confirmButton = {
                TextButton(onClick = {
                    showDiscardDialog = false
                    hasUnsavedChanges = false
                    onBack()
                }) { Text("مغادرة") }
            },
            dismissButton = {
                TextButton(onClick = { showDiscardDialog = false }) {
                    Text("إلغاء")
                }
            }
        )
    }

    if (showRoomChangeConfirm) {
        val changed = guest.bookings.filter {
            roomSelections[it.id] != it.roomNumber
        }
        AlertDialog(
            onDismissRequest = { showRoomChangeConfirm = false },
            title = { Text("تأكيد تغيير الغرفة", color = AppColors.TextPrimary) },
            text = {
                Column {
                    Text(
                        "سيتم نقل الحجز إلى الغرفة (الغرف) الجديدة:",
                        fontWeight = FontWeight.Bold,
                        color = AppColors.TextPrimary
                    )
                    Spacer(Modifier.height(8.dp))
                    Text(
                        "• تعديلات السعر النشطة تنتقل مع الحجز",
                        fontSize = 13.sp,
                        color = AppColors.TextPrimary
                    )
                    Text(
                        "• المدفوعات تبقى منسوبة لغرفتها التاريخية",
                        fontSize = 13.sp,
                        color = AppColors.TextSecondary
                    )
                    Text(
                        "• الديون: مرتبطة بالحجز تلقائياً",
                        fontSize = 13.sp,
                        color = AppColors.TextSecondary
                    )
                    for (booking in changed) {
                        Spacer(Modifier.height(8.dp))
                        Text(
                            "من: ${booking.roomNumber} → إلى: " +
                                "${roomSelections[booking.id]}",
                            fontSize = 13.sp,
                            fontWeight = FontWeight.Bold,
                            color = AppColors.TextPrimary
                        )
                        val oldPrice = rooms.firstOrNull {
                            it.roomNumber == booking.roomNumber
                        }?.price
                        val newPrice = rooms.firstOrNull {
                            it.roomNumber == roomSelections[booking.id]
                        }?.price
                        if (oldPrice != null && newPrice != null &&
                            CurrencyFormatter.truncate(oldPrice) !=
                            CurrencyFormatter.truncate(newPrice)
                        ) {
                            val diff = CurrencyFormatter.truncate(newPrice) -
                                CurrencyFormatter.truncate(oldPrice)
                            val sign = if (diff > 0) "+" else ""
                            Spacer(Modifier.height(8.dp))
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                Icon(
                                    Icons.Filled.Warning,
                                    contentDescription = null,
                                    tint = AppColors.WarningColor,
                                    modifier = Modifier.size(18.dp)
                                )
                                Spacer(Modifier.width(8.dp))
                                Text(
                                    "سعر الغرفة يتغير: " +
                                        "${CurrencyFormatter.formatAmount(oldPrice)} → " +
                                        "${CurrencyFormatter.formatAmount(newPrice)} ريال " +
                                        "($sign${CurrencyFormatter.formatAmount(diff)})",
                                    style = MaterialTheme.typography.bodySmall,
                                    color = AppColors.TextPrimary
                                )
                            }
                        }
                    }
                    Spacer(Modifier.height(12.dp))
                    Text(
                        "هل تريد المتابعة؟",
                        fontWeight = FontWeight.Bold,
                        color = AppColors.TextPrimary
                    )
                }
            },
            confirmButton = {
                Button(onClick = {
                    showRoomChangeConfirm = false
                    doSave()
                }) { Text("متابعة") }
            },
            dismissButton = {
                TextButton(onClick = { showRoomChangeConfirm = false }) {
                    Text("إلغاء")
                }
            }
        )
    }
}

@Composable
private fun SectionTitle(text: String) {
    Text(
        text,
        style = MaterialTheme.typography.bodyMedium,
        fontWeight = FontWeight.Bold,
        color = AppColors.TextPrimary,
        modifier = Modifier.padding(bottom = 8.dp)
    )
}

@Composable
private fun GuestTextField(
    value: String,
    label: String,
    icon: ImageVector,
    enabled: Boolean,
    keyboardType: KeyboardType = KeyboardType.Text,
    onValueChange: (String) -> Unit
) {
    OutlinedTextField(
        value = value,
        onValueChange = onValueChange,
        enabled = enabled,
        label = { Text(label) },
        leadingIcon = { Icon(icon, contentDescription = null) },
        keyboardOptions = KeyboardOptions(keyboardType = keyboardType),
        singleLine = true,
        modifier = Modifier.fillMaxWidth()
    )
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun GuestDropdown(
    label: String,
    icon: ImageVector?,
    value: String,
    options: List<Pair<String, String>>,
    enabled: Boolean,
    onSelect: (String) -> Unit
) {
    var expanded by remember { mutableStateOf(false) }
    val display = options.firstOrNull { it.first == value }?.second ?: value
    ExposedDropdownMenuBox(
        expanded = expanded,
        onExpandedChange = { if (enabled) expanded = !expanded }
    ) {
        OutlinedTextField(
            value = display,
            onValueChange = {},
            readOnly = true,
            enabled = enabled,
            label = { Text(label) },
            leadingIcon = icon?.let {
                { Icon(it, contentDescription = null) }
            },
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

@Composable
private fun BookingRoomCard(
    booking: Booking,
    rooms: List<Room>,
    roomSelection: String,
    checkinDate: String,
    discountText: String,
    discountType: String,
    discountStart: String,
    enabled: Boolean,
    onRoomSelect: (String) -> Unit,
    onPickCheckin: () -> Unit,
    onDiscountChange: (String) -> Unit,
    onDiscountTypeSelect: (String) -> Unit,
    onPickDiscountStart: () -> Unit,
    adjustments: List<BookingPriceAdjustment> = emptyList(),
    canDiscountPayments: Boolean = false,
    canViewPriceAdjustments: Boolean = false,
    onEditAdjustment: (BookingPriceAdjustment, PriceAdjustmentEdit) -> Unit = { _, _ -> },
    onCancelAdjustment: (BookingPriceAdjustment) -> Unit = {}
) {
    val availableRooms = rooms
        .filter { StatusUtils.isRoomAvailable(it.status) }
        .sortedBy { it.roomNumber }
    val options = buildList {
        if (availableRooms.none { it.roomNumber == roomSelection }) {
            add(roomSelection to "$roomSelection (الحالي)")
        }
        addAll(availableRooms.map { it.roomNumber to "${it.roomNumber} • ${it.type}" })
    }
    val roomChanged = roomSelection != booking.roomNumber
    val checkinChanged =
        checkinDate != booking.checkinDate.substringBefore('T')

    MarinaCard(
        variant = MarinaCardVariant.Section,
        containerColor = AppColors.SurfaceColor,
        modifier = Modifier
            .fillMaxWidth()
            .padding(bottom = 12.dp)
    ) {
        Column(modifier = Modifier.padding(16.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Icon(
                    Icons.Filled.Hotel,
                    contentDescription = null,
                    tint = AppColors.PrimaryColor
                )
                Spacer(Modifier.width(8.dp))
                Column {
                    Text(
                        "حجز رقم ${booking.id}",
                        fontWeight = FontWeight.Bold,
                        color = AppColors.TextPrimary
                    )
                    Text(
                        "حالة: ${booking.status} • دخول: ${booking.checkinDate}",
                        style = MaterialTheme.typography.bodySmall,
                        color = AppColors.TextSecondary
                    )
                }
            }
            Spacer(Modifier.height(12.dp))
            GuestDropdown(
                label = "رقم الغرفة *",
                icon = null,
                value = roomSelection,
                options = options,
                enabled = enabled,
                onSelect = onRoomSelect
            )
            if (roomChanged) {
                Spacer(Modifier.height(8.dp))
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Icon(
                        Icons.Filled.Info,
                        contentDescription = null,
                        tint = AppColors.WarningColor,
                        modifier = Modifier.size(16.dp)
                    )
                    Spacer(Modifier.width(8.dp))
                    Text(
                        "سيتم نقل الغرفة من ${booking.roomNumber} إلى $roomSelection",
                        style = MaterialTheme.typography.bodySmall,
                        color = AppColors.TextPrimary
                    )
                }
            }
            Spacer(Modifier.height(12.dp))
            OutlinedTextField(
                value = checkinDate,
                onValueChange = {},
                readOnly = true,
                enabled = enabled,
                label = { Text("تاريخ الدخول") },
                placeholder = { Text("اضغط لتعديل تاريخ الدخول") },
                leadingIcon = { Icon(Icons.Filled.Login, contentDescription = null) },
                trailingIcon = {
                    androidx.compose.material3.IconButton(onClick = onPickCheckin) {
                        Icon(
                            if (checkinChanged) {
                                Icons.Filled.Edit
                            } else {
                                Icons.Filled.CalendarToday
                            },
                            contentDescription = "اختيار تاريخ الدخول",
                            tint = if (checkinChanged) {
                                AppColors.WarningColor
                            } else {
                                AppColors.TextSecondary
                            }
                        )
                    }
                },
                modifier = Modifier.fillMaxWidth()
            )
            if (checkinChanged) {
                Spacer(Modifier.height(8.dp))
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Icon(
                        Icons.Filled.Info,
                        contentDescription = null,
                        tint = AppColors.PrimaryColor,
                        modifier = Modifier.size(16.dp)
                    )
                    Spacer(Modifier.width(8.dp))
                    Text(
                        "سيتم تغيير تاريخ الدخول وإعادة حساب المبالغ تلقائياً",
                        style = MaterialTheme.typography.bodySmall,
                        color = AppColors.TextPrimary
                    )
                }
            }
            // التخفيض/الزيادة بحسب الصلاحية، وللمدير عرض كامل:
            // بلا صلاحية عرض لا تظهر الحقول ولا قسم التعديلات،
            // والقيم الأصلية محفوظة كما هي عند الحفظ.
            if (canViewPriceAdjustments) {
                Spacer(Modifier.height(12.dp))
                GuestDropdown(
                    label = "نوع الخصم الإداري",
                    icon = null,
                    value = discountType,
                    options = listOf(
                        "per_night" to "لكل ليلة",
                        "total" to "على الإجمالي"
                    ),
                    enabled = enabled && canDiscountPayments,
                    onSelect = onDiscountTypeSelect
                )
                Spacer(Modifier.height(12.dp))
                OutlinedTextField(
                    value = discountText,
                    onValueChange = onDiscountChange,
                    enabled = enabled && canDiscountPayments,
                    label = { Text("مبلغ الخصم الإداري") },
                    placeholder = { Text("0 = لا خصم") },
                    keyboardOptions = KeyboardOptions(
                        keyboardType = KeyboardType.Number
                    ),
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth()
                )
                Spacer(Modifier.height(12.dp))
                OutlinedTextField(
                    value = discountStart,
                    onValueChange = {},
                    readOnly = true,
                    enabled = enabled && canDiscountPayments,
                    label = { Text("ابتداءً من تاريخ (اختياري)") },
                    trailingIcon = {
                        androidx.compose.material3.IconButton(
                            onClick = onPickDiscountStart
                        ) {
                            Icon(
                                Icons.Filled.CalendarToday,
                                contentDescription = "اختيار التاريخ"
                            )
                        }
                    },
                    modifier = Modifier.fillMaxWidth()
                )
                Spacer(Modifier.height(16.dp))
                PriceAdjustmentsSection(
                    legacyDiscountAmount = CurrencyFormatter
                        .parseWholeAmount(discountText) ?: 0.0,
                    adjustments = adjustments,
                    canDiscountPayments = canDiscountPayments && enabled,
                    onEditAdjustment = onEditAdjustment,
                    onCancelAdjustment = onCancelAdjustment
                )
            }
        }
    }
}

@Composable
private fun PriceAdjustmentsSection(
    legacyDiscountAmount: Double,
    adjustments: List<BookingPriceAdjustment>,
    canDiscountPayments: Boolean,
    onEditAdjustment: (BookingPriceAdjustment, PriceAdjustmentEdit) -> Unit,
    onCancelAdjustment: (BookingPriceAdjustment) -> Unit
) {
    var editTarget by remember { mutableStateOf<BookingPriceAdjustment?>(null) }
    var editText by remember { mutableStateOf("") }
    var editType by remember { mutableStateOf("0") }
    var editMode by remember { mutableStateOf("per_night") }
    var editStart by remember { mutableStateOf("") }
    var editEnd by remember { mutableStateOf("") }
    var editReason by remember { mutableStateOf("") }
    var cancelTarget by remember { mutableStateOf<BookingPriceAdjustment?>(null) }
    Text(
        "تعديلات السعر",
        fontWeight = FontWeight.Bold,
        color = AppColors.TextPrimary
    )
    Spacer(Modifier.height(8.dp))
    if (legacyDiscountAmount > 0 && adjustments.isNotEmpty()) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Icon(
                Icons.Filled.Warning,
                contentDescription = null,
                tint = AppColors.WarningColor,
                modifier = Modifier.size(18.dp)
            )
            Spacer(Modifier.width(8.dp))
            Text(
                "تنبيه: الخصم الإداري وتعديلات السعر مطبقة معاً على هذا " +
                    "الحجز وتُجمع في حساب كل ليلة — راجع المجموع قبل الحفظ.",
                style = MaterialTheme.typography.bodySmall,
                color = AppColors.TextPrimary
            )
        }
        Spacer(Modifier.height(8.dp))
    }
    if (adjustments.isEmpty()) {
        Text(
            "لا تعديلات سعر نشطة",
            style = MaterialTheme.typography.bodySmall,
            color = AppColors.TextSecondary
        )
    }
    for (adj in adjustments) {
        val isSurcharge = adj.adjustmentType == 1
        val typeLabel = if (isSurcharge) "زيادة" else "خصم"
        val modeLabel = if (adj.adjustmentMode == "total") {
            "على الإجمالي"
        } else {
            "لكل ليلة"
        }
        val range = if (adj.endHotelDay.isNullOrBlank()) {
            "من ${adj.effectiveHotelDay}"
        } else {
            "من ${adj.effectiveHotelDay} إلى ${adj.endHotelDay}"
        }
        Column(modifier = Modifier.padding(vertical = 6.dp)) {
            Text(
                "$typeLabel ${CurrencyFormatter.formatAmount(adj.amount)} ريال • $modeLabel",
                fontWeight = FontWeight.Bold,
                color = AppColors.TextPrimary
            )
            Text(
                range + (adj.reason?.takeIf { it.isNotBlank() }
                    ?.let { " • $it" } ?: ""),
                style = MaterialTheme.typography.bodySmall,
                color = AppColors.TextSecondary
            )
            if (canDiscountPayments) {
                Row {
                    TextButton(onClick = {
                        editTarget = adj
                        editText = CurrencyFormatter.truncate(adj.amount)
                            .toLong().toString()
                        editType = (adj.adjustmentType ?: 0).toString()
                        editMode = adj.adjustmentMode ?: "per_night"
                        editStart = adj.effectiveHotelDay
                        editEnd = adj.endHotelDay.orEmpty()
                        editReason = adj.reason.orEmpty()
                    }) { Text("تعديل") }
                    TextButton(onClick = { cancelTarget = adj }) {
                        Text("إلغاء التعديل", color = AppColors.DangerActionColor)
                    }
                }
            }
        }
    }
    editTarget?.let { adj ->
        val amount = CurrencyFormatter.parseWholeAmount(editText)
        val startValid = editStart.trim().matches(Regex("\\d{4}-\\d{2}-\\d{2}"))
        val endValid = editEnd.isBlank() ||
            editEnd.trim().matches(Regex("\\d{4}-\\d{2}-\\d{2}"))
        val rangeValid = editEnd.isBlank() || editEnd.trim() >= editStart.trim()
        AlertDialog(
            onDismissRequest = { editTarget = null },
            title = { Text("تعديل تعديل السعر", color = AppColors.TextPrimary) },
            text = {
                Column(
                    modifier = Modifier.verticalScroll(rememberScrollState())
                ) {
                    OutlinedTextField(
                        value = editText,
                        onValueChange = {
                            editText = CurrencyFormatter.normalizeAmountInput(it)
                        },
                        label = { Text("المبلغ بالريال") },
                        keyboardOptions = KeyboardOptions(
                            keyboardType = KeyboardType.Number
                        ),
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth()
                    )
                    Spacer(Modifier.height(12.dp))
                    GuestDropdown(
                        label = "النوع",
                        icon = null,
                        value = editType,
                        options = listOf("0" to "خصم", "1" to "زيادة"),
                        enabled = true,
                        onSelect = { editType = it }
                    )
                    Spacer(Modifier.height(12.dp))
                    GuestDropdown(
                        label = "النمط",
                        icon = null,
                        value = editMode,
                        options = listOf(
                            "per_night" to "لكل ليلة",
                            "total" to "على الإجمالي"
                        ),
                        enabled = true,
                        onSelect = { editMode = it }
                    )
                    Spacer(Modifier.height(12.dp))
                    OutlinedTextField(
                        value = editStart,
                        onValueChange = { editStart = it.trim() },
                        label = { Text("من تاريخ (yyyy-MM-dd)") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth()
                    )
                    Spacer(Modifier.height(12.dp))
                    OutlinedTextField(
                        value = editEnd,
                        onValueChange = { editEnd = it.trim() },
                        label = { Text("إلى تاريخ (اختياري، yyyy-MM-dd)") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth()
                    )
                    Spacer(Modifier.height(12.dp))
                    OutlinedTextField(
                        value = editReason,
                        onValueChange = { editReason = it },
                        label = { Text("السبب") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth()
                    )
                    if (!rangeValid) {
                        Spacer(Modifier.height(8.dp))
                        Text(
                            "تاريخ النهاية قبل البداية",
                            style = MaterialTheme.typography.bodySmall,
                            color = AppColors.DangerActionColor
                        )
                    }
                }
            },
            confirmButton = {
                Button(
                    enabled = amount != null && amount > 0 &&
                        startValid && endValid && rangeValid,
                    onClick = {
                        if (amount != null) {
                            onEditAdjustment(
                                adj,
                                PriceAdjustmentEdit(
                                    amount = amount,
                                    effectiveHotelDay = editStart.trim(),
                                    endHotelDay = editEnd.trim()
                                        .takeIf { it.isNotEmpty() },
                                    adjustmentType = editType.toIntOrNull() ?: 0,
                                    adjustmentMode = editMode,
                                    reason = editReason.trim()
                                        .takeIf { it.isNotEmpty() }
                                )
                            )
                        }
                        editTarget = null
                    }
                ) { Text("حفظ") }
            },
            dismissButton = {
                TextButton(onClick = { editTarget = null }) { Text("إلغاء") }
            }
        )
    }
    cancelTarget?.let { adj ->
        AlertDialog(
            onDismissRequest = { cancelTarget = null },
            title = { Text("إلغاء تعديل السعر", color = AppColors.TextPrimary) },
            text = {
                Text(
                    "سيُعطَّل هذا التعديل ويُعاد حساب الحجز. هل تريد المتابعة؟",
                    color = AppColors.TextPrimary
                )
            },
            confirmButton = {
                Button(onClick = {
                    onCancelAdjustment(adj)
                    cancelTarget = null
                }) { Text("إلغاء التعديل") }
            },
            dismissButton = {
                TextButton(onClick = { cancelTarget = null }) { Text("تراجع") }
            }
        )
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun GuestDatePickerDialog(
    initialDateOnly: String,
    onDismiss: () -> Unit,
    onPicked: (String) -> Unit
) {
    val initialMillis = remember(initialDateOnly) {
        dateOnlyToUtcMillis(initialDateOnly) ?: System.currentTimeMillis()
    }
    val pickerState = rememberDatePickerState(
        initialSelectedDateMillis = initialMillis
    )
    DatePickerDialog(
        onDismissRequest = onDismiss,
        confirmButton = {
            TextButton(onClick = {
                val millis = pickerState.selectedDateMillis ?: initialMillis
                onPicked(utcMillisToDateOnly(millis))
            }) { Text("موافق") }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("إلغاء") }
        }
    ) {
        DatePicker(state = pickerState)
    }
}

internal fun dateOnlyToUtcMillis(dateOnly: String): Long? {
    val parts = dateOnly.substringBefore('T').split('-')
    if (parts.size != 3) return null
    val year = parts[0].toIntOrNull() ?: return null
    val month = parts[1].toIntOrNull() ?: return null
    val day = parts[2].toIntOrNull() ?: return null
    return Calendar.getInstance(TimeZone.getTimeZone("UTC")).apply {
        clear()
        set(year, month - 1, day)
    }.timeInMillis
}

internal fun utcMillisToDateOnly(millis: Long): String {
    val cal = Calendar.getInstance(TimeZone.getTimeZone("UTC")).apply {
        timeInMillis = millis
    }
    return "%04d-%02d-%02d".format(
        java.util.Locale.US,
        cal.get(Calendar.YEAR),
        cal.get(Calendar.MONTH) + 1,
        cal.get(Calendar.DAY_OF_MONTH)
    )
}
