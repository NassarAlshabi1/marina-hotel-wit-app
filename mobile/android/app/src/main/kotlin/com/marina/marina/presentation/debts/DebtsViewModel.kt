package com.marina.marina.presentation.debts

import android.util.Log
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.google.gson.JsonArray
import com.google.gson.JsonObject
import com.google.gson.JsonParser
import com.marina.marina.data.repository.PaymentsRepositoryImpl
import com.marina.marina.domain.model.Debt
import com.marina.marina.domain.repository.BookingsRepository
import com.marina.marina.domain.repository.DebtsRepository
import com.marina.marina.domain.repository.SyncRepository
import com.marina.marina.domain.session.UserSessionManager
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.util.HotelDayClock
import com.marina.marina.domain.util.HotelDayCommitGuard
import com.marina.marina.domain.util.HotelTimeEngine
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.catch
import kotlinx.coroutines.flow.launchIn
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.launch
import com.marina.marina.presentation.common.UiEventQueue
import com.marina.marina.presentation.common.consumeUiEvent
import kotlinx.coroutines.flow.update
import androidx.lifecycle.SavedStateHandle
import com.marina.marina.presentation.common.PendingRecordUuid

/** Kind mirrors the Dart SnackBar backgroundColor for exact parity. */
enum class DebtsMsgKind { DEFAULT, SUCCESS_GREEN, ERROR_RED, ERROR_RED900, ORANGE, BLUE }

data class DebtsUiMessage(val text: String, val kind: DebtsMsgKind = DebtsMsgKind.DEFAULT)

/** One-shot WhatsApp share request (Android equivalent of whatsappService.sendMessage). */
data class DebtsWhatsAppShare(val phoneE164: String, val message: String, val guestName: String)

data class DebtsUiState(
    val isLoading: Boolean = true,
    val debts: List<Debt> = emptyList(),
    val searchQuery: String = "",
    val statusFilter: String = "all", // all | pending | settled | overdue (Dart _filterStatus)
    val events: UiEventQueue<DebtsUiMessage> = UiEventQueue(),
    val share: DebtsWhatsAppShare? = null,
    val isSendingWhatsApp: Boolean = false,
    val error: String? = null,
    /** اليوم الفندقي التفاعلي — فلتر التأخر يتبعه عند العبور. */
    val hotelDayKey: String = HotelTimeEngine.currentHotelDayKey()
) {
    /** Dart debts_list l.270-313 — search + status filter + sorting, verbatim. */
    val filtered: List<Debt>
        get() {
            // البحث بأرقام إنجليزية دائماً: الاستعلام والحقل
            // المخزن (هاتف/مبلغ/تاريخ/سبب بأرقام عربية إرثية)
            // يُطبَّعان معاً فيطابق 40000 ديناً مخزناً ٤٠٠٠٠.
            val q = CurrencyFormatter.forceEnglishDigits(searchQuery.trim())
                .lowercase()
            val list = debts.filter { debt ->
                val haystack = CurrencyFormatter.forceEnglishDigits(
                    listOf(
                        debt.guestName, debt.guestPhone.orEmpty(),
                        debt.debtReason, debt.note.orEmpty(),
                        debt.checkinDate, debt.checkoutDate,
                        debt.dateRecorded, debt.paymentDate,
                        CurrencyFormatter.formatAmount(debt.totalAmount),
                        CurrencyFormatter.formatAmount(debt.paidAmount),
                        CurrencyFormatter.formatAmount(debt.remainingAmount),
                        CurrencyFormatter.truncate(debt.totalAmount)
                            .toLong().toString(),
                        CurrencyFormatter.truncate(debt.remainingAmount)
                            .toLong().toString()
                    ).joinToString(" ")
                ).lowercase()
                val matchesSearch = q.isEmpty() || haystack.contains(q) ||
                    haystack.replace(",", "").contains(q.replace(",", ""))
                val matchesFilter = when (statusFilter) {
                    "pending" -> !debt.isSettled && debt.remainingAmount > 0
                    "settled" -> debt.isSettled || debt.remainingAmount <= 0
                    "overdue" -> {
                        val debtDate = overdueBaseDate(debt)
                        debtDate != null && daysPassed(debtDate) > 30 &&
                            !debt.isSettled && debt.remainingAmount > 0
                    }
                    else -> true
                }
                matchesSearch && matchesFilter
            }
            // ترتيب الديون: غير المسددة أولاً، ثم حسب تاريخ الخروج (الأحدث أولاً)
            return list.sortedWith(
                compareBy<Debt> { if (it.isSettled) 1 else 0 }.thenByDescending { it.checkoutDate }
            )
        }

    /** Dart _buildQuickStats — totals computed over ALL debts. */
    val totalDebts: Int get() = debts.size
    val pendingDebts: Int get() = debts.count { !it.isSettled }
    /** ريالات كاملة فقط: قصّ متبقي كل دين نحو الصفر قبل الجمع. */
    val totalRemaining: Double
        get() = debts.sumOf { CurrencyFormatter.truncate(it.remainingAmount) }
}

/** Dart: `DateTime.tryParse(dateRecorded.isNotEmpty ? dateRecorded : checkoutDate)`. */
internal fun overdueBaseDate(debt: Debt): Long? =
    HotelTimeEngine.parseDate(debt.dateRecorded.ifEmpty { debt.checkoutDate })

internal fun daysPassed(debtDateMillis: Long): Long =
    java.util.concurrent.TimeUnit.MILLISECONDS.toDays(System.currentTimeMillis() - debtDateMillis)

@HiltViewModel
class DebtsViewModel @Inject constructor(
    private val debtsRepository: DebtsRepository,
    private val paymentsRepository: PaymentsRepositoryImpl,
    private val bookingsRepository: BookingsRepository,
    private val syncRepository: SyncRepository,
    private val userSessionManager: UserSessionManager,
    private val hotelDayClock: HotelDayClock? = null,
    savedStateHandle: SavedStateHandle = SavedStateHandle()
) : ViewModel() {

    /** هوية سداد (كامل/جزئي) ثابتة عبر إعادات المحاولة: لا دفعة سداد ثانية. */
    private val pendingSettlementUuid = PendingRecordUuid(savedStateHandle, "pendingDebtSettlementLocalUuid")
    /** هوية دين جديد ثابتة عبر إعادات المحاولة. */
    private val pendingDebtUuid = PendingRecordUuid(savedStateHandle, "pendingDebtLocalUuid")

    private val _state = MutableStateFlow(DebtsUiState())
    private var observeJob: Job? = null
    val state: StateFlow<DebtsUiState> = _state.asStateFlow()

    private companion object {
        const val TAG = "DebtsViewModel"
    }

    init {
        observe()
        hotelDayClock?.hotelDayKey?.onEach { key ->
            if (_state.value.hotelDayKey != key) {
                _state.value = _state.value.copy(hotelDayKey = key)
            }
        }?.launchIn(viewModelScope)
    }

    /** سحب-للتحديث: إعادة اشتراك مصادر القائمة الحية. */
    fun refresh() {
        _state.value = _state.value.copy(isLoading = true)
        observe()
    }

    private fun observe() {
        observeJob?.cancel()
        observeJob =         debtsRepository.getAll().flowOn(Dispatchers.Default).onEach { debts ->
            _state.value = _state.value.copy(isLoading = false, debts = debts, error = null)
        }.catch { e ->
            // خطأ تحميل دائم في جسم الشاشة، لا حدث Snackbar عابر.
            _state.value = _state.value.copy(
                isLoading = false, error = e.message ?: "تعذر تحميل الديون"
            )
        }.launchIn(viewModelScope)
    }

    fun setSearchQuery(query: String) {
        _state.value = _state.value.copy(searchQuery = CurrencyFormatter.forceEnglishDigits(query))
    }

    fun setStatusFilter(filter: String) {
        _state.value = _state.value.copy(statusFilter = filter)
    }

    fun consumeEvent(id: Long): Boolean =
        _state.consumeUiEvent({ it.events }, { state, queue -> state.copy(events = queue) }, id)

    fun consumeShare() {
        _state.value = _state.value.copy(share = null, isSendingWhatsApp = false)
    }

    /** حارس سداد: debts.settle الصريح أو debts.update الفعلي أو المدير. */
    private fun canSettle(): Boolean =
        userSessionManager.currentUser.value?.canSettleDebts == true

    private fun rejectSettle() {
        _state.update { it.copy(events = it.events.enqueue(DebtsUiMessage(
                "ليست لديك صلاحية سداد الدين — راجع مدير النظام",
                DebtsMsgKind.ERROR_RED900
            ))) }
    }

    /** Dart _markAsSettled (l.797-846) — ببوابة [canSettle]. */
    fun settleDebt(debt: Debt) {
        if (!canSettle()) {
            rejectSettle()
            return
        }
        viewModelScope.launch {
            try {
                // ختم كامل بالوقت لا تاريخ تقويمي: سداد 10:00 صباحاً
                // ينتمي لليوم الفندقي السابق (14:01) فيظهر في تقريره
                // ويُقبل إلغاؤه في يومه، لا يدخل يوماً تالياً.
                val nowMillis = System.currentTimeMillis()
                val today = HotelTimeEngine.formatIso(nowMillis)
                val hotelDay = HotelTimeEngine.hotelDayKey(nowMillis)
                // ريالات كاملة: مبلغ السداد هو المتبقي مقصوصاً نحو الصفر.
                val amount = CurrencyFormatter.truncate(debt.remainingAmount)
                if (amount > 0) {
                    // دفعة مرتبطة بالدين ذرياً مع تحديثه وكاش الحجز —
                    // لا تحديث دين وحده ينقطع عن الحجز والصندوق.
                    paymentsRepository.settleDebtWithPayment(
                        debt = debt,
                        amount = amount,
                        paymentDate = today,
                        debtNote = debt.note,
                        paymentNotes = "سداد دين ${debt.guestName}",
                        paymentLocalUuid = pendingSettlementUuid.get()
                    )
                    pendingSettlementUuid.consume()
                } else {
                    // لا متبقي فعلياً: إغلاق الحالة فقط، بلا دفعة صفرية.
                    debtsRepository.update(
                        debt.copy(
                            isSettled = true,
                            paidAmount = CurrencyFormatter.truncate(debt.totalAmount),
                            remainingAmount = 0.0,
                            paymentDate = hotelDay
                        )
                    )
                }
                pushLocalChanges()
                _state.update { it.copy(events = it.events.enqueue(DebtsUiMessage("تم تسجيل سداد دين ${debt.guestName}"))) }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update { it.copy(events = it.events.enqueue(DebtsUiMessage("فشل تسجيل السداد: ${e.message}", DebtsMsgKind.ERROR_RED900))) }
            }
        }
    }

    /**
     * Dart partial payment (debts_list l.983-1204): validations, paid/remaining
     * update, JSON payment log appended to the note, and the colored snackbar.
     */
    fun addPartialPayment(
        debt: Debt,
        amount: Double,
        paymentDate: String,
        note: String,
        previewHotelDayKey: String? = null,
        crossingAcknowledged: Boolean = false
    ) {
        if (!canSettle()) {
            rejectSettle()
            return
        }
        viewModelScope.launch {
            // يوم المعاينة/الالتزام وصلاحية الجلسة الحالية لحظة
            // التنفيذ: سحب الصلاحية أو عبور الحدّ أثناء الحوار
            // لا يمرّ صامتاً.
            try {
                HotelDayCommitGuard.requireFreshOrAcknowledged(
                    previewHotelDayKey,
                    hotelDayClock?.refresh()
                        ?: HotelTimeEngine.currentHotelDayKey(),
                    crossingAcknowledged
                )
            } catch (e: IllegalStateException) {
                _state.update { it.copy(events = it.events.enqueue(DebtsUiMessage("⚠️ ${e.message}", DebtsMsgKind.ERROR_RED))) }
                return@launch
            }
            if (!canSettle()) {
                rejectSettle()
                return@launch
            }
            // ريالات كاملة فقط: أي كسر مدخل يُقصّ نحو الصفر.
            val wholeAmount = CurrencyFormatter.truncate(amount)
            if (wholeAmount <= 0) {
                _state.update { it.copy(events = it.events.enqueue(DebtsUiMessage("⚠️ المبلغ غير صالح", DebtsMsgKind.ERROR_RED))) }
                return@launch
            }
            if (wholeAmount > CurrencyFormatter.truncate(debt.remainingAmount)) {
                _state.update { it.copy(events = it.events.enqueue(DebtsUiMessage(
                        "⚠️ المبلغ يتجاوز المتبقي (${CurrencyFormatter.formatAmount(debt.remainingAmount)})",
                        DebtsMsgKind.ERROR_RED
                    ))) }
                return@launch
            }
            try {
                val newRemaining = CurrencyFormatter
                    .truncate(debt.remainingAmount - wholeAmount).coerceAtLeast(0.0)
                val isSettled = newRemaining <= 0

                val payments = parsePaymentHistory(debt.note).toMutableList()
                payments.add(Triple(wholeAmount, paymentDate, note.trim()))
                val newNote = buildPaymentHistoryNote(debt.note, payments)

                val effectivePaymentDate =
                    effectiveDebtPaymentDate(paymentDate, System.currentTimeMillis())
                // دفعة مرتبطة + تحديث الدين (بسجل دفعاته) ذرياً.
                paymentsRepository.settleDebtWithPayment(
                    debt = debt,
                    amount = wholeAmount,
                    paymentDate = effectivePaymentDate,
                    debtNote = newNote,
                    paymentNotes = note.trim().ifBlank { "دفعة جزئية من دين ${debt.guestName}" },
                    paymentLocalUuid = pendingSettlementUuid.get()
                )
                pendingSettlementUuid.consume()
                pushLocalChanges()
                _state.update { it.copy(events = it.events.enqueue(DebtsUiMessage(
                        "✅ تم تسجيل دفعة ${CurrencyFormatter.formatAmount(wholeAmount)} بتاريخ $paymentDate" +
                            if (isSettled) " — تمت تسوية الدين بالكامل" else "",
                        DebtsMsgKind.BLUE
                    ))) }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update { it.copy(events = it.events.enqueue(DebtsUiMessage("فشل تسجيل الدفعة: ${e.message}", DebtsMsgKind.ERROR_RED))) }
            }
        }
    }

    /** Dart _openDebtForm save branch (l.1508-1571). */
    fun saveDebt(
        existing: Debt?,
        guestName: String,
        checkinDate: String,
        checkoutDate: String,
        totalAmount: Double,
        paidAmount: Double,
        debtReason: String,
        pledge: String?,
        pledgeType: String?,
        note: String?,
        previewHotelDayKey: String? = null,
        crossingAcknowledged: Boolean = false
    ) {
        viewModelScope.launch {
            try {
                val today = hotelDayClock?.refresh()
                    ?: HotelTimeEngine.currentHotelDayKey()
                HotelDayCommitGuard.requireFreshOrAcknowledged(
                    previewHotelDayKey, today, crossingAcknowledged
                )
                val user = userSessionManager.currentUser.value
                val allowed = if (existing == null) {
                    user?.canPerform("debts", "create") == true
                } else {
                    user?.canPerform("debts", "update") == true
                }
                check(allowed) {
                    "ليست لديك صلاحية حفظ الدين — راجع مدير النظام"
                }
                // ريالات كاملة فقط في إنشاء/تعديل الدين.
                val wholeTotal = CurrencyFormatter.truncate(totalAmount)
                val wholePaid = CurrencyFormatter.truncate(paidAmount)
                val remaining = (wholeTotal - wholePaid).coerceAtLeast(0.0)
                if (existing != null && !existing.isSettled) {
                    // تعديل يدوي لا يغلق ديناً ولا يرفع مدفوعه بلا نقد
                    // صندوق: الزيادة/الإغلاق عبر سداد كامل/جزئي فقط.
                    val existingPaid = CurrencyFormatter.truncate(existing.paidAmount)
                    if (wholePaid > existingPaid || remaining <= 0.0) {
                        _state.update { it.copy(events = it.events.enqueue(DebtsUiMessage(
                                "لا يُغلق الدين ولا يُرفع مدفوعه من التعديل — استخدم سداد كامل/جزئي لتسجيل النقد في الصندوق",
                                DebtsMsgKind.ERROR_RED
                            ))) }
                        return@launch
                    }
                }
                if (existing == null) {
                    debtsRepository.insert(
                        Debt(
                            localUuid = pendingDebtUuid.get(),
                            guestName = guestName,
                            checkinDate = checkinDate,
                            checkoutDate = checkoutDate,
                            dateRecorded = today,
                            debtReason = debtReason,
                            totalAmount = wholeTotal,
                            paidAmount = wholePaid,
                            remainingAmount = remaining,
                            paymentDate = today,
                            isSettled = remaining <= 0,
                            pledge = pledge,
                            pledgeType = pledgeType,
                            note = note
                        )
                    )
                    pendingDebtUuid.consume()
                } else {
                    debtsRepository.update(
                        existing.copy(
                            guestName = guestName,
                            checkinDate = checkinDate,
                            checkoutDate = checkoutDate,
                            debtReason = debtReason,
                            totalAmount = wholeTotal,
                            paidAmount = wholePaid,
                            remainingAmount = remaining,
                            paymentDate = today,
                            isSettled = remaining <= 0,
                            pledge = pledge,
                            pledgeType = pledgeType,
                            note = note
                        )
                    )
                }
                pushLocalChanges()
                _state.update { it.copy(events = it.events.enqueue(DebtsUiMessage(
                        if (existing == null) "تم إضافة الدين بنجاح" else "تم تحديث الدين بنجاح"
                    ))) }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update { it.copy(events = it.events.enqueue(DebtsUiMessage("فشل حفظ الدين: ${e.message}", DebtsMsgKind.ERROR_RED))) }
            }
        }
    }

    /** Dart _deleteDebt (l.1705-1754). */
    fun deleteDebt(debt: Debt) {
        viewModelScope.launch {
            try {
                debtsRepository.softDelete(debt.id)
                pushLocalChanges()
                _state.update { it.copy(events = it.events.enqueue(DebtsUiMessage("تم حذف دين ${debt.guestName}"))) }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update { it.copy(events = it.events.enqueue(DebtsUiMessage("فشل حذف الدين: ${e.message}", DebtsMsgKind.ERROR_RED900))) }
            }
        }
    }

    /**
     * Dart _sendDebtWhatsApp (l.1589-1703): guest phone resolved from the
     * booking (bookingLocalId), cleaned to E.164, message built verbatim.
     * The Android port shares the text via the WhatsApp deep link
     * (PdfExporter.openWhatsAppText) instead of the Cloud WhatsApp API.
     */
    fun sendDebtWhatsApp(debt: Debt) {
        viewModelScope.launch {
            var phone = ""
            try {
                // استعلام محدود بمعرّف حجز الدين بدل جلب كل الحجوزات لهاتف واحد.
                phone = debt.bookingLocalId
                    ?.let { bookingsRepository.getById(it)?.guestPhone }
                    ?: ""
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                Log.w(TAG, "تعذر جلب هاتف نزيل الدين ${debt.id} لرسالة واتساب", e)
            }

            if (phone.isEmpty()) {
                _state.update { it.copy(events = it.events.enqueue(DebtsUiMessage("لا يوجد رقم هاتف لهذا النزيل", DebtsMsgKind.ORANGE))) }
                return@launch
            }
            val cleanedPhone = cleanAndFormatPhone(phone)
            if (cleanedPhone.isEmpty()) {
                _state.update { it.copy(events = it.events.enqueue(DebtsUiMessage("رقم الهاتف غير صالح", DebtsMsgKind.ORANGE))) }
                return@launch
            }

            val debtDate = overdueBaseDate(debt)
            val daysPassed = debtDate?.let { daysPassed(it) } ?: 0L

            val sb = StringBuilder()
            sb.appendLine("عزيزي ${debt.guestName}")
            sb.appendLine()
            sb.appendLine("تذكير بالمبلغ المتبقي عليكم")
            sb.appendLine("إجمالي المبلغ: ${CurrencyFormatter.formatAmount(debt.totalAmount)}")
            sb.appendLine("المدفوع: ${CurrencyFormatter.formatAmount(debt.paidAmount)}")
            sb.appendLine("المتبقي: ${CurrencyFormatter.formatAmount(debt.remainingAmount)}")
            if (debt.debtReason.isNotEmpty()) {
                sb.appendLine("السبب: ${debt.debtReason}")
            }
            if (daysPassed > 0) {
                sb.appendLine("مرت: $daysPassed يوم")
            }
            sb.appendLine()
            sb.appendLine("نرجو منكم تسديد المبلغ المتبقي")
            sb.appendLine()
            sb.appendLine("شكراً لتعاونكم")
            sb.appendLine("فندق مارينا")
            sb.append("للاستفسار: 9677734587456")

            _state.value = _state.value.copy(
                isSendingWhatsApp = true,
                share = DebtsWhatsAppShare(cleanedPhone, sb.toString(), debt.guestName)
            )
        }
    }

    // -------------------------------------------------------------------------
    // Dart JSON payment-log helpers (debts_list l.848-976)
    // -------------------------------------------------------------------------

    /** Entries of the `{"payments":[{amount,date,note}...]}` log stored in note. */
    private fun parsePaymentHistory(rawNote: String?): List<Triple<Double, String, String>> {
        if (rawNote.isNullOrEmpty() || !rawNote.startsWith("{")) return emptyList()
        return try {
            val root = JsonParser.parseString(rawNote).asJsonObject
            val payments = root.getAsJsonArray("payments") ?: return emptyList()
            payments.mapNotNull { el ->
                val obj = el.asJsonObject
                val amount = obj.get("amount")?.asDouble ?: return@mapNotNull null
                Triple(
                    amount,
                    obj.get("date")?.asString ?: "",
                    obj.get("note")?.asString ?: ""
                )
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Log.w(TAG, "تعذر قراءة سجل دفعات الدين من الملاحظة؛ يُعامل فارغاً", e)
            emptyList()
        }
    }

    /** Dart _buildPaymentHistoryNote — preserves the original free-text note. */
    private fun buildPaymentHistoryNote(rawNote: String?, payments: List<Triple<Double, String, String>>): String {
        val existing = parsePaymentHistory(rawNote)
        var originalNote: String? = null
        if (existing.isNotEmpty()) {
            originalNote = try {
                JsonParser.parseString(rawNote ?: "{}").asJsonObject.get("original_note")?.asString
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                Log.w(TAG, "تعذر قراءة الملاحظة الأصلية لسجل دفعات الدين", e)
                null
            }
        } else if (!rawNote.isNullOrEmpty() && !rawNote.startsWith("{")) {
            originalNote = rawNote
        }

        val root = JsonObject()
        val arr = JsonArray()
        payments.forEach { (amount, date, note) ->
            val entry = JsonObject()
            entry.addProperty("amount", amount)
            entry.addProperty("date", date)
            entry.addProperty("note", note)
            arr.add(entry)
        }
        root.add("payments", arr)
        if (!originalNote.isNullOrEmpty()) {
            root.addProperty("original_note", originalNote)
        }
        return root.toString()
    }

    /** Dart: `unawaited(ref.read(appwriteSyncManagerProvider).pushLocalChanges())` — رفع فوري. */
    private fun pushLocalChanges() {
        viewModelScope.launch {
            try {
                syncRepository.pushOnly(silent = true)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                Log.w(TAG, "فشل الرفع الفوري بعد كتابة دين؛ يبقى في outbox", e)
            }
        }
    }
}

/** Dart _cleanAndFormatPhone (debts_list l.39-62) — verbatim normalization. */
internal fun cleanAndFormatPhone(phone: String): String {
    var digitsOnly = CurrencyFormatter.normalizeDigits(phone).filter { it in '0'..'9' }
    if (digitsOnly.isEmpty()) return ""
    if (digitsOnly.startsWith("00")) {
        digitsOnly = digitsOnly.substring(2)
    }
    if (digitsOnly.startsWith("967")) return digitsOnly
    if (digitsOnly.startsWith("07")) {
        digitsOnly = "967${digitsOnly.substring(1)}"
    } else if (digitsOnly.startsWith("7") && digitsOnly.length == 9) {
        digitsOnly = "967$digitsOnly"
    } else if (digitsOnly.startsWith("5") && digitsOnly.length == 9) {
        digitsOnly = "966$digitsOnly"
    } else if (digitsOnly.startsWith("966")) {
        return digitsOnly
    } else if (digitsOnly.length <= 10 && !digitsOnly.startsWith("+")) {
        digitsOnly = "967$digitsOnly"
    }
    return digitsOnly
}

/**
 * تاريخ سداد جزئي مختار من المنتقي هو **يوم فندقي**: اختيار اليوم
 * الفندقي الحالي يعني الآن فيُختم بوقت التسجيل الفعلي (01:00 صباحاً
 * يبقى في يومه الفندقي السابق)، واختيار يوم آخر صراحة يبقى تاريخاً
 * بلا وقت يدل على يومه الفندقي نفسه. المقارنة بالتاريخ التقويمي
 * كانت تنقل سداد الصباح لليوم التالي عند اختيار تاريخه التقويمي.
 */
internal fun effectiveDebtPaymentDate(paymentDate: String, nowMillis: Long): String =
    if (paymentDate.trim().take(10) == HotelTimeEngine.hotelDayKey(nowMillis)) {
        HotelTimeEngine.formatIso(nowMillis)
    } else {
        paymentDate
    }
