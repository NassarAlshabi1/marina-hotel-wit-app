package com.marina.marina.data.repository

import android.util.Log
import androidx.room.withTransaction
import com.google.gson.Gson
import com.google.gson.GsonBuilder
import com.google.gson.JsonObject
import com.google.gson.JsonPrimitive
import com.google.gson.JsonSerializer
import com.google.gson.annotations.SerializedName
import com.marina.marina.data.local.entity.AncestorCacheEntity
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
import com.marina.marina.data.local.entity.BookingEntity
import com.marina.marina.data.local.entity.BookingNightEntity
import com.marina.marina.data.local.entity.BookingPriceAdjustmentEntity
import com.marina.marina.data.mapper.toDomain as adjustmentToDomain
import com.marina.marina.data.local.entity.DebtEntity
import com.marina.marina.data.local.entity.EmployeeEntity
import com.marina.marina.data.local.entity.ExpenseEntity
import com.marina.marina.data.local.entity.HotelDayLedgerEntity
import com.marina.marina.data.local.entity.PaymentEntity
import com.marina.marina.data.local.entity.PaymentVoidEntity
import com.marina.marina.data.local.entity.PriceAdjustmentEntity
import com.marina.marina.data.local.entity.RoomEntity
import com.marina.marina.data.local.entity.SalaryCarryOverLogEntity
import com.marina.marina.data.local.entity.SalaryCycleEntity
import com.marina.marina.data.local.entity.SalaryPaymentEntity
import com.marina.marina.data.local.entity.SalaryWithdrawalEntity
import com.marina.marina.data.local.entity.SyncConflictEntity
import com.marina.marina.domain.util.HotelTimeEngine
import com.marina.marina.domain.util.StatusUtils
import com.marina.marina.data.local.entity.SyncQuarantineEntity
import com.marina.marina.data.local.entity.SyncRemoteMetaEntity
import com.marina.marina.data.sync.SyncConflictGate
import com.marina.marina.data.sync.VectorClock
import kotlinx.coroutines.CancellationException
import java.security.MessageDigest
import java.util.UUID
import javax.inject.Inject
import javax.inject.Singleton

/**
 * ✅ (2026-09-25) محرك استيعاب سجلات السحب — أُعيدت كتابته على العقد
 * الدارتي الكامل (cloudflare_sync_manager.dart — الجذري الثالث
 * 2026-09-09 + سجل الانتظار 2026-09-15):
 *
 * 1. **ظلّ هوية الخادم**: كل صف واصل يحمل `id` (AUTOINCREMENT خادمي)
 *    — يُخزن في عمود `server_id` المحلي ظلاًّ تشخيصياً فقط؛ لا هوية
 *    ولا رابط ولا قرار يعتمد عليه (مبدأ المالك: UUID حصراً).
 *
 * 2. **ترجمة FK عند التطبيق** (تكافؤ _fkRules + IdResolver):
 *    مؤشرات الأبناء الرقمية على السلك (booking_local_id/employee_id/
 *    cycle_id/item_id) تحمل فضاء id الجهاز الدافع — كتابتها كما هي
 *    محلياً تربط الابن بأب **خاطئ** (تصادم autoIncrement بين الأجهزة).
 *    UUID هو المرجع الحاسم (بصيغته المعيارية/المضغوطة وبلا حساسية لحالة
 *    الأحرف)؛ **لا fallback بـserver_id/id إطلاقاً** ولا تخمين عند
 *    تعدد النتائج (فجوة #14). غير المحلول يُؤجَّل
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
 *    انظر `SyncEpochs` لعلّة الميلي ثانية)؛ التعادل لا يذهب للوارد
 *    أعمى بل لهيمنة vectorClock ثم version، والتعادل الكامل للمحلي
 *    (فجوة #19). الحذفيات تُستوعب ناعمياً، والتعديل الخاسر أمام
 *    tombstone أو في تزامن حقيقي يُسجَّل تعارضاً مرئياً (#7).
 *
 * hotel_day_ledger مُدرَج في النطاق منذ 2026-12-13 (توجيه المالك — إلغاء
 * قرار «محلي-فقط» في خطة D8): يُدمج بالمفتاح الطبيعي hotel_day_key
 * (فريد بـidx_ledger_day وخادمياً بقيود UNIQUE) فتتقارب الأجهزة على صفّ
 * واحد لكل يوم حتى لو وصل نسخة بـlocal_uuid عشوائي قديم.
 */

/** نتيجة تطبيق سجل واحد. */
private sealed interface ApplyOutcome {
    /**
     * طُبّق فعلاً — يحمل UUIDs الحجوزات المتأثرة اشتقاقياً بهذا الصف وحده
     * (بند النقل 9: إعادة حساب المتأثرين فقط بعد السحب، لا كل النشطين).
     * تُحسب من الصفين قبل/بعد التطبيق فتشمل طرفَي إعادة الربط.
     */
    data class Applied(
        val affectedBookingUuids: Set<String> = emptySet(),
        /** هويات ancestor: الواردة والباقية محلياً عند الدمج الطبيعي. */
        val ancestorUuids: Set<String> = emptySet(),
        /** حذفيّة مطبَّقة: يُحذف ancestor بدل حفظه. */
        val ancestorTombstone: Boolean = false
    ) : ApplyOutcome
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
    val failedRecords: List<DeferredRecord> = emptyList(),
    /**
     * UUIDs الحجوزات التي تأثرت حقولها المشتقة بالصفوف المطبَّقة في هذه
     * الدفعة فقط (حجوزات/مدفوعات/ليالٍ/تعديلات سعر/سعر غرفة للنشطين/
     * إلغاء دفعات/إعادة ربط دفعات بطرفيها) — عليها تُبنى إعادة الحساب
     * بعد السحب بدل مسح كل النشطين. لا يدخلها المؤجَّل ولا المتخطّى
     * (LWW خاسر = لا تغيير محلي) ولا الفاشل.
     */
    val affectedBookingUuids: Set<String> = emptySet()
) {
    val hasFailures: Boolean get() = failed > 0
    val hasDeferred: Boolean get() = deferred.isNotEmpty()
}

/**
 * شاهد التزام معاملة الصفحة: يُكتب داخل معاملة الصفحة نفسها في جدول
 * `sync_remote_meta` (غير مقروء في أي قرار مزامنة) ثم يُتحقق من وجوده
 * بعد انتهائها ويُحذف. غيابه يعني أن المعاملة تراجعت صامتاً رغم
 * `setTransactionSuccessful` — فشل معاملة DAO متداخلة (قيد فريد مثلاً
 * في `@Update`/`@Insert`) يضبط `mChildFailed` في SQLiteSession فيُلغي
 * التزام الصفحة كلها بما فيها الحجر والصفوف السليمة، بينما التقرير
 * يقول «طُبّق». عندها تُعاد الصفحة سجلاً سجلاً بمعاملات منفصلة.
 */
private const val INGEST_COMMIT_PROBE_COLLECTION = "__ingest_commit_probe__"

/** تراجع مقصود لمعاملة سجل فاشل وحده في إعادة التشغيل المنفصلة. */
private class FailedRecordRollback : RuntimeException()

/** عدّادات صفحة سحب واحدة أثناء تطبيق سجلاتها. */
private class PageAccumulator {
    var applied = 0
    var skipped = 0
    var failed = 0
    var firstError: String? = null
    val deferred = mutableListOf<DeferredRecord>()
    val failures = mutableListOf<DeferredRecord>()
    val touched = mutableSetOf<String>()
    val affectedBookingUuids = mutableSetOf<String>()

    fun report(): PullApplyReport {
        val salaryOrphans = deferred.count {
            it.entity in setOf("salary_withdrawals", "salary_cycles", "salary_carry_over_logs")
        }
        if (salaryOrphans > 0) {
            Log.w(
                "SyncIngestorRegistry",
                "Preserved $salaryOrphans unresolved salary records in durable inbox; no rows deleted"
            )
        }
        return PullApplyReport(
            applied, skipped, failed, firstError, deferred, touched, failures,
            affectedBookingUuids
        )
    }
}

/** Keep the Android Int version contract aligned with the Worker sanitizer. */
private const val MAX_SANE_SYNC_VERSION = 1_000_000

/**
 * سقوف سجل الحجر المحلي — لا نهائية (تكلفة صفرية) وحمولاته في SQLite
 * المحلي: يُعاد حلّها من الحمولة في كل دورة حتى يُشفى سبب الفشل.
 */
// سقف واسع عمداً: الإخلاء الأقدم كان يفقد صفوفاً غير مرئية بعد
// تقدم المؤشر فوقها. الحجر دليل محلي صغير الحمولة، و5000 صف
// أضعاف أي عطل واقعي؛ عند بلوغه يُسجَّل الإخلاء تعارضاً مرئياً.
internal const val PULL_QUARANTINE_CAP = 5_000

/** سقف محاولات الشفاء في الدورة الواحدة (نظير `_quarantineHealRetryLimit`). */
internal const val PULL_QUARANTINE_HEAL_LIMIT = 500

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

    // حمولة مؤجلة تُعاد لاحقاً (pending_sync_links) لا دليل حجر:
    // null الصريح يبقى (قصد مسح)، لكن غير المنتهي يرمي فيُعزل الصف
    // بدل حفظه بعلامة __sync_non_finite_number التي تفسد إعادة
    // تطبيقه (amount يعود كائناً لا رقماً فيعلق مؤجلاً للأبد).
    private val pendingGson = GsonBuilder().serializeNulls().create()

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
            // Boolean محلي غير قابل للnull: غياب أو null صريح = افتراضي.
            if (mapped[name] != null && mapped[name] !is com.google.gson.JsonNull) continue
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
            // الاسم يُبنى من الموظف المرتبط بالـUUID حصراً — employee_id
            // الرقمي فضاء مرسل لا يُعتمد عليه (#14).
            val employee = employeeUuid?.let { employeesDao.getByLocalUuid(it) }
            mapped["employee_name"] = employee?.name.orEmpty()
        }
    }

    private fun normalizeEpochMillis(value: Long): Long =
        if (value in -99_999_999_999L..99_999_999_999L) value * 1_000L else value

    // ─── واجهات عامة ────────────────────────────────────────────

    /**
     * استيعاب صفحة كاملة داخل معاملة Room واحدة (ذريّة الأداء — ليس
     * ذريّة الدلالة: فشل SQL لسجل يُحصى ولا يُجهض الصفحة، عقد Dart).
     * التزام المعاملة يُتحقق منه بشاهد داخلها: فشل معاملة DAO متداخلة
     * يسمّمها فيتراجع كل شيء صامتاً، فتُعاد الصفحة سجلاً سجلاً بدل
     * تصديق تقرير لم يُكتب منه شيء.
     *
     * @param forceAdopt اعتماد قسري لصف فائز خادمياً (بند 2): تجاوز
     *   حسم LWW/قِدم tombstone لهذه الصفوف وحدها — الخادم حسم
     *   التعارض أصلاً وبقيت نسخته، والسحب التالي لن يجلبها (استبعاد
     *   الجهاز + مؤشر متجاوز). ترجمة FK والحجر والتأجيل كما هي،
     *   وتسجيل التعارض مسؤولية المستدعي (لا تكرار هنا).
     * @return تقرير [PullApplyReport] — المؤجّلون يُعادون من المستدعي
     *   بعد اكتمال كل الصفحات (الآباء المتأخرون).
     */
    suspend fun ingestPage(
        records: List<Map<String, Any>>,
        forceAdopt: Boolean = false
    ): PullApplyReport {
        if (records.isEmpty()) {
            return PullApplyReport(0, 0, 0, null, emptyList())
        }
        val page = PageAccumulator()
        val probeId = UUID.randomUUID().toString()
        db.withTransaction {
            for (record in records) {
                processRecord(record, forceAdopt, page, persistQuarantineInside = true)
            }
            // شاهد الالتزام داخل المعاملة نفسها: إن سمّم فشلُ معاملة
            // DAO متداخلة (قيد فريد في @Update/@Insert) معاملةَ الصفحة
            // تراجعت كلها صامتاً وغاب الشاهد، فلا يُصدَّق تقرير يقول
            // «طُبّق/حُجر» بينما لم يُكتب شيء والمؤشر سيتقدم فوقه.
            db.syncRemoteMetaDao().upsert(
                SyncRemoteMetaEntity(INGEST_COMMIT_PROBE_COLLECTION, probeId, nowSeconds())
            )
        }
        val committed = db.syncRemoteMetaDao()
            .get(INGEST_COMMIT_PROBE_COLLECTION, probeId) != null
        if (committed) {
            try {
                db.syncRemoteMetaDao().delete(INGEST_COMMIT_PROBE_COLLECTION, probeId)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                // بقاء الشاهد في جدول غير مقروء قرارياً أهون من إفشال
                // صفحة التزمت فعلاً وإعادة تطبيقها بلا داعٍ.
                Log.w("SyncIngestorRegistry", "Could not delete ingest commit probe", error)
            }
            return page.report()
        }
        // تراجعت الصفحة صامتاً: لا شيء منها التزم (لا السليم ولا
        // الحجر)، فتُعاد سجلاً سجلاً. كل سجل في معاملته: السليم
        // يلتزم، والفاشل تتراجع كتاباته الجزئية وحده ثم يُحجر في
        // معاملة منفصلة لاحقة فلا يسمّم فشلُه حجرَه ولا جيرانه.
        // فشل الحجر نفسه يرمي فيبقى مؤشر المستدعي مكانه (إعادة
        // الصفحة آمنة: التطبيق LWW والحجر بمفتاح ثابت).
        Log.w(
            "SyncIngestorRegistry",
            "Pull page transaction rolled back silently; replaying ${records.size} records individually"
        )
        return replayRecordsIndividually(records, forceAdopt)
    }

    /** إعادة صفحة تراجعت صامتاً: كل سجل بمعاملته وحجره منفصلاً. */
    private suspend fun replayRecordsIndividually(
        records: List<Map<String, Any>>,
        forceAdopt: Boolean
    ): PullApplyReport {
        val replay = PageAccumulator()
        for (record in records) {
            var outcome: ApplyOutcome? = null
            try {
                db.withTransaction {
                    val result = processRecord(
                        record, forceAdopt, replay, persistQuarantineInside = false
                    )
                    outcome = result
                    if (result is ApplyOutcome.Failed) throw FailedRecordRollback()
                }
            } catch (_: FailedRecordRollback) {
                // تراجعت كتابات السجل الفاشل الجزئية وحده كما قصدنا.
            }
            val finalOutcome = outcome
            if (finalOutcome is ApplyOutcome.Failed) {
                val entity = resolveEntity(record) ?: "unknown"
                val uuid = record["local_uuid"] as? String ?: ""
                db.withTransaction {
                    persistQuarantine(entity, uuid, record, finalOutcome.error)
                }
            }
        }
        return replay.report()
    }

    /**
     * تطبيق سجل واحد ومحاسبته داخل معاملة المستدعي. الحجر داخل
     * المعاملة في مسار الصفحة (ذريّة الصفحة وفشل الحجر يُجهضها)،
     * ومؤجل لما بعدها في إعادة التشغيل المنفصلة (فشل السجل قد
     * يسمّم معاملته فيبتلع حجره لو كُتب داخلها).
     */
    private suspend fun processRecord(
        record: Map<String, Any>,
        forceAdopt: Boolean,
        page: PageAccumulator,
        persistQuarantineInside: Boolean
    ): ApplyOutcome {
        val entity = resolveEntity(record) ?: "unknown"
        val uuid = record["local_uuid"] as? String ?: ""
        val outcome = try {
            applyRecord(record, forceAdopt).also { result ->
                if (result is ApplyOutcome.Deferred) {
                    require(uuid.isNotBlank()) { "Deferred row has no local_uuid" }
                    db.pendingSyncLinksDao().put(PendingSyncLinkEntity(entity, uuid, pendingGson.toJson(record)))
                }
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: Exception) {
            ApplyOutcome.Failed("$entity: ${error.javaClass.simpleName}")
        }
        if (outcome is ApplyOutcome.Failed) {
            if (persistQuarantineInside) {
                persistQuarantine(entity, uuid, record, outcome.error)
            }
            page.failures += DeferredRecord(entity = entity, record = record)
        } else if (uuid.isNotBlank()) {
            db.syncQuarantineDao().remove(entity, "uuid:$uuid")
        }
        if (outcome is ApplyOutcome.Applied || outcome is ApplyOutcome.Skipped) {
            db.pendingSyncLinksDao().remove(entity, uuid)
            // نسخة الخادم لهذا الصف وصلت وطُبّقت/طابقت المحلي:
            // تعارض dead-letter التاريخي له حُسم فيُنظَّف،
            // والتعارضات الحقيقية الأخرى لا تُمس.
            if (uuid.isNotBlank()) {
                syncConflictsDao.deleteResolvedDeadLetterConflicts(entity, uuid)
            }
        }
        // نسخة الخادم طُبّقت محلياً فعلاً (Applied وحده — Skipped
        // بحسم LWW ليس اعتماداً): تعارض adoption_failed:merged
        // التاريخي لنفس الصف حُسم، فيُخفى بلا حذف. إعادة اشتقاق
        // كاش الحجوزات المتأثرة تجري بعد الدورة كالمعتاد
        // (affectedBookingUuids). داخل معاملة الصفحة نفسها،
        // فتراجعها يتراجع معه الإخفاء.
        if (outcome is ApplyOutcome.Applied && uuid.isNotBlank()) {
            syncConflictsDao.hideAdoptionFailedMerged(
                entity, uuid, System.currentTimeMillis()
            )
        }
        // ancestor الدمج الثلاثي: صف طُبّق فعلاً من الخادم هو الأساس
        // الصادق لتعديل محلي لاحق بلا لقطة صريحة من المنتج. الحفظ
        // داخل معاملة الصفحة نفسها فلا ancestor يتيم عند تراجعها،
        // والحذفيّة المطبَّقة تحذفه. المتخطّى/المؤجَّل/الفاشل لا يحفظ.
        if (outcome is ApplyOutcome.Applied && outcome.ancestorUuids.isNotEmpty()) {
            if (outcome.ancestorTombstone) {
                outcome.ancestorUuids.forEach { ancestorUuid ->
                    db.ancestorCacheDao().deleteByIdentity(entity, ancestorUuid)
                }
            } else {
                outcome.ancestorUuids.forEach { ancestorUuid ->
                    saveAncestor(entity, ancestorUuid, record)
                }
            }
        }
        // تسوية إلغاء الدفعات (Dart `_applyVoidToLocalPayment`
        // l.11910 + `_reconcilePaymentWithLocalVoids` l.11969):
        // سجل إلغاء مسحوب يعلّم دفعته الأصلية ملغاة محلياً حتى
        // لو تخطّى LWW صف الإلغاء نفسه (l.12030-12032) أو لم
        // يصل تحديث صف الدفعة بعد — بلا هذا تبقى الإجماليات
        // المعاد حسابها محتسبةً دفعة ملغاة. ودفعة مطبَّقة بعد
        // وصول إلغائها لا تُحييها نسخة أحدث بلا علم إلغاء.
        if (entity == "payment_voids" &&
            (outcome is ApplyOutcome.Applied || outcome is ApplyOutcome.Skipped)
        ) {
            page.affectedBookingUuids += reconcilePaymentVoid(record)
        } else if (entity == "payments" && outcome is ApplyOutcome.Applied) {
            reconcilePaymentWithLocalVoids(uuid)
        }
        when (outcome) {
            is ApplyOutcome.Applied -> {
                page.applied++
                page.touched += entity
                page.affectedBookingUuids += outcome.affectedBookingUuids
            }
            is ApplyOutcome.Skipped -> page.skipped++
            is ApplyOutcome.Deferred -> page.deferred += DeferredRecord(
                entity = resolveEntity(record) ?: "unknown",
                record = record
            )
            is ApplyOutcome.Failed -> {
                page.failed++
                if (page.firstError == null) page.firstError = outcome.error
            }
        }
        return outcome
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
            // إخلاء اضطراري لا صامت: تعارض مرئي يحمل هوية الصف
            // المُخلَى وسببه قبل حذف حمولته، فلا يختفي بلا أثر بعد
            // أن تقدم المؤشر فوقه.
            runCatching {
                syncConflictsDao.insert(
                    SyncConflictEntity(
                        logId = 0L,
                        targetTable = row.entity,
                        uuid = row.recordKey.removePrefix("uuid:"),
                        resolution = "quarantine_evicted",
                        localPayload = row.payload.take(2_000),
                        remotePayload = "quarantine cap $cap evicted oldest: ${row.reason}",
                        createdAt = HotelTimeEngine.formatIso(System.currentTimeMillis())
                    )
                )
            }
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
        val records = candidates.mapNotNull { row ->
            runCatching {
                com.marina.marina.data.sync.SyncJsonValues.parseObjectStrict(row.payload)
            }.getOrNull()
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
        val affectedBookingUuids = mutableSetOf<String>()
        while (true) {
            val pending = db.pendingSyncLinksDao().getAll()
            if (pending.isEmpty()) {
                return PullApplyReport(
                    total, 0, 0, null, emptyList(), touched,
                    affectedBookingUuids = affectedBookingUuids
                )
            }
            val records = pending.mapNotNull { row ->
                runCatching {
                    com.marina.marina.data.sync.SyncJsonValues.parseObjectStrict(row.payload)
                }.getOrNull()
            }
            if (records.isEmpty()) {
                return PullApplyReport(
                    total, 0, 0, null, emptyList(), touched,
                    affectedBookingUuids = affectedBookingUuids
                )
            }
            val report = ingestPage(records)
            total += report.applied
            // كيانات المؤجَّل التي حُلّت في هذه المرورات تُحسب كتطبيق فعلي
            // (نظير onApplied في _retryDeferredRecords الدارتي).
            touched += report.touched
            affectedBookingUuids += report.affectedBookingUuids
            if (report.hasFailures || report.applied == 0) {
                return report.copy(
                    applied = total, touched = touched,
                    affectedBookingUuids = affectedBookingUuids
                )
            }
        }
    }

    suspend fun clearPendingLinksForEpochReset() = db.pendingSyncLinksDao().clear()

    /** لقطة روابط مؤجلة عند بدء دورة سحب (قبل مسح/شفاء الدورة). */
    suspend fun snapshotPendingLinks(): List<PendingSyncLinkEntity> =
        db.pendingSyncLinksDao().getAll()

    /**
     * حذف روابط لقطة بدء الدورة بشرط بقاء حمولتها كما هي: ما أنشأه
     * مسح/شفاء الدورة الحالية أو حدّثه لا يُمس، فلا يضيع مؤجَّل
     * الجيل الجديد مع روابط الجيل القديم عند تبنّي epoch من الصفر.
     */
    suspend fun clearPendingLinksSnapshot(snapshot: List<PendingSyncLinkEntity>) {
        snapshot.forEach { row ->
            db.pendingSyncLinksDao().removeIfPayload(row.entity, row.localUuid, row.payload)
        }
    }

    /**
     * حفظ ancestor (أساس الدمج الثلاثي) لصف معروف خادمياً: حمولة
     * السلك مجرّدة من المفاتيح المحجوزة والهوية الرقمية، بهوية
     * [localUuid] نفسها. حذف-ثم-إدراج داخل معاملة المستدعي يطهّر
     * أي مكرر مستورَد ويغني عن قيد فريد (لا ترحيل مخطط).
     */
    suspend fun saveAncestor(
        entity: String,
        localUuid: String,
        record: Map<String, Any>,
        mergeExisting: Boolean = false
    ) {
        if (localUuid.isBlank()) return
        // حمولة رفع جزئية تُدمج فوق ancestor القائم فلا تمحو حقولاً
        // لم تحملها؛ سجل سحب كامل يستبدل كما هو.
        val payload = if (mergeExisting) {
            (ancestorBase(entity, localUuid)?.toMutableMap() ?: mutableMapOf())
                .apply { putAll(record) }
        } else {
            record.toMutableMap()
        }
        payload.remove("_entity")
        payload.remove("id")
        payload.remove("server_id")
        payload.remove("serverId")
        payload.remove("__base")
        payload.remove("__actor")
        payload.remove("__upload_booking_totals")
        if (asLong(payload["deleted_at"]) == 0L) payload.remove("deleted_at")
        payload["local_uuid"] = localUuid
        val dao = db.ancestorCacheDao()
        dao.deleteByIdentity(entity, localUuid)
        dao.insert(
            AncestorCacheEntity(
                entity = entity,
                localUuid = localUuid,
                dataJson = pendingGson.toJson(payload),
                capturedAt = System.currentTimeMillis()
            )
        )
    }

    /** حذف ancestor عند حذف خادمي مطبَّق/مؤكد. */
    suspend fun deleteAncestor(entity: String, localUuid: String) {
        if (localUuid.isNotBlank()) db.ancestorCacheDao().deleteByIdentity(entity, localUuid)
    }

    /**
     * ancestor المحفوظ أساساً احتياطياً لتحديث بلا لقطة صريحة.
     * حمولة تالفة = لا أساس (LWW) مع سجل، لا إفشال إدراج التعديل.
     */
    suspend fun ancestorBase(entity: String, localUuid: String): Map<String, Any>? {
        if (localUuid.isBlank()) return null
        val row = db.ancestorCacheDao().getByIdentity(entity, localUuid) ?: return null
        return runCatching {
            com.marina.marina.data.sync.SyncJsonValues.parseObjectStrict(row.dataJson)
        }.onFailure {
            Log.w("SyncIngestorRegistry", "ancestor تالف لـ$entity/$localUuid — بلا أساس احتياطي", it)
        }.getOrNull()
    }

    /** سجل استيعاب واحد (توافق الاستدعاءات القديمة) — بلا معاملة صفحة. */
    suspend fun ingest(record: Map<String, Any>): Boolean =
        ingestPage(listOf(record)).applied == 1

    /**
     * اعتماد صف فائز خادمياً بعد merged/lost_race/duplicate/
     * superseded (بند 2) — تجاوز LWW لهذا الصف وحده مع بقاء ترجمة
     * الروابط بالـUUID والحجر عند فشل التطبيق.
     */
    suspend fun ingestServerWinner(record: Map<String, Any>): PullApplyReport =
        ingestPage(listOf(record), forceAdopt = true)

    /**
     * UUIDs الحجوزات المتأثرة اشتقاقياً بصفٍّ واحد طُبّق فعلاً (بند 9) —
     * تُحسب من الصف المحلي قبل التطبيق [existing] والوارد [remote] معاً
     * قبل الكتابة، فإعادة ربط دفعة/ليلة/تعديل/إلغاء من حجز إلى آخر
     * تُدخل الطرفين. الربط بالـUUID حصراً؛ الرقم المحلي لا يُستخدم إلا
     * لاسترجاع UUID حجزٍ قائم محلياً حين تكون ذاكرة UUID فارغة (صفوف
     * إرثية) — لا هوية عابرة للأجهزة ولا اعتماد على id الواصل.
     *
     * المسارات: `bookings` نفسه بشرط Dart حرفياً (نشط بلا خروج فعلي أو
     * إقامة مجمّدة خروجها مضى — `appwrite_sync_manager.dart` l.2715-2728؛
     * غير النشط بلا خروج لا تُعاد بناء لياليه)؛ `payments` عبر
     * `booking_uuid_cache` بطرفَي إعادة الربط؛ `booking_nights`
     * للإقامات المكتملة فقط (خروج فعلي غير فارغ وغير محذوفة —
     * `_refreshCompletedStaysForNights` l.10760-10764؛ ليلة حجز نشط
     * وحدها لا تعيد حسابه في المرجع)؛ `booking_price_adjustments` عبر
     * `booking_local_uuid`/`booking_uuid`؛ `price_adjustments` عبر
     * `booking_uuid` أو هدفه (حجز/غرفة — وللغرفة: حجوزاتها بلا خروج
     * فعلي `IS NULL` بلا شرط حالة، l.11554-11567)؛ `payment_voids` عبر
     * `booking_uuid` أو دفعته الأصلية/العكسية؛ `rooms` فقط عند تغيّر
     * السعر/رقم الغرفة أو حذفها/إنشائها، وللحجوزات النشطة في الغرفة
     * وحدها (المجمّدة لا تُعاد تسعيرها بسعر الغرفة الحالي؛ مسار غرفة
     * Dart نفسه بلا إعادة حساب — إضافة موثّقة سابقة).
     */
    private suspend fun affectedBookingUuids(
        entity: String,
        existing: BaseSyncEntity?,
        remote: BaseSyncEntity?
    ): Set<String> {
        val affected = mutableSetOf<String>()
        fun add(uuid: String?) {
            uuid?.trim()?.takeIf { it.isNotEmpty() }?.let { affected += it }
        }
        suspend fun addByLocalBookingId(localId: Long?) {
            if (localId != null) add(bookingsDao.getById(localId)?.localUuid)
        }
        suspend fun addActiveBookingsForRoom(roomNumber: String) {
            bookingsDao.listDerivedRefreshCandidates()
                .filter { it.roomNumber == roomNumber && StatusUtils.isBookingActive(it.status) }
                .forEach { add(it.localUuid) }
        }
        // نظير استعلام سعر الغرفة في Dart (l.11554-11559): غرفة مطابقة،
        // غير محذوف، `actual_checkout IS NULL` حصراً (الفارغ مستبعَد)،
        // وبلا شرط حالة — ملغى بلا خروج يدخل إعادة الحساب هناك.
        suspend fun addRoomPriceBookingsForRoom(roomNumber: String) {
            bookingsDao.listDerivedRefreshCandidates()
                .filter { it.roomNumber == roomNumber && it.actualCheckout == null }
                .forEach { add(it.localUuid) }
        }
        when (entity) {
            "bookings" -> {
                // الحالة بعد التطبيق هي الحاسمة (Dart يفحص الصف المحفوظ):
                // remote غائب = tombstone مبكر، وحذفيته لا تعيد حساباً
                // (`refreshForBookingId` يستبعد المحذوف أصلاً).
                val booking = remote as? BookingEntity
                if (booking != null && booking.deletedAt == null) {
                    val checkout = HotelTimeEngine.parseDate(booking.actualCheckout)
                    val frozen = checkout != null && checkout <= System.currentTimeMillis()
                    val active = booking.actualCheckout.isNullOrEmpty() &&
                        StatusUtils.isBookingActive(booking.status)
                    if (frozen || active) add(booking.localUuid)
                }
            }
            "payments" -> listOfNotNull(existing as? PaymentEntity, remote as? PaymentEntity)
                .forEach { payment ->
                    add(payment.bookingUuidCache)
                    if (payment.bookingUuidCache.isNullOrBlank()) {
                        addByLocalBookingId(payment.bookingLocalId)
                    }
                }
            "booking_nights" ->
                listOfNotNull(existing as? BookingNightEntity, remote as? BookingNightEntity)
                    .forEach { night ->
                        // Dart `_refreshCompletedStaysForNights`: الليلة
                        // تعيد حساب حجزها فقط إن كان مكتملاً (خروج فعلي
                        // غير فارغ) وغير محذوف — نشطاً كان فلا إعادة
                        // حساب من مسار الليالي وحده. الطرفان عند إعادة
                        // الربط (أوسع من Dart الذي يرى الطرف الجديد فقط).
                        val booking = night.bookingUuidCache
                            ?.trim()?.takeIf { it.isNotEmpty() }
                            ?.let { bookingsDao.getByLocalUuid(it) }
                            ?: bookingsDao.getById(night.bookingLocalId)
                        if (booking != null && booking.deletedAt == null &&
                            !booking.actualCheckout.isNullOrEmpty()
                        ) {
                            add(booking.localUuid)
                        }
                    }
            "booking_price_adjustments" -> listOfNotNull(
                existing as? BookingPriceAdjustmentEntity,
                remote as? BookingPriceAdjustmentEntity
            ).forEach { adjustment ->
                add(adjustment.bookingLocalUuid)
                add(adjustment.bookingUuid)
            }
            "price_adjustments" -> listOfNotNull(
                existing as? PriceAdjustmentEntity,
                remote as? PriceAdjustmentEntity
            ).forEach { adjustment ->
                add(adjustment.bookingUuid)
                when (adjustment.targetType.trim().lowercase()) {
                    "booking", "bookings" -> add(adjustment.targetUuid)
                    "room", "rooms" -> roomsDao.getByLocalUuid(adjustment.targetUuid)
                        ?.roomNumber?.let { addRoomPriceBookingsForRoom(it) }
                }
            }
            "payment_voids" -> listOfNotNull(
                existing as? PaymentVoidEntity,
                remote as? PaymentVoidEntity
            ).forEach { void ->
                add(void.bookingUuid)
                listOfNotNull(void.originalPaymentUuid, void.paymentUuid, void.reversalPaymentUuid)
                    .forEach { paymentUuid ->
                        paymentsDao.getByLocalUuid(paymentUuid)?.let { payment ->
                            add(payment.bookingUuidCache)
                            if (payment.bookingUuidCache.isNullOrBlank()) {
                                addByLocalBookingId(payment.bookingLocalId)
                            }
                        }
                    }
            }
            "rooms" -> {
                val old = existing as? RoomEntity
                val new = remote as? RoomEntity
                // إنشاء/حذف/تغيّر سعر أو رقم فقط يمسّ إجماليات النشطين؛
                // تغيير حالة/تنظيف وحده لا يعيد حساب أحد.
                val priceOrNumberChanged = when {
                    old == null -> true
                    new == null || new.deletedAt != null -> true
                    else -> old.price != new.price || old.roomNumber != new.roomNumber
                }
                if (priceOrNumberChanged) {
                    old?.roomNumber?.let { addActiveBookingsForRoom(it) }
                    if (new != null && new.deletedAt == null && new.roomNumber != old?.roomNumber) {
                        addActiveBookingsForRoom(new.roomNumber)
                    }
                }
            }
        }
        return affected
    }

    /**
     * نظير `_applyVoidToLocalPayment` في Dart (l.11910-11974): يعلّم
     * الدفعة الأصلية (بالـUUID، بصيغتيه المعيارية/المضغوطة) ملغاة
     * وثابتة بلا مساس بـ`last_modified`/`version` (ليست تعديلاً محلياً
     * جديداً ولا تُرفع — إعادة اشتقاق من سجل مسحوب)، ويعيد UUID حجزها
     * ليدخل إعادة الحساب حتى عند تخطّي صف الإلغاء بـLWW. حذفيّة
     * الإلغاء نفسها لا تعلّم شيئاً (لا إحياء ولا إلغاء من tombstone).
     */
    private suspend fun reconcilePaymentVoid(record: Map<String, Any>): Set<String> {
        if ((asLong(record["deleted_at"]) ?: 0L) > 0L ||
            (asLong(record["deletedAt"]) ?: 0L) > 0L
        ) {
            return emptySet()
        }
        val originalUuid = asString(record["original_payment_uuid"])
            ?: asString(record["originalPaymentUuid"])
            ?: asString(record["payment_uuid"])
            ?: return emptySet()
        val payment = findPaymentByUuidVariants(originalUuid) ?: return emptySet()
        markPaymentVoided(
            payment = payment,
            voidedAt = asLong(record["voided_at"]) ?: asLong(record["voidedAt"])
                ?: (System.currentTimeMillis() / 1_000L),
            voidedBy = asString(record["voided_by"]) ?: asString(record["voidedBy"]),
            voidReason = asString(record["void_reason"]) ?: asString(record["voidReason"])
        )
        val affected = mutableSetOf<String>()
        payment.bookingUuidCache?.trim()?.takeIf { it.isNotEmpty() }?.let { affected += it }
        if (affected.isEmpty() && payment.bookingLocalId != null) {
            bookingsDao.getById(payment.bookingLocalId)?.localUuid
                ?.takeIf { it.isNotBlank() }?.let { affected += it }
        }
        asString(record["booking_uuid"])?.let { affected += it }
        return affected
    }

    /**
     * نظير `_reconcilePaymentWithLocalVoids` في Dart (l.11969-12000):
     * دفعة طُبّقت للتو وإلغاؤها معروف محلياً (غير محذوف) تبقى ملغاة
     * ولو حملت النسخة الواصلة `is_voided=false`.
     */
    private suspend fun reconcilePaymentWithLocalVoids(paymentUuid: String) {
        if (paymentUuid.isBlank()) return
        val voidRecord = paymentVoidsDao.getByPaymentUuidComparable(uuidComparable(paymentUuid))
            ?: return
        val payment = findPaymentByUuidVariants(paymentUuid) ?: return
        markPaymentVoided(
            payment = payment,
            voidedAt = voidRecord.voidedAt,
            voidedBy = voidRecord.voidedBy,
            voidReason = voidRecord.voidReason
        )
    }

    /** بحث دفعة بالـUUID بصيغتيه (شرطات/مضغوط، بلا حساسية حالة). */
    private suspend fun findPaymentByUuidVariants(uuid: String): PaymentEntity? {
        paymentsDao.getByLocalUuid(uuid.trim())?.let { return it }
        return paymentsDao.getByLocalUuidComparable(uuidComparable(uuid))
    }

    /** تعليم الإلغاء فقط — لا طوابع مزامنة ولا version (عقد Dart). */
    private suspend fun markPaymentVoided(
        payment: PaymentEntity,
        voidedAt: Long,
        voidedBy: String?,
        voidReason: String?
    ) {
        if (payment.isVoided && payment.isImmutable) return
        paymentsDao.update(
            payment.copy(
                isVoided = true,
                voidedAt = voidedAt,
                voidedBy = voidedBy ?: payment.voidedBy,
                voidReason = voidReason ?: payment.voidReason,
                isImmutable = true
            )
        )
    }

    // ─── تطبيق سجل واحد ─────────────────────────────────────────

    private suspend fun applyRecord(
        record: Map<String, Any>,
        forceAdopt: Boolean = false
    ): ApplyOutcome {
        // وسم `_entity` من الخادم، وإن غاب فبصمة الأعمدة (نظير
        // `record['_entity'] ?? _detectEntity(record)` في Dart) — قديم
        // الـWorker لا يوسم السجلات، وكان غياب الوسم هنا يُعزل صفاً سليماً.
        val entity = resolveEntity(record) ?: return ApplyOutcome.Failed("missing_entity")
        // ✅ (2026-12-18 توجيه المالك «لا اريد سحب جدول devices»):
        // الخادم يستبعده من السحب، وهذا حارس دفاعي ضد Worker أقدم —
        // تخطٍّ صامت محسوب Skipped لا عزل ولا فشل، فالمؤشر يتقدم.
        // الرفع وتسجيل الجهاز باقيان كما هما.
        if (entity == "devices") return ApplyOutcome.Skipped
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
        // ✅ حمولة جزئية (تحديث إجماليات رقيق مثلاً) تُركَّب فوق الصف
        // القائم: غياب الحقل لا يعني مسحه. بلا هذا كانت الافتراضيات
        // أدناه تمحو room_number/checkin_date/status بفراغات عند
        // تطبيق تحديث إجماليات وحده — فقدان بيانات صامت. الحقل
        // الحاضر (شاملاً null الصريح قصدَ المسح) يغلب دائماً، وغياب
        // deleted_at وحده يبقى بمعناه القائم: صف حي.
        asString(mapped["local_uuid"])?.trim()?.takeIf { it.isNotEmpty() }
            ?.let { incomingUuid ->
                fetchExisting(entity, incomingUuid)?.let { existing ->
                    val merged = entityPayloadMap(existing).toMutableMap()
                    merged.remove("id")
                    // قيم الصف القائم الفارغة غيابٌ لا null صريح:
                    // إبقاؤها JsonNull كان يُقرأ في فروع FK قيمةً
                    // حاضرة غير صالحة (expense_kind مثلاً) فيُحجر
                    // صف سليم. null الصريح الوارد وحده قصد مسح.
                    merged.entries.removeAll {
                        it.value is com.google.gson.JsonNull
                    }
                    // فك ربط موظف صريح بلا ربط وارد: لا يُبعث الربط
                    // القديم من الصف القائم فوق علم الفصل.
                    if (entity == "expenses" &&
                        !mapped.containsKey("employee_uuid") &&
                        (mapped["clear_employee_link"] == true ||
                            asLong(mapped["clear_employee_link"]) == 1L ||
                            mapped["employee_link_cleared"] == true ||
                            asLong(mapped["employee_link_cleared"]) == 1L)
                    ) {
                        merged.remove("employee_uuid")
                        merged.remove("related_id")
                    }
                    if (!mapped.containsKey("deleted_at")) {
                        merged.remove("deleted_at")
                    }
                    if (!mapped.containsKey("deleted_at_iso")) {
                        merged.remove("deleted_at_iso")
                    }
                    merged.putAll(mapped)
                    mapped.clear()
                    @Suppress("UNCHECKED_CAST")
                    mapped.putAll(merged as Map<String, Any>)
                }
            }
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
        // last_night_epoch عمود ثوانٍ Int?: ميلي Dart/D1 القديم يُردّ لثوانٍ
        // قبل بناء الكيان وإلا قُصّ 32بت أو فشل تحويل Gson.
        com.marina.marina.data.sync.SyncEpochs.normalizeLastNightEpochField(mapped)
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
                // ساعة مصفّرة تاريخ مفقود: اعتماد حذف الخادم حتى لو بدا
                // قديماً أمام طابع صفّ أُعيدت تهيئته (لا تعارض وهمي).
                val zeroedLocalClock = VectorClock.isZeroedLocalClock(
                    existing.vectorClock,
                    asString(mapped["vector_clock"])
                )
                if (!forceAdopt && !zeroedLocalClock &&
                    isStaleRemoteTombstone(existing, deletionStamp, asLong(mapped["version"]))
                ) {
                    return ApplyOutcome.Skipped
                }
                // ✅ (فجوة #7) تعديل محلي حيّ يخسر أمام tombstone وارد:
                // يُسجَّل تعارضاً مرئياً قبل التطبيق بدل اختفائه صامتاً
                // من شاشة صاحبه (تزامن ساعتين أو تعديل غير مسلّم).
                // الاعتماد القسري سجّل مستدعيه التعارض أصلاً.
                if (!forceAdopt) recordEditVsTombstoneConflict(entity, existing, record)
                val affected = affectedBookingUuids(entity, existing, null)
                applyRemoteTombstone(
                    entity, existing.id, deletionStamp,
                    asLong(mapped["updated_at"]) ?: deletionStamp,
                    localVersion = existing.version,
                    remoteVersion = (mapped["version"] as? Number)?.toInt(),
                    remoteVectorClock = asString(mapped["vector_clock"]),
                    remoteServerId = (mapped["server_id"] as? Number)?.toInt(),
                    // origin القبر الوارد نفسه لا المدموج فوق القائم:
                    // قبر cancelled-gap على صف حي قائم يجب أن يوسمه
                    // وإلا أُحيي يوم الفجوة وفُوتر على هذا الجهاز.
                    remoteOrigin = asString(record["origin"])
                )
                return ApplyOutcome.Applied(
                    affected,
                    ancestorUuids = setOf(deletionUuid, existing.localUuid),
                    ancestorTombstone = true
                )
            }
        }
        val existingForLink = if (
            entity in setOf(
                "payments", "expenses", "debts", "salary_cycles", "salary_payments",
                "salary_withdrawals", "salary_carry_over_logs", "payment_voids",
                "cash_transactions", "audit_logs", "inventory_transactions",
                "booking_nights", "booking_notes", "booking_price_adjustments",
                "price_adjustments"
            )
        ) {
            asString(mapped["local_uuid"])?.trim()?.takeIf { it.isNotEmpty() }?.let { fetchExisting(entity, it) }
        } else {
            null
        }

        // ─── ترجمة FK (UUID أولاً؛ أي fallback عددي فريد فقط) ───
        when (entity) {
            "booking_nights" -> {
                // الأب بالـUUID حصراً (مبدأ المالك): server_booking_id و
                // booking_local_id الرقميان لا يُعتمد عليهما — ظلّ/فضاء
                // مرسل. صف قائم حُلّ رابطه سابقاً يُبقى رابطه المحلي
                // ويُعبَّأ رفيق UUID منه، وإلا تأجيل حتى يصل الأب بـUUID.
                val incomingUuid = asString(mapped["booking_uuid_cache"])?.trim()?.takeIf { it.isNotEmpty() }
                val resolved = resolveBookingId(uuid = incomingUuid)
                val existingNight = existingForLink as? com.marina.marina.data.local.entity.BookingNightEntity
                when {
                    resolved != null -> mapped["booking_local_id"] = resolved
                    incomingUuid == null && existingNight != null -> {
                        mapped["booking_local_id"] = existingNight.bookingLocalId
                        bookingsDao.getById(existingNight.bookingLocalId)?.localUuid
                            ?.takeIf { it.isNotBlank() }?.let { mapped["booking_uuid_cache"] = it }
                    }
                    else -> return ApplyOutcome.Deferred
                }
            }
            "payments" -> {
                val existingPayment = existingForLink as? PaymentEntity
                val incomingUuid = asString(mapped["booking_uuid_cache"])
                    ?.trim()?.takeIf { it.isNotEmpty() }
                // لا رجل server_booking_id: الرقمي ظلّ تشخيصي فقط (#14).
                val lookupUuid = incomingUuid
                    ?: existingPayment?.bookingUuidCache?.takeIf { it.isNotBlank() }
                val resolved = resolveBookingId(uuid = lookupUuid)
                when {
                    resolved != null -> {
                        mapped["booking_local_id"] = resolved
                        val canonicalUuid = incomingUuid ?: lookupUuid
                            ?: bookingsDao.getById(resolved)?.localUuid
                        canonicalUuid?.let { mapped["booking_uuid_cache"] = it }
                    }
                    incomingUuid != null -> return ApplyOutcome.Deferred
                    existingPayment?.bookingLocalId != null -> {
                        // The existing FK was created in this Room database;
                        // unlike the incoming numeric id, it is safe to retain.
                        mapped["booking_local_id"] = existingPayment.bookingLocalId
                        existingPayment.bookingUuidCache?.takeIf { it.isNotBlank() }
                            ?.let { mapped["booking_uuid_cache"] = it }
                    }
                    else -> mapped.remove("booking_local_id")
                }
                // ✅ (فجوة #14) رابط الصندوق بالـUUID (cash_transaction_uuid)
                // لا بالرقمي الخام — كان يُحذف فيضيع الرابط على المستقبِل.
                resolveOptionalNumericLink(forceAdopt,
                    mapped, idKey = "cash_transaction_local_id",
                    parentEntity = "cash_transactions", uuidKey = "cash_transaction_uuid",
                    existingId = existingPayment?.cashTransactionLocalId,
                    existingUuid = existingPayment?.cashTransactionUuid
                )
                // المستلِم بالـUUID (received_by_user_uuid): الرقمي
                // received_by_user_id فضاء مرسل ويُفلتر به محلياً فلا يجوز
                // كتابته خاماً (قد يطابق مستخدماً محلياً مختلفاً).
                resolveOptionalNumericLink(forceAdopt,
                    mapped, idKey = "received_by_user_id",
                    parentEntity = "app_users", uuidKey = "received_by_user_uuid",
                    existingId = existingPayment?.receivedByUserId,
                    existingUuid = existingPayment?.receivedByUserUuid
                )
            }
            "booking_notes" -> {
                // NOT NULL — الأب بالـUUID حصراً (booking_uuid_cache)؛
                // booking_id الرقمي لا يُعتمد عليه (#14). صف قائم يُبقى
                // رابطه المحلي، وإلا تأجيل حتى يصل الحجز بـUUID.
                val incomingUuid = asString(mapped["booking_uuid_cache"])?.trim()?.takeIf { it.isNotEmpty() }
                val resolved = resolveBookingId(uuid = incomingUuid)
                val existingNote = existingForLink as? com.marina.marina.data.local.entity.BookingNoteEntity
                when {
                    resolved != null -> mapped["booking_id"] = resolved
                    incomingUuid == null && existingNote != null -> {
                        mapped["booking_id"] = existingNote.bookingId
                        bookingsDao.getById(existingNote.bookingId)?.localUuid
                            ?.takeIf { it.isNotBlank() }?.let { mapped["booking_uuid_cache"] = it }
                    }
                    else -> return ApplyOutcome.Deferred
                }
            }
            "booking_price_adjustments" -> {
                // رجلان: booking_local_uuid مفتاح طبيعي ثم booking_uuid
                // (تكافؤ قاعدتَي Dart لهذا الجدول) — nullable=true.
                val existingAdj = existingForLink as? BookingPriceAdjustmentEntity
                val incomingLocalUuid = asString(mapped["booking_local_uuid"])
                    ?.trim()?.takeIf { it.isNotEmpty() }
                val incomingUuid = asString(mapped["booking_uuid"])
                    ?.trim()?.takeIf { it.isNotEmpty() }
                val lookupLocalUuid = incomingLocalUuid
                    ?: existingAdj?.bookingLocalUuid?.takeIf { it.isNotBlank() }
                val lookupUuid = incomingUuid
                    ?: existingAdj?.bookingUuid?.takeIf { it.isNotBlank() }
                val resolvedAdj = resolveBookingByLocalUuid(lookupLocalUuid)
                    ?: resolveBookingId(uuid = lookupUuid)
                when {
                    resolvedAdj != null -> {
                        mapped["booking_local_id"] = resolvedAdj
                        val canonicalUuid = bookingsDao.getById(resolvedAdj)?.localUuid
                            ?.takeIf { it.isNotBlank() }
                            ?: lookupLocalUuid
                            ?: lookupUuid
                        canonicalUuid?.let {
                            mapped["booking_local_uuid"] = it
                            mapped["booking_uuid"] = it
                        }
                    }
                    incomingLocalUuid != null || incomingUuid != null -> return ApplyOutcome.Deferred
                    existingAdj?.bookingLocalId != null -> {
                        mapped["booking_local_id"] = existingAdj.bookingLocalId
                        existingAdj.bookingLocalUuid.takeIf { it.isNotBlank() }
                            ?.let { mapped["booking_local_uuid"] = it }
                        existingAdj.bookingUuid?.takeIf { it.isNotBlank() }
                            ?.let { mapped["booking_uuid"] = it }
                    }
                    else -> mapped.remove("booking_local_id")
                }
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
                // employee_link_cleared عمود دائم في D1 (بند 2): بقاؤه
                // 1 بعد إعادة ربط لاحقة لا يجوز أن يعامل فكاً صريحاً
                // فيمحو الربط الجديد في كل سحب. الفك الصريح العابر
                // clear_employee_link وحده يغلب، والدائم يفك فقط عند
                // غياب ربط وارد؛ ربط وارد حاضر يرفع العلم.
                val transientClear =
                    mapped["clear_employee_link"] == true ||
                        asLong(mapped["clear_employee_link"]) == 1L
                val persistentCleared =
                    mapped["employee_link_cleared"] == true ||
                        asLong(mapped["employee_link_cleared"]) == 1L
                val explicitUnlink = transientClear ||
                    (persistentCleared && incomingUuid == null)
                mapped["employee_link_cleared"] =
                    explicitUnlink || (incomingUuid == null && existing?.employeeLinkCleared == true)
                mapped.remove("clear_employee_link")
                when {
                    explicitUnlink -> {
                        mapped.remove("employee_uuid")
                        mapped.remove("related_id")
                    }
                    incomingUuid != null -> {
                        val employee = resolveEmployee(uuid = incomingUuid)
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
                    // لا موظف ولا صف قائم: related_id الواصل رقمي خام
                    // بفضاء المرسل فلا يُكتب أبداً (#14).
                    else -> mapped.remove("related_id")
                }
                // ✅ (فجوة #14) رابط حركة الصندوق بالـUUID.
                resolveOptionalNumericLink(forceAdopt,
                    mapped, idKey = "cash_transaction_id",
                    parentEntity = "cash_transactions", uuidKey = "cash_transaction_uuid",
                    existingId = existing?.cashTransactionId,
                    existingUuid = existing?.cashTransactionUuid
                )
            }
            "salary_cycles" -> {
                val existing = existingForLink as? SalaryCycleEntity
                if (!mapEmployeeReference(
                        mapped = mapped,
                        uuidKey = "employee_uuid",
                        idKey = "employee_id",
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
                    // الدورة بالـUUID حصراً؛ cycle_id الرقمي لا يُعتمد عليه.
                    val cycle = resolveSalaryCycle(uuid = incomingCycleUuid)
                        ?: return ApplyOutcome.Deferred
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
                            val employee = resolveEmployee(uuid = suppliedEmployeeUuid)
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
                // ✅ (فجوة #14 الأخطر) expense_id يُحلّ من expense_uuid:
                // الرقمي الخام كان يُطابَق مرآةً لمصروف محلي مختلف صدفةً
                // فيُحذف من العدّ النقدي. غير المحلول = NULL مع بقاء
                // expense_uuid (المطابقة بالـUUID أولاً في كل الأحوال).
                resolveOptionalNumericLink(forceAdopt,
                    mapped, idKey = "expense_id",
                    parentEntity = "expenses", uuidKey = "expense_uuid",
                    existingId = existing?.expenseId,
                    existingUuid = existing?.expenseUuid
                )
                if (!mapEmployeeReference(
                        mapped = mapped,
                        uuidKey = "employee_uuid",
                        idKey = "employee_id",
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
                        existingId = existing?.employeeId,
                        existingUuid = existing?.employeeUuid?.takeIf { it.isNotBlank() }
                            ?: existing?.employeeId?.let { employeesDao.getByIdIncludingDeleted(it)?.localUuid }
                    )
                ) return ApplyOutcome.Deferred
            }
            "inventory_transactions" -> {
                // الصنف بالـUUID حصراً؛ صف قائم يُبقى رابطه المحلي (#14).
                val incomingItemUuid = asString(mapped["item_local_uuid"])?.trim()?.takeIf { it.isNotEmpty() }
                val resolved = resolveItemId(uuid = incomingItemUuid)
                val existingTx = existingForLink as? com.marina.marina.data.local.entity.InventoryTransactionEntity
                when {
                    resolved != null -> mapped["item_id"] = resolved
                    incomingItemUuid == null && existingTx != null -> {
                        mapped["item_id"] = existingTx.itemId
                        resolveLocalUuidById("inventory_items", existingTx.itemId)
                            ?.let { mapped["item_local_uuid"] = it }
                    }
                    else -> return ApplyOutcome.Deferred
                }
                // المستخدم بالـUUID (user_uuid) لا بالرقمي الخام.
                resolveOptionalNumericLink(forceAdopt,
                    mapped, idKey = "user_id",
                    parentEntity = "app_users", uuidKey = "user_uuid",
                    existingId = existingTx?.userId,
                    existingUuid = existingTx?.userUuid
                )
            }
            "payment_voids" -> {
                // ✅ (فجوة #14) original_payment_id NOT NULL يُحلّ من
                // original_payment_uuid حصراً — الرقمي الخام فضاء مرسل.
                // غير المحلول يُؤجَّل (لا صفر ولا رقم خاطئ).
                val existingVoid = existingForLink as? com.marina.marina.data.local.entity.PaymentVoidEntity
                val incomingPaymentUuid = asString(mapped["original_payment_uuid"])
                    ?.trim()?.takeIf { it.isNotEmpty() }
                val resolvedPayment = resolveLocalIdByUuid("payments", incomingPaymentUuid)
                when {
                    resolvedPayment != null -> mapped["original_payment_id"] = resolvedPayment
                    incomingPaymentUuid == null && existingVoid != null ->
                        mapped["original_payment_id"] = existingVoid.originalPaymentId
                    else -> return ApplyOutcome.Deferred
                }
            }
            "cash_transactions" -> {
                // ✅ (فجوة #14) روابط الصندوق بالـUUID: المرجع
                // (reference_type + reference_uuid)، والسجل register_uuid
                // (لا جدول سجلات متزامناً — يُحفظ UUID ويُسقَط الرقمي
                // الخام)، والمنشئ created_by_uuid → app_users.
                val existingCash = existingForLink as? com.marina.marina.data.local.entity.CashTransactionEntity
                val referenceEntity = when (asString(mapped["reference_type"])?.trim()?.lowercase()) {
                    "payment", "payments" -> "payments"
                    "expense", "expenses" -> "expenses"
                    "booking", "bookings" -> "bookings"
                    "debt", "debts" -> "debts"
                    "salary_withdrawal", "salary_withdrawals" -> "salary_withdrawals"
                    "cash_transaction", "cash_transactions" -> "cash_transactions"
                    "room", "rooms" -> "rooms"
                    "employee", "employees" -> "employees"
                    "booking_night", "booking_nights" -> "booking_nights"
                    "inventory_item", "inventory_items" -> "inventory_items"
                    "blacklist", "blacklist_entries" -> "blacklist"
                    else -> null
                }
                if (referenceEntity != null) {
                    resolveOptionalNumericLink(forceAdopt,
                        mapped, idKey = "reference_id",
                        parentEntity = referenceEntity, uuidKey = "reference_uuid",
                        existingId = existingCash?.referenceId,
                        existingUuid = existingCash?.referenceUuid
                    )
                } else if (asString(mapped["reference_uuid"]).isNullOrBlank() &&
                    existingCash?.referenceId != null
                ) {
                    mapped["reference_id"] = existingCash.referenceId
                } else {
                    mapped.remove("reference_id")
                }
                if (asString(mapped["register_uuid"]).isNullOrBlank() &&
                    existingCash?.registerId != null
                ) {
                    mapped["register_id"] = existingCash.registerId
                    existingCash.registerUuid?.let { mapped["register_uuid"] = it }
                } else {
                    // register_id الرقمي فضاء مرسل ولا جدول سجلات متزامن
                    // يُحلّ منه — يُسقَط ويبقى register_uuid الرابط.
                    mapped.remove("register_id")
                }
                resolveOptionalNumericLink(forceAdopt,
                    mapped, idKey = "created_by",
                    parentEntity = "app_users", uuidKey = "created_by_uuid",
                    existingId = existingCash?.createdBy,
                    existingUuid = existingCash?.createdByUuid
                )
            }
            "audit_logs" -> {
                // ✅ (فجوة #14) entity_id يُحلّ من (entity_type,
                // entity_uuid) إن كان النوع جدولاً متزامناً معروفاً؛ وإلا
                // يُسقَط الرقمي الخام ويبقى entity_uuid الرابط العابر.
                val existingAudit = existingForLink as? com.marina.marina.data.local.entity.AuditLogEntity
                val auditEntityType = asString(mapped["entity_type"])?.trim()
                    ?.let { com.marina.marina.data.sync.SyncWireFields.canonicalEntity(it) }
                if (auditEntityType != null && localTableName(auditEntityType) != null) {
                    resolveOptionalNumericLink(forceAdopt,
                        mapped, idKey = "entity_id",
                        parentEntity = auditEntityType, uuidKey = "entity_uuid",
                        existingId = existingAudit?.entityId,
                        existingUuid = existingAudit?.entityUuid
                    )
                } else if (asString(mapped["entity_uuid"]).isNullOrBlank() &&
                    existingAudit?.entityId != null
                ) {
                    mapped["entity_id"] = existingAudit.entityId
                } else {
                    mapped.remove("entity_id")
                }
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
            // من السجل المطبَّع لا الخام: قيمة رقمية كنص (عميل قديم) كانت
            // تُقرأ 0 فلا يفوز الوارد زمنياً أبداً.
            val remoteLastModified = when (val rawLastModified = mapped["last_modified"]) {
                is Number -> rawLastModified.toLong()
                is String -> rawLastModified.trim().toLongOrNull() ?: 0L
                else -> 0L
            }

            val existing = fetchExisting(entity, remote.localUuid)
                ?: fetchByNaturalKey(entity, remote)

            // ساعة محلية مصفّرة (عدّاد وحيد=1 منفصل عن مفاتيح الخادم) تاريخ
            // مفقود لا تزامن حقيقي: تُعتمد نسخة الخادم مع دمج الساعتين في
            // فرعها أدناه، دون تسجيل تعارض وهمي.
            val zeroedLocalClock = existing != null &&
                VectorClock.isZeroedLocalClock(existing.vectorClock, remote.vectorClock)
            val concurrentLocal = existing?.takeIf {
                remote.deletedAt == null && !zeroedLocalClock &&
                    VectorClock.isConcurrent(it.vectorClock, remote.vectorClock)
            }
            // Keep pull's established LWW/version winner policy below, but
            // retain evidence when independent device histories compete.
            // Tombstones keep their existing terminal/staleness contract.
            // بوابة المحتوى: تزامن الساعتين وحده لا يُسجَّل — فرق مشتق/وصفي
            // فقط (حقول محسوبة/طوابع/نسخة) لا عمل مستخدم فيه يُفقد، فيُحسم
            // صامتاً بـLWW ودمج الساعتين دون إغراق شاشة التشخيص وعدّادها.
            if (!forceAdopt && concurrentLocal != null &&
                SyncConflictGate.hasSubstantiveDifference(
                    entityPayloadMap(concurrentLocal),
                    entityPayloadMap(remote)
                )
            ) {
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

            val outcome = when {
                existing == null -> {
                    val affected = affectedBookingUuids(entity, null, remote)
                    store(entity, remote)
                    ApplyOutcome.Applied(affected, ancestorUuids = setOf(remote.localUuid))
                }
                remote.deletedAt != null -> {
                    // A tombstone is terminal only when it is not older than
                    // the local row. Pull pages can be replayed or arrive out
                    // of order; applying an old tombstone unconditionally
                    // would delete a newer edit with the same local_uuid.
                    if (!forceAdopt && !zeroedLocalClock &&
                        isStaleRemoteTombstone(existing, remote.deletedAt, remote.version.toLong())
                    ) {
                        ApplyOutcome.Skipped
                    } else {
                        // ✅ (فجوة #7) تعديل-ضد-tombstone يُسجَّل مرئياً
                        // (الاعتماد القسري سجّله مستدعيه).
                        if (!forceAdopt) recordEditVsTombstoneConflict(entity, existing, record)
                        // requireNotNull يُرفع إلى متغير — الخاصية بـ getter
                        // مخصص فلا يثبت smart cast داخل وسيطَي الاستدعاء.
                        val remoteDeletedAtStamp = requireNotNull(remote.deletedAt)
                        val affected = affectedBookingUuids(entity, existing, remote)
                        applyRemoteTombstone(
                            entity = entity,
                            localId = existing.id,
                            deletedAt = remoteDeletedAtStamp,
                            localVersion = existing.version,
                            remoteVersion = remote.version,
                            remoteVectorClock = remote.vectorClock,
                            remoteServerId = remote.serverId,
                            remoteOrigin = asString(record["origin"]),
                            // Some legacy tombstone payloads omit updated_at;
                            // the deletion timestamp is still authoritative.
                            updatedAt = maxOf(remote.updatedAt, remoteDeletedAtStamp)
                        )
                        ApplyOutcome.Applied(
                            affected,
                            ancestorUuids = setOf(remote.localUuid, existing.localUuid),
                            ancestorTombstone = true
                        )
                    }
                }
                // ساعة مصفّرة: التاريخ الحقيقي عند الخادم — اعتماد نسخته
                // ودمج العدّاد المحلي في ساعتها، بلا تعارض وبلا حسم LWW
                // بطابع صفّ أُعيدت تهيئته محلياً. الاعتماد القسري
                // (بند 2) نفس الفرع: الخادم حسم وبقيت نسخته فتُعتمد
                // ولو بدا الطابع المحلي أحدث، مع دمج الساعتين.
                (zeroedLocalClock || forceAdopt) && remote.deletedAt == null -> {
                    val affected = affectedBookingUuids(entity, existing, remote)
                    val applied = preserveNaturalIdentity(entity, existing, remote)
                        .copyWithId(existing.id)
                    store(
                        entity,
                        applied.copyWithVectorClock(
                            VectorClock.merge(existing.vectorClock, remote.vectorClock)
                        )
                    )
                    ApplyOutcome.Applied(affected, ancestorUuids = setOf(remote.localUuid, existing.localUuid))
                }
                // ✅ مقارنة بوحدة موحّدة: صف محلي قديم الطابع (ميلي ثانية من
                // بناء سابق) لا يجوز أن يفوز على تحديث خادمي أحدث زمنياً.
                (com.marina.marina.data.sync.SyncEpochs.toSeconds(remoteLastModified) ?: 0L) >
                    (com.marina.marina.data.sync.SyncEpochs.toSeconds(existing.lastModified) ?: 0L) -> {
                    // ✅ تدقيق المزامنة (2026-12-13): قبل الاستبدال — إن كان
                    // لهذا الصف تعديل محلي لم يُرفع بعد (outbox غير مُسلَّم)،
                    // فالاستبدال التالي يُسقط ذلك التعديل صامتاً بلا أي أثر.
                    recordPullOverwriteConflict(entity, existing.localUuid, existing, remote)
                    // تحديث الصف المحلي نفسه في مكانه (ذات id المحلي، بلا حذف/إعادة إدراج).
                    val affected = affectedBookingUuids(entity, existing, remote)
                    val applied = preserveNaturalIdentity(entity, existing, remote).copyWithId(existing.id)
                    store(
                        entity,
                        if (concurrentLocal == null) applied else applied.copyWithVectorClock(
                            VectorClock.merge(concurrentLocal.vectorClock, remote.vectorClock)
                        )
                    )
                    ApplyOutcome.Applied(affected, ancestorUuids = setOf(remote.localUuid, existing.localUuid))
                }
                // ✅ (فجوة #19) تعادل last_modified (بدقة ثانية) لا يذهب
                // للوارد تلقائياً: تعديلان في الثانية نفسها على جهازين كان
                // الثاني وصولاً يمحو الأول ولو كان أقدم فعلياً بجزء من
                // الثانية. الحسم: هيمنة vectorClock، ثم version الخادمي
                // (يختمه الخادم عند كل كتابة)، والتعادل الكامل يُبقي
                // المحلي (صدى الصف نفسه أو نسخة الخادم ذاتها).
                (com.marina.marina.data.sync.SyncEpochs.toSeconds(remoteLastModified) ?: 0L) ==
                    (com.marina.marina.data.sync.SyncEpochs.toSeconds(existing.lastModified) ?: 0L) -> {
                    if (remoteWinsOnTie(existing, remote)) {
                        recordPullOverwriteConflict(entity, existing.localUuid, existing, remote)
                        val affected = affectedBookingUuids(entity, existing, remote)
                        val applied = preserveNaturalIdentity(entity, existing, remote).copyWithId(existing.id)
                        store(
                            entity,
                            if (concurrentLocal == null) applied else applied.copyWithVectorClock(
                                VectorClock.merge(concurrentLocal.vectorClock, remote.vectorClock)
                            )
                        )
                        ApplyOutcome.Applied(affected, ancestorUuids = setOf(remote.localUuid, existing.localUuid))
                    } else {
                        ApplyOutcome.Skipped
                    }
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
                    recordPullOverwriteConflict(entity, existing.localUuid, existing, remote)
                    val affected = affectedBookingUuids(entity, existing, remote)
                    val applied = preserveNaturalIdentity(entity, existing, remote).copyWithId(existing.id)
                    store(
                        entity,
                        if (concurrentLocal == null) applied else applied.copyWithVectorClock(
                            VectorClock.merge(concurrentLocal.vectorClock, remote.vectorClock)
                        )
                    )
                    ApplyOutcome.Applied(affected, ancestorUuids = setOf(remote.localUuid, existing.localUuid))
                }
                // المحلي أحدث (تعديل محلي لم يُرفع بعد) — نحتفظ به.
                else -> ApplyOutcome.Skipped
            }
            // فترتا تعديل متداخلتان من جهازين (UUIDان مختلفان) تُجمعان
            // حسابياً — لا دمج صامت: تعارض مرئي قابل للمراجعة في شاشة
            // المزامنة، بلا كسر مؤشر السحب وبلا تكرار عند الإعادة.
            if (outcome is ApplyOutcome.Applied &&
                entity == "booking_price_adjustments"
            ) {
                (remote as? BookingPriceAdjustmentEntity)?.let {
                    recordOverlappingPricePeriods(it)
                }
            }
            outcome
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (e: Exception) {
            ApplyOutcome.Failed("${entity}: ${e.javaClass.simpleName}")
        }
    }

    /**
     * تداخل فترات تعديل سعر من نفس النوع والنمط بعد سحب صف: الصفان
     * يبقيان ويُجمعان في التسوية (لا فقدان)، ويُسجَّل تعارض مرئي
     * واحد لكل زوج متداخل حتى يراجعه المدير ويوقف/يصحح أحدهما.
     */
    private suspend fun recordOverlappingPricePeriods(
        remote: BookingPriceAdjustmentEntity
    ) {
        if (!remote.isActive || remote.deletedAt != null) return
        val bookingUuid = remote.bookingUuid?.takeIf { it.isNotBlank() }
            ?: remote.bookingLocalUuid.takeIf { it.isNotBlank() }
        val bookingId = remote.bookingLocalId
            ?: bookingUuid?.let { bookingsDao.getByLocalUuid(it)?.id }
            ?: -1L
        val active = bookingPriceAdjustmentsDao
            .getActiveByBookingOrId(bookingId, bookingUuid)
            .map { it.adjustmentToDomain() }
        val overlaps = com.marina.marina.domain.util.GuestSettlementEngine
            .overlaps(active)
            .filter {
                it.firstUuid == remote.localUuid ||
                    it.secondUuid == remote.localUuid
            }
        for (overlap in overlaps) {
            val pair = listOf(overlap.firstUuid, overlap.secondUuid)
                .sorted().joinToString(",")
            val range = "${overlap.fromDay}..${overlap.toDay ?: "مفتوحة"}"
            val conflictsDao = db.syncConflictsDao()
            if (!conflictsDao.hasConflict(
                    targetTable = "booking_price_adjustments",
                    uuid = remote.localUuid,
                    resolution = "overlapping_price_periods",
                    localPayload = pair,
                    remotePayload = range
                )
            ) {
                conflictsDao.insert(
                    SyncConflictEntity(
                        logId = 0L,
                        targetTable = "booking_price_adjustments",
                        uuid = remote.localUuid,
                        resolution = "overlapping_price_periods",
                        localPayload = pair,
                        remotePayload = range,
                        createdAt = HotelTimeEngine.formatIso(
                            System.currentTimeMillis()
                        )
                    )
                )
            }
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
        // بوابة المحتوى: استبدالٌ فروقه مشتقة/وصفية فقط لا يُسقط عملاً
        // جوهرياً للمستخدم فلا يُسجَّل تعارضاً مرئياً.
        if (!SyncConflictGate.hasSubstantiveDifference(
                entityPayloadMap(existing),
                entityPayloadMap(remote)
            )
        ) return
        runCatching {
            val clazz = entityClass(entity) ?: return@runCatching
            val gson = gsonFor(clazz)
            val localPayload = gson.toJson(existing)
            val remotePayload = gson.toJson(remote).take(2_000)
            // لا سجل مكرر لنفس الاستبدال (إعادة تشغيل الصفحة نفسها/سحب
            // متكرر لنفس النسخة) — الفهرس الفريد لا يحمي هذا الجدول.
            if (syncConflictsDao.hasConflict(
                    entity, localUuid, "pull_overwrite_local_pending",
                    localPayload, remotePayload
                )
            ) return@runCatching
            syncConflictsDao.insert(
                SyncConflictEntity(
                    logId = 0L,
                    targetTable = entity,
                    uuid = localUuid,
                    resolution = "pull_overwrite_local_pending",
                    localPayload = localPayload,
                    remotePayload = remotePayload,
                    createdAt = HotelTimeEngine.formatIso(System.currentTimeMillis())
                )
            )
        }.onFailure {
            // فشل SQL داخل معاملة DAO متداخلة يسمّم معاملة الصفحة
            // (mChildFailed) فيتراجع كل شيء صامتاً لو ابتُلع هنا
            // وتابع التطبيق كأن شيئاً لم يحدث — يُرمى فيفشل السجل
            // ويُحجر بحمولته بدل فقد صامت. غير SQL (تسلسل مثلاً)
            // لا يسمّم فيبقى تسجيلاً تشخيصياً لا يُفشل التطبيق.
            if (it is android.database.SQLException) throw it
            Log.w("SyncIngestorRegistry", "Could not record pull-overwrite sync conflict ($entity/$localUuid)", it)
        }
    }

    /**
     * حمولة الكيان بأسماء السلك (snake_case) لبوابة المحتوى — الطرفان
     * بنفس الصنف والأسماء فيُقارن المحتوى لا التمثيل.
     */
    private fun entityPayloadMap(entity: BaseSyncEntity): Map<String, Any?> =
        com.marina.marina.data.sync.SyncEntityGson.toMap(entity)

    private fun remoteWinsOnTie(existing: BaseSyncEntity, remote: BaseSyncEntity): Boolean =
        remoteWinsOnTie(existing.vectorClock, remote.vectorClock, existing.version, remote.version)

    /**
     * ✅ (فجوة #7) تعديل محلي حيّ يخسر أمام tombstone وارد — يُسجَّل في
     * `sync_conflicts` (تعرضه شاشةا الصحة والتشخيص) بدل اختفائه صامتاً.
     * فقط إن كان المحلي حياً وفيه ما يُفقد: تزامن ساعتين أو تعديل لم
     * يُسلَّم بعد. إعادة تشغيل الصفحة نفسها لا تكرر الصف (حارس
     * hasPullConflict). فشل التسجيل لا يُفشل التطبيق نفسه.
     */
    private suspend fun recordEditVsTombstoneConflict(
        entity: String,
        existing: BaseSyncEntity,
        record: Map<String, Any>
    ) {
        if (existing.deletedAt != null || existing.localUuid.isBlank()) return
        val remoteClock = record["vector_clock"] as? String
        // ساعة مصفّرة تاريخ مفقود: لا تزامن وهمي ضد tombstone (يبقى
        // التعديل غير المسلَّم وحده سبباً للتسجيل).
        val concurrent = !VectorClock.isZeroedLocalClock(existing.vectorClock, remoteClock) &&
            VectorClock.isConcurrent(existing.vectorClock, remoteClock)
        if (!concurrent && !outboxDao.hasPendingLocalEdit(entity, existing.localUuid)) return
        // بوابة المحتوى (deleted_at الوارد فرق جوهري بذاته فيبقى التسجيل
        // عند خسارة تعديل حيّ أمام الحذف).
        if (!SyncConflictGate.hasSubstantiveDifference(entityPayloadMap(existing), record)) return
        runCatching {
            val localPayload = gsonFor(existing.javaClass).toJson(existing)
            val remotePayload = quarantineGson.toJson(record.toSortedMap())
            val conflictsDao = db.syncConflictsDao()
            if (!conflictsDao.hasPullConflict(
                    targetTable = entity,
                    uuid = existing.localUuid,
                    localPayload = localPayload,
                    remotePayload = remotePayload
                )
            ) {
                conflictsDao.insert(
                    SyncConflictEntity(
                        logId = 0L,
                        targetTable = entity,
                        uuid = existing.localUuid,
                        resolution = "edit_vs_tombstone",
                        localPayload = localPayload,
                        remotePayload = remotePayload,
                        createdAt = HotelTimeEngine.formatIso(System.currentTimeMillis())
                    )
                )
            }
        }.onFailure {
            // كتسجيل تعارض الاستبدال: فشل SQL يسمّم معاملة الصفحة
            // لو ابتُلع، فيُرمى ليفشل السجل ويُحجر بدل فقد صامت.
            if (it is android.database.SQLException) throw it
            Log.w("SyncIngestorRegistry", "Could not record edit-vs-tombstone conflict ($entity/${existing.localUuid})", it)
        }
    }

    /**
     * ساعة المتجه المخزنة في صف الكيان المحلي نفسه — قرين
     * [persistVectorClock] قراءةً بنفس النمط (جدول من قائمة
     * [localTableName] البيضاء، مطابقة بالـlocal_uuid حصراً).
     * قاعدة bump عند الـenqueue تدمجها مع ساعة الحمولة فلا ترجع
     * الساعة للوراء حين تحمل الحمولة نسخة أقدم من الصف (نموذج
     * مجال بلا ساعة أصلاً). @return null = كيان غير معروف/صف
     * غير مُدرج بعد/ساعة فارغة.
     */
    fun storedVectorClock(entity: String, localUuid: String): String? {
        val table = localTableName(
            com.marina.marina.data.sync.SyncWireFields.canonicalEntity(entity)
        ) ?: return null
        if (localUuid.isBlank()) return null
        return db.openHelper.readableDatabase.query(
            "SELECT vector_clock FROM $table WHERE local_uuid = ?",
            arrayOf<Any?>(localUuid)
        ).use { cursor ->
            if (cursor.moveToFirst() && !cursor.isNull(0)) {
                cursor.getString(0)?.takeIf { it.isNotBlank() }
            } else {
                null
            }
        }
    }

    /**
     * ✅ (فجوة #19) حفظ bump الـvectorClock في الكيان المحلي عند
     * الـenqueue — كان يُبنى عند الدفع فقط ولا يُحفظ، فتعديلات محلية
     * متتالية قبل الدفع تحمل القاعدة نفسها +1 فيضعف كشف التزامن
     * وحسم تعادل last_modified. التحديث بالـlocal_uuid حصراً.
     * @return عدد الصفوف المحدَّثة (0 = الكيان غير معروف/غير مُدرج بعد).
     */
    suspend fun persistVectorClock(entity: String, localUuid: String, vectorClock: String): Int {
        val table = localTableName(
            com.marina.marina.data.sync.SyncWireFields.canonicalEntity(entity)
        ) ?: return 0
        if (localUuid.isBlank()) return 0
        return db.openHelper.writableDatabase.compileStatement(
            "UPDATE $table SET vector_clock = ? WHERE local_uuid = ?"
        ).use { statement ->
            statement.bindString(1, vectorClock)
            statement.bindString(2, localUuid)
            statement.executeUpdateDelete()
        }
    }

    /**
     * UUID صف محلي من معرّفه الرقمي **المحلي** (تحميل داخلي فقط عند
     * الـenqueue لملء رفيق UUID في الحمولة) — لا يُستعمل أبداً لحلّ
     * رابط وارد؛ الوارد يُحلّ بالـUUID حصراً (#14).
     */
    fun localUuidByLocalId(entity: String, localId: Long?): String? =
        localId?.takeIf { it > 0 }?.let { resolveLocalUuidById(entity, it) }

    /**
     * ✅ تكامل #14: الرفيق الذي مُلئ في حمولة الـoutbox يُحفظ في عمود
     * الصف المحلي نفسه أيضاً — بلا هذا تبقى أعمدة `*_uuid` الجديدة
     * NULL على جهاز المنشئ (السحب يستبعد صدى الجهاز) رغم وصولها D1،
     * وأي تحديث لاحق عبر domain/mapper يمسحها. قائمة بيضاء صريحة
     * (كيان → أعمدة رفقاء) فلا حقن أسماء أعمدة من الحمولة.
     *
     * @return عدد الصفوف المحدَّثة (0 = صف غير مُدرج بعد/عمود غير مسموح).
     */
    fun persistUuidCompanion(
        entity: String,
        localUuid: String,
        column: String,
        value: String
    ): Int {
        val canonical = com.marina.marina.data.sync.SyncWireFields.canonicalEntity(entity)
        val allowed = UUID_COMPANION_COLUMNS[canonical] ?: return 0
        if (column !in allowed || localUuid.isBlank() || value.isBlank()) return 0
        val table = localTableName(canonical) ?: return 0
        return db.openHelper.writableDatabase.compileStatement(
            "UPDATE $table SET $column = ? WHERE local_uuid = ?"
        ).use { statement ->
            statement.bindString(1, value)
            statement.bindString(2, localUuid)
            statement.executeUpdateDelete()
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
        // حقول أساس غير قابلة للnull: الغياب وnull الصريح سيان هنا.
        fun fill(key: String, value: Any) {
            if (mapped[key] == null || mapped[key] is com.google.gson.JsonNull) {
                mapped[key] = value
            }
        }
        fill("created_at", 0L)
        fill("updated_at", 0L)
        fill("last_modified", 0L)
        fill("created_at_epoch", 0L)
        fill("last_modified_epoch", 0L)
        fill("version", 1)
        fill("origin", "local")
        fill("vector_clock", "{}")
        fill("device_id", "")
        fill("sync_timestamp", 0L)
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

    /**
     * Apply only deletion metadata, preserving newer local business fields.
     *
     * ✅ (مراجعة 2026-12-30) القبر يحمل بيانات الخادم الوصفية كاملة:
     * الطابع لا يتأخر عن وقت الحذف (قبر `updated_at < deleted_at` كان يرجّع
     * `last_modified` المحلي لما دونه)، و`version`/`vector_clock`/`server_id`
     * من القبر الوارد — بلا ذلك يبقى الصف بساعة ما قبل الحذف فيُصنَّف
     * سجل حي لاحق له بأنه «متزامن» فيُسجَّل تعارض last_write_wins وهمي،
     * ولا يتعلم الصف هويته الخادمية أبداً.
     */
    private fun applyRemoteTombstone(
        entity: String,
        localId: Long,
        deletedAt: Long,
        updatedAt: Long,
        localVersion: Int = 0,
        remoteVersion: Int? = null,
        remoteVectorClock: String? = null,
        remoteServerId: Int? = null,
        remoteOrigin: String? = null
    ) {
        val table = localTableName(entity)
            ?: throw IllegalArgumentException("No local table for tombstoned entity: $entity")
        val stamp = maxOf(updatedAt, deletedAt)
        val sets = mutableListOf("deleted_at = ?", "updated_at = ?", "last_modified = ?")
        val args = mutableListOf<Any?>(deletedAt, stamp, stamp)
        remoteVersion?.let { version ->
            sets += "version = ?"
            args += maxOf(version, localVersion)
        }
        remoteVectorClock?.let { sets += "vector_clock = ?"; args += it }
        remoteServerId?.let { sets += "server_id = ?"; args += it }
        // origin من القبر الوارد: cancelled-gap على صف قائم حي
        // يوسمه فيستبعده عقد الحساب؛ إغفاله كان يُبقي origin
        // المحلي فيُحيا يوم الفجوة عند إعادة البناء ويُفوتر.
        remoteOrigin?.takeIf { it.isNotBlank() }?.let {
            sets += "origin = ?"; args += it
        }
        args += localId
        db.openHelper.writableDatabase.execSQL(
            "UPDATE $table SET ${sets.joinToString(", ")} WHERE id = ?",
            args.toTypedArray()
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
        "custom_list_items" -> "custom_list_items"
        else -> null
    }

    companion object {
        /** أعمدة رفقاء UUID المسموح حفظها محلياً عند الـenqueue (#14). */
        private val UUID_COMPANION_COLUMNS: Map<String, Set<String>> = mapOf(
            "expenses" to setOf("cash_transaction_uuid"),
            "payments" to setOf("cash_transaction_uuid", "received_by_user_uuid"),
            "cash_transactions" to setOf("reference_uuid", "register_uuid", "created_by_uuid"),
            "inventory_transactions" to setOf("user_uuid"),
            "salary_withdrawals" to setOf("expense_uuid"),
            "payment_voids" to setOf("original_payment_uuid"),
            "audit_logs" to setOf("entity_uuid")
        )

        /** حسم تعادل last_modified (#19): هيمنة الساعة ثم version؛ التعادل الكامل للمحلي. */
        internal fun remoteWinsOnTie(
            localVectorClock: String?,
            remoteVectorClock: String?,
            localVersion: Int,
            remoteVersion: Int
        ): Boolean = when {
            VectorClock.dominates(remoteVectorClock, localVectorClock) -> true
            VectorClock.dominates(localVectorClock, remoteVectorClock) -> false
            else -> remoteVersion > localVersion
        }

        /**
         * الكيان الفعلي للسجل: وسم `_entity` من الخادم إن وُجد (وهو مسار كل
         * سجل يرسله Worker حديث)، وإلا بصمة الأعمدة عبر [inferEntityFromRecord].
         */
        fun resolveEntity(record: Map<String, Any>): String? =
            ((record["_entity"] as? String)?.takeIf { it.isNotBlank() }
                ?: inferEntityFromRecord(record))
                // تطبيع blacklist باتجاهين: وسم blacklist_entries الوارد
                // يُستوعب كـblacklist كما يُدفع بها.
                ?.let { com.marina.marina.data.sync.SyncWireFields.canonicalEntity(it) }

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
                has("list_key", "name") -> "custom_list_items"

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
            "hotel_day_ledger" to "hotel_day_ledger",
            "custom_list_items" to "custom_list_items"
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
            "custom_list_items" -> db.customListsDao().getByLocalUuid(localUuid)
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
            // مفتاح القيد الفريد الجزئي أولاً: صف حي بنفس
            // (booking_uuid_cache, hotel_day_key) لكن برقمي محلي آخر
            // يجب أن يُدمج LWW في مكانه، وإلا اصطدم إدراج الوارد
            // بالقيد وحُجر صف سليم. الرقمي المحلي احتياطي لصفوف بلا
            // ذاكرة (خارج القيد). كلا الاستعلامين يفضّل الحي حتمياً.
            val cache = night.bookingUuidCache?.trim()?.takeIf { it.isNotEmpty() }
            if (cache != null && night.hotelDayKey.isNotBlank()) {
                bookingNightsDao.getByBookingUuidDay(cache, night.hotelDayKey)
                    ?.let { return it }
            }
            return bookingNightsDao.getByNaturalKey(night.bookingLocalId, night.hotelDayKey)
        }
        // ✅ (2026-12-13) سجل اليوم الفندقي: مفتاحه الطبيعي hotel_day_key
        // (فريد بـidx_ledger_day) — نسخة بـlocal_uuid جديد لنفس اليوم
        // (صفّ قديم بمعرّف عشوائي مثلاً) تُدمج LWW بدل صفّ ثانٍ.
        if (entity == "hotel_day_ledger") {
            val ledger = remote as? HotelDayLedgerEntity ?: return null
            return hotelDayLedgerDao.getByHotelDayKeyIncludingDeleted(ledger.hotelDayKey)
        }
        // ✅ (فجوة #6) custom_list_items: فهرس فريد محلي (list_key,
        // name) — نسخة بـlocal_uuid جديد لنفس العنصر (بذرة كل جهاز
        // تولّد UUID مختلفاً) تُدمج LWW بالمفتاح الطبيعي بدل صف ثانٍ
        // يصطدم بالفهرس ويُحجر.
        if (entity == "custom_list_items") {
            val item = remote as? com.marina.marina.data.local.entity.CustomListItemEntity
                ?: return null
            return db.customListsDao().getByName(item.listKey, item.name)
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
        if (entity == "custom_list_items") {
            val current = existing as? com.marina.marina.data.local.entity.CustomListItemEntity
                ?: return remote
            val incoming = remote as? com.marina.marina.data.local.entity.CustomListItemEntity
                ?: return remote
            return incoming.copy(
                localUuid = current.localUuid,
                createdAt = current.createdAt,
                createdAtIso = current.createdAtIso,
                createdAtEpoch = current.createdAtEpoch
            )
        }
        return remote
    }

    /**
     * كتابة وارد السحب لكل الكيانات المتزامنة: إدراج للجديد فقط
     * (id == 0) وتحديث في المكان للصف القائم (id المحلي معروف من
     * copyWithId بعد الجلب بالـUUID/المفتاح الطبيعي). لا REPLACE
     * إطلاقاً هنا: INSERT OR REPLACE يحذف الصف القائم ثم يعيد
     * إدراجه، فتعارض قيد فريد (local_uuid أو مفتاح طبيعي كـ
     * hotel_day_key/(list_key,name)/device_id) كان يحذف صفاً آخر
     * صامتاً، وإعادة الإدراج بـid جديد تيتّم الأبناء المرتبطين
     * رقمياً (ليالي/مدفوعات الحجز لا تُعاد في سحب دلتا لم تتغير
     * فيه). insert كل DAO صار ABORT، فأي تعارض غير متوقع (UUID
     * قائم بلا id معروف، أو مفتاح طبيعي لصف آخر) يرمي فيُحجر
     * الوارد بحمولته (ApplyOutcome.Failed) بدل فقد صامت،
     * و@Update نفسه ABORT عند تعارض قيد فريد مع صف آخر.
     */
    private suspend fun store(entity: String, value: BaseSyncEntity) {
        when (entity) {
            "rooms" -> {
                val row = value as com.marina.marina.data.local.entity.RoomEntity
                if (row.id == 0L) roomsDao.insert(row) else roomsDao.update(row)
            }
            "bookings" -> {
                val row = value as com.marina.marina.data.local.entity.BookingEntity
                if (row.id == 0L) bookingsDao.insert(row) else bookingsDao.update(row)
            }
            "payments" -> {
                val row = value as com.marina.marina.data.local.entity.PaymentEntity
                if (row.id == 0L) paymentsDao.insert(row) else paymentsDao.update(row)
            }
            "expenses" -> {
                val row = value as com.marina.marina.data.local.entity.ExpenseEntity
                if (row.id == 0L) expensesDao.insert(row) else expensesDao.update(row)
            }
            "employees" -> {
                val row = value as com.marina.marina.data.local.entity.EmployeeEntity
                if (row.id == 0L) employeesDao.insert(row) else employeesDao.update(row)
            }
            "debts" -> {
                val row = value as com.marina.marina.data.local.entity.DebtEntity
                if (row.id == 0L) debtsDao.insert(row) else debtsDao.update(row)
            }
            "booking_notes" -> {
                val row = value as com.marina.marina.data.local.entity.BookingNoteEntity
                if (row.id == 0L) bookingNotesDao.insert(row) else bookingNotesDao.update(row)
            }
            "booking_nights" -> {
                val row = value as com.marina.marina.data.local.entity.BookingNightEntity
                if (row.id == 0L) bookingNightsDao.insert(row) else bookingNightsDao.update(row)
            }
            "booking_price_adjustments" -> {
                val row = value as com.marina.marina.data.local.entity.BookingPriceAdjustmentEntity
                if (row.id == 0L) bookingPriceAdjustmentsDao.insert(row) else bookingPriceAdjustmentsDao.update(row)
            }
            "guest_infos" -> {
                val row = value as com.marina.marina.data.local.entity.GuestInfoEntity
                if (row.id == 0L) guestInfosDao.insert(row) else guestInfosDao.update(row)
            }
            "shift_notes" -> {
                val row = value as com.marina.marina.data.local.entity.ShiftNoteEntity
                if (row.id == 0L) shiftNotesDao.insert(row) else shiftNotesDao.update(row)
            }
            "salary_cycles" -> {
                val row = value as com.marina.marina.data.local.entity.SalaryCycleEntity
                if (row.id == 0L) salaryCyclesDao.insert(row) else salaryCyclesDao.update(row)
            }
            "salary_payments" -> {
                val row = value as com.marina.marina.data.local.entity.SalaryPaymentEntity
                if (row.id == 0L) salaryPaymentsDao.insert(row) else salaryPaymentsDao.update(row)
            }
            "salary_withdrawals" -> {
                val row = value as com.marina.marina.data.local.entity.SalaryWithdrawalEntity
                if (row.id == 0L) salaryWithdrawalsDao.insert(row) else salaryWithdrawalsDao.update(row)
            }
            "salary_carry_over_logs" -> {
                val row = value as com.marina.marina.data.local.entity.SalaryCarryOverLogEntity
                if (row.id == 0L) salaryCarryOverLogsDao.insert(row) else salaryCarryOverLogsDao.update(row)
            }
            "app_users" -> {
                val row = value as com.marina.marina.data.local.entity.AppUserEntity
                if (row.id == 0L) appUsersDao.insert(row) else appUsersDao.update(row)
            }
            "devices" -> {
                val row = value as com.marina.marina.data.local.entity.DeviceInfoEntity
                if (row.id == 0L) devicesDao.insert(row) else devicesDao.update(row)
            }
            "cash_transactions" -> {
                val row = value as com.marina.marina.data.local.entity.CashTransactionEntity
                if (row.id == 0L) cashTransactionsDao.insert(row) else cashTransactionsDao.update(row)
            }
            "audit_logs" -> {
                val row = value as com.marina.marina.data.local.entity.AuditLogEntity
                if (row.id == 0L) auditLogsDao.insert(row) else auditLogsDao.update(row)
            }
            "payment_voids" -> {
                val row = value as com.marina.marina.data.local.entity.PaymentVoidEntity
                if (row.id == 0L) paymentVoidsDao.insert(row) else paymentVoidsDao.update(row)
            }
            "price_adjustments" -> {
                val row = value as com.marina.marina.data.local.entity.PriceAdjustmentEntity
                if (row.id == 0L) priceAdjustmentsDao.insert(row) else priceAdjustmentsDao.update(row)
            }
            "inventory_items" -> {
                val row = value as com.marina.marina.data.local.entity.InventoryItemEntity
                if (row.id == 0L) inventoryDao.insertItem(row) else inventoryDao.updateItem(row)
            }
            "inventory_transactions" -> {
                val row = value as com.marina.marina.data.local.entity.InventoryTransactionEntity
                if (row.id == 0L) inventoryDao.insertTransaction(row) else inventoryDao.updateTransaction(row)
            }
            "blacklist" -> {
                val row = value as com.marina.marina.data.local.entity.BlacklistEntryEntity
                if (row.id == 0L) blacklistEntriesDao.insert(row) else blacklistEntriesDao.update(row)
            }
            "hotel_day_ledger" -> {
                val row = value as com.marina.marina.data.local.entity.HotelDayLedgerEntity
                if (row.id == 0L) hotelDayLedgerDao.insert(row) else hotelDayLedgerDao.update(row)
            }
            "custom_list_items" -> {
                val row = value as com.marina.marina.data.local.entity.CustomListItemEntity
                if (row.id == 0L) {
                    db.customListsDao().insert(row)
                } else if (db.customListsDao().update(row) == 0) {
                    // update بلا صف يعني أن الصف القائم اختفى بين الجلب
                    // والكتابة — فشل صريح يُحجر، لا نجاح وهمي بلا كتابة.
                    throw IllegalStateException("custom_list_items update matched no row: ${row.localUuid}")
                }
            }
            // بلا فرع else كان كيان يمر من entityClass ولا يمر هنا
            // يُبتلع صامتاً ويُحسب «مطبقاً» — الآن يفشل فيُحجر بحمولته.
            else -> throw IllegalStateException("unsupported_entity_store: $entity")
        }
    }

    // ─── محلّلات الهوية (تكافؤ IdResolver في Dart) ──────────────

    /**
     * الأب بالـUUID حصراً (مبدأ المالك #14): لا رجل server_id ولا id
     * رقمي خام — غياب UUID أو فشل حلّه يعني تأجيل/إبقاء الرابط المحلي
     * القائم عند المستدعي، لا تخميناً برقم من فضاء جهاز آخر.
     */
    private suspend fun resolveBookingId(uuid: String?): Long? {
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

    /** الموظف بالـUUID حصراً — لا fallback بـserver_id/id (#14). */
    private suspend fun resolveEmployee(uuid: String?): EmployeeEntity? {
        val candidate = uuid?.trim()?.takeIf { it.isNotEmpty() } ?: return null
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

    /** الدورة بالـUUID حصراً — لا fallback بـserver_id/id (#14). */
    private suspend fun resolveSalaryCycle(uuid: String?): SalaryCycleEntity? {
        val candidate = uuid?.trim()?.takeIf { it.isNotEmpty() } ?: return null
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

    /**
     * رابط موظف وارد: UUID حاضر يُحلّ حصراً (غير المحلول = تأجيل)؛
     * غياب UUID يُبقي الرابط المحلي القائم كما هو؛ ولا صف قائم بلا
     * UUID = تأجيل — الرقمي الواصل لا يُكتب ولا يُحلّ به أبداً (#14).
     */
    private suspend fun mapEmployeeReference(
        mapped: MutableMap<String, Any>,
        uuidKey: String,
        idKey: String,
        existingId: Long?,
        existingUuid: String?
    ): Boolean {
        val incomingUuid = asString(mapped[uuidKey])?.trim()?.takeIf { it.isNotEmpty() }
        if (incomingUuid != null) {
            val employee = resolveEmployee(uuid = incomingUuid) ?: return false
            mapped[uuidKey] = employee.localUuid
            mapped[idKey] = employee.id
            return true
        }
        if (existingId != null) {
            mapped[idKey] = existingId
            existingUuid?.takeIf { it.isNotBlank() }?.let { mapped[uuidKey] = it }
                ?: mapped.remove(uuidKey)
            return true
        }
        return false
    }

    private fun preserveExpenseEmployeeLink(mapped: MutableMap<String, Any>, existing: ExpenseEntity) {
        existing.employeeUuid?.takeIf { it.isNotBlank() }?.let { mapped["employee_uuid"] = it }
            ?: mapped.remove("employee_uuid")
        existing.relatedId?.let { mapped["related_id"] = it } ?: mapped.remove("related_id")
    }

    private fun uuidComparable(value: String): String =
        value.trim().replace("-", "").lowercase()

    /** الصنف بالـUUID حصراً — لا fallback بـserver_id/id (#14). */
    private suspend fun resolveItemId(uuid: String?): Long? {
        val candidate = uuid?.trim()?.takeIf { it.isNotEmpty() } ?: return null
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

    /**
     * حلّ id محلي لصف أب من local_uuid حصراً (جدول من قائمة بيضاء
     * [localTableName] فقط — لا اسم جدول من السلك). صيغ UUID
     * (مشرطة/مضغوطة/حالة أحرف) تُقبل، والتعدد يُرفض بلا تخمين.
     */
    private fun resolveLocalIdByUuid(parentEntity: String, uuid: String?): Long? {
        val candidate = uuid?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        val table = localTableName(
            com.marina.marina.data.sync.SyncWireFields.canonicalEntity(parentEntity)
        ) ?: return null
        val forms = linkedSetOf(candidate)
        val dashless = stripDashes(candidate)
        if (dashless.length == 32) {
            forms.add(dashless)
            normalizeUuid(dashless)?.let(forms::add)
        }
        val placeholders = forms.joinToString(",") { "?" }
        val ids = mutableListOf<Long>()
        db.openHelper.readableDatabase.query(
            "SELECT id FROM $table WHERE local_uuid IN ($placeholders) " +
                "OR REPLACE(LOWER(local_uuid), '-', '') = ?",
            (forms.toList() + dashless).toTypedArray<Any?>()
        ).use { cursor ->
            while (cursor.moveToNext()) ids += cursor.getLong(0)
        }
        return ids.distinct().singleOrNull()
    }

    /** UUID صف محلي من id المحلي — تحميل داخلي فقط (ملء رفيق/إبقاء رابط). */
    private fun resolveLocalUuidById(parentEntity: String, localId: Long): String? {
        val table = localTableName(
            com.marina.marina.data.sync.SyncWireFields.canonicalEntity(parentEntity)
        ) ?: return null
        return db.openHelper.readableDatabase.query(
            "SELECT local_uuid FROM $table WHERE id = ?",
            arrayOf<Any?>(localId)
        ).use { cursor ->
            if (cursor.moveToFirst() && !cursor.isNull(0)) {
                cursor.getString(0)?.takeIf { it.isNotBlank() }
            } else {
                null
            }
        }
    }

    /**
     * ✅ (فجوة #14) حلّ رابط رقمي اختياري من رفيق UUID حصراً:
     *  • رفيق وارد يُحلّ إلى id المحلي للأب (غير المحلول = NULL مع
     *    بقاء الرفيق — المطابقة بالـUUID أولاً في كل الأحوال، والصف
     *    لا يُؤجَّل لرابط اختياري).
     *  • غياب الرفيق يُبقي الرابط المحلي القائم ويعبّئ رفيقه منه.
     *  • لا رفيق ولا قائم: يُسقَط الرقمي الخام (فضاء مرسل) نهائياً.
     */
    private fun resolveOptionalNumericLink(
        explicitNullClears: Boolean,
        mapped: MutableMap<String, Any>,
        idKey: String,
        parentEntity: String,
        uuidKey: String,
        existingId: Long?,
        existingUuid: String?
    ) {
        // اعتماد صف فائز: null صريح لرفيق UUID مسحٌ مقصود لا غياب
        // إرثي — لا يُحفظ الرابط المحلي القديم مكانه.
        if (explicitNullClears && mapped[uuidKey] is com.google.gson.JsonNull) {
            mapped.remove(idKey)
            mapped.remove(uuidKey)
            return
        }
        val incomingUuid = asString(mapped[uuidKey])?.trim()?.takeIf { it.isNotEmpty() }
        when {
            incomingUuid != null -> {
                val resolved = resolveLocalIdByUuid(parentEntity, incomingUuid)
                if (resolved != null) mapped[idKey] = resolved else mapped.remove(idKey)
                mapped[uuidKey] = incomingUuid
            }
            existingId != null -> {
                mapped[idKey] = existingId
                val companion = existingUuid?.takeIf { it.isNotBlank() }
                    ?: resolveLocalUuidById(parentEntity, existingId)
                companion?.let { mapped[uuidKey] = it } ?: mapped.remove(uuidKey)
            }
            else -> {
                mapped.remove(idKey)
                mapped.remove(uuidKey)
            }
        }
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
        val map = com.marina.marina.data.sync.SyncEntityGson.toMap(this).toMutableMap()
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
        "custom_list_items" -> com.marina.marina.data.local.entity.CustomListItemEntity::class.java
        else -> null
    }
}
