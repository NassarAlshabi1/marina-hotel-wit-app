package com.marina.marina.data.search

import com.marina.marina.data.local.dao.BlacklistEntriesDao
import com.marina.marina.data.local.dao.BookingsDao
import com.marina.marina.data.local.dao.DebtsDao
import com.marina.marina.data.local.dao.EmployeesDao
import com.marina.marina.data.local.dao.ExpensesDao
import com.marina.marina.data.local.dao.GuestInfosDao
import com.marina.marina.data.local.dao.InventoryDao
import com.marina.marina.data.local.dao.PaymentsDao
import com.marina.marina.data.local.dao.RoomsDao
import com.marina.marina.data.local.dao.SalaryWithdrawalsDao
import com.marina.marina.domain.util.ArabicQuery
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import javax.inject.Inject
import javax.inject.Singleton
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.withContext

/**
 * خدمة البحث الشامل — محرك موحّد فوق كل كيانات النظام.
 * Port 1:1 من `mobile/lib/services/search/global_search_service.dart`
 * (فرع feat/cloudflare-sync-execution).
 *
 * مبني على عقد طبقة البيانات الفعلية (لا اجتهاد):
 * - كل الجداول متزامنة تحمل `deletedAt` — البحث يستبعدها افتراضياً
 *   ([GlobalSearchQuery.includeDeleted] للمدير تدقيقياً).
 * - المدفوعات تحمل `isVoided`/`isPendingBalance` وتُستبعد من التقارير
 *   المالية — البحث يحترم نفس العقد ويضمها للمدير عند الطلب.
 * - التواريخ الفندقية: `hotelDayKey` هو المفتاح، مع سقوط تاريخي على
 *   عمود التاريخ القديم حين يكون المفتاح NULL (نفس عقد
 *   `PaymentsDao.listFilteredByHotelDay`).
 * - البحث النصي بتطبيع همزي عربي ([ArabicQuery]) — «احمد» تجد «أحمد».
 * - المدخل الرقمي المفرد يطابق المبالغ بالمساواة — «40000» تجد
 *   المصروف والدفعة والسحبية بمبلغها — ويطابق رقم الحجز.
 * - الصلاحيات: كل كيان مربوط بمفتاح صلاحية شاشة موجود — النتائج
 *   تُحجب قبل البناء لا بعده (لا يفتح البحث ما لا يفتحه التنقل).
 *
 * الاستعلامات محدودة دائماً (سقف النتائج لكل نوع) مع عدّاد إجمالي صادق،
 * والواجهة مسؤولة عن الـ debounce — الخدمة صمّاء لا تعرف UI.
 */

/** أنواع الكيانات القابلة للبحث. */
enum class SearchEntityKind(val wireName: String) {
    @com.google.gson.annotations.SerializedName("booking") BOOKING("booking"),
    @com.google.gson.annotations.SerializedName("guestInfo") GUEST_INFO("guestInfo"),
    @com.google.gson.annotations.SerializedName("payment") PAYMENT("payment"),
    @com.google.gson.annotations.SerializedName("expense") EXPENSE("expense"),
    @com.google.gson.annotations.SerializedName("withdrawal") WITHDRAWAL("withdrawal"),
    @com.google.gson.annotations.SerializedName("debt") DEBT("debt"),
    @com.google.gson.annotations.SerializedName("employee") EMPLOYEE("employee"),
    @com.google.gson.annotations.SerializedName("room") ROOM("room"),
    @com.google.gson.annotations.SerializedName("inventoryItem") INVENTORY_ITEM("inventoryItem"),
    @com.google.gson.annotations.SerializedName("blacklist") BLACKLIST("blacklist")
}

/** نتيجة واحدة موحّدة من أي كيان. */
data class GlobalSearchHit(
    val kind: SearchEntityKind,
    val id: Long,
    val localUuid: String,
    /** السطر الأول في النتيجة (اسم/وصف). */
    val title: String,
    /** السطر الثاني (غرفة/نوع/سبب). */
    val subtitle: String,
    /** الرقم المالي ذو الصلة إن وجد (مبلغ/متبقي). */
    val amount: Double? = null,
    /** مفتاح اليوم الفندقي 'yyyy-MM-dd' المرتبط بالسجل. */
    val dayKey: String? = null,
    /** أسماء الحقول (عربية) التي طابق عليها الاستعلام. */
    val matchedFields: List<String> = emptyList(),
    /** الصف الأصلي بفئته (BookingEntity/PaymentEntity/... — انظر شاشة العرض). */
    val record: Any? = null
)

/** استعلام بحث شامل. */
data class GlobalSearchQuery(
    val text: String,
    /** بداية النطاق (مفتاح يوم 'yyyy-MM-dd'، شامل) — null = بلا حد. */
    val fromDay: String? = null,
    /** نهاية النطاق (مفتاح يوم 'yyyy-MM-dd'، شامل) — null = بلا حد. */
    val toDay: String? = null,
    /** إظهار السجلات المحذوفة ناعماً (تدقيق المدير). */
    val includeDeleted: Boolean = false,
    /** إظهار المدفوعات الملغاة والمعلقة مع السليم. */
    val includeInactivePayments: Boolean = false,
    /** حصر البحث بأنواع محددة — null = كل الأنواع المسموحة. */
    val kinds: Set<SearchEntityKind>? = null
)

/** حصيلة بحث شامل. */
data class GlobalSearchResults(
    val hits: Map<SearchEntityKind, List<GlobalSearchHit>>,
    val totals: Map<SearchEntityKind, Int>,
    val elapsedMs: Long,
    /** أنواع فشل باحثها (بند 19): صفرها فشل لا «لا نتائج». */
    val failedKinds: Set<SearchEntityKind> = emptySet()
) {
    val totalHits: Int get() = hits.values.sumOf { it.size }
    val isEmpty: Boolean get() = totals.values.all { it == 0 }
    val isPartial: Boolean get() = failedKinds.isNotEmpty()

    companion object {
        val EMPTY = GlobalSearchResults(emptyMap(), emptyMap(), 0)
    }
}

/** نتيجة باحث واحد. */
private data class KindResult(val hits: List<GlobalSearchHit>, val total: Int)

/** مفتاح صلاحية الشاشة الذي يحرس بيانات كل كيان (عقد مسارات Dart). */
val searchPermissionKeyByKind: Map<SearchEntityKind, String> = mapOf(
    SearchEntityKind.BOOKING to "bookings",
    SearchEntityKind.GUEST_INFO to "bookings",
    SearchEntityKind.PAYMENT to "payments",
    SearchEntityKind.EXPENSE to "expenses",
    SearchEntityKind.WITHDRAWAL to "employees",
    SearchEntityKind.DEBT to "debts",
    SearchEntityKind.EMPLOYEE to "employees",
    SearchEntityKind.ROOM to "rooms",
    SearchEntityKind.INVENTORY_ITEM to "settings",
    SearchEntityKind.BLACKLIST to "blacklist"
)

/** قيم مشتقة من الاستعلام يشترك فيها كل الباحثين. */
private data class SharedMatchers(
    val words: List<String>,
    val amount: Double?,
    val bookingId: Long?
)

@Singleton
class GlobalSearchService @Inject constructor(
    private val bookingsDao: BookingsDao,
    private val guestInfosDao: GuestInfosDao,
    private val paymentsDao: PaymentsDao,
    private val expensesDao: ExpensesDao,
    private val salaryWithdrawalsDao: SalaryWithdrawalsDao,
    private val debtsDao: DebtsDao,
    private val employeesDao: EmployeesDao,
    private val roomsDao: RoomsDao,
    private val inventoryDao: InventoryDao,
    private val blacklistDao: BlacklistEntriesDao
) {

    /** سقف النتائج المعروضة لكل نوع — الواجهة تعرض «N من الإجمالي». */
    val maxHitsPerKind: Int get() = MAX_HITS_PER_KIND

    private val dayFormat: SimpleDateFormat = SimpleDateFormat("yyyy-MM-dd", Locale.US)

    companion object {
        /** سقف النتائج المعروضة لكل نوع (عقد Dart). */
        const val MAX_HITS_PER_KIND = 15

        /** حجم صفحة مسح البحث: ذاكرة محدودة مهما كبر الجدول (بند 7/16). */
        const val SEARCH_PAGE_SIZE = 500
    }

    /** null = بلا قيد (المدير يرى كل الأنواع). */
    private var allowedPermissionKeys: Set<String>? = null

    fun configure(allowedPermissionKeys: Set<String>?) {
        this.allowedPermissionKeys = allowedPermissionKeys
    }

    /** الأنواع التي يُسمح لهذه الخدمة بالبحث فيها. */
    val allowedKinds: Set<SearchEntityKind>
        get() = SearchEntityKind.entries.filter { isKindAllowed(it) }.toSet()

    fun isKindAllowed(kind: SearchEntityKind): Boolean {
        val keys = allowedPermissionKeys ?: return true
        return keys.contains(searchPermissionKeyByKind[kind])
    }

    /** بحث شامل — يُرجع نتائج كل الأنواع المطلوبة المسموحة. */
    suspend fun search(query: GlobalSearchQuery): GlobalSearchResults = withContext(Dispatchers.Default) {
        val started = System.currentTimeMillis()
        val words = ArabicQuery.tokenizeQuery(query.text)
        if (words.isEmpty()) {
            GlobalSearchResults.EMPTY
        } else {
            runSearch(query, words, started)
        }
    }

    private suspend fun runSearch(query: GlobalSearchQuery, words: List<String>, started: Long): GlobalSearchResults =
        withContext(Dispatchers.Default) {
        val single = words.singleOrNull()
        val matchers = SharedMatchers(
            words = words,
            amount = single?.let { ArabicQuery.tryParseAmount(it) },
            bookingId = single?.removePrefix("#")?.toLongOrNull()
        )

        val requestedKinds = query.kinds ?: SearchEntityKind.entries.toSet()
        val searchers: Map<SearchEntityKind, suspend () -> KindResult> = mapOf(
            SearchEntityKind.BOOKING to { searchBookings(query, matchers) },
            SearchEntityKind.GUEST_INFO to { searchGuestInfos(query, matchers) },
            SearchEntityKind.PAYMENT to { searchPayments(query, matchers) },
            SearchEntityKind.EXPENSE to { searchExpenses(query, matchers) },
            SearchEntityKind.WITHDRAWAL to { searchWithdrawals(query, matchers) },
            SearchEntityKind.DEBT to { searchDebts(query, matchers) },
            SearchEntityKind.EMPLOYEE to { searchEmployees(query, matchers) },
            SearchEntityKind.ROOM to { searchRooms(query, matchers) },
            SearchEntityKind.INVENTORY_ITEM to { searchInventoryItems(query, matchers) },
            SearchEntityKind.BLACKLIST to { searchBlacklist(query, matchers) }
        )

        coroutineScope {
            val jobs = searchers.entries
                .filter { requestedKinds.contains(it.key) && isKindAllowed(it.key) }
                .map { entry ->
                    async {
                        // حصن كل باحث: فشل نوع لا يُسقط البحث كله،
                        // لكنه يُسجَّل ويُميَّز في الحصيلة (بند 19) —
                        // صفر صامت كان يبدو «لا نتائج» وهو عطل.
                        // الإلغاء يُعاد رميه لا يُبتلع نتيجةً جزئية.
                        try {
                            entry.key to entry.value()
                        } catch (cancelled: kotlinx.coroutines.CancellationException) {
                            throw cancelled
                        } catch (failure: Exception) {
                            android.util.Log.w(
                                "GlobalSearch",
                                "فشل باحث ${entry.key}؛ النتيجة جزئية",
                                failure
                            )
                            entry.key to null
                        }
                    }
                }
            val entries = jobs.awaitAll()
            val hits = linkedMapOf<SearchEntityKind, List<GlobalSearchHit>>()
            val totals = linkedMapOf<SearchEntityKind, Int>()
            val failedKinds = linkedSetOf<SearchEntityKind>()
            for ((kind, result) in entries) {
                if (result == null) {
                    failedKinds += kind
                } else if (result.total > 0) {
                    hits[kind] = result.hits
                    totals[kind] = result.total
                }
            }
            GlobalSearchResults(
                hits, totals, System.currentTimeMillis() - started, failedKinds
            )
        }
    }

    /**
     * مسح صفحات مقيد (بند 7/16): DAO يصفّي الحياة/النطاق ويرتّب بترتيب
     * العرض النهائي ويحدّ بـ LIMIT، وهنا مطابقة عربية حرفية على كل
     * صفحة مع الاحتفاظ بأول [MAX_HITS_PER_KIND] مطابقة وعدّ الإجمالي
     * الصادق — الذاكرة O(صفحة + 15) لا O(جدول). المسند الكامل يعاد
     * تطبيقه حرفياً، فاستعلام SQL مرشّح أولي لا مصدر حقيقة ثانٍ.
     */
    private suspend fun <T> scanPages(
        fetch: suspend (limit: Int, offset: Int) -> List<T>,
        matches: (T) -> Boolean
    ): Pair<List<T>, Int> {
        val kept = ArrayList<T>(MAX_HITS_PER_KIND)
        var total = 0
        var offset = 0
        while (true) {
            currentCoroutineContext().ensureActive()
            val page = fetch(SEARCH_PAGE_SIZE, offset)
            if (page.isEmpty()) break
            for (row in page) {
                if (matches(row)) {
                    total++
                    if (kept.size < MAX_HITS_PER_KIND) kept.add(row)
                }
            }
            if (page.size < SEARCH_PAGE_SIZE) break
            offset += page.size
        }
        return kept to total
    }

    // ══════════════════════════ باحثو الكيانات ══════════════════════════
    private suspend fun searchBookings(query: GlobalSearchQuery, m: SharedMatchers): KindResult {
        val (rows, total) = scanPages(
            fetch = { limit, offset ->
                bookingsDao.searchPage(query.includeDeleted, query.fromDay, query.toDay, limit, offset)
            }
        ) { b ->
            var match = textMatchAny(
                listOf(b.guestName, b.guestPhone, b.guestIdNumber, b.guestNationality, b.roomNumber, b.notes),
                m
            )
            if (!match && m.bookingId != null && b.id == m.bookingId) match = true
            alive(b.deletedAt, query.includeDeleted) && match &&
                plainDayRange(b.checkinDate, query.fromDay, query.toDay)
        }
        val hits = rows.map { b ->
            GlobalSearchHit(
                kind = SearchEntityKind.BOOKING,
                id = b.id,
                localUuid = b.localUuid,
                title = b.guestName,
                subtitle = "غرفة ${b.roomNumber} • ${b.status}",
                amount = b.remainingBalanceCached,
                dayKey = dayOf(b.checkinDate),
                matchedFields = matchedFields(
                    linkedMapOf(
                        "اسم النزيل" to b.guestName,
                        "الهاتف" to b.guestPhone,
                        "رقم الهوية" to b.guestIdNumber,
                        "الجنسية" to b.guestNationality,
                        "الغرفة" to b.roomNumber,
                        "ملاحظات" to b.notes
                    ),
                    m,
                    idHit = if (m.bookingId != null && b.id == m.bookingId) "رقم الحجز" else null
                ),
                record = b
            )
        }
        return KindResult(hits, total)
    }

    private suspend fun searchGuestInfos(query: GlobalSearchQuery, m: SharedMatchers): KindResult {
        val (rows, total) = scanPages(
            fetch = { limit, offset -> guestInfosDao.searchPage(query.includeDeleted, limit, offset) }
        ) { g ->
            alive(g.deletedAt, query.includeDeleted) && textMatchAny(
                listOf(g.guestName, g.idNumber, g.guestPhone, g.nationality, g.roomNumber, g.governorate, g.notes),
                m
            )
        }
        val hits = rows.map { g ->
            GlobalSearchHit(
                kind = SearchEntityKind.GUEST_INFO,
                id = g.id,
                localUuid = g.localUuid,
                title = g.guestName,
                subtitle = "غرفة ${g.roomNumber} • ${g.nationality}",
                matchedFields = matchedFields(
                    linkedMapOf(
                        "اسم الضيف" to g.guestName,
                        "رقم الهوية" to g.idNumber,
                        "الهاتف" to g.guestPhone,
                        "الجنسية" to g.nationality,
                        "الغرفة" to g.roomNumber,
                        "المحافظة" to g.governorate,
                        "ملاحظات" to g.notes
                    ),
                    m
                ),
                record = g
            )
        }
        return KindResult(hits, total)
    }

    private suspend fun searchPayments(query: GlobalSearchQuery, m: SharedMatchers): KindResult {
        val (rows, total) = scanPages(
            fetch = { limit, offset ->
                paymentsDao.searchPage(
                    includeDeleted = query.includeDeleted,
                    includeInactive = query.includeInactivePayments,
                    fromDay = query.fromDay,
                    toDay = query.toDay,
                    toDayExclusive = query.toDay?.let { nextDay(it) },
                    limit = limit,
                    offset = offset
                )
            }
        ) { p ->
            if (!alive(p.deletedAt, query.includeDeleted)) return@scanPages false
            if (!query.includeInactivePayments && (p.isVoided || p.isPendingBalance)) return@scanPages false
            var match = textMatchAny(
                listOf(p.roomNumber, p.notes, p.referenceNumber, p.receivedByName, p.revenueType, p.paymentMethod),
                m
            )
            if (!match && m.amount != null && p.amount == m.amount) match = true
            match && hotelDayRange(p.hotelDayKey, p.paymentDate, query.fromDay, query.toDay, legacyIsIso = true)
        }
        val hits = rows.map { p ->
            GlobalSearchHit(
                kind = SearchEntityKind.PAYMENT,
                id = p.id,
                localUuid = p.localUuid,
                title = if (!p.roomNumber.isNullOrBlank()) "دفعة — غرفة ${p.roomNumber}" else "دفعة — ${p.revenueType}",
                subtitle = listOfNotNull(
                    p.receivedByName?.takeIf { it.isNotBlank() },
                    p.paymentMethod
                ).joinToString(" • "),
                amount = p.amount,
                dayKey = p.hotelDayKey ?: dayOf(p.paymentDate),
                matchedFields = matchedFields(
                    linkedMapOf(
                        "الغرفة" to p.roomNumber,
                        "ملاحظات" to p.notes,
                        "رقم المرجع" to p.referenceNumber,
                        "المستلم" to p.receivedByName,
                        "نوع الإيراد" to p.revenueType,
                        "طريقة الدفع" to p.paymentMethod
                    ),
                    m,
                    amountHit = if (m.amount != null && p.amount == m.amount) "المبلغ" else null
                ),
                record = p
            )
        }
        return KindResult(hits, total)
    }

    private suspend fun searchExpenses(query: GlobalSearchQuery, m: SharedMatchers): KindResult {
        val (rows, total) = scanPages(
            fetch = { limit, offset ->
                expensesDao.searchPage(query.includeDeleted, query.fromDay, query.toDay, limit, offset)
            }
        ) { e ->
            var match = textMatchAny(listOf(e.description, e.expenseType), m)
            if (!match && m.amount != null && e.amount == m.amount) match = true
            alive(e.deletedAt, query.includeDeleted) && match &&
                hotelDayRange(e.hotelDayKey, e.date, query.fromDay, query.toDay, legacyIsIso = false)
        }
        val hits = rows.map { e ->
            GlobalSearchHit(
                kind = SearchEntityKind.EXPENSE,
                id = e.id,
                localUuid = e.localUuid,
                title = e.description,
                subtitle = e.expenseType,
                amount = e.amount,
                dayKey = e.hotelDayKey ?: dayOf(e.date),
                matchedFields = matchedFields(
                    linkedMapOf("الوصف" to e.description, "النوع" to e.expenseType),
                    m,
                    amountHit = if (m.amount != null && e.amount == m.amount) "المبلغ" else null
                ),
                record = e
            )
        }
        return KindResult(hits, total)
    }

    private suspend fun searchWithdrawals(query: GlobalSearchQuery, m: SharedMatchers): KindResult {
        // مطابقة اسم الموظف: أسماء الموظفين تُجلب أولاً — المحذوف ناعمياً
        // يظل اسمه يطابق سحبياته (نفس عقد Dart).
        // أسماء فقط بإسقاط خفيف (id/اسم) لا كل أعمدة الموظفين.
        val nameById = employeesDao.listEmployeeLinksIncludingDeleted()
            .associate { it.id to it.name }
        val fmt = dayFormat()
        val (rows, total) = scanPages(
            fetch = { limit, offset ->
                salaryWithdrawalsDao.searchPage(query.includeDeleted, limit, offset)
            }
        ) { w ->
            val legacyDay = fmt.format(Date(w.withdrawDate))
            var match = textMatchAny(listOf(w.reason, w.description, w.withdrawalType), m)
            if (!match) {
                val empName = w.employeeName.ifBlank { nameById[w.employeeId] }
                if (!empName.isNullOrBlank() && textMatchAny(listOf(empName), m)) match = true
            }
            if (!match && m.amount != null && w.amount == m.amount) match = true
            alive(w.deletedAt, query.includeDeleted) && match &&
                hotelDayRange(w.hotelDayKey, legacyDay, query.fromDay, query.toDay, legacyIsIso = false)
        }
        val hits = rows.map { w ->
            val empName = w.employeeName.ifBlank { nameById[w.employeeId] }
            GlobalSearchHit(
                kind = SearchEntityKind.WITHDRAWAL,
                id = w.id,
                localUuid = w.localUuid,
                title = empName ?: "موظف محذوف",
                subtitle = listOfNotNull(
                    w.reason?.takeIf { it.isNotBlank() },
                    w.withdrawalType.takeIf { it.isNotBlank() }
                ).joinToString(" • "),
                amount = w.amount,
                dayKey = w.hotelDayKey ?: fmt.format(Date(w.withdrawDate)),
                matchedFields = matchedFields(
                    linkedMapOf(
                        "السبب" to w.reason,
                        "الوصف" to w.description,
                        "النوع" to w.withdrawalType,
                        "اسم الموظف" to empName
                    ),
                    m,
                    amountHit = if (m.amount != null && w.amount == m.amount) "المبلغ" else null
                ),
                record = w
            )
        }
        return KindResult(hits, total)
    }

    private suspend fun searchDebts(query: GlobalSearchQuery, m: SharedMatchers): KindResult {
        val (rows, total) = scanPages(
            fetch = { limit, offset ->
                debtsDao.searchPage(query.includeDeleted, query.fromDay, query.toDay, limit, offset)
            }
        ) { d ->
            var match = textMatchAny(
                listOf(d.guestName, d.debtorName, d.debtReason, d.note, d.pledge, d.guestPhone),
                m
            )
            if (!match && m.amount != null &&
                (d.totalAmount == m.amount || d.paidAmount == m.amount || d.remainingAmount == m.amount)
            ) match = true
            alive(d.deletedAt, query.includeDeleted) && match &&
                plainDayRange(d.paymentDate, query.fromDay, query.toDay)
        }
        val hits = rows.map { d ->
            val amountHit = m.amount != null &&
                (d.totalAmount == m.amount || d.paidAmount == m.amount || d.remainingAmount == m.amount)
            GlobalSearchHit(
                kind = SearchEntityKind.DEBT,
                id = d.id,
                localUuid = d.localUuid,
                title = d.guestName,
                subtitle = listOfNotNull(
                    d.debtReason.takeIf { it.isNotEmpty() },
                    if (d.isSettled == 1) "مسدد" else "قائم"
                ).joinToString(" • "),
                amount = d.remainingAmount,
                dayKey = dayOf(d.paymentDate),
                matchedFields = matchedFields(
                    linkedMapOf(
                        "اسم المدين" to d.guestName,
                        "المدين (تفصيلي)" to d.debtorName,
                        "السبب" to d.debtReason,
                        "ملاحظات" to d.note,
                        "الرهان" to d.pledge,
                        "الهاتف" to d.guestPhone
                    ),
                    m,
                    amountHit = if (amountHit) "المبلغ" else null
                ),
                record = d
            )
        }
        return KindResult(hits, total)
    }

    private suspend fun searchEmployees(query: GlobalSearchQuery, m: SharedMatchers): KindResult {
        val (rows, total) = scanPages(
            fetch = { limit, offset -> employeesDao.searchPage(query.includeDeleted, limit, offset) }
        ) { e ->
            alive(e.deletedAt, query.includeDeleted) &&
                textMatchAny(listOf(e.name, e.position, e.phone, e.employeeID), m)
        }
        val hits = rows.map { e ->
            GlobalSearchHit(
                kind = SearchEntityKind.EMPLOYEE,
                id = e.id,
                localUuid = e.localUuid,
                title = e.name,
                subtitle = "${e.position} • ${e.status}",
                matchedFields = matchedFields(
                    linkedMapOf(
                        "الاسم" to e.name,
                        "الوظيفة" to e.position,
                        "الهاتف" to e.phone,
                        "الرقم الوظيفي" to e.employeeID
                    ),
                    m
                ),
                record = e
            )
        }
        return KindResult(hits, total)
    }

    private suspend fun searchRooms(query: GlobalSearchQuery, m: SharedMatchers): KindResult {
        val (rows, total) = scanPages(
            fetch = { limit, offset -> roomsDao.searchPage(query.includeDeleted, limit, offset) }
        ) { r ->
            alive(r.deletedAt, query.includeDeleted) &&
                textMatchAny(listOf(r.roomNumber, r.type, r.status), m)
        }
        val hits = rows.map { r ->
            GlobalSearchHit(
                kind = SearchEntityKind.ROOM,
                id = r.id,
                localUuid = r.localUuid,
                title = "غرفة ${r.roomNumber}",
                subtitle = "${r.type} • ${r.status}",
                matchedFields = matchedFields(
                    linkedMapOf(
                        "رقم الغرفة" to r.roomNumber,
                        "النوع" to r.type,
                        "الحالة" to r.status
                    ),
                    m
                ),
                record = r
            )
        }
        return KindResult(hits, total)
    }

    private suspend fun searchInventoryItems(query: GlobalSearchQuery, m: SharedMatchers): KindResult {
        val (rows, total) = scanPages(
            fetch = { limit, offset -> inventoryDao.searchPage(query.includeDeleted, limit, offset) }
        ) { i ->
            alive(i.deletedAt, query.includeDeleted) &&
                textMatchAny(listOf(i.name, i.category, i.unit), m)
        }
        val hits = rows.map { i ->
            GlobalSearchHit(
                kind = SearchEntityKind.INVENTORY_ITEM,
                id = i.id,
                localUuid = i.localUuid,
                title = i.name,
                subtitle = listOfNotNull(
                    i.category?.takeIf { it.isNotBlank() },
                    "الكمية: ${i.currentQuantity.toInt()}"
                ).joinToString(" • "),
                matchedFields = matchedFields(
                    linkedMapOf(
                        "الاسم" to i.name,
                        "التصنيف" to i.category,
                        "الوحدة" to i.unit
                    ),
                    m
                ),
                record = i
            )
        }
        return KindResult(hits, total)
    }

    private suspend fun searchBlacklist(query: GlobalSearchQuery, m: SharedMatchers): KindResult {
        // السجلات المحذوفة ناعمياً لا تظهر (عقد getAllOnce الثابت) —
        // المسح بصفحات LIMIT كالبقية فلا افتراض صِغر الجدول.
        val fmt = dayFormat()
        val fromDay = query.fromDay
        val toDay = query.toDay
        val (matched, total) = scanPages(
            fetch = { limit, offset -> blacklistDao.searchPage(limit, offset) }
        ) { entry ->
            val textHit = listOf(entry.name, entry.nationality, entry.nationalId, entry.phone, entry.reason, entry.notes)
                .any { value -> !value.isNullOrEmpty() && wordHitsAny(value, m.words) }
            val day = fmt.format(Date(entry.createdAt))
            val afterFrom = fromDay == null || day >= fromDay
            val beforeTo = toDay == null || day <= toDay
            textHit && afterFrom && beforeTo
        }
        val hits = matched.map { entry ->
            GlobalSearchHit(
                kind = SearchEntityKind.BLACKLIST,
                id = entry.id,
                localUuid = entry.localUuid,
                title = entry.name,
                subtitle = listOfNotNull(
                    entry.reason?.takeIf { it.isNotBlank() },
                    if (entry.active) "نشط" else "موقوف"
                ).joinToString(" • "),
                dayKey = fmt.format(Date(entry.createdAt)),
                record = entry
            )
        }
        return KindResult(hits, total)
    }

    // ══════════════════════════ مساعدات البناء ══════════════════════════

    /** شرط الحياة: deletedAt IS NULL ما لم يطلب المدير إظهار المحذوف. */
    private fun alive(deletedAt: Long?, includeDeleted: Boolean): Boolean =
        includeDeleted || deletedAt == null

    /** هل تطابق قيمة نصية أي كلمة من الاستعلام (بالتطبيع)؟ */
    private fun wordHitsAny(value: String, words: List<String>): Boolean {
        val normalized = ArabicQuery.normalizeArabicForSearch(value)
        return words.any { normalized.contains(it) }
    }

    /**
     * مطابقة نصية: كلمات AND، الأعمدة OR — نظيف SQL-LIKE بتوسيع همزي:
     * التطبيع هنا يغطي نفس متغيرات Dart (عائلة الألف/الياء/الواو/الهاء).
     */
    private fun textMatchAny(columns: List<String?>, m: SharedMatchers): Boolean {
        if (m.words.isEmpty()) return false
        // كل كلمة يجب أن تطابق أي عمود (AND عبر الكلمات، OR عبر الأعمدة)
        return m.words.all { word ->
            columns.any { col -> col != null && col.isNotEmpty() && ArabicQuery.normalizeArabicForSearch(col).contains(word) }
        }
    }

    /** نطاق يوم فندقي على عمود مفتاح + سقوط تاريخي (عقد listFilteredByHotelDay). */
    private fun hotelDayRange(
        hotelDayKey: String?,
        legacyDate: String,
        fromDay: String?,
        toDay: String?,
        legacyIsIso: Boolean
    ): Boolean {
        if (fromDay != null) {
            val ok = (hotelDayKey != null && hotelDayKey >= fromDay) ||
                (hotelDayKey == null && legacyDate >= fromDay)
            if (!ok) return false
        }
        if (toDay != null) {
            val upper = (hotelDayKey != null && hotelDayKey <= toDay) ||
                (hotelDayKey == null && if (legacyIsIso) legacyDate < nextDay(toDay) else legacyDate <= toDay)
            if (!upper) return false
        }
        return true
    }

    /** نطاق على عمود تاريخ نصي (مقارنة نصية كاملة كما في Dart drift). */
    private fun plainDayRange(dateValue: String, fromDay: String?, toDay: String?): Boolean {
        if (fromDay != null && dateValue < fromDay) return false
        if (toDay != null && dateValue > toDay) return false
        return true
    }

    /** أسماء الحقول التي طابقت — مقارنة مطبَّعة على الصفوف المرجعة فقط. */
    private fun matchedFields(
        fieldsByLabel: Map<String, String?>,
        m: SharedMatchers,
        idHit: String? = null,
        amountHit: String? = null
    ): List<String> {
        val labels = mutableListOf<String>()
        for ((label, value) in fieldsByLabel) {
            if (value.isNullOrEmpty()) continue
            if (wordHitsAny(value, m.words)) labels.add(label)
        }
        idHit?.let { labels.add(it) }
        amountHit?.let { labels.add(it) }
        return labels
    }

    private fun dayOf(value: String): String = if (value.length >= 10) value.substring(0, 10) else value

    private fun nextDay(day: String): String {
        return try {
            val df = SimpleDateFormat("yyyy-MM-dd", Locale.US)
            val parsed = df.parse(day) ?: return day
            df.format(Date(parsed.time + 24L * 60 * 60 * 1000))
        } catch (_: Exception) {
            day
        }
    }

    private fun dayFormat(): SimpleDateFormat = SimpleDateFormat("yyyy-MM-dd", Locale.US)
}
