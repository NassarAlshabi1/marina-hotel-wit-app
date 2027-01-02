package com.marina.marina.presentation.information

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.model.GuestInfo
import com.marina.marina.domain.repository.GuestInfosRepository
import com.marina.marina.domain.repository.SyncRepository
import com.marina.marina.domain.session.UserSessionManager
import com.marina.marina.domain.util.ArabicQuery
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.presentation.common.AppSnackbar
import com.marina.marina.ui.theme.AppColors
import dagger.hilt.android.lifecycle.HiltViewModel
import javax.inject.Inject
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.catch
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.launchIn
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.launch
import com.marina.marina.presentation.common.UiEventQueue
import com.marina.marina.presentation.common.consumeUiEvent
import kotlinx.coroutines.flow.update

/**
 * حالة شاشة سجل المعلومية — نظير guestInfoListProvider في
 * information_screen.dart + مزامنة الخروج (SyncOnExitMixin).
 */
data class InformationUiState(
    val isLoading: Boolean = true,
    val entries: List<GuestInfo> = emptyList(),
    val loadError: String? = null,
    val hasUnsyncedChanges: Boolean = false,
    /** إضافة سجل معلومية بصلاحية information.create الفعلية. */
    val canCreate: Boolean = false,
    val events: UiEventQueue<AppSnackbar> = UiEventQueue()
)

@HiltViewModel
class InformationViewModel @Inject constructor(
    private val guestInfosRepository: GuestInfosRepository,
    private val syncRepository: SyncRepository,
    private val userSessionManager: UserSessionManager
) : ViewModel() {

    private val _state = MutableStateFlow(InformationUiState())
    val state: StateFlow<InformationUiState> = _state.asStateFlow()

    private var observeJob: Job? = null

    init {
        observe()
        userSessionManager.currentUser
            .onEach { user ->
                _state.value = _state.value.copy(
                    canCreate = user?.canPerform("information", "create") == true
                )
            }
            .launchIn(viewModelScope)
    }

    private fun observe() {
        observeJob?.cancel()
        observeJob = guestInfosRepository.getAll()
            .flowOn(Dispatchers.Default)
            .onEach { entries ->
                _state.value = _state.value.copy(isLoading = false, entries = entries, loadError = null)
            }
            .catch { e ->
                _state.value = _state.value.copy(isLoading = false, loadError = e.toString())
            }
            .launchIn(viewModelScope)
    }

    /** سحب-للتحديث. */
    fun refresh() = retry()

    fun retry() {
        _state.value = _state.value.copy(isLoading = true, loadError = null)
        observe()
    }

    fun consumeEvent(id: Long): Boolean =
        _state.consumeUiEvent({ it.events }, { state, queue -> state.copy(events = queue) }, id)

    /** نظير repo.create(...) — الحقول النصية كما أدخلها المستخدم حرفياً. */
    fun create(
        roomNumber: String,
        guestName: String,
        nationality: String,
        idNumber: String,
        idType: String,
        issueDate: String,
        issuePlace: String,
        governorate: String,
        entryDate: String,
        notes: String
    ) {
        viewModelScope.launch {
            try {
                guestInfosRepository.insert(
                    GuestInfo(
                        roomNumber = roomNumber,
                        guestName = guestName,
                        nationality = nationality,
                        idNumber = idNumber,
                        idType = idType,
                        issueDate = issueDate.ifEmpty { null },
                        issuePlace = issuePlace,
                        governorate = governorate,
                        // نظير Dart create: entryDate كما هو (المحرر يملؤه بتاريخ اليوم).
                        entryDate = entryDate,
                        notes = notes
                    )
                )
                _state.update { it.copy(hasUnsyncedChanges = true, events = it.events.enqueue(AppSnackbar("تم حفظ السجل بنجاح"))) }
                pushToCloud()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update { it.copy(events = it.events.enqueue(AppSnackbar("فشل حفظ السجل: ${e.message}", AppColors.DangerActionColor))) }
            }
        }
    }

    /** نظير repo.update(existing.id, ...) — يحفظ الحقول على السجل الحي. */
    fun update(
        existing: GuestInfo,
        roomNumber: String,
        guestName: String,
        nationality: String,
        idNumber: String,
        idType: String,
        issueDate: String,
        issuePlace: String,
        governorate: String,
        entryDate: String,
        notes: String
    ) {
        viewModelScope.launch {
            try {
                val current = guestInfosRepository.getById(existing.id) ?: existing
                guestInfosRepository.update(
                    current.copy(
                        roomNumber = roomNumber,
                        guestName = guestName,
                        nationality = nationality,
                        idNumber = idNumber,
                        idType = idType,
                        issueDate = issueDate,
                        issuePlace = issuePlace,
                        governorate = governorate,
                        // نظير Dart update: فارغ يصبح null (مسح صريح).
                        entryDate = entryDate.ifEmpty { null },
                        notes = notes
                    )
                )
                _state.update { it.copy(hasUnsyncedChanges = true, events = it.events.enqueue(AppSnackbar("تم تحديث السجل بنجاح"))) }
                pushToCloud()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update { it.copy(events = it.events.enqueue(AppSnackbar("فشل حفظ السجل: ${e.message}", AppColors.DangerActionColor))) }
            }
        }
    }

    /** نظير _confirmDelete: حذف السجل مع مزامنة فورية. */
    fun delete(info: GuestInfo) {
        viewModelScope.launch {
            try {
                guestInfosRepository.softDelete(info.id)
                _state.update { it.copy(hasUnsyncedChanges = true, events = it.events.enqueue(AppSnackbar("تم حذف السجل"))) }
                pushToCloud()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                _state.update { it.copy(events = it.events.enqueue(AppSnackbar("فشل حذف السجل: ${e.message}", AppColors.DangerActionColor))) }
            }
        }
    }

    /**
     * نظير _pushToAppwrite (information_screen.dart l.806-813): مزامنة فورية
     * بعد كل عملية CRUD — رفع فقط بدون سحب، والفشل صامت (سجل فقط).
     */
    private fun pushToCloud() {
        viewModelScope.launch {
            try {
                val outcome = syncRepository.pushOnlyOutcome(silent = true)
                // المؤشر لا ينطفئ إلا بتسليم فعلي وفراغ غير المسلَّم:
                // رفع فاشل/جزئي/مشغول كان يعرض «لا تغييرات» كاذباً.
                val undelivered = syncRepository.undeliveredCount().first()
                if (!outcome.isFailure && !outcome.isPartialTransient &&
                    undelivered <= 0
                ) {
                    _state.value = _state.value.copy(hasUnsyncedChanges = false)
                } else {
                    _state.value = _state.value.copy(hasUnsyncedChanges = true)
                }
            } catch (_: Exception) {
                _state.value = _state.value.copy(hasUnsyncedChanges = true)
            }
        }
    }

    companion object {
        /**
         * مقارنة تصاعدية لأرقام الغرف: القيم الرقمية أولاً (تصاعدياً)، ثم
         * القيم النصية أبجدياً — نظير
         * InformationScreen.compareByRoomNumber (information_screen.dart
         * l.28-41) الذي يختبره information_screen_sort_test.dart.
         */
        fun compareByRoomNumber(a: GuestInfo, b: GuestInfo): Int {
            val aNum = CurrencyFormatter.parseWholeInt(a.roomNumber)
            val bNum = CurrencyFormatter.parseWholeInt(b.roomNumber)
            if (aNum != null && bNum != null) return aNum.compareTo(bNum)
            if (aNum != null) return -1
            if (bNum != null) return 1
            return a.roomNumber.compareTo(b.roomNumber)
        }

        /** نسخة جديدة مرتّبة تصاعدياً حسب رقم الغرفة دون تعديل الأصل. */
        fun sortedByRoomNumber(entries: List<GuestInfo>): List<GuestInfo> =
            entries.sortedWith { a, b -> compareByRoomNumber(a, b) }

        /**
         * بحث فوري باسم النزيل: مطابقة جزئية بعد تطبيع عربي
         * ([ArabicQuery.normalizeArabicForSearch]) يوحّد الهمزات
         * والتاء المربوطة ويحذف التشكيل، ويُصغّر الحروف اللاتينية
         * فلا حساسية لحالة الأحرف. كل كلمة في الاستعلام يجب أن تظهر
         * داخل الاسم، واستعلام فارغ يُرجع القائمة كاملة كما هي.
         */
        fun filterByName(entries: List<GuestInfo>, query: String): List<GuestInfo> {
            val tokens = ArabicQuery.normalizeArabicForSearch(query)
                .split(' ')
                .filter { it.isNotEmpty() }
            if (tokens.isEmpty()) return entries
            return entries.filter { entry ->
                val name = ArabicQuery.normalizeArabicForSearch(entry.guestName)
                tokens.all { token -> name.contains(token) }
            }
        }

        /**
         * القيمة الافتراضية لحقل «تاريخ الدخول» في محرر سجل معلومات جديد:
         * **اليوم الفندقي** (حدّ 14:01 Asia/Aden) لا اليوم التقويمي —
         * [HotelTimeEngine.hotelDayKey]. تسجيل نزيل الساعة 01:00 يخص اليوم
         * الفندقي السابق، وهو نفس اليوم الذي تُحسب فيه ليلته وقيوده في
         * كل الشاشات الأخرى، فلا يخرج في تقرير المعلومية بتاريخٍ لا يوافق
         * اليوم الفندقي الذي دخل فيه. الوقت محقون للاختبار.
         *
         * انحراف مقصود عن نظير Dart (`DateFormat('yyyy-MM-dd').format(
         * DateTime.now())` يكتب اليوم التقويمي) — بند P1 رقم 2 في
         * «تقرير-تشخيص-اليوم-الفندقي.md». المستخدم يعدّل القيمة من
         * منتقي التاريخ قبل الحفظ كما كان.
         */
        fun defaultEntryDate(nowMillis: Long = System.currentTimeMillis()): String =
            HotelTimeEngine.hotelDayKey(nowMillis)
    }
}
