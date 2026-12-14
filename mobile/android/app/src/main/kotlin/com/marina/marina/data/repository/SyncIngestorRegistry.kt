package com.marina.marina.data.repository

import android.util.Log
import androidx.room.withTransaction
import com.google.gson.Gson
import com.google.gson.GsonBuilder
import com.google.gson.JsonObject
import com.google.gson.JsonPrimitive
import com.google.gson.JsonSerializer
import com.google.gson.annotations.SerializedName
import com.google.gson.reflect.TypeToken
import com.marina.marina.data.local.entity.PendingSyncLinkEntity
import com.marina.marina.data.local.AppDatabase
import com.marina.marina.data.local.dao.AppUsersDao
import com.marina.marina.data.local.dao.AuditLogsDao
import com.marina.marina.data.local.dao.BlacklistEntriesDao
import com.marina.marina.data.local.dao.BookingNightsDao
import com.marina.marina.data.local.dao.BookingNotesDao
import com.marina.marina.data.local.dao.BookingPriceAdjustmentsDao
import com.marina.marina.data.local.dao.BookingsDao
import com.marina.marina.data.local.dao.CashTransactionsDao
import com.marina.marina.data.local.dao.DebtsDao
import com.marina.marina.data.local.dao.DevicesDao
import com.marina.marina.data.local.dao.EmployeesDao
import com.marina.marina.data.local.dao.ExpensesDao
import com.marina.marina.data.local.dao.GuestInfosDao
import com.marina.marina.data.local.dao.HotelDayLedgerDao
import com.marina.marina.data.local.dao.InventoryDao
import com.marina.marina.data.local.dao.OutboxDao
import com.marina.marina.data.local.dao.PaymentVoidsDao
import com.marina.marina.data.local.dao.PaymentsDao
import com.marina.marina.data.local.dao.PriceAdjustmentsDao
import com.marina.marina.data.local.dao.RoomsDao
import com.marina.marina.data.local.dao.SalaryCarryOverLogsDao
import com.marina.marina.data.local.dao.SalaryCyclesDao
import com.marina.marina.data.local.dao.SalaryPaymentsDao
import com.marina.marina.data.local.dao.SalaryWithdrawalsDao
import com.marina.marina.data.local.dao.ShiftNotesDao
import com.marina.marina.data.local.dao.SyncConflictsDao
import com.marina.marina.data.local.entity.BaseSyncEntity
import com.marina.marina.data.local.entity.DebtEntity
import com.marina.marina.data.local.entity.EmployeeEntity
import com.marina.marina.data.local.entity.ExpenseEntity
import com.marina.marina.data.local.entity.HotelDayLedgerEntity
import com.marina.marina.data.local.entity.PaymentEntity
import com.marina.marina.data.local.entity.SalaryCarryOverLogEntity
import com.marina.marina.data.local.entity.SalaryCycleEntity
import com.marina.marina.data.local.entity.SalaryPaymentEntity
import com.marina.marina.data.local.entity.SalaryWithdrawalEntity
import com.marina.marina.data.local.entity.SyncConflictEntity
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.data.local.entity.SyncQuarantineEntity
import com.marina.marina.data.sync.VectorClock
import kotlinx.coroutines.CancellationException
import java.security.MessageDigest
import javax.inject.Inject
import javax.inject.Singleton

/**
 * ✅ (2026-09-25) محرك استيعاب سجلات السحب — أُعيدت كتابته على العقد
 * الدارتي الكامل (cloudflare_sync_manager.dart — الجذري الثالث
 * 2026-09-09 + سجل الانتظار 2026-09-15):
 *
 * 1. **تعلّم ظلّ هوية الخادم**: كل صف واصل يحمل `id` (AUTOINCREMENT
 *    خادمي) — يُخزن في عمود `server_id` المحلي فيصير سجلَّ ترجمة
 *    دائماً «D1 id → صف محلي» داخل البيانات نفسها (عمود server_id
 *    الواصل من D1 إرثي وNULL غالباً — لم يكن يُتعلم إطلاقاً).
 *
 * 2. **ترجمة FK عند التطبيق** (تكافؤ _fkRules + IdResolver):
 *    مؤشرات الأبناء الرقمية على السلك (booking_local_id/employee_id/
 *    cycle_id/item_id) تحمل فضاء id الجهاز الدافع — كتابتها كما هي
 *    محلياً تربط الابن بأب **خاطئ** (تصادم autoIncrement بين الأجهزة).
 *    UUID هو المرجع الحاسم (بصيغته المعيارية/المضغوطة وبلا حساسية لحالة
 *    الأحرف)، وتُقبل رجل server_id الإرثية فقط إذا غاب UUID تماماً؛ لا
 *    fallback عند فشل UUID ولا تخمين عند تعدد النتائج. غير المحلول يُؤجَّل
 *    أو يبقى NULL للعلاقة الاختيارية. **لا يُستخدم id الخام من جهاز بعيد
 *    أبداً** («employeeId=5 على جهاز A ≠ جهاز B»).
 *
 * 3. **الدمج بالمفتاح الطبيعي** لليالي الحجز (booking_local_id,
 *    hotel_day_key — عقد _naturalUniqueKeys): صف بـ local_uuid جديد
 *    بنفس الليلة = نسخة مكررة منطقياً تُدمج LWW بدل صف ثانٍ.
 *
 * 4. **الصفحة كلها في معاملة واحدة** — 7,300 commit → ~18 (تسريع
 *     السحب الكامل 2026-09-22 في Dart).
 *
 * 5. **آخر-كتابة-تفوز** بمقارنة last_modified (بوحدة موحّدة — ثوانٍ؛
 *    انظر `SyncEpochs` لعلّة الميلي ثانية)؛ التعادل للقادم من
 *    الخادم (حسم التعارض خادمياً). الحذفيات تُستوعب ناعمياً.
 *
 * hotel_day_ledger مُدرَج في النطاق منذ 2026-12-13 (توجيه المالك — إلغاء
 * قرار «محلي-فقط» في خطة D8): يُدمج بالمفتاح الطبيعي hotel_day_key
 * (فريد بـidx_ledger_day وخادمياً بقيود UNIQUE) فتتقارب الأجهزة على صفّ
 * واحد لكل يوم حتى لو وصل نسخة بـlocal_uuid عشوائي قديم.
 */

/** نتيجة تطبيق سجل واحد. */
private sealed interface ApplyOutcome {
    data object Applied : ApplyOutcome
    data object Skipped : ApplyOutcome
    data object Deferred : ApplyOutcome
    data class Failed(val error: String) : ApplyOutcome
}

/** سجل مؤجل — فشلت ترجمة آبائه في هذه الصفحة (تُعاد بعد اكتمال الصفحات). */
data class DeferredRecord(val entity: String, val record: Map<String, Any>)

/** تقرير تطبيق صفحة كاملة (تكافؤ PullApplyReport في Dart). */
data class PullApplyReport(
    val applied: Int,
    val skipped: Int,
    val failed: Int,
    val firstError: String?,
    val deferred: List<DeferredRecord>,
    /**
     * كيانات الصفوف التي طُبّقت فعلاً في هذه الدفعة — نظير `touchedEntities`
     * في `PullApplyReport` الدارتي (cloudflare_sync_manager.dart l.135):
     * يُبنى عليها قرار إعادة بناء الحقول المشتقة بعد السحب
     * (`_derivedRefreshEntities`). لا يدخل فيها المؤجَّل ولا المتخطّى ولا
     * الفاشل.
     */
    val touched: Set<String> = emptySet(),
    /**
     * ✅ (2026-10-06) سجلات فشل التطبيق كاملة (entity + الحمولة) — نظير
     * `conflictedRecords` في تقرير Dart. بلا هذا الحقل كان المدير يعرف
     * «فشل N سجلاً» فقط، فيُجمّد المؤشر لعدم قدرته على محاسبتها وشفائها
     * لاحقاً (عطل «الدلتا لا تسحب شيئاً» عند أول صف غير قابل للتطبيق).
     */
    val failedRecords: List<DeferredRecord> = emptyList()
) {
    val hasFailures: Boolean get() = failed > 0
    val hasDeferred: Boolean get() = deferred.isNotEmpty()
}

/** Keep the Android Int version contract aligned with the Worker sanitizer. */
private const val MAX_SANE_SYNC_VERSION = 1_000_000

/**
 * سقوف سجل الحجر المحلي — لا نهائية (تكلفة صفرية) وحمولاته في SQLite
 * المحلي: يُعاد حلّها من الحمولة في كل دورة حتى يُشفى سبب الفشل.
 */
internal const val PULL_QUARANTINE_CAP = 300

/** سقف محاولات الشفاء في الدورة الواحدة (نظير `_quarantineHealRetryLimit`). */
internal const val PULL_QUARANTINE_HEAL_LIMIT = 100

// أسماء الحقول بين السلك والحقل المحلي انتقلت إلى `data/sync/SyncWireFields.kt`
// (مصدر حقيقة واحد للاتجاهين: السحب عبر applyLocalAliases والرفع عبر toWire).
private val EMPLOYEE_EXPENSE_TYPES = setOf(
    "رواتب", "سحب راتب", "سحب من الراتب", "سلفة", "خصم راتب", "خصم من الراتب", "خصم", "غياب", "employee"
)

@Singleton
class SyncIngestorRegistry @Inject constructor(
    private val db: AppDatabase,
    private val roomsDao: RoomsDao,
    private val bookingsDao: BookingsDao,
    private val paymentsDao: PaymentsDao,
    private val expensesDao: ExpensesDao,
    private val employeesDao: EmployeesDao,
    private val debtsDao: DebtsDao,
    private val bookingNotesDao: BookingNotesDao,
    private val bookingNightsDao: BookingNightsDao,
    private val bookingPriceAdjustmentsDao: BookingPriceAdjustmentsDao,
    private val guestInfosDao: GuestInfosDao,
    private val shiftNotesDao: ShiftNotesDao,
    private val salaryCyclesDao: SalaryCyclesDao,
    private val salaryPaymentsDao: SalaryPaymentsDao,
    private val salaryWithdrawalsDao: SalaryWithdrawalsDao,
    private val salaryCarryOverLogsDao: SalaryCarryOverLogsDao,
    private val appUsersDao: AppUsersDao,
    private val devicesDao: DevicesDao,
    private val cashTransactionsDao: CashTransactionsDao,
    private val auditLogsDao: AuditLogsDao,
    private val paymentVoidsDao: PaymentVoidsDao,
    private val priceAdjustmentsDao: PriceAdjustmentsDao,
    private val inventoryDao: InventoryDao,
    private val blacklistEntriesDao: BlacklistEntriesDao,
    private val hotelDayLedgerDao: HotelDayLedgerDao,
    private val outboxDao: OutboxDao,
    private val syncConflictsDao: SyncConflictsDao
) {
    // Evidence only, never used to apply/replay a financial row. Non-finite
    // parsed numbers get explicit typed markers instead of invalid JSON literals.
    private val quarantineGson = GsonBuilder()
        .serializeNulls()
        .registerTypeHierarchyAdapter(Number::class.java, JsonSerializer<Number> { value, _, _ ->
            if ((value is Double || value is Float) && !value.toDouble().isFinite()) {
                JsonObject().apply { addProperty("__sync_non_finite_number", value.toString()) }
            } else {
                JsonPrimitive(value)
            }
        })
        .create()

    /**
     * ✅ (2026-09-25) Gson لكل صنف كيان — الإصلاح الجذري لموت الاستيعاب:
     * الكيانات تعيد إعلان حقول BaseSyncEntity (id، وبعضها local_uuid مثل
     * PaymentEntity) لتعليقها بـ@PrimaryKey/@ColumnInfo — Gson يفشل
     * «declares multiple JSON fields named 'id'» على كل سجل، وكان
     * catch(_: Exception) القديم يبتلع ذلك صمتاً فلا يصل صفّ واحد إلى
     * Room إطلاقاً. الاستراتيجية: الحقل المورّث يُتجاهل عندما يعيد
     * الصنف الفعلي إعلانه (الفرعي هو المصدر المرجعي).
     */
    private val booleanWireFieldsCache = java.util.concurrent.ConcurrentHashMap<Class<*>, Set<String>>()

    /**
     * ✅ (2026-10-07) التسلسل من نقطة واحدة مشتركة مع مسار الرفع
     * ([com.marina.marina.data.sync.SyncEntityGson]) — كانت الاستراتيجية هنا
     * مكرّرة، و`OutboxRepository` كان يستعمل `Gson()` بسيطاً فيرمي استثناءً
     * على أي كيان يرث `BaseSyncEntity` ⇒ حركات المخزون لم تُرفع إطلاقاً.
     */
    private fun gsonFor(clazz: Class<*>): Gson =
        com.marina.marina.data.sync.SyncEntityGson.forClass(clazz)

    /** D1/SQLite booleans arrive over both sync transports as INTEGER 0/1. */
    /** أسماء حقول Boolean كما تظهر على السلك (مخزّنة لكل كيان). */
    private fun booleanWireFields(clazz: Class<*>): Set<String> = booleanWireFieldsCache.getOrPut(clazz) {
        generateSequence(clazz) { it.superclass }
            .takeWhile { it != Any::class.java }
            .flatMap { it.declaredFields.asSequence() }
            .filter { field ->
                field.type == Boolean::class.javaPrimitiveType ||
                    field.type == Boolean::class.javaObjectType
            }
            .map { field ->
                field.getAnnotation(SerializedName::class.java)?.value ?: field.name
            }
            .toSet()
    }

    /**
     * ✅ (2026-10-06) درع الأعلام: علم غير قابل للـnull غاب عن الصفّ الواصل
     * (عمود جديد ليس في مخطط D1 المنشور، أو ردّ ناقص) كان يصل `null` إلى
     * Room فيرفض الصف كاملاً لقيد NOT NULL — فيُعزل صف سليم ويظهر العطل
     * «لا تُسحب الجداول». الافتراضي: المُثبت في `SyncWireFields.entityDefaults`
     * (مثل `booking_price_adjustments.is_active` = true و`inventory_items.is_active`
     * = true)، وإلا `false` (وهو افتراض مُنشئ الكيان في كل الأعلام المتبقية).
     * الأعلام الواردة صريحةً لا تُلمس.
     */
    private fun shieldMissingBooleans(mapped: MutableMap<String, Any>, clazz: Class<*>, entity: String) {
        val pinned = com.marina.marina.data.sync.SyncWireFields.entityDefaults[entity].orEmpty()
        for (name in booleanWireFields(clazz)) {
            if (mapped[name] != null) continue
            mapped[name] = pinned[name] as? Boolean ?: false
        }
    }

    private fun normalizeBooleanWireFields(mapped: MutableMap<String, Any>, clazz: Class<*>) {
        val fieldNames = booleanWireFields(clazz)
        fieldNames.forEach { name ->
            val wireValue = mapped[name] ?: return@forEach
            val booleanValue = when (wireValue) {
                is Boolean -> wireValue
                is Number -> wireValue.toDouble() != 0.0
                is String -> when (val normalized = wireValue.trim().lowercase()) {
                    "true" -> true
                    "false" -> false
                    else -> normalized.toDoubleOrNull()?.let { it != 0.0 }
                }
                else -> null
            }
            if (booleanValue != null) mapped[name] = booleanValue
        }
    }

    /**
     * D1 can contain legacy `version` values polluted by old bulk migrations
     * (for example 1e12). Gson cannot deserialize those into the app's Int
     * field. Match the Worker policy: values outside the sane range reset to 1.
     */
    private fun normalizeSyncVersionWireField(mapped: MutableMap<String, Any>) {
        if (!mapped.containsKey("version")) return
        val rawVersion = mapped["version"]
        val numericVersion = when (rawVersion) {
            is Number -> rawVersion.toDouble()
            is String -> rawVersion.trim().toDoubleOrNull()
            else -> null
        }
        val saneVersion = numericVersion?.takeIf {
            it.isFinite() &&
                it >= 0.0 &&
                it <= MAX_SANE_SYNC_VERSION.toDouble() &&
                it % 1.0 == 0.0
        }
        mapped["version"] = saneVersion?.toInt() ?: 1
    }

    /**
     * D1 stores `salary_withdrawals.withdraw_date` as TEXT (usually yyyy-MM-dd),
     * while the local Room entity stores epoch milliseconds. Normalize at the
     * wire boundary before Gson attempts to coerce the date string to Long.
     */
    private suspend fun normalizeSalaryWithdrawalFields(mapped: MutableMap<String, Any>) {
        val rawDate = mapped["withdraw_date"]
            ?: throw IllegalArgumentException("salary_withdrawals.withdraw_date is missing")
        val withdrawDateMillis = when (rawDate) {
            is Number -> normalizeEpochMillis(rawDate.toLong())
            is String -> {
                val raw = rawDate.trim()
                val numeric = raw.toLongOrNull()
                if (numeric != null) {
                    normalizeEpochMillis(numeric)
                } else {
                    HotelTimeEngine.parseDate(raw)
                }
            }
            else -> null
        } ?: throw IllegalArgumentException(
            "salary_withdrawals.withdraw_date has an unsupported date format"
        )
        mapped["withdraw_date"] = withdrawDateMillis

        // `employee_name` is a local display snapshot and is not present in
        // every deployed Worker schema. Never let its absence turn an otherwise
        // valid salary row into a NOT NULL insert failure.
        val remoteName = (mapped["employee_name"] as? String)?.trim().orEmpty()
        if (remoteName.isEmpty()) {
            val employeeUuid = asString(mapped["employee_uuid"])
            val employee = employeeUuid?.let { employeesDao.getByLocalUuid(it) }
                ?: asLong(mapped["employee_id"])?.let { employeesDao.getByIdIncludingDeleted(it) }
            mapped["employee_name"] = employee?.name.orEmpty()
        }
    }

    private fun normalizeEpochMillis(value: Long): Long =
        if (value in -99_999_999_999L..99_999_999_999L) value * 1_000L else value

    // ─── واجهات عامة ────────────────────────────────────────────

    /**
     * استيعاب صفحة كاملة داخل معاملة Room واحدة (ذريّة الأداء — ليس
     * ذريّة الدلالة: فشل SQL لسجل يُحصى ولا يُجهض الصفحة، عقد Dart).
     *
     * @return تقرير [PullApplyReport] — المؤجّلون يُعادون من المستدعي
     *   بعد اكتمال كل الصفحات (الآباء المتأخرون).
     */
    suspend fun ingestPage(records: List<Map<String, Any>>): PullApplyReport {
        var applied = 0
        var skipped = 0
        var failed = 0
        var firstError: String? = null
        val deferred = mutableListOf<DeferredRecord>()
        val failures = mutableListOf<DeferredRecord>()
        val touched = mutableSetOf<String>()

        db.withTransaction {
            for (record in records) {
                val entity = resolveEntity(record) ?: "unknown"
                val uuid = record["local_uuid"] as? String ?: ""
                val outcome = try {
                    applyRecord(record).also { result ->
                        if (result is ApplyOutcome.Deferred) {
                            require(uuid.isNotBlank()) { "Deferred row has no local_uuid" }
                            db.pendingSyncLinksDao().put(PendingSyncLinkEntity(entity, uuid, Gson().toJson(record)))
                        }
                    }
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (error: Exception) {
                    ApplyOutcome.Failed("$entity: ${error.javaClass.simpleName}")
                }
                if (outcome is ApplyOutcome.Failed) {
                    persistQuarantine(entity, uuid, record, outcome.error)
                    failures += DeferredRecord(entity = entity, record = record)
                } else if (uuid.isNotBlank()) {
                    db.syncQuarantineDao().remove(entity, "uuid:$uuid")
                }
                if (outcome is ApplyOutcome.Applied || outcome is ApplyOutcome.Skipped) {
                    db.pendingSyncLinksDao().remove(entity, uuid)
                }
                when (outcome) {
                    is ApplyOutcome.Applied -> {
                        applied++
                        touched += entity
                    }
                    is ApplyOutcome.Skipped -> skipped++
                    is ApplyOutcome.Deferred -> deferred += DeferredRecord(
                        entity = resolveEntity(record) ?: "unknown",
                        record = record
                    )
                    is ApplyOutcome.Failed -> {
                        failed++
                        if (firstError == null) firstError = outcome.error
                    }
                }
            }
        }
        val salaryOrphans = deferred.count { it.entity in setOf("salary_withdrawals", "salary_cycles", "salary_carry_over_logs") }
        if (salaryOrphans > 0) {
            Log.w("SyncIngestorRegistry", "Preserved $salaryOrphans unresolved salary records in durable inbox; no rows deleted")
        }
        return PullApplyReport(applied, skipped, failed, firstError, deferred, touched, failures)
    }

    private suspend fun persistQuarantine(
        entity: String, uuid: String, record: Map<String, Any>, reason: String
    ) {
        try {
            // Serialize/hash only rejected rows, inside the protected path.
            val payload = quarantineGson.toJson(record.toSortedMap())
            val key = if (uuid.isNotBlank()) "uuid:$uuid" else "sha256:" +
                MessageDigest.getInstance("SHA-256").digest(payload.toByteArray(Charsets.UTF_8))
                    .joinToString("") { "%02x".format(it) }
            val previous = db.syncQuarantineDao().getAll().firstOrNull { it.entity == entity && it.recordKey == key }
            db.syncQuarantineDao().put(
                SyncQuarantineEntity(
                    entity = entity,
                    recordKey = key,
                    payload = payload,
                    reason = reason,
                    // الصف نفسه يُعاد عزله كل دورة يفشل فيها: العدّاد يتصاعد
                    // (نظير `accountBlocked`) والعمر لا يُصفَّر كي يبقى أساس
                    // إخلاء السقف الأقدم-أولاً صادقاً.
                    attempts = (previous?.attempts ?: 0) + 1,
                    firstSeen = previous?.firstSeen?.takeIf { it > 0L } ?: nowSeconds()
                )
            )
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            // No lossy fallback or successful skip: roll back the page if evidence
            // cannot be persisted. The caller must keep its previous checkpoint.
            throw IllegalStateException("Unable to persist pull quarantine", error)
        }
    }

    /**
     * محاسبة الحجر بعد دورة فيها فشل تطبيق — نظير `accountBlocked` +
     * `evictQuarantineOverflow` في `pull_quarantine.dart`: تُبقي السجل داخل
     * السقف بإخلاء الأقدم عمراً.
     *
     * العدّاد نفسه يُدار في [persistQuarantine] (يزيد مع كل تطبيق فاشل: صفحة
     * سحب أو محاولة شفاء). وفشل الشفاء قد يزيده مرتين في الدورة نفسها حين
     * تعود الصفحة بالصف ذاته، ولا يضرّ: العدّاد للتشخيص فقط، والسقف يُحسب من
     * العمر (`firstSeen`) لا من العدّاد.
     *
     * هذا هو ما يمنع عطل «صف واحد يجمّد الدلتا كلها»: الصف يُعزل، والمؤشر
     * يتقدم، وبقية الجداول تُسحب.
     *
     * @return عدد السجلات المُخلَّاة بالسقف.
     */
    suspend fun enforceQuarantineCap(cap: Int = PULL_QUARANTINE_CAP): Int {
        val all = db.syncQuarantineDao().oldestFirst()
        if (all.size <= cap) return 0
        var evicted = 0
        for (row in all.take(all.size - cap)) {
            db.syncQuarantineDao().remove(row.entity, row.recordKey)
            evicted++
        }
        return evicted
    }

    /**
     * محاولات شفاء دورية من الحمولة المحفوظة — نظير `collectHealCandidates()`
     * في Dart: كل دورة تُعيد تطبيق ما عُزل من حمولته الكاملة (بلا إعادة سحب
     * صفحة واحدة). سبب الفشل قد يزول بين الدورات (وصول الأب، إصلاح قيمة على
     * الخادم، أو **ترقية التطبيق** التي تضيف عموداً/تحويلاً كان ناقصاً).
     *
     * فشل الشفاء يُعيد كتابة الصف نفسه (بزيادة العدّاد، وبلا مساس بـ
     * `firstSeen`) ولا يُصعِّد فشل الدورة: الصف مُعزول أصلاً والمدير لا
     * يجمّد المؤشر من أجله.
     *
     * @return تقرير يطابق عقد بقية مسارات التطبيق.
     */
    suspend fun healQuarantinedBatch(limit: Int = PULL_QUARANTINE_HEAL_LIMIT): PullApplyReport {
        val candidates = db.syncQuarantineDao().listForHeal(limit)
        if (candidates.isEmpty()) return PullApplyReport(0, 0, 0, null, emptyList(), emptySet())
        val type = object : TypeToken<Map<String, Any>>() {}.type
        val records = candidates.mapNotNull { row ->
            runCatching { quarantineGson.fromJson<Map<String, Any>>(row.payload, type) }.getOrNull()
        }
        if (records.isEmpty()) return PullApplyReport(0, 0, 0, null, emptyList(), emptySet())
        // تطبيق واحد: النجاح يُزيل الصف (من داخل ingestPage)، والفشل يُبقي
        // العدّاد — لكن بلا تصعيد (محاولة الشفاء ليست دورة حجب جديدة).
        val report = ingestPage(records)
        return report
    }

    private fun nowSeconds(): Long = System.currentTimeMillis() / 1_000L

    /** Retry across process restarts; parent/child chains may require more than one pass. */
    suspend fun retryPendingLinks(): PullApplyReport {
        var total = 0
        val touched = mutableSetOf<String>()
        while (true) {
            val pending = db.pendingSyncLinksDao().getAll()
            if (pending.isEmpty()) {
                return PullApplyReport(total, 0, 0, null, emptyList(), touched)
            }
            val type = object : TypeToken<Map<String, Any>>() {}.type
            val report = ingestPage(pending.map { Gson().fromJson<Map<String, Any>>(it.payload, type) })
            total += report.applied
            // كيانات المؤجَّل التي حُلّت في هذه المرورات تُحسب كتطبيق فعلي
            // (نظير onApplied في _retryDeferredRecords الدارتي).
            touched += report.touched
            if (report.hasFailures || report.applied == 0) {
                return report.copy(applied = total, touched = touched)
            }
        }
    }

    suspend fun clearPendingLinksForEpochReset() = db.pendingSyncLinksDao().clear()

    /** سجل استيعاب واحد (توافق الاستدعاءات القديمة) — بلا معاملة صفحة. */
    suspend fun ingest(record: Map<String, Any>): Boolean =
        ingestPage(listOf(record)).applied == 1

    // ─── تطبيق سجل واحد ─────────────────────────────────────────

    private suspend fun applyRecord(record: Map<String, Any>): ApplyOutcome {
        // وسم `_entity` من الخادم، وإن غاب فبصمة الأعمدة (نظير
        // `record['_entity'] ?? _detectEntity(record)` في Dart) — قديم
        // الـWorker لا يوسم السجلات، وكان غياب الوسم هنا يُعزل صفاً سليماً.
        val entity = resolveEntity(record) ?: return ApplyOutcome.Failed("missing_entity")
        if (entityClass(entity) == null) return ApplyOutcome.Failed("unsupported_entity: $entity")
        if ((record["local_uuid"] as? String).isNullOrBlank()) {
            return ApplyOutcome.Failed("missing_local_uuid: $entity")
        }

        // نسخة قابلة للتعديل: يُزال _entity (ليس عموداً محلياً) ويُتعلم
        // الظل (server_id := id الخادمي AUTOINCREMENT — الرجل الأولى في
        // ترجمة الأبناء لاحقاً).
        val mapped = record.toMutableMap()
        mapped.remove("_entity")
        (record["id"] as? Number)?.let { mapped["server_id"] = it.toLong() }
        // D1's `id` is never a Room primary key. Keeping it here lets an
        // incoming row REPLACE an unrelated local row whose autoincrement id
        // happens to match, silently destroying offline-first data.
        mapped.remove("id")
        com.marina.marina.data.sync.SyncWireFields.applyLocalAliases(entity, mapped)
        // ✅ (2026-10-06) افتراضيات الحقول الناقصة/الفارغة — نظير `?? fallback`
        // في محوّلات Dart. بلا هذا: حقل Kotlin غير قابل للـnull يصل null
        // (Gson لا يستدعي قيم المُنشئ) ⇒ Room يرفض الصف كاملاً لقيد NOT NULL
        // ⇒ عزل صف سليم ⇒ «لا تُسحب الجداول ولا الحقول».
        com.marina.marina.data.sync.SyncWireFields.applyWireDefaults(entity, mapped)
        // ✅ (2026-10-06) توحيد وحدة الطوابع: الثواني هي العقد (Dart `Time.nowEpoch`
        // + ختم الـ Worker)، وأي طابع ميلي (صف D1 مسموم من ناشر قديم) يُردّ
        // لثوانٍ قبل قرار «آخر كتابة تفوز» وقبل الخزن — وإلا بقي الصف يرفض
        // تحديثات الخادم إلى الأبد (1.77e12 > 1.76e9 دائماً).
        com.marina.marina.data.sync.SyncEpochs.normalizeWireEpochFields(mapped)
        // بعض الصفوف القديمة (خصوصاً المدفوعات المنشأة خارج عقد المزامنة)
        // تحمل `deleted_at = 0` بدلاً من NULL. الصفر ليس tombstone؛ تركه
        // هنا يجعل Room يخزن 0 ثم تخفيه PaymentsDao بشرط `IS NULL`، فتبدو
        // الدفعة وكأنها لم تُسحب. نحوله إلى الغياب قبل فحص الحذف وGson.
        if (asLong(mapped["deleted_at"]) == 0L) mapped.remove("deleted_at")
        // الحارس نفسه أعلى الدالة يمنع null هنا، لكن نُبقيه صريحاً بلا تعقيد.
        entityClass(entity)?.let { shieldMissingBooleans(mapped, it, entity) }
        applyBaseDefaults(mapped)
        // A server tombstone does not need its parent to exist locally. Apply it
        // before resolving required references, but never let an older tombstone
        // overwrite a newer local version.
        val deletionStamp = asLong(mapped["deleted_at"])
        val deletionUuid = asString(mapped["local_uuid"])
        if (deletionStamp != null && deletionUuid != null) {
            fetchExisting(entity, deletionUuid)?.let { existing ->
                if (isStaleRemoteTombstone(existing, deletionStamp, asLong(mapped["version"]))) {
                    return ApplyOutcome.Skipped
                }
                applyRemoteTombstone(entity, existing.id, deletionStamp,
                    asLong(mapped["updated_at"]) ?: deletionStamp)
                return ApplyOutcome.Applied
            }
        }
        val existingForLink = if (
            entity in setOf("payments", "expenses", "debts", "salary_cycles", "salary_payments", "salary_withdrawals", "salary_carry_over_logs")
        ) {
            asString(mapped["local_uuid"])?.trim()?.takeIf { it.isNotEmpty() }?.let { fetchExisting(entity, it) }
        } else {
            null
        }

        // ─── ترجمة FK (UUID أولاً؛ أي fallback عددي فريد فقط) ───
        when (entity) {
            "booking_nights" -> {
                // Prefer the stable parent UUID; legacy server_booking_id is
                // only a compatibility fallback. Never trust the sender's
                // device-local booking_local_id as a local Room id.
                val resolved = resolveBookingId(
                    uuid = asString(mapped["booking_uuid_cache"]),
                    legacyServerId = asLong(mapped["server_booking_id"])
                ) ?: return ApplyOutcome.Deferred
                mapped["booking_local_id"] = resolved
            }
            "payments" -> {
                val existingPayment = existingForLink as? PaymentEntity
                val incomingUuid = asString(mapped["booking_uuid_cache"])
                    ?.trim()?.takeIf { it.isNotEmpty() }
                val incomingServerId = asLong(mapped["server_booking_id"])
                val lookupUuid = incomingUuid
                    ?: existingPayment?.bookingUuidCache?.takeIf { it.isNotBlank() }
                val lookupServerId = incomingServerId ?: existingPayment?.serverBookingId?.toLong()
                val resolved = resolveBookingId(
                    uuid = lookupUuid,
                    legacyServerId = lookupServerId
                )
                when {
                    resolved != null -> {
                        mapped["booking_local_id"] = resolved
                        val canonicalUuid = incomingUuid ?: lookupUuid
                            ?: bookingsDao.getById(resolved)?.localUuid
                        canonicalUuid?.let { mapped["booking_uuid_cache"] = it }
                    }
                    incomingUuid != null || incomingServerId != null -> return ApplyOutcome.Deferred
                    existingPayment?.bookingLocalId != null -> {
                        // The existing FK was created in this Room database;
                        // unlike the incoming numeric id, it is safe to retain.
                        mapped["booking_local_id"] = existingPayment.bookingLocalId
                        existingPayment.bookingUuidCache?.takeIf { it.isNotBlank() }
                            ?.let { mapped["booking_uuid_cache"] = it }
                    }
                    else -> mapped.remove("booking_local_id")
                }
                // The optional cash-transaction FK has no portable key.
                mapped.remove("cash_transaction_local_id")
            }
            "booking_notes" -> {
                // NOT NULL — uuidCache على السلك (عمود D1 booking_uuid_cache
                // من هجرة 0016؛ تكافؤ uuidCacheColumn في fk_rules.dart) أولاً،
                // ثم الرجل الإرثية (فضاء server_id) وإلا التأجيل (عقد Dart
                // الحرفي بعد التحديث).
                val resolved = resolveBookingId(
                    uuid = asString(mapped["booking_uuid_cache"]),
                    legacyServerId = asLong(mapped["booking_id"])
                ) ?: return ApplyOutcome.Deferred
                mapped["booking_id"] = resolved
            }
            "booking_price_adjustments" -> {
                // رجلان: booking_local_uuid مفتاح طبيعي ثم booking_uuid
                // (تكافؤ قاعدتَي Dart لهذا الجدول) — nullable=true.
                val resolvedAdj = resolveBookingByLocalUuid(
                    asString(mapped["booking_local_uuid"])
                ) ?: resolveBookingId(uuid = asString(mapped["booking_uuid"]))
                if (resolvedAdj != null) mapped["booking_local_id"] = resolvedAdj
                else mapped.remove("booking_local_id")
            }
            "debts" -> {
                // الديون كانت خارج كتلة ترجمة FK إطلاقاً: الرقمي
                // booking_local_id على السلك فضاء معرّفات جهاز المرسل ولا
                // يجوز الوثوق به عبر الأجهزة. العمود booking_uuid_cache
                // (هجرة 0005) هو المفتاح: عند حضوره يُحلّ الأب ويُكتب
                // القانوني في ذاكرة الصف؛ عند غيابه يُسقَط الرقمي (لا
                // يُوثق به) — خدمة backfill تعيد رفع الديون القديمة بذاكرة
                // UUID فتسترجع الربط بأمان.
                val incomingDebtUuid = asString(mapped["booking_uuid_cache"])?.trim()?.takeIf { it.isNotEmpty() }
                val resolvedDebt = resolveBookingId(uuid = incomingDebtUuid)
                when {
                    resolvedDebt != null -> {
                        mapped["booking_local_id"] = resolvedDebt
                        val existingDebt = existingForLink as? DebtEntity
                        val canonicalDebtUuid = incomingDebtUuid
                            ?: existingDebt?.bookingUuidCache?.takeIf { it.isNotBlank() }
                            ?: bookingsDao.getById(resolvedDebt)?.localUuid
                        canonicalDebtUuid?.let { mapped["booking_uuid_cache"] = it }
                    }
                    incomingDebtUuid != null -> return ApplyOutcome.Deferred
                    else -> mapped.remove("booking_local_id")
                }
            }
            "expenses" -> {
                val existing = existingForLink as? ExpenseEntity
                val suppliedKind = mapped["expense_kind"]
                val kind = if (suppliedKind != null) {
                    if (suppliedKind !is String || suppliedKind !in com.marina.marina.domain.model.ExpenseKind.values) {
                        return ApplyOutcome.Failed("invalid expense_kind")
                    }
                    suppliedKind
                } else existing?.expenseKind ?: com.marina.marina.domain.model.ExpenseKind.fromLegacy(
                    existing?.expenseType ?: asString(mapped["expense_type"]).orEmpty(),
                    existing?.isAutoGenerated ?: (mapped["is_auto_generated"] == true || asLong(mapped["is_auto_generated"]) == 1L),
                    existing?.description ?: asString(mapped["description"]).orEmpty()
                )
                mapped["expense_kind"] = kind

                val incomingUuid = asString(mapped["employee_uuid"])?.trim()?.takeIf { it.isNotEmpty() }
                val explicitUnlink =
                    mapped["employee_link_cleared"] == true ||
                        asLong(mapped["employee_link_cleared"]) == 1L ||
                        mapped["clear_employee_link"] == true ||
                        asLong(mapped["clear_employee_link"]) == 1L
                // ✅ (2026-10-06) يُحفظ العلم في العمود المحلي الجديد بدل
                // إزالته: بلا حفظه كانت إعادة سحب الصف نفسه تربط الموظف
                // القديم مجدداً (و`clear_employee_link` اسم قديم لا عمود له).
                // لاصق: حمولة لا تحمل العلم ولا ربطاً جديداً لا تمسح فصلاً
                // سابقاً، وحمولة تحمل `employee_uuid` جديداً ترفعه (إعادة ربط).
                mapped["employee_link_cleared"] =
                    explicitUnlink || (incomingUuid == null && existing?.employeeLinkCleared == true)
                mapped.remove("clear_employee_link")
                when {
                    explicitUnlink -> {
                        mapped.remove("employee_uuid")
                        mapped.remove("related_id")
                    }
                    incomingUuid != null -> {
                        val employee = resolveEmployee(uuid = incomingUuid, rawId = null)
                        if (employee != null) {
                            mapped["employee_uuid"] = employee.localUuid
                            mapped["related_id"] = employee.id
                        } else {
                            // Preserve the incoming identity in the durable inbox, not the old employee.
                            return ApplyOutcome.Deferred
                        }
                    }
                    existing != null -> preserveExpenseEmployeeLink(mapped, existing)
                    asString(mapped["expense_type"])?.trim()?.lowercase()?.let { it in EMPLOYEE_EXPENSE_TYPES } == true -> {
                        mapped.remove("employee_uuid")
                        mapped.remove("related_id")
                    }
                    else -> Unit
                }
            }
            "salary_cycles" -> {
                val existing = existingForLink as? SalaryCycleEntity
                if (!mapEmployeeReference(
                        mapped = mapped,
                        uuidKey = "employee_uuid",
                        idKey = "employee_id",
                        rawId = asLong(mapped["employee_id"]),
                        existingId = existing?.employeeId,
                        existingUuid = existing?.employeeUuid
                    )
                ) return ApplyOutcome.Deferred
            }
            "salary_payments" -> {
                val existing = existingForLink as? SalaryPaymentEntity
                val incomingCycleUuid = asString(mapped["cycle_uuid"])?.trim()?.takeIf { it.isNotEmpty() }
                if (incomingCycleUuid == null && existing != null) {
                    mapped["cycle_id"] = existing.cycleId
                    // Only the already persisted LOCAL FK may fill an absent UUID cache.
                    val cachedCycleUuid = existing.cycleUuid?.takeIf { it.isNotBlank() }
                        ?: salaryCyclesDao.getById(existing.cycleId)?.localUuid?.takeIf { it.isNotBlank() }
                    cachedCycleUuid?.let { mapped["cycle_uuid"] = it } ?: mapped.remove("cycle_uuid")
                    existing.employeeUuid?.let { mapped["employee_uuid"] = it } ?: mapped.remove("employee_uuid")
                } else {
                    val cycle = resolveSalaryCycle(
                        uuid = incomingCycleUuid,
                        rawId = if (incomingCycleUuid == null) asLong(mapped["cycle_id"]) else null
                    ) ?: return ApplyOutcome.Deferred
                    val suppliedEmployeeUuid = asString(mapped["employee_uuid"])?.trim()?.takeIf { it.isNotEmpty() }
                    val cycleEmployeeUuid = cycle.employeeUuid?.trim()?.takeIf { it.isNotEmpty() }
                    if (
                        suppliedEmployeeUuid != null && cycleEmployeeUuid != null &&
                        uuidComparable(suppliedEmployeeUuid) != uuidComparable(cycleEmployeeUuid)
                    ) {
                        return ApplyOutcome.Failed("salary_payments.employee_uuid does not match cycle_uuid")
                    }
                    mapped["cycle_id"] = cycle.id
                    mapped["cycle_uuid"] = cycle.localUuid
                    when {
                        cycleEmployeeUuid != null -> mapped["employee_uuid"] = cycleEmployeeUuid
                        suppliedEmployeeUuid != null -> {
                            val employee = resolveEmployee(uuid = suppliedEmployeeUuid, rawId = null)
                                ?: return ApplyOutcome.Deferred
                            mapped["employee_uuid"] = employee.localUuid
                        }
                        else -> mapped.remove("employee_uuid")
                    }
                }
            }
            "salary_withdrawals" -> {
                val existing = existingForLink as? SalaryWithdrawalEntity
                if (asString(mapped["expense_uuid"]).isNullOrBlank()) {
                    existing?.expenseUuid?.let { mapped["expense_uuid"] = it }
                }
                if (!mapEmployeeReference(
                        mapped = mapped,
                        uuidKey = "employee_uuid",
                        idKey = "employee_id",
                        rawId = asLong(mapped["employee_id"]),
                        existingId = existing?.employeeId,
                        existingUuid = existing?.employeeUuid
                    )
                ) return ApplyOutcome.Deferred
            }
            "salary_carry_over_logs" -> {
                val existing = existingForLink as? SalaryCarryOverLogEntity
                if (!mapEmployeeReference(
                        mapped = mapped,
                        uuidKey = "employee_uuid",
                        idKey = "employee_id",
                        rawId = asLong(mapped["employee_id"]),
                        existingId = existing?.employeeId,
                        existingUuid = existing?.employeeUuid?.takeIf { it.isNotBlank() }
                            ?: existing?.employeeId?.let { employeesDao.getByIdIncludingDeleted(it)?.localUuid }
                    )
                ) return ApplyOutcome.Deferred
            }
            "inventory_transactions" -> {
                val resolved = resolveItemId(
                    uuid = asString(mapped["item_local_uuid"]),
                    rawId = asLong(mapped["item_id"])
                ) ?: return ApplyOutcome.Deferred
                mapped["item_id"] = resolved
            }
        }

        // ─── تسلسل + LWW ───
        return try {
            val clazz = entityClass(entity) ?: return ApplyOutcome.Failed("unsupported_entity: $entity")
            normalizeBooleanWireFields(mapped, clazz)
            normalizeSyncVersionWireField(mapped)
            if (entity == "salary_withdrawals") normalizeSalaryWithdrawalFields(mapped)
            val entityGson = gsonFor(clazz)
            @Suppress("UNCHECKED_CAST")
            val remote = entityGson.fromJson(entityGson.toJson(mapped), clazz) as? BaseSyncEntity
                ?: return ApplyOutcome.Failed("invalid_record: $entity")
            if (remote.localUuid.isBlank()) return ApplyOutcome.Failed("missing_local_uuid: $entity")
            val remoteLastModified = (record["last_modified"] as? Number)?.toLong() ?: 0L

            val existing = fetchExisting(entity, remote.localUuid)
                ?: fetchByNaturalKey(entity, remote)

            val concurrentLocal = existing?.takeIf {
                remote.deletedAt == null && VectorClock.isConcurrent(it.vectorClock, remote.vectorClock)
            }
            // Keep pull's established LWW/version winner policy below, but
            // retain evidence when independent device histories compete.
            // Tombstones keep their existing terminal/staleness contract.
            if (concurrentLocal != null) {
                val localPayload = gsonFor(concurrentLocal.javaClass).toJson(concurrentLocal)
                val remotePayload = quarantineGson.toJson(record.toSortedMap())
                val conflictsDao = db.syncConflictsDao()
                if (!conflictsDao.hasPullConflict(
                        targetTable = entity,
                        uuid = concurrentLocal.localUuid,
                        localPayload = localPayload,
                        remotePayload = remotePayload
                    )
                ) {
                    conflictsDao.insert(
                        SyncConflictEntity(
                            // Pull has no corresponding outbox operation id; zero
                            // is the no-outbox sentinel (this field has no FK).
                            logId = 0L,
                            targetTable = entity,
                            uuid = concurrentLocal.localUuid,
                            resolution = "last_write_wins",
                            localPayload = localPayload,
                            remotePayload = remotePayload,
                            createdAt = HotelTimeEngine.formatIso(System.currentTimeMillis())
                        )
                    )
                }
            }

            when {
                existing == null -> {
                    store(entity, remote)
                    ApplyOutcome.Applied
                }
                remote.deletedAt != null -> {
                    // A tombstone is terminal only when it is not older than
                    // the local row. Pull pages can be replayed or arrive out
                    // of order; applying an old tombstone unconditionally
                    // would delete a newer edit with the same local_uuid.
                    if (isStaleRemoteTombstone(existing, remote.deletedAt, remote.version.toLong())) {
                        ApplyOutcome.Skipped
                    } else {
                        // requireNotNull يُرفع إلى متغير — الخاصية بـ getter
                        // مخصص فلا يثبت smart cast داخل وسيطَي الاستدعاء.
                        val remoteDeletedAtStamp = requireNotNull(remote.deletedAt)
                        applyRemoteTombstone(
                            entity = entity,
                            localId = existing.id,
                            deletedAt = remoteDeletedAtStamp,
                            // Some legacy tombstone payloads omit updated_at;
                            // the deletion timestamp is still authoritative.
                            updatedAt = maxOf(remote.updatedAt, remoteDeletedAtStamp)
                        )
                        ApplyOutcome.Applied
                    }
                }
                // ✅ مقارنة بوحدة موحّدة: صف محلي قديم الطابع (ميلي ثانية من
                // بناء سابق) لا يجوز أن يفوز على تحديث خادمي أحدث زمنياً.
                (com.marina.marina.data.sync.SyncEpochs.toSeconds(remoteLastModified) ?: 0L) >=
                    (com.marina.marina.data.sync.SyncEpochs.toSeconds(existing.lastModified) ?: 0L) -> {
                    // ✅ تدقيق المزامنة (2026-12-13): قبل الاستبدال — إن كان
                    // لهذا الصف تعديل محلي لم يُرفع بعد (outbox غير مُسلَّم)،
                    // فالاستبدال التالي يُسقط ذلك التعديل صامتاً بلا أي أثر.
                    recordPullOverwriteConflict(entity, remote.localUuid, existing, remote)
                    // استبدال الصف المحلي نفسه (REPLACE بذات المفتاح).
                    val applied = preserveNaturalIdentity(entity, existing, remote).copyWithId(existing.id)
                    store(
                        entity,
                        if (concurrentLocal == null) applied else applied.copyWithVectorClock(
                            VectorClock.merge(concurrentLocal.vectorClock, remote.vectorClock)
                        )
                    )
                    ApplyOutcome.Applied
                }
                // ✅ (2026-10-07) حارس انزياح الساعة — نظير Dart (M3 في
                // `cloudflare_sync_manager.dart` l.3014-3037): الطابع المحلي
                // الأحدث **لا يعني** أن المحتوى أحدث؛ ساعة الجهاز قد تكون
                // متقدمة. الخادم يختم `version` بنفسه عند كل كتابة
                // (`database.ts` l.1285-1293: `existing.version + 1` — لا يقبل
                // نسخة العميل)، فارتفاع الوارد دليل مستقل على أنه الأحدث.
                // بلا هذا الحارس: جهاز ساعته متقدمة يُسقط كل وارد بينما مؤشر
                // السحب يتقدم فوقه ⇒ **فقد دائم بلا أثر** (الصف لا يعود في أي
                // دلتا قادمة). التطابق مع Dart: `remoteVersion > localVersion`
                // ⇒ مضيّ بالوارد، وإلا تخطٍّ (المحلي يفوز).
                remote.version > existing.version -> {
                    recordPullOverwriteConflict(entity, remote.localUuid, existing, remote)
                    val applied = preserveNaturalIdentity(entity, existing, remote).copyWithId(existing.id)
                    store(
                        entity,
                        if (concurrentLocal == null) applied else applied.copyWithVectorClock(
                            VectorClock.merge(concurrentLocal.vectorClock, remote.vectorClock)
                        )
                    )
                    ApplyOutcome.Applied
                }
                // المحلي أحدث (تعديل محلي لم يُرفع بعد) — نحتفظ به.
                else -> ApplyOutcome.Skipped
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (e: Exception) {
            ApplyOutcome.Failed("${entity}: ${e.javaClass.simpleName}")
        }
    }

    /**
     * ✅ تدقيق المزامنة (2026-12-13): حسم تعارض LWW على مسار السحب كان —
     * ولا يزال، خارج هذه الدالة — صامتاً تماماً: لا سجل مرئي ولا إشعار
     * للمستخدم أن تعديله على هذا الجهاز استُبدل بنسخة من جهاز آخر. هذا
     * يكتب سجلاً إلى `sync_conflicts` (نفس الجدول/المسار الذي يستخدمه رفض
     * الدفع الدائم في [OutboxRepository.recordConflict]) **فقط** عندما كان
     * للصف المحلي تعديل لم يُرفع بعد (outbox غير مُسلَّم لنفس الكيان/UUID) —
     * أي عندما يكون الاستبدال فعلاً إسقاطاً لعمل المستخدم، لا مجرد استيعاب
     * عادي لصف لم يُعدَّل محلياً. يظهر الصف في شاشة "حالة المزامنة" ضمن
     * قائمة التعارضات القابلة للمراجعة.
     */
    private suspend fun recordPullOverwriteConflict(
        entity: String,
        localUuid: String,
        existing: BaseSyncEntity,
        remote: BaseSyncEntity
    ) {
        if (localUuid.isBlank()) return
        if (!outboxDao.hasPendingLocalEdit(entity, localUuid)) return
        runCatching {
            val clazz = entityClass(entity) ?: return@runCatching
            val gson = gsonFor(clazz)
            syncConflictsDao.insert(
                SyncConflictEntity(
                    logId = 0L,
                    targetTable = entity,
                    uuid = localUuid,
                    resolution = "pull_overwrite_local_pending",
                    localPayload = gson.toJson(existing),
                    remotePayload = gson.toJson(remote).take(2_000),
                    createdAt = HotelTimeEngine.formatIso(System.currentTimeMillis())
                )
            )
        }.onFailure {
            Log.w("SyncIngestorRegistry", "Could not record pull-overwrite sync conflict ($entity/$localUuid)", it)
        }
    }

    /**
     * ✅ (2026-09-25) تحصين انحراف المخطط: حقول العمود الفقري المشترك
     * (BaseSyncEntity) غير القابلة للنل تُعبأ بقيمها الافتراضية عند
     * غيابها عن الصف الواصل — صف قديم في D1 أُضيف عمود بعده أو جدول
     * يفتقد عموداً لا يُفشل الاستيعاب كله (فلسفة Dart: «الصف يُطبَّق»).
     * الحقول الخاصة بالكيان تبقى صارمة — نقصها يعني انحرافاً حقيقياً
     * يجب أن يظهر كفشل مرئي لا صمت.
     */
    private fun applyBaseDefaults(mapped: MutableMap<String, Any>) {
        mapped.putIfAbsent("created_at", 0L)
        mapped.putIfAbsent("updated_at", 0L)
        mapped.putIfAbsent("last_modified", 0L)
        mapped.putIfAbsent("created_at_epoch", 0L)
        mapped.putIfAbsent("last_modified_epoch", 0L)
        mapped.putIfAbsent("version", 1)
        mapped.putIfAbsent("origin", "local")
        mapped.putIfAbsent("vector_clock", "{}")
        mapped.putIfAbsent("device_id", "")
        mapped.putIfAbsent("sync_timestamp", 0L)
    }

    private fun isStaleRemoteTombstone(
        existing: BaseSyncEntity,
        deletedAt: Long?,
        remoteVersion: Long?
    ): Boolean {
        val remoteDeletedAt = com.marina.marina.data.sync.SyncEpochs.toSeconds(deletedAt) ?: 0L
        val localDeletedAt = com.marina.marina.data.sync.SyncEpochs.toSeconds(existing.deletedAt)
        val localLastModified = com.marina.marina.data.sync.SyncEpochs.toSeconds(existing.lastModified) ?: 0L
        val remoteVersionIsNewer = (remoteVersion ?: 0L) > existing.version.toLong()
        return (localDeletedAt != null && localDeletedAt >= remoteDeletedAt) ||
            (localDeletedAt == null && remoteDeletedAt < localLastModified && !remoteVersionIsNewer)
    }

    /** Apply only deletion metadata, preserving newer local business fields. */
    private fun applyRemoteTombstone(
        entity: String,
        localId: Long,
        deletedAt: Long,
        updatedAt: Long
    ) {
        val table = localTableName(entity)
            ?: throw IllegalArgumentException("No local table for tombstoned entity: $entity")
        db.openHelper.writableDatabase.execSQL(
            "UPDATE $table SET deleted_at = ?, updated_at = ?, last_modified = ? WHERE id = ?",
            arrayOf<Any?>(deletedAt, updatedAt, updatedAt, localId)
        )
    }

    /**
     * Immediately mirror the server's delete-wins push disposition locally.
     * The following pull remains authoritative and can refresh the exact
     * server timestamp; this prevents a stale edited row from staying visible
     * when the user selected push-only.
     */
    suspend fun tombstoneLocalRecord(entity: String, localUuid: String): Boolean {
        val canonicalEntity = if (entity == "blacklist_entries") "blacklist" else entity
        val existing = fetchExisting(canonicalEntity, localUuid) ?: return false
        if (existing.deletedAt != null) return true
        val table = localTableName(canonicalEntity) ?: return false
        val now = System.currentTimeMillis() / 1_000L
        db.withTransaction {
            db.openHelper.writableDatabase.execSQL(
                "UPDATE $table SET deleted_at = ?, updated_at = ?, last_modified = ? WHERE id = ?",
                arrayOf<Any?>(now, now, now, existing.id)
            )
        }
        return true
    }

    /** Local table mapping is explicit so dynamic SQL never uses wire input. */
    private fun localTableName(entity: String): String? = when (entity) {
        "rooms" -> "rooms"
        "bookings" -> "bookings"
        "payments" -> "payments"
        "expenses" -> "expenses"
        "employees" -> "employees"
        "debts" -> "debts"
        "booking_notes" -> "booking_notes"
        "booking_nights" -> "booking_nights"
        "booking_price_adjustments" -> "booking_price_adjustments"
        "guest_infos" -> "guest_infos"
        "shift_notes" -> "shift_notes"
        "salary_cycles" -> "salary_cycles"
        "salary_payments" -> "salary_payments"
        "salary_withdrawals" -> "salary_withdrawals"
        "salary_carry_over_logs" -> "salary_carry_over_logs"
        "app_users" -> "app_users"
        "devices" -> "devices"
        "cash_transactions" -> "cash_transactions"
        "audit_logs" -> "audit_logs"
        "payment_voids" -> "payment_voids"
        "price_adjustments" -> "price_adjustments"
        "inventory_items" -> "inventory_items"
        "inventory_transactions" -> "inventory_transactions"
        "blacklist", "blacklist_entries" -> "blacklist_entries"
        "hotel_day_ledger" -> "hotel_day_ledger"
        else -> null
    }

    companion object {
        /**
         * الكيان الفعلي للسجل: وسم `_entity` من الخادم إن وُجد (وهو مسار كل
         * سجل يرسله Worker حديث)، وإلا بصمة الأعمدة عبر [inferEntityFromRecord].
         */
        fun resolveEntity(record: Map<String, Any>): String? =
            (record["_entity"] as? String)?.takeIf { it.isNotBlank() }
                ?: inferEntityFromRecord(record)

        /**
         * استنتاج الكيان من بصمة أعمدة السجل — نظير `_detectEntity`
         * (`cloudflare_sync_manager.dart:3798`@`ac283c6c`، الفرع المرجعي
         * `feat/cloudflare-sync-execution`) ويُستعمل **فقط** عند غياب وسم
         * `_entity` عن السجل (نشر Worker أقدم من إضافة الوسم، أو سجل مقطوع).
         *
         * ⚠️ منقول بأمانة عن Dart: نفس الترتيب ونفس الأزواج ونفس أسماء
         * `snake_case` — ولأن الخادم يرسل snake_case دائماً لا تُفحص أسماء
         * camelCase المقابلة (فحصها هنا كان سيخالف المرجع بدل أن يطابقه).
         * السجل الذي لا يطابق أي بصمة يُرجع `null` — والفرق الوحيد المقصود
         * عن Dart أن مستدعينا يُعزله بأنه `missing_entity` بدل إسقاطه صامتاً
         * (لا نفقد حمولة؛ انظر `android-pull-quarantine.md`).
         */
        fun inferEntityFromRecord(record: Map<String, Any>): String? {
            fun has(vararg keys: String) = keys.all { record.containsKey(it) }
            return when {
                // Core hotel entities
                has("room_number", "price") -> "rooms"
                has("guest_name", "checkin_date") -> "bookings"
                has("amount", "payment_method") -> "payments"
                has("expense_type", "description") -> "expenses"
                has("basic_salary", "position") -> "employees"
                has("debt_reason", "remaining_amount") -> "debts"

                // Booking-related
                has("final_rate", "hotel_day_key") -> "booking_nights"
                has("adjustment_type", "effective_hotel_day") -> "booking_price_adjustments"
                has("note_text", "alert_type") -> "booking_notes"
                has("guest_name", "id_number") -> "guest_infos"
                // ملخص اليوم الفندقي — بصمته لا تتعارض مع booking_nights
                // (الليلة تحمل final_rate ولا تحمل total_income).
                has("hotel_day_key", "total_income") -> "hotel_day_ledger"

                // Shift & cash
                has("shift_date", "is_read") -> "shift_notes"
                has("transaction_type", "transaction_time") -> "cash_transactions"

                // Salary
                has("cycle_key", "expected_amount") -> "salary_cycles"
                has("payment_date_iso", "cycle_id") -> "salary_payments"
                has("withdrawal_type", "amount") -> "salary_withdrawals"
                has("previous_cycle_start", "new_cycle_start") -> "salary_carry_over_logs"

                // Adjustments & audit
                has("target_type", "target_uuid") -> "price_adjustments"
                has("operation_type", "entity_type") -> "audit_logs"
                has("void_reason", "voided_by") -> "payment_voids"

                // Inventory / devices / blacklist / app_users
                has("minimum_quantity") -> "inventory_items"
                has("movement_type", "balance_after") -> "inventory_transactions"
                has("device_name") -> "devices"
                has("reported_by") -> "blacklist"
                has("username", "credentials_version") -> "app_users"

                else -> null
            }
        }

        /**
         * خريطة الكيانات المزامَنة كلها → جدول Room المحلي — **مصدر حقيقة
         * واحد** يستعمله اكتشاف «الجداول المسحوبة» في شاشة حالة المزامنة
         * (`SyncHealthRepository`)، بعد أن كانت الشاشة تعرض 8 جداول ثابتة
         * من أصل 24 فلا يرى المستخدم بقية الجداول ولا سجلاتها.
         * hotel_day_ledger مُدرَج منذ 2026-12-13 (توجيه المالك — إلغاء D8).
         */
        val SYNC_ENTITY_TABLES: Map<String, String> = mapOf(
            "rooms" to "rooms",
            "bookings" to "bookings",
            "payments" to "payments",
            "expenses" to "expenses",
            "employees" to "employees",
            "debts" to "debts",
            "booking_notes" to "booking_notes",
            "booking_nights" to "booking_nights",
            "booking_price_adjustments" to "booking_price_adjustments",
            "guest_infos" to "guest_infos",
            "shift_notes" to "shift_notes",
            "cash_transactions" to "cash_transactions",
            "salary_cycles" to "salary_cycles",
            "salary_payments" to "salary_payments",
            "salary_withdrawals" to "salary_withdrawals",
            "salary_carry_over_logs" to "salary_carry_over_logs",
            "price_adjustments" to "price_adjustments",
            "audit_logs" to "audit_logs",
            "payment_voids" to "payment_voids",
            "inventory_items" to "inventory_items",
            "inventory_transactions" to "inventory_transactions",
            "app_users" to "app_users",
            "devices" to "devices",
            "blacklist" to "blacklist_entries",
            "hotel_day_ledger" to "hotel_day_ledger"
        )
    }

    /** الجلب بـ local_uuid — ثم بالمفتاح الطبيعي (ليالي الحجز وسجل اليوم الفندقي). */
    private suspend fun fetchExisting(entity: String, localUuid: String): BaseSyncEntity? =
        when (entity) {
            "rooms" -> roomsDao.getByLocalUuid(localUuid)
            "bookings" -> bookingsDao.getByLocalUuid(localUuid)
            "payments" -> paymentsDao.getByLocalUuid(localUuid)
            "expenses" -> expensesDao.getByLocalUuid(localUuid)
            "employees" -> employeesDao.getByLocalUuid(localUuid)
            "debts" -> debtsDao.getByLocalUuid(localUuid)
            "booking_notes" -> bookingNotesDao.getByLocalUuid(localUuid)
            "booking_nights" -> bookingNightsDao.getByLocalUuid(localUuid)
            "booking_price_adjustments" -> bookingPriceAdjustmentsDao.getByLocalUuid(localUuid)
            "guest_infos" -> guestInfosDao.getByLocalUuid(localUuid)
            "shift_notes" -> shiftNotesDao.getByLocalUuid(localUuid)
            "salary_cycles" -> salaryCyclesDao.getByLocalUuid(localUuid)
            "salary_payments" -> salaryPaymentsDao.getByLocalUuid(localUuid)
            "salary_withdrawals" -> salaryWithdrawalsDao.getByLocalUuid(localUuid)
            "salary_carry_over_logs" -> salaryCarryOverLogsDao.getByLocalUuid(localUuid)
            "app_users" -> appUsersDao.getByLocalUuid(localUuid)
            "devices" -> devicesDao.getByLocalUuid(localUuid)
            "cash_transactions" -> cashTransactionsDao.getByLocalUuid(localUuid)
            "audit_logs" -> auditLogsDao.getByLocalUuid(localUuid)
            "payment_voids" -> paymentVoidsDao.getByLocalUuid(localUuid)
            "price_adjustments" -> priceAdjustmentsDao.getByLocalUuid(localUuid)
            "inventory_items" -> inventoryDao.getItemByLocalUuid(localUuid)
            "inventory_transactions" -> inventoryDao.getTransactionByLocalUuid(localUuid)
            "blacklist" -> blacklistEntriesDao.getByLocalUuid(localUuid)
            "hotel_day_ledger" -> hotelDayLedgerDao.getByLocalUuid(localUuid)
            else -> null
        }

    /** المفتاح الطبيعي الوحيد المتزامن: ليلة الحجز (Dart _naturalUniqueKeys). */
    private suspend fun fetchByNaturalKey(
        entity: String,
        remote: BaseSyncEntity
    ): BaseSyncEntity? {
        if (entity == "booking_nights") {
            val night = remote as? com.marina.marina.data.local.entity.BookingNightEntity
                ?: return null
            return bookingNightsDao.getByNaturalKey(night.bookingLocalId, night.hotelDayKey)
        }
        // ✅ (2026-12-13) سجل اليوم الفندقي: مفتاحه الطبيعي hotel_day_key
        // (فريد بـidx_ledger_day) — نسخة بـlocal_uuid جديد لنفس اليوم
        // (صفّ قديم بمعرّف عشوائي مثلاً) تُدمج LWW بدل صفّ ثانٍ.
        if (entity == "hotel_day_ledger") {
            val ledger = remote as? HotelDayLedgerEntity ?: return null
            return hotelDayLedgerDao.getByHotelDayKeyIncludingDeleted(ledger.hotelDayKey)
        }
        return null
    }

    /** Preserve the local identity after a natural-key match. */
    private fun preserveNaturalIdentity(
        entity: String,
        existing: BaseSyncEntity,
        remote: BaseSyncEntity
    ): BaseSyncEntity {
        if (entity == "booking_nights") {
            val current = existing as? com.marina.marina.data.local.entity.BookingNightEntity
                ?: return remote
            val incoming = remote as? com.marina.marina.data.local.entity.BookingNightEntity
                ?: return remote
            return incoming.copy(
                localUuid = current.localUuid,
                createdAt = current.createdAt,
                createdAtIso = current.createdAtIso,
                createdAtEpoch = current.createdAtEpoch
            )
        }
        if (entity == "hotel_day_ledger") {
            val current = existing as? HotelDayLedgerEntity ?: return remote
            val incoming = remote as? HotelDayLedgerEntity ?: return remote
            return incoming.copy(
                localUuid = current.localUuid,
                createdAt = current.createdAt,
                createdAtIso = current.createdAtIso,
                createdAtEpoch = current.createdAtEpoch
            )
        }
        return remote
    }

    private suspend fun store(entity: String, value: BaseSyncEntity) {
        when (entity) {
            "rooms" -> roomsDao.insert(value as com.marina.marina.data.local.entity.RoomEntity)
            "bookings" -> bookingsDao.insert(value as com.marina.marina.data.local.entity.BookingEntity)
            "payments" -> paymentsDao.insert(value as com.marina.marina.data.local.entity.PaymentEntity)
            "expenses" -> expensesDao.insert(value as com.marina.marina.data.local.entity.ExpenseEntity)
            "employees" -> employeesDao.insert(value as com.marina.marina.data.local.entity.EmployeeEntity)
            "debts" -> debtsDao.insert(value as com.marina.marina.data.local.entity.DebtEntity)
            "booking_notes" -> bookingNotesDao.insert(value as com.marina.marina.data.local.entity.BookingNoteEntity)
            "booking_nights" -> bookingNightsDao.insert(value as com.marina.marina.data.local.entity.BookingNightEntity)
            "booking_price_adjustments" -> bookingPriceAdjustmentsDao.insert(value as com.marina.marina.data.local.entity.BookingPriceAdjustmentEntity)
            "guest_infos" -> guestInfosDao.insert(value as com.marina.marina.data.local.entity.GuestInfoEntity)
            "shift_notes" -> shiftNotesDao.insert(value as com.marina.marina.data.local.entity.ShiftNoteEntity)
            "salary_cycles" -> salaryCyclesDao.insert(value as com.marina.marina.data.local.entity.SalaryCycleEntity)
            "salary_payments" -> salaryPaymentsDao.insert(value as com.marina.marina.data.local.entity.SalaryPaymentEntity)
            "salary_withdrawals" -> salaryWithdrawalsDao.insert(value as com.marina.marina.data.local.entity.SalaryWithdrawalEntity)
            "salary_carry_over_logs" -> salaryCarryOverLogsDao.insert(value as com.marina.marina.data.local.entity.SalaryCarryOverLogEntity)
            "app_users" -> appUsersDao.insert(value as com.marina.marina.data.local.entity.AppUserEntity)
            "devices" -> devicesDao.insert(value as com.marina.marina.data.local.entity.DeviceInfoEntity)
            "cash_transactions" -> cashTransactionsDao.insert(value as com.marina.marina.data.local.entity.CashTransactionEntity)
            "audit_logs" -> auditLogsDao.insert(value as com.marina.marina.data.local.entity.AuditLogEntity)
            "payment_voids" -> paymentVoidsDao.insert(value as com.marina.marina.data.local.entity.PaymentVoidEntity)
            "price_adjustments" -> priceAdjustmentsDao.insert(value as com.marina.marina.data.local.entity.PriceAdjustmentEntity)
            "inventory_items" -> inventoryDao.insertItem(value as com.marina.marina.data.local.entity.InventoryItemEntity)
            "inventory_transactions" -> inventoryDao.insertTransaction(value as com.marina.marina.data.local.entity.InventoryTransactionEntity)
            "blacklist" -> blacklistEntriesDao.insert(value as com.marina.marina.data.local.entity.BlacklistEntryEntity)
            "hotel_day_ledger" -> hotelDayLedgerDao.insert(value as HotelDayLedgerEntity)
        }
    }

    // ─── محلّلات الهوية (تكافؤ IdResolver في Dart) ──────────────

    /** UUID is authoritative; a legacy server_booking_id is considered only when UUID is absent. */
    private suspend fun resolveBookingId(
        uuid: String?,
        legacyServerId: Long? = null
    ): Long? {
        val candidate = uuid?.trim()?.takeIf { it.isNotEmpty() }
        if (candidate != null) {
            val forms = linkedSetOf(candidate)
            val dashless = stripDashes(candidate)
            if (dashless.length == 32) {
                forms.add(dashless)
                normalizeUuid(dashless)?.let(forms::add)
            }
            return forms.flatMap { bookingsDao.getByLocalUuidCandidates(it) }
                .distinctBy { it.id }
                .singleOrNull()
                ?.id
        }
        val legacy = legacyServerId ?: return null
        return bookingsDao.getByServerBookingIdCandidates(legacy).singleOrNull()?.id
    }

    /** Natural-key resolver for booking_local_uuid; ambiguous variants are rejected. */
    private suspend fun resolveBookingByLocalUuid(uuid: String?): Long? {
        val candidate = uuid?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        val forms = linkedSetOf(candidate)
        val dashless = stripDashes(candidate)
        if (dashless.length == 32) {
            forms.add(dashless)
            normalizeUuid(dashless)?.let(forms::add)
        }
        return forms.flatMap { bookingsDao.getByLocalUuidCandidates(it) }
            .distinctBy { it.id }
            .singleOrNull()
            ?.id
    }

    /** UUID wins absolutely; only UUID-absent legacy rows may use a unique server_id shadow. */
    private suspend fun resolveEmployee(uuid: String?, rawId: Long?): EmployeeEntity? {
        val candidate = uuid?.trim()?.takeIf { it.isNotEmpty() }
        if (candidate != null) {
            val forms = linkedSetOf(candidate)
            val dashless = stripDashes(candidate)
            if (dashless.length == 32) {
                forms.add(dashless)
                normalizeUuid(dashless)?.let(forms::add)
            }
            val matches = forms.flatMap { employeesDao.getByLocalUuidCandidates(it) }
                .distinctBy { it.id }
            return matches.singleOrNull()
        }
        val legacyId = rawId ?: return null
        return employeesDao.getByServerIdCandidates(legacyId).singleOrNull()
    }

    /** UUID wins absolutely; duplicates or unresolved UUIDs are never guessed. */
    private suspend fun resolveSalaryCycle(uuid: String?, rawId: Long?): SalaryCycleEntity? {
        val candidate = uuid?.trim()?.takeIf { it.isNotEmpty() }
        if (candidate != null) {
            val forms = linkedSetOf(candidate)
            val dashless = stripDashes(candidate)
            if (dashless.length == 32) {
                forms.add(dashless)
                normalizeUuid(dashless)?.let(forms::add)
            }
            val matches = forms.flatMap { salaryCyclesDao.getByLocalUuidCandidates(it) }
                .distinctBy { it.id }
            return matches.singleOrNull()
        }
        val legacyId = rawId ?: return null
        return salaryCyclesDao.getByServerIdCandidates(legacyId).singleOrNull()
    }

    /** A link already stored locally survives UUID-absent snapshots unchanged. */
    private suspend fun mapEmployeeReference(
        mapped: MutableMap<String, Any>,
        uuidKey: String,
        idKey: String,
        rawId: Long?,
        existingId: Long?,
        existingUuid: String?
    ): Boolean {
        val incomingUuid = asString(mapped[uuidKey])?.trim()?.takeIf { it.isNotEmpty() }
        if (incomingUuid != null) {
            val employee = resolveEmployee(uuid = incomingUuid, rawId = null) ?: return false
            mapped[uuidKey] = employee.localUuid
            mapped[idKey] = employee.id
            return true
        }

        if (existingId != null) {
            mapped[idKey] = existingId
            existingUuid?.takeIf { it.isNotBlank() }?.let { mapped[uuidKey] = it } ?: mapped.remove(uuidKey)
            return true
        }

        val employee = resolveEmployee(uuid = null, rawId = rawId) ?: return false
        mapped[uuidKey] = employee.localUuid
        mapped[idKey] = employee.id
        return true
    }

    private fun preserveExpenseEmployeeLink(mapped: MutableMap<String, Any>, existing: ExpenseEntity) {
        existing.employeeUuid?.takeIf { it.isNotBlank() }?.let { mapped["employee_uuid"] = it }
            ?: mapped.remove("employee_uuid")
        existing.relatedId?.let { mapped["related_id"] = it } ?: mapped.remove("related_id")
    }

    private fun uuidComparable(value: String): String =
        value.trim().replace("-", "").lowercase()

    /** UUID is authoritative; a unique server_id shadow is legacy-only. */
    private suspend fun resolveItemId(uuid: String?, rawId: Long?): Long? {
        val candidate = uuid?.trim()?.takeIf { it.isNotEmpty() }
        if (candidate != null) {
            val forms = linkedSetOf(candidate)
            val dashless = stripDashes(candidate)
            if (dashless.length == 32) {
                forms.add(dashless)
                normalizeUuid(dashless)?.let(forms::add)
            }
            return forms.flatMap { inventoryDao.getItemByLocalUuidCandidates(it) }
                .distinctBy { it.id }
                .singleOrNull()
                ?.id
        }
        val legacyId = rawId ?: return null
        return inventoryDao.getItemByServerIdCandidates(legacyId).singleOrNull()?.id
    }

    // ─── أدوات UUID (تكافؤ normalizeUuid/stripDashes في Dart) ───

    /** 32 خانة سداسية عشري بلا شرطات → الصيغة المعيارية المشرطة. */
    private fun normalizeUuid(raw: String): String? {
        val trimmed = raw.trim().lowercase()
        if (trimmed.length != 32) return null
        if (trimmed.any { it !in '0'..'9' && it !in 'a'..'f' }) return null
        return buildString {
            append(trimmed, 0, 8); append('-')
            append(trimmed, 8, 12); append('-')
            append(trimmed, 12, 16); append('-')
            append(trimmed, 16, 20); append('-')
            append(trimmed, 20, 32)
        }
    }

    private fun stripDashes(raw: String): String = raw.replace("-", "").lowercase()

    // ─── أدوات قراءة آمنة من الخريطة ────────────────────────────

    private fun asString(value: Any?): String? = (value as? String)?.takeIf { it.isNotBlank() }

    private fun asLong(value: Any?): Long? = when (value) {
        is Number -> value.toLong()
        is String -> value.toLongOrNull()
        else -> null
    }

    /** نسخ الكيان مع استبدال id — Gson round-trip بديل آمن عن copy(). */
    @Suppress("UNCHECKED_CAST")
    private fun <T : BaseSyncEntity> T.copyWithId(newId: Long): T {
        val entityGson = gsonFor(this.javaClass)
        val json = entityGson.toJson(this)
        val map = entityGson.fromJson<Map<String, Any>>(json, Map::class.java)
            .toMutableMap()
        map["id"] = newId
        return entityGson.fromJson(entityGson.toJson(map), this.javaClass) as T
    }

    /** Merge conflict histories on a remote LWW win, mirroring Worker resolution. */
    @Suppress("UNCHECKED_CAST")
    private fun <T : BaseSyncEntity> T.copyWithVectorClock(vectorClock: String): T {
        val entityGson = gsonFor(this.javaClass)
        val json = entityGson.toJsonTree(this).asJsonObject
        json.addProperty("vector_clock", vectorClock)
        return entityGson.fromJson(json, this.javaClass) as T
    }

    /** خريطة الكيان → صنف الـ Room المطابق (مرآة جدول D1). */
    private fun entityClass(entity: String): Class<*>? = when (entity) {
        "rooms" -> com.marina.marina.data.local.entity.RoomEntity::class.java
        "bookings" -> com.marina.marina.data.local.entity.BookingEntity::class.java
        "payments" -> com.marina.marina.data.local.entity.PaymentEntity::class.java
        "expenses" -> com.marina.marina.data.local.entity.ExpenseEntity::class.java
        "employees" -> com.marina.marina.data.local.entity.EmployeeEntity::class.java
        "debts" -> com.marina.marina.data.local.entity.DebtEntity::class.java
        "booking_notes" -> com.marina.marina.data.local.entity.BookingNoteEntity::class.java
        "booking_nights" -> com.marina.marina.data.local.entity.BookingNightEntity::class.java
        "booking_price_adjustments" -> com.marina.marina.data.local.entity.BookingPriceAdjustmentEntity::class.java
        "guest_infos" -> com.marina.marina.data.local.entity.GuestInfoEntity::class.java
        "shift_notes" -> com.marina.marina.data.local.entity.ShiftNoteEntity::class.java
        "salary_cycles" -> com.marina.marina.data.local.entity.SalaryCycleEntity::class.java
        "salary_payments" -> com.marina.marina.data.local.entity.SalaryPaymentEntity::class.java
        "salary_withdrawals" -> com.marina.marina.data.local.entity.SalaryWithdrawalEntity::class.java
        "salary_carry_over_logs" -> com.marina.marina.data.local.entity.SalaryCarryOverLogEntity::class.java
        "app_users" -> com.marina.marina.data.local.entity.AppUserEntity::class.java
        "devices" -> com.marina.marina.data.local.entity.DeviceInfoEntity::class.java
        "cash_transactions" -> com.marina.marina.data.local.entity.CashTransactionEntity::class.java
        "audit_logs" -> com.marina.marina.data.local.entity.AuditLogEntity::class.java
        "payment_voids" -> com.marina.marina.data.local.entity.PaymentVoidEntity::class.java
        "price_adjustments" -> com.marina.marina.data.local.entity.PriceAdjustmentEntity::class.java
        "inventory_items" -> com.marina.marina.data.local.entity.InventoryItemEntity::class.java
        "inventory_transactions" -> com.marina.marina.data.local.entity.InventoryTransactionEntity::class.java
        "blacklist" -> com.marina.marina.data.local.entity.BlacklistEntryEntity::class.java
        "hotel_day_ledger" -> com.marina.marina.data.local.entity.HotelDayLedgerEntity::class.java
        else -> null
    }
}
