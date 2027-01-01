package com.marina.marina.di

import android.content.Context
import androidx.room.Room
import androidx.room.RoomDatabase
import androidx.room.migration.Migration
import androidx.sqlite.db.SupportSQLiteDatabase
import com.marina.marina.data.local.AppDatabase
import dagger.Module
import dagger.Provides
import dagger.hilt.InstallIn
import dagger.hilt.components.SingletonComponent
import dagger.hilt.android.qualifiers.ApplicationContext
import javax.inject.Singleton

@Module
@InstallIn(SingletonComponent::class)
object DatabaseModule {

    /**
     * إضافة عمود محروسة: ترقية جزئية/إعادة تشغيل بعد فشل لاحق أو
     * عمود وصل من مسار آخر لا تفشل بـ«duplicate column» فتعلق
     * القاعدة للأبد. fail-closed يبقى: لا fallback تدميري، وأقدم
     * من 70 أو downgrade يفشل مغلقاً حفاظاً على البيانات (لا
     * مخططات تاريخية آمنة لإعادة بناء عكسية).
     */
    internal fun addColumnIfMissing(
        db: SupportSQLiteDatabase,
        table: String,
        column: String,
        definition: String
    ) {
        require(table.matches(Regex("[A-Za-z_][A-Za-z0-9_]*")))
        require(column.matches(Regex("[A-Za-z_][A-Za-z0-9_]*")))
        val exists = db.query("PRAGMA table_info($table)").use { cursor ->
            val nameIndex = cursor.getColumnIndex("name")
            var found = false
            while (cursor.moveToNext()) {
                if (nameIndex >= 0 && cursor.getString(nameIndex) == column) {
                    found = true
                    break
                }
            }
            found
        }
        if (!exists) {
            db.execSQL("ALTER TABLE $table ADD COLUMN $column $definition")
        }
    }

    /** Add stable UUID references for salary-payment cycles and carry-over employees. */
    val MIGRATION_70_71 = object : Migration(70, 71) {
        override fun migrate(db: SupportSQLiteDatabase) {
            addColumnIfMissing(db, "salary_payments", "cycle_uuid", "TEXT")
            addColumnIfMissing(db, "salary_carry_over_logs", "employee_uuid", "TEXT")
            db.execSQL(
                "CREATE INDEX IF NOT EXISTS idx_salary_payments_cycle_uuid " +
                    "ON salary_payments(cycle_uuid)"
            )
            db.execSQL(
                "CREATE INDEX IF NOT EXISTS idx_salary_carryover_employee_uuid " +
                    "ON salary_carry_over_logs(employee_uuid)"
            )
        }
    }

    val MIGRATION_71_72 = object : Migration(71, 72) {
        override fun migrate(db: SupportSQLiteDatabase) {
            addColumnIfMissing(db, "salary_withdrawals", "expense_uuid", "TEXT")
            db.execSQL("CREATE INDEX IF NOT EXISTS idx_salary_wd_expense_uuid ON salary_withdrawals(expense_uuid)")
            db.execSQL("CREATE TABLE IF NOT EXISTS pending_sync_links (entity TEXT NOT NULL, localUuid TEXT NOT NULL, payload TEXT NOT NULL, PRIMARY KEY(entity, localUuid))")
        }
    }

    val MIGRATION_72_73 = object : Migration(72, 73) {
        override fun migrate(db: SupportSQLiteDatabase) {
            db.execSQL("CREATE TABLE IF NOT EXISTS sync_quarantine (entity TEXT NOT NULL, recordKey TEXT NOT NULL, payload TEXT NOT NULL, reason TEXT NOT NULL, PRIMARY KEY(entity, recordKey))")
        }
    }

    /** Additive indexes only: no backfill, no financial-row rewrite. */
    val MIGRATION_73_74 = object : Migration(73, 74) {
        override fun migrate(db: SupportSQLiteDatabase) {
            db.execSQL("CREATE INDEX IF NOT EXISTS idx_salary_wd_employee_uuid ON salary_withdrawals(employee_uuid)")
            db.execSQL("CREATE INDEX IF NOT EXISTS idx_salary_cycles_employee_uuid ON salary_cycles(employee_uuid)")
            db.execSQL("CREATE INDEX IF NOT EXISTS idx_salary_payments_employee_uuid ON salary_payments(employee_uuid)")
        }
    }

    val MIGRATION_74_75 = object : Migration(74, 75) {
        override fun migrate(db: SupportSQLiteDatabase) {
            addColumnIfMissing(db, "expenses", "expense_kind", "TEXT")
            db.execSQL("""UPDATE expenses SET expense_kind = CASE
 WHEN TRIM(expense_type) IN ('رواتب','سحب راتب','سحب من الراتب') THEN 'salary_withdrawal'
 WHEN TRIM(expense_type) = 'سلفة' THEN 'salary_advance'
 WHEN TRIM(expense_type) = 'خصم من الراتب' AND is_auto_generated = 1 AND instr(description, 'قسط سلفة') > 0 THEN 'salary_installment'
 WHEN TRIM(expense_type) = 'خصم من الراتب' AND is_auto_generated = 1 THEN 'unclassified'
 WHEN TRIM(expense_type) IN ('خصم من الراتب','خصم راتب','خصم','غياب') THEN 'salary_deduction'
 ELSE 'normal' END WHERE expense_kind IS NULL""")
        }
    }

    /**
     * ✅ (2026-10-06) إغلاق فجوة «حقول خادمية تُسقَط صامتة عند السحب».
     *
     * اكتُشفت بمقارنة أعمدة `worker/schema.sql` بأعمدة كيانات Room لكل
     * الكيانات الـ24: 14 عموداً خادمياً بلا عمود محلي، منها ما كان يُخزَّن
     * بصفر/فراغ (كمية المخزون) ومنها ما كان يُفشل التطبيق كلياً (قيد
     * NOT NULL في `inventory_transactions.transaction_type` بلا واجهة
     * خادمية) فيتجمّد مؤشر الدلتا. كلها إضافية بحتة بلا إعادة كتابة صف:
     *  • `expenses.employee_link_cleared` — يُحفظ العلم بدل إزالته.
     *  • `salary_withdrawals.expense_id` — الرقم التسلسلي للمصروف المرتبط.
     *  • `inventory_items.is_active` — نظير `quantity` (الاسم المحلي
     *    `current_quantity` يُغذّى بالاسم الخادمي عند الاستيعاب).
     *  • `inventory_transactions.item_local_uuid` / `user_id` / `user_name`.
     *  • `blacklist_entries.added_by` / `added_date`.
     */
    val MIGRATION_75_76 = object : Migration(75, 76) {
        override fun migrate(db: SupportSQLiteDatabase) {
            addColumnIfMissing(db, "expenses", "employee_link_cleared", "INTEGER NOT NULL DEFAULT 0")
            addColumnIfMissing(db, "salary_withdrawals", "expense_id", "INTEGER")
            addColumnIfMissing(db, "inventory_items", "is_active", "INTEGER NOT NULL DEFAULT 1")
            addColumnIfMissing(db, "inventory_transactions", "item_local_uuid", "TEXT")
            addColumnIfMissing(db, "inventory_transactions", "user_id", "INTEGER")
            addColumnIfMissing(db, "inventory_transactions", "user_name", "TEXT")
            addColumnIfMissing(db, "blacklist_entries", "added_by", "TEXT")
            addColumnIfMissing(db, "blacklist_entries", "added_date", "TEXT")
            // حجر السحب: عدّاد المحاولات وعمر أول عزل — يقودان الشفاء الدوري
            // وإخلاء السقف الأقدم-أولاً (نظير Dart pull_quarantine).
            addColumnIfMissing(db, "sync_quarantine", "attempts", "INTEGER NOT NULL DEFAULT 1")
            addColumnIfMissing(db, "sync_quarantine", "firstSeen", "INTEGER NOT NULL DEFAULT 0")
        }
    }

    /**
     * Parity unification: ports branch2's worker migration 0009
     * (finance_snapshots table) to the local Room schema.
     *
     * NOTE: branch2's worker migration 0008 (idx_idempotency_processed_at)
     * is intentionally NOT ported here — `idempotency_log` is a Worker/D1
     * table only, not a Room entity on Android. The Android client never
     * stores idempotency keys locally (they live on the server). The
     * Worker applies 0008 to D1 independently via its own migration
     * pipeline; the Android side only mirrors tables that are Room
     * entities in AppDatabase.kt.
     *
     * Pure additive — no financial rewrite, no row mutation.
     * Mirrors worker/migrations/0009_finance_snapshots.sql.
     */
    val MIGRATION_76_77 = object : Migration(76, 77) {
        override fun migrate(db: SupportSQLiteDatabase) {
            db.execSQL(
                """CREATE TABLE IF NOT EXISTS finance_snapshots (
                  id INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL,
                  label TEXT NOT NULL DEFAULT '',
                  scenario_key TEXT NOT NULL DEFAULT 'base',
                  scenario_json TEXT NOT NULL DEFAULT '{}',
                  model_start TEXT NOT NULL,
                  model_end TEXT NOT NULL,
                  opening_balance REAL NOT NULL DEFAULT 0,
                  total_inflow REAL NOT NULL DEFAULT 0,
                  total_outflow REAL NOT NULL DEFAULT 0,
                  financing_need REAL NOT NULL DEFAULT 0,
                  weeks_below_threshold INTEGER NOT NULL DEFAULT 0,
                  forecast_json TEXT NOT NULL,
                  approved_by TEXT NOT NULL DEFAULT '',
                  approved_at INTEGER NOT NULL
                )""".trimIndent()
            )
            db.execSQL(
                "CREATE INDEX IF NOT EXISTS idx_finance_snapshots_approved " +
                    "ON finance_snapshots(approved_at)"
            )
            db.execSQL(
                "CREATE INDEX IF NOT EXISTS idx_finance_snapshots_scenario " +
                    "ON finance_snapshots(scenario_key, approved_at)"
            )
        }
    }

    /**
     * Migration 77 → 78: custom_list_items (قوائم ديناميكية) + withdrawal_uuid
     * للمصروفات + مواءمة blacklist_entries مع Flutter (المرجع).
     *
     * ملاحظات تحقّق المخطط (Room يقارن الجدول الفعلي بالكيان بعد الهجرة):
     *  • الجداول/الأعمدة الجديدة تُنشأ هنا، وكل فهرس معلن في @Entity يجب
     *    إنشاؤه هنا أيضاً (وإلا: "Migration didn't properly handle").
     *  • `added_by`/`added_date` كانا يُضافان في MIGRATION_75_76 ثم حُذفا من
     *    الكيان لمواءمة Flutter — أي عمود زائد في الجدول الفعلي يُفشل التحقق،
     *    فتُعاد بناء الجدول بدونهما (SQLite على minSdk 26 بلا DROP COLUMN).
     *  • بلا بذر بيانات: القوائم تملأ من المزامنة أو إدخال المستخدم.
     */
    val MIGRATION_77_78 = object : Migration(77, 78) {
        override fun migrate(db: SupportSQLiteDatabase) {
            db.execSQL(
                // الأنواع/القيود مطابقة لما يولّده Room من CustomListItemEntity —
                // بلا DEFAULT لأن الكيان لا يعلن @ColumnInfo(defaultValue=…).
                """CREATE TABLE IF NOT EXISTS custom_list_items (
                  id INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL,
                  list_key TEXT NOT NULL,
                  name TEXT NOT NULL,
                  sort_order INTEGER NOT NULL,
                  is_active INTEGER NOT NULL,
                  is_system INTEGER NOT NULL,
                  local_uuid TEXT NOT NULL,
                  server_id INTEGER,
                  created_at INTEGER NOT NULL,
                  updated_at INTEGER NOT NULL,
                  deleted_at INTEGER,
                  last_modified INTEGER NOT NULL,
                  created_at_iso TEXT,
                  updated_at_iso TEXT,
                  deleted_at_iso TEXT,
                  created_at_epoch INTEGER NOT NULL,
                  last_modified_epoch INTEGER NOT NULL,
                  version INTEGER NOT NULL,
                  origin TEXT NOT NULL,
                  vector_clock TEXT NOT NULL,
                  device_id TEXT NOT NULL,
                  sync_timestamp INTEGER NOT NULL,
                  idempotency_key TEXT
                )""".trimIndent()
            )
            db.execSQL(
                "CREATE INDEX IF NOT EXISTS idx_custom_list_key_order " +
                    "ON custom_list_items(list_key, sort_order)"
            )
            db.execSQL(
                "CREATE UNIQUE INDEX IF NOT EXISTS idx_custom_list_key_name " +
                    "ON custom_list_items(list_key, name) WHERE deleted_at IS NULL"
            )

            // Add withdrawal_uuid column to expenses table (parity with Flutter)
            addColumnIfMissing(db, "expenses", "withdrawal_uuid", "TEXT")
            // فهرس ExpenseEntity idx_expenses_withdrawal_uuid — مطلوب للتحقق.
            db.execSQL(
                "CREATE INDEX IF NOT EXISTS idx_expenses_withdrawal_uuid " +
                    "ON expenses(withdrawal_uuid)"
            )

            // ── blacklist_entries: إزالة added_by/added_date وبناء الفهارس ──
            db.execSQL(
                """CREATE TABLE blacklist_entries_new (
                  id INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL,
                  name TEXT NOT NULL,
                  nationality TEXT,
                  national_id TEXT,
                  phone TEXT,
                  reason TEXT,
                  notes TEXT,
                  reported_by TEXT NOT NULL,
                  active INTEGER NOT NULL,
                  local_uuid TEXT NOT NULL,
                  server_id INTEGER,
                  created_at INTEGER NOT NULL,
                  updated_at INTEGER NOT NULL,
                  deleted_at INTEGER,
                  last_modified INTEGER NOT NULL,
                  created_at_iso TEXT,
                  updated_at_iso TEXT,
                  deleted_at_iso TEXT,
                  created_at_epoch INTEGER NOT NULL,
                  last_modified_epoch INTEGER NOT NULL,
                  version INTEGER NOT NULL,
                  origin TEXT NOT NULL,
                  vector_clock TEXT NOT NULL,
                  device_id TEXT NOT NULL,
                  sync_timestamp INTEGER NOT NULL,
                  idempotency_key TEXT
                )""".trimIndent()
            )
            db.execSQL(
                """INSERT INTO blacklist_entries_new (
                  id, name, nationality, national_id, phone, reason, notes,
                  reported_by, active, local_uuid, server_id, created_at,
                  updated_at, deleted_at, last_modified, created_at_iso,
                  updated_at_iso, deleted_at_iso, created_at_epoch,
                  last_modified_epoch, version, origin, vector_clock,
                  device_id, sync_timestamp, idempotency_key
                ) SELECT
                  id, name, nationality, national_id, phone, reason, notes,
                  reported_by, active, local_uuid, server_id, created_at,
                  updated_at, deleted_at, last_modified, created_at_iso,
                  updated_at_iso, deleted_at_iso, created_at_epoch,
                  last_modified_epoch, version, origin, vector_clock,
                  device_id, sync_timestamp, idempotency_key
                FROM blacklist_entries""".trimIndent()
            )
            db.execSQL("DROP TABLE blacklist_entries")
            db.execSQL(
                "ALTER TABLE blacklist_entries_new RENAME TO blacklist_entries"
            )
            // فهارس BlacklistEntryEntity (معلنة في الكيان منذ مواءمة Flutter).
            db.execSQL(
                "CREATE INDEX IF NOT EXISTS idx_blacklist_entries_active " +
                    "ON blacklist_entries(active) WHERE deleted_at IS NULL"
            )
            db.execSQL(
                "CREATE INDEX IF NOT EXISTS idx_blacklist_entries_search " +
                    "ON blacklist_entries(name, phone, national_id, nationality) " +
                    "WHERE deleted_at IS NULL AND active = 1"
            )
        }
    }

    /**
     * 78 → 79: `booking_notes.booking_uuid_cache` — تخزين UUID الحجز على
     * السطر محلياً وعلى السلك، نظير هجرة D1 0016 في الفرع المرجعي
     * (`worker/migrations/0016_booking_notes_uuid_cache.sql`). العمود
     * nullable لأن الصفوف القديمة تُعبّأ بخدمة
     * [com.marina.marina.data.sync.BookingChildUuidBackfillService].
     */
    val MIGRATION_78_79 = object : Migration(78, 79) {
        override fun migrate(db: SupportSQLiteDatabase) {
            addColumnIfMissing(db, "booking_notes", "booking_uuid_cache", "TEXT")
            db.execSQL(
                "CREATE INDEX IF NOT EXISTS idx_booking_notes_uuid_cache " +
                    "ON booking_notes(booking_uuid_cache)"
            )
        }
    }

    /**
     * 79 → 80: إغلاق فجوة «حقول D1 الحي الناقصة محلياً» — مقارنة آلية بين
     * `worker/schema.sql` (تدقيق 2026-12-10) وأعمدة كيانات Room 79.json
     * أظهرت ما يلي، وكلها إضافية بحتة بلا إعادة كتابة صف:
     *
     *  • `sync_origin TEXT` على 20 جدولاً متزامناً (audit/booking_nights/
     *    booking_notes/booking_price_adjustments/bookings/cash_transactions/
     *    debts/employees/expenses/guest_infos/payment_voids/payments/
     *    price_adjustments/rooms/salary_carry_over_logs/salary_cycles/
     *    salary_payments/salary_withdrawals/shift_notes/blacklist_entries
     *    — نظير D1 `blacklist`) — كانت القيمة الواصلة من السحب تُسقَط
     *    صامتة (Gson يتجاهل الحقل غير المعلن) ولا تُعاد عند الرفع.
     *  • `guest_infos.entry_date` — نظير هجرة D1 0017 (تقرير المعلومات PDF).
     *  • `payments.deleted_by_device`/`deleted_by_name` — هوية منفّذ الحذف
     *    الناعم (تدقيق التوافق #11).
     *  • `salary_withdrawals.recorder_name` — اسم منفّذ السحب في Dart منذ
     *    migration 66 (تدقيق التوافق #8).
     *  • `audit_logs.action` — العمود التوافقي؛ يُعبَّأ من operation_type
     *    للصفوف القديمة مطابقةً لهجرة D1 0018.
     *  • `booking_price_adjustments.applied_date`/`hotel_day_key` — عمودا
     *    D1 الحي التوافقيان.
     *
     * بلا فهارس جديدة (لا تعلنها الكيانات، ولا تعرفها D1) — بلا بذر بيانات
     * عدا backfill التوافقي لـ action حصراً.
     */
    val MIGRATION_79_80 = object : Migration(79, 80) {
        override fun migrate(db: SupportSQLiteDatabase) {
            val syncOriginTables = listOf(
                "rooms", "bookings", "payments", "expenses", "employees",
                "debts", "booking_notes", "booking_nights", "cash_transactions",
                "booking_price_adjustments", "audit_logs", "payment_voids",
                "guest_infos", "price_adjustments", "salary_cycles",
                "salary_payments", "salary_withdrawals", "salary_carry_over_logs",
                "shift_notes", "blacklist_entries"
            )
            for (table in syncOriginTables) {
                addColumnIfMissing(db, table, "sync_origin", "TEXT")
            }
            addColumnIfMissing(db, "guest_infos", "entry_date", "TEXT")
            addColumnIfMissing(db, "payments", "deleted_by_device", "TEXT")
            addColumnIfMissing(db, "payments", "deleted_by_name", "TEXT")
            addColumnIfMissing(db, "salary_withdrawals", "recorder_name", "TEXT")
            addColumnIfMissing(db, "audit_logs", "action", "TEXT")
            // Backfill توافقي — مطابق لهجرة D1 0018 (operation_type → action).
            db.execSQL(
                "UPDATE audit_logs SET action = operation_type " +
                    "WHERE action IS NULL AND operation_type IS NOT NULL AND operation_type != ''"
            )
            addColumnIfMissing(db, "booking_price_adjustments", "applied_date", "TEXT")
            addColumnIfMissing(db, "booking_price_adjustments", "hotel_day_key", "TEXT")
        }
    }

    /**
     * 80 → 81: «ربط الجداول uuid» + «لا اعتماد على id» (توجيه المالك
     * 2026-12-13، فجوات المزامنة #15/#23/#14).
     *
     *  • فهرس فريد على `local_uuid` في الجداول المتزامنة الـ22 التي كانت
     *    بلا فهرس (الثلاثة الباقية inventory_items/inventory_transactions/
     *    salary_withdrawals لها فهرسها أصلاً) + `custom_list_items`.
     *    قبل إنشاء الفهرس تُصلَح الصفوف القديمة بلا فقدان بيانات: الصف
     *    الأقدم (أصغر id) يحتفظ بالـUUID المشترك — هو الهوية التي يعرفها
     *    الخادم — وكل مكرر لاحق أو فارغ يأخذ UUID عشوائياً جديداً
     *    يُحفظ في الصف نفسه (لا `repair:<table>:<id>` حتمية جديدة)
     *    فيُزامَن كصف جديد بدل أن يُبتلع صامتاً عند الدفع. محتوى
     *    الصفوف لا يُمس.
     *  • رفقاء `*_uuid` الناقصة لروابط بند 14: expenses.cash_transaction_uuid،
     *    cash_transactions.reference_uuid/register_uuid/created_by_uuid،
     *    payments.received_by_user_uuid/cash_transaction_uuid،
     *    inventory_transactions.user_uuid — أعمدة nullable متوافقة رجعياً
     *    مع فهارس حلّ، وbackfill من الرابط الرقمي المحلي الموثوق حيث أمكن
     *    (الهدف موجود محلياً وUUIDه غير فارغ). ما تعذّر (register بلا جدول
     *    هدف، reference_type غير معروف، هدف غائب) يبقى NULL: الاحتياطي
     *    الموثق هو الرقمي محلياً فقط، ولا يُستعمل عابراً للأجهزة أبداً.
     *  • backfill الرفقاء القائمين الفارغين (booking_uuid_cache وأخواتها)
     *    من FK الرقمي المحلي — قبل أي اعتماد عليها.
     *  • إعادة بناء price_adjustments/booking_price_adjustments لتوافق
     *    NOT NULL مع D1 (#23): hotel_day_key ‏NULL→''،
     *    adjustment_type ‏NULL→0، adjustment_mode ‏NULL→'per_night'.
     *
     * fail-closed: بلا fallback تدميري؛ أي تعارض غير متوقع يُفشل الترحيل
     * ويبقى الملف على 80 بدل فقدان صف.
     */
    val MIGRATION_80_81 = object : Migration(80, 81) {
        override fun migrate(db: SupportSQLiteDatabase) {
            // ── 1) إصلاح local_uuid الفارغ/المكرر قبل الفهرس الفريد ──
            val uniqueUuidTables = listOf(
                "rooms", "employees", "salary_cycles", "cash_transactions",
                "bookings", "guest_infos", "booking_notes", "booking_nights",
                "booking_price_adjustments", "payments", "expenses", "debts",
                "salary_payments", "salary_carry_over_logs", "audit_logs",
                "payment_voids", "shift_notes", "price_adjustments",
                "app_users", "devices", "blacklist_entries", "hotel_day_ledger",
                "custom_list_items"
            )
            for (table in uniqueUuidTables) {
                // UUID عشوائي لكل صف فارغ/مكرر يُكتب في الصف قبل
                // الفهرس الفريد وقبل أي رفع — لا هوية repair حتمية.
                val ids = mutableListOf<Long>()
                db.query(
                    "SELECT id FROM $table WHERE TRIM(local_uuid) = '' " +
                        "OR id NOT IN (SELECT MIN(id) FROM $table " +
                        "GROUP BY local_uuid)"
                ).use { cursor ->
                    while (cursor.moveToNext()) ids += cursor.getLong(0)
                }
                for (id in ids) {
                    db.execSQL(
                        "UPDATE $table SET local_uuid = ? WHERE id = ?",
                        arrayOf<Any>(java.util.UUID.randomUUID().toString(), id)
                    )
                }
            }

            // ── 2) أعمدة رفقاء *_uuid الجديدة + فهارس الحل ──
            val companionColumns = listOf(
                Triple("expenses", "cash_transaction_uuid", "idx_expenses_cash_transaction_uuid"),
                Triple("cash_transactions", "reference_uuid", "idx_cash_trans_reference_uuid"),
                Triple("cash_transactions", "register_uuid", "idx_cash_trans_register_uuid"),
                Triple("cash_transactions", "created_by_uuid", "idx_cash_trans_created_by_uuid"),
                Triple("payments", "received_by_user_uuid", "idx_payments_received_by_user_uuid"),
                Triple("payments", "cash_transaction_uuid", "idx_payments_cash_transaction_uuid"),
                Triple("inventory_transactions", "user_uuid", "idx_inv_tx_user_uuid")
            )
            for ((table, column, index) in companionColumns) {
                addColumnIfMissing(db, table, column, "TEXT")
                db.execSQL("CREATE INDEX IF NOT EXISTS $index ON $table($column)")
            }

            // ── 3) إعادة بناء جدولَي #23 لتوافق NOT NULL مع D1 ──
            db.execSQL(
                "CREATE TABLE `price_adjustments_new` (`id` INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL, " +
                    "`target_type` TEXT NOT NULL, `target_uuid` TEXT NOT NULL, `adjustment_type` TEXT NOT NULL, " +
                    "`previous_value` REAL NOT NULL, `new_value` REAL NOT NULL, `reason` TEXT, " +
                    "`effective_date` TEXT NOT NULL, `applied_by` TEXT NOT NULL, `hotel_day_key` TEXT NOT NULL, " +
                    "`adjustment_mode` TEXT NOT NULL, `booking_uuid` TEXT, `applied_at` INTEGER, " +
                    "`is_reversed` INTEGER NOT NULL, `reversed_at` TEXT, `reversed_by` TEXT, " +
                    "`local_uuid` TEXT NOT NULL, `server_id` INTEGER, `created_at` INTEGER NOT NULL, " +
                    "`updated_at` INTEGER NOT NULL, `deleted_at` INTEGER, `last_modified` INTEGER NOT NULL, " +
                    "`created_at_iso` TEXT, `updated_at_iso` TEXT, `deleted_at_iso` TEXT, " +
                    "`created_at_epoch` INTEGER NOT NULL, `last_modified_epoch` INTEGER NOT NULL, " +
                    "`version` INTEGER NOT NULL, `origin` TEXT NOT NULL, `vector_clock` TEXT NOT NULL, " +
                    "`device_id` TEXT NOT NULL, `sync_timestamp` INTEGER NOT NULL, `sync_origin` TEXT, " +
                    "`idempotency_key` TEXT)"
            )
            db.execSQL(
                "INSERT INTO price_adjustments_new (id, target_type, target_uuid, adjustment_type, " +
                    "previous_value, new_value, reason, effective_date, applied_by, hotel_day_key, " +
                    "adjustment_mode, booking_uuid, applied_at, is_reversed, reversed_at, reversed_by, " +
                    "local_uuid, server_id, created_at, updated_at, deleted_at, last_modified, " +
                    "created_at_iso, updated_at_iso, deleted_at_iso, created_at_epoch, last_modified_epoch, " +
                    "version, origin, vector_clock, device_id, sync_timestamp, sync_origin, idempotency_key) " +
                    "SELECT id, target_type, target_uuid, adjustment_type, previous_value, new_value, reason, " +
                    "effective_date, applied_by, COALESCE(hotel_day_key, ''), adjustment_mode, booking_uuid, " +
                    "applied_at, is_reversed, reversed_at, reversed_by, local_uuid, server_id, created_at, " +
                    "updated_at, deleted_at, last_modified, created_at_iso, updated_at_iso, deleted_at_iso, " +
                    "created_at_epoch, last_modified_epoch, version, origin, vector_clock, device_id, " +
                    "sync_timestamp, sync_origin, idempotency_key FROM price_adjustments"
            )
            db.execSQL("DROP TABLE price_adjustments")
            db.execSQL("ALTER TABLE price_adjustments_new RENAME TO price_adjustments")
            db.execSQL("CREATE INDEX IF NOT EXISTS idx_price_adj_target ON price_adjustments(target_type, target_uuid)")
            db.execSQL("CREATE INDEX IF NOT EXISTS idx_price_adj_day ON price_adjustments(hotel_day_key)")

            db.execSQL(
                "CREATE TABLE `booking_price_adjustments_new` (`id` INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL, " +
                    "`booking_local_uuid` TEXT NOT NULL, `booking_local_id` INTEGER, `room_number` TEXT, " +
                    "`amount` REAL NOT NULL, `effective_hotel_day` TEXT NOT NULL, `end_hotel_day` TEXT, " +
                    "`is_active` INTEGER NOT NULL, `reason` TEXT, `applied_by` TEXT, `cancelled_at` TEXT, " +
                    "`cancelled_by` TEXT, `booking_uuid` TEXT, `adjustment_type` INTEGER NOT NULL, " +
                    "`adjustment_mode` TEXT NOT NULL, `applied_at` INTEGER, `applied_date` TEXT, " +
                    "`hotel_day_key` TEXT, `local_uuid` TEXT NOT NULL, `server_id` INTEGER, " +
                    "`created_at` INTEGER NOT NULL, `updated_at` INTEGER NOT NULL, `deleted_at` INTEGER, " +
                    "`last_modified` INTEGER NOT NULL, `created_at_iso` TEXT, `updated_at_iso` TEXT, " +
                    "`deleted_at_iso` TEXT, `created_at_epoch` INTEGER NOT NULL, " +
                    "`last_modified_epoch` INTEGER NOT NULL, `version` INTEGER NOT NULL, " +
                    "`origin` TEXT NOT NULL, `vector_clock` TEXT NOT NULL, `device_id` TEXT NOT NULL, " +
                    "`sync_timestamp` INTEGER NOT NULL, `sync_origin` TEXT, `idempotency_key` TEXT)"
            )
            db.execSQL(
                "INSERT INTO booking_price_adjustments_new (id, booking_local_uuid, booking_local_id, " +
                    "room_number, amount, effective_hotel_day, end_hotel_day, is_active, reason, applied_by, " +
                    "cancelled_at, cancelled_by, booking_uuid, adjustment_type, adjustment_mode, applied_at, " +
                    "applied_date, hotel_day_key, local_uuid, server_id, created_at, updated_at, deleted_at, " +
                    "last_modified, created_at_iso, updated_at_iso, deleted_at_iso, created_at_epoch, " +
                    "last_modified_epoch, version, origin, vector_clock, device_id, sync_timestamp, " +
                    "sync_origin, idempotency_key) " +
                    "SELECT id, booking_local_uuid, booking_local_id, room_number, amount, effective_hotel_day, " +
                    "end_hotel_day, is_active, reason, applied_by, cancelled_at, cancelled_by, booking_uuid, " +
                    "COALESCE(adjustment_type, 0), COALESCE(adjustment_mode, 'per_night'), applied_at, " +
                    "applied_date, hotel_day_key, local_uuid, server_id, created_at, updated_at, deleted_at, " +
                    "last_modified, created_at_iso, updated_at_iso, deleted_at_iso, created_at_epoch, " +
                    "last_modified_epoch, version, origin, vector_clock, device_id, sync_timestamp, " +
                    "sync_origin, idempotency_key FROM booking_price_adjustments"
            )
            db.execSQL("DROP TABLE booking_price_adjustments")
            db.execSQL("ALTER TABLE booking_price_adjustments_new RENAME TO booking_price_adjustments")
            db.execSQL("CREATE INDEX IF NOT EXISTS idx_booking_price_adj_booking ON booking_price_adjustments(booking_local_uuid, is_active)")
            db.execSQL("CREATE INDEX IF NOT EXISTS idx_booking_price_adj_dates ON booking_price_adjustments(effective_hotel_day, end_hotel_day)")

            // ── 4) backfill الرفقاء من FK الرقمي المحلي الموثوق ──
            // (table, uuidColumn, numericColumn, targetTable) — يُملأ الفارغ
            // فقط، وحيث الهدف موجود محلياً وUUIDه غير فارغ بعد خطوة 1.
            val backfills = listOf(
                arrayOf("expenses", "cash_transaction_uuid", "cash_transaction_id", "cash_transactions"),
                arrayOf("cash_transactions", "created_by_uuid", "created_by", "app_users"),
                arrayOf("payments", "received_by_user_uuid", "received_by_user_id", "app_users"),
                arrayOf("payments", "cash_transaction_uuid", "cash_transaction_local_id", "cash_transactions"),
                arrayOf("inventory_transactions", "user_uuid", "user_id", "app_users"),
                arrayOf("inventory_transactions", "item_local_uuid", "item_id", "inventory_items"),
                arrayOf("salary_withdrawals", "expense_uuid", "expense_id", "expenses"),
                arrayOf("salary_withdrawals", "employee_uuid", "employee_id", "employees"),
                arrayOf("salary_cycles", "employee_uuid", "employee_id", "employees"),
                arrayOf("salary_payments", "cycle_uuid", "cycle_id", "salary_cycles"),
                arrayOf("salary_carry_over_logs", "employee_uuid", "employee_id", "employees"),
                arrayOf("payment_voids", "original_payment_uuid", "original_payment_id", "payments"),
                arrayOf("booking_nights", "booking_uuid_cache", "booking_local_id", "bookings"),
                arrayOf("booking_notes", "booking_uuid_cache", "booking_id", "bookings"),
                arrayOf("debts", "booking_uuid_cache", "booking_local_id", "bookings"),
                arrayOf("payments", "booking_uuid_cache", "booking_local_id", "bookings"),
                arrayOf("booking_price_adjustments", "booking_uuid", "booking_local_id", "bookings")
            )
            // حلقات Kotlin بوسائط مربوطة بدل UPDATE مترابط باستعلام
            // فرعي: مستقلة عن محرك SQLite (جهاز/Robolectric LEGACY)
            // وآمنة على minSdk 26 بلا UPDATE...FROM.
            fun uuidById(target: String, uuidColumn: String = "local_uuid"): Map<Long, String> {
                val out = mutableMapOf<Long, String>()
                db.query(
                    "SELECT id, $uuidColumn FROM $target " +
                        "WHERE $uuidColumn IS NOT NULL AND TRIM($uuidColumn) <> ''"
                ).use { c -> while (c.moveToNext()) out[c.getLong(0)] = c.getString(1) }
                return out
            }
            fun fillCompanion(
                table: String, uuidColumn: String, numericColumn: String,
                values: Map<Long, String>, extraWhere: String = ""
            ) {
                for ((id, uuid) in values) {
                    db.execSQL(
                        "UPDATE $table SET $uuidColumn = ? WHERE $numericColumn = ? " +
                            "AND ($uuidColumn IS NULL OR TRIM($uuidColumn) = '')$extraWhere",
                        arrayOf<Any>(uuid, id)
                    )
                }
            }
            for ((table, uuidColumn, numericColumn, target) in backfills) {
                fillCompanion(table, uuidColumn, numericColumn, uuidById(target))
            }
            // expenses.related_id هو رقم الموظف ورفيقه employee_uuid القائم —
            // بلا إحياء ربط فُصل صراحةً (employee_link_cleared).
            fillCompanion(
                "expenses", "employee_uuid", "related_id", uuidById("employees"),
                extraWhere = " AND employee_link_cleared = 0"
            )
            // salary_payments بلا رقم موظف — يُشتق من دورته بعد تعبئتها أعلاه.
            fillCompanion(
                "salary_payments", "employee_uuid", "cycle_id",
                uuidById("salary_cycles", "employee_uuid")
            )
            // روابط متعددة الأشكال: (النوع، الرقمي) → reference_uuid/entity_uuid
            // لأنواع معروفة حصراً؛ النوع غير المعروف يبقى NULL (احتياطي محلي).
            val polymorphicTargets = listOf(
                "payments" to "payments", "payment" to "payments",
                "expenses" to "expenses", "expense" to "expenses",
                "bookings" to "bookings", "booking" to "bookings",
                "debts" to "debts", "debt" to "debts",
                "salary_withdrawals" to "salary_withdrawals",
                "salary_withdrawal" to "salary_withdrawals",
                "cash_transactions" to "cash_transactions",
                "cash_transaction" to "cash_transactions",
                "rooms" to "rooms", "room" to "rooms",
                "employees" to "employees", "employee" to "employees",
                "booking_nights" to "booking_nights", "booking_night" to "booking_nights",
                "inventory_items" to "inventory_items", "inventory_item" to "inventory_items",
                "blacklist" to "blacklist_entries", "blacklist_entries" to "blacklist_entries"
            )
            for ((type, target) in polymorphicTargets) {
                val values = uuidById(target)
                fillCompanion(
                    "cash_transactions", "reference_uuid", "reference_id", values,
                    extraWhere = " AND reference_type = '$type'"
                )
                fillCompanion(
                    "audit_logs", "entity_uuid", "entity_id", values,
                    extraWhere = " AND entity_type = '$type'"
                )
            }

            // ── 5) الفهارس الفريدة على local_uuid ──
            for (table in uniqueUuidTables) {
                db.execSQL(
                    "CREATE UNIQUE INDEX IF NOT EXISTS index_${table}_local_uuid " +
                        "ON $table(local_uuid)"
                )
            }
        }
    }

    /** اسم فهرس القيد الطبيعي لليلة — نفس اسم فهرس D1 في ترحيل 0019. */
    const val BOOKING_NIGHT_UNIQUE_INDEX = "idx_booking_nights_booking_uuid_day"

    /**
     * إنشاء الفهرس جزئياً: حيّ + مفتاحا UUID/يوم غير فارغين حرفياً.
     * الصفوف المدفونة أو بلا مفتاح تبقى خارج القيد بلا فقد — قبر + حي
     * لنفس (حجز، يوم) مسموح كما في D1، وصف قديم بلا ذاكرة لا يُحذف
     * ولا يمنع غيره. الفرق الوحيد عن D1 0019: استبعاد hotel_day_key
     * الفارغ أيضاً (عمود NOT NULL قد يحمل '' محلياً) حتى لا تصطدم
     * صفوف قديمة بلا يوم صالح.
     *
     * بلا دوال في WHERE: SQLite يمنعها في الفهرس الجزئي
     * ("functions prohibited in partial index WHERE clauses") — صيغة
     * TRIM السابقة فشلت عند كل فتح قاعدة. لذلك القيم البيضاء الصرفة
     * (' ' مثلاً) داخلة في القيد لا خارجه، مطابقةً لدلالة D1 0019 في
     * الذاكرة: مكرر حي بنفس القيمة البيضاء حرفياً يُرفض/يُدمج في
     * dedupe الترحيل، ولا تطبيع عند الكتابة يلزم لأن المطابقة حرفية
     * أصلاً في كل مسارات البحث/المزامنة.
     */
    private const val CREATE_BOOKING_NIGHT_PARTIAL_INDEX =
        "CREATE UNIQUE INDEX IF NOT EXISTS $BOOKING_NIGHT_UNIQUE_INDEX " +
            "ON booking_nights(booking_uuid_cache, hotel_day_key) " +
            "WHERE deleted_at IS NULL " +
            "AND booking_uuid_cache IS NOT NULL AND booking_uuid_cache <> '' " +
            "AND hotel_day_key <> ''"

    /** صف ليلة حية مرشح لـdedupe ترحيل 81→82. */
    private data class LiveNightRow(
        val localUuid: String,
        val cache: String,
        val day: String,
        val updatedAt: Long,
        val version: Int
    )

    /**
     * 81 → 82: القيد الفريد (booking, hotel_day_key) محلياً — نظير
     * فهرس D1 الجزئي الذي أنشأه ترحيل 0019 أصلاً على
     * (booking_uuid_cache, hotel_day_key) مع dedupe، فلا ترحيل D1
     * جديد. ترتيب النشر الإلزامي: 0019 على D1 أولاً، ثم Worker، ثم
     * Android بهذا الترحيل (عميل أقدم بلا القيد قد يدفع مكرراً حياً
     * يرفضه D1 بعد 0019؛ وAndroid الجديد قبل 0019 يمنع المكرر
     * محلياً لكن الخادم بلا قيد بعد).
     *
     * الخطوات:
     *  1) backfill ذاكرة UUID الفارغة من bookings عبر booking_local_id
     *     المحلي الموثوق (كل الصفوف، حية ومدفونة — اكتمال هوية).
     *  2) dedupe الحي المكرر (نفس الذاكرة+اليوم، مفاتيح غير فارغة):
     *     يبقى الأحدث بقاعدة D1 0019 الحتمية نفسها — updated_at ثم
     *     version ثم local_uuid، بلا id في القرار — والزائد حذف ناعم
     *     بطابع فوق كل updated_at القائم (مطبَّعاً للثواني) كي يفوز
     *     tombstone على النسخة الحية عند أي مقارنة LWW لاحقة. لا حذف
     *     صلب ولا فقد: الصف باقٍ قابلاً للفحص/الإحياء. بلا outbox من
     *     الترحيل: نظير dedupe الخادمي في 0019 يطابق القاعدة نفسها
     *     فيُدفن الزائد على D1 أيضاً، وكل جهاز يرحّل يصل للنتيجة ذاتها.
     *  3) إنشاء الفهرس الجزئي.
     *
     * صفوف بلا مفتاح (ذاكرة لم تُردم لأن الحجز غائب محلياً، أو يوم
     * فارغ) تبقى خارج القيد كما هي — لا تخمين ولا فقد.
     *
     * fail-closed: بلا fallback تدميري؛ تعارض غير متوقع يُفشل الترحيل
     * ويبقى الملف على 81. حلقات Kotlin بوسائط مربوطة بدل
     * UPDATE...FROM/ROW_NUMBER: محرك SQLite على minSdk 26 أقدم من
     * دوال النوافذ (نفس قيد MIGRATION_80_81).
     */
    val MIGRATION_81_82 = object : Migration(81, 82) {
        override fun migrate(db: SupportSQLiteDatabase) {
            // ── 1) backfill booking_uuid_cache من الحجز الأب ──
            val bookingUuidById = mutableMapOf<Long, String>()
            db.query(
                "SELECT id, local_uuid FROM bookings " +
                    "WHERE local_uuid IS NOT NULL AND TRIM(local_uuid) <> ''"
            ).use { c -> while (c.moveToNext()) bookingUuidById[c.getLong(0)] = c.getString(1) }
            for ((bookingId, uuid) in bookingUuidById) {
                db.execSQL(
                    "UPDATE booking_nights SET booking_uuid_cache = ? " +
                        "WHERE booking_local_id = ? " +
                        "AND (booking_uuid_cache IS NULL OR TRIM(booking_uuid_cache) = '')",
                    arrayOf<Any>(uuid, bookingId)
                )
            }

            // ── 2) dedupe الحي المكرر قبل فرض الفهرس ──
            val live = mutableListOf<LiveNightRow>()
            db.query(
                "SELECT local_uuid, booking_uuid_cache, hotel_day_key, updated_at, version " +
                    // نفس predicate الفهرس حرفياً (بلا TRIM): البيضاء
                    // الصرفة داخلة في القيد فيجب أن تدخل dedupe أيضاً
                    // وإلا فشل إنشاء الفهرس على مكررها.
                    "FROM booking_nights WHERE deleted_at IS NULL " +
                    "AND booking_uuid_cache IS NOT NULL AND booking_uuid_cache <> '' " +
                    "AND hotel_day_key <> ''"
            ).use { c ->
                while (c.moveToNext()) {
                    live += LiveNightRow(
                        localUuid = c.getString(0),
                        cache = c.getString(1),
                        day = c.getString(2),
                        updatedAt = c.getLong(3),
                        version = c.getInt(4)
                    )
                }
            }
            val losers = live.groupBy { it.cache to it.day }.values
                .filter { it.size > 1 }
                .flatMap { group ->
                    // الفائز أولاً: updated_at DESC, version DESC, local_uuid ASC.
                    group.sortedWith(
                        compareByDescending<LiveNightRow> { it.updatedAt }
                            .thenByDescending { it.version }
                            .thenBy { it.localUuid }
                    ).drop(1)
                }
                .sortedBy { it.localUuid }
            if (losers.isNotEmpty()) {
                // طابع فوق أحدث updated_at (مطبَّعاً من ميلي لثوانٍ بنفس
                // عتبة SyncEpochs) وفوق الآن — نظير sync_clock في D1.
                var maxUpdated = 0L
                db.query(
                    "SELECT COALESCE(MAX(CASE WHEN updated_at > 100000000000 " +
                        "THEN updated_at / 1000 ELSE updated_at END), 0) FROM booking_nights"
                ).use { c -> if (c.moveToFirst()) maxUpdated = c.getLong(0) }
                val base = maxOf(System.currentTimeMillis() / 1000L, maxUpdated)
                losers.forEachIndexed { index, loser ->
                    val stamp = base + index + 1
                    val stampIso = java.time.Instant.ofEpochSecond(stamp).toString()
                    db.execSQL(
                        "UPDATE booking_nights SET deleted_at = ?, deleted_at_iso = ?, " +
                            "updated_at = ?, updated_at_iso = ?, last_modified = ?, " +
                            "last_modified_epoch = ?, version = version + 1 " +
                            "WHERE local_uuid = ? AND deleted_at IS NULL",
                        arrayOf<Any>(
                            stamp, stampIso, stamp, stampIso, stamp, stamp, loser.localUuid
                        )
                    )
                }
            }

            // ── 3) الفهرس الفريد الجزئي ──
            db.execSQL(CREATE_BOOKING_NIGHT_PARTIAL_INDEX)
        }
    }

    /**
     * sync_origin للجداول الستة التي كانت تسقطه عند السحب
     * (app_users/custom_list_items/devices/hotel_day_ledger/
     * inventory_items/inventory_transactions) — بقية الكيانات
     * تحمله منذ ترحيل سابق. إضافي بحت، بلا إعادة كتابة صف.
     */
    val MIGRATION_82_83 = object : Migration(82, 83) {
        override fun migrate(db: SupportSQLiteDatabase) {
            listOf(
                "app_users", "custom_list_items", "devices",
                "hotel_day_ledger", "inventory_items", "inventory_transactions"
            ).forEach { table ->
                addColumnIfMissing(db, table, "sync_origin", "TEXT")
            }
        }
    }

    /**
     * إخفاء تاريخي بلا حذف: عمود `hidden_at` على sync_conflicts،
     * وإخفاء صفوف `dropped_fields:__upload_booking_totals` بالضبط
     * (علامة تحكم داخلية سافرت مع الليالي قبل إصلاح تجريد
     * PushWireContract فأسقطها Worker — ضجيج لا فقدان بيانات).
     * أي صف يحمل حقلاً مجهولاً مرافقاً يبقى ظاهراً، وصفوف
     * `adoption_failed:merged` لا تُخفى هنا إطلاقاً — إخفاؤها
     * مشروط بتحقق لاحق (SyncConflictsDao.hideAdoptionFailedMerged).
     */
    val MIGRATION_83_84 = object : Migration(83, 84) {
        override fun migrate(db: SupportSQLiteDatabase) {
            addColumnIfMissing(db, "sync_conflicts", "hidden_at", "INTEGER")
            db.execSQL(
                "UPDATE sync_conflicts SET hidden_at = ${System.currentTimeMillis()} " +
                    "WHERE hidden_at IS NULL " +
                    "AND resolution = 'dropped_fields:__upload_booking_totals'"
            )
        }
    }

    /**
     * ✅ 84→85 (مراجعة UUID والمزامنة 2026-12-30 — S14): فهرس
     * ancestor_cache(entity, localUuid). استعلامات الهوية في
     * AncestorCacheDao كانت تمسح الجدول كاملاً. الفهرس فقط — لا عمود ولا
     * صف يُمسّ؛ الاسم هو ما يتوقعه Room من `@Index` ليتحقق المخطط عند
     * الفتح. IF NOT EXISTS: آمن على قاعدة أنشأت الفهرس خارجه.
     */
    val MIGRATION_84_85 = object : Migration(84, 85) {
        override fun migrate(db: SupportSQLiteDatabase) {
            db.execSQL(
                "CREATE INDEX IF NOT EXISTS `index_ancestor_cache_entity_localUuid` " +
                    "ON `ancestor_cache` (`entity`, `localUuid`)"
            )
        }
    }

    /** اسم فهرس Room الافتراضي لفريد `bookings.local_uuid`. */
    const val BOOKINGS_LOCAL_UUID_INDEX = "index_bookings_local_uuid"

    /**
     * فريد جزئي على هوية الحجز: الصفوف الإرثية بـ`local_uuid = ''`
     * خارج القيد (أكثر من صف فارغ مسموح) والهوية الحقيقية فريدة.
     * بلا دوال في WHERE كفهرس الليالي (قيد SQLite الجزئي).
     */
    private const val CREATE_BOOKINGS_LOCAL_UUID_PARTIAL_INDEX =
        "CREATE UNIQUE INDEX IF NOT EXISTS $BOOKINGS_LOCAL_UUID_INDEX " +
            "ON bookings(local_uuid) WHERE local_uuid <> ''"

    /**
     * يستبدل الفهارس غير الجزئية التي ينشئها Room من `@Index`
     * (لا دعم WHERE في Room 2.6.1) بجزئية: فهرس الليالي المطابق
     * لـD1/MIGRATION_81_82، وفهرس `index_bookings_local_uuid`
     * بفريد جزئي `WHERE local_uuid <> ''` — بلا رفع نسخة قاعدة
     * ولا تغيير schema JSON (الاسم/unique/العمود كما يتوقعها Room).
     *
     *  • تثبيت جديد: onCreate بعد إنشاء الجداول — الجدول فارغ فالاستبدال
     *    آمن، وبدونه يكون القيد أشد من الإنتاج المرحَّل (قبر+حي أو
     *    مفاتيح فارغة مكررة تُرفض).
     *  • onOpen: إن وُجد الفهرس جزئياً (قاعدة مرحَّلة) لا يُمس؛ وإن وُجد
     *    غير جزئي (قاعدة أُنشئت بلا هذا الـcallback) يُستبدل — الصفوف
     *    القائمة اجتازت الأشد أصلاً فالجزئي الأوسع ينجح حتماً. غياب
     *    الفهرس كلياً يُنشئه جزئياً ويفشل مغلقاً إن وُجد مكرر حي.
     *
     * تحقق مخطط Room لا يرفض الجزئي: TableInfo.Index يقارن
     * الاسم/unique/الأعمدة فقط، وقراءة الفهارس (PRAGMA index_list)
     * تتجاهل عمود partial — فلا حقل WHERE في المقارنة أصلاً.
     * كل بنّاء AppDatabase (إنتاج واختبارات) يجب أن يسجّل هذا
     * الـcallback حتى لا تختلف دلالة القيد بين المسارات.
     */
    val BOOKING_NIGHT_PARTIAL_INDEX_CALLBACK = object : RoomDatabase.Callback() {
        override fun onCreate(db: SupportSQLiteDatabase) = ensurePartialIndexes(db)

        override fun onOpen(db: SupportSQLiteDatabase) = ensurePartialIndexes(db)

        private fun ensurePartialIndexes(db: SupportSQLiteDatabase) {
            ensurePartialIndex(
                db, BOOKING_NIGHT_UNIQUE_INDEX, CREATE_BOOKING_NIGHT_PARTIAL_INDEX
            )
            ensurePartialIndex(
                db, BOOKINGS_LOCAL_UUID_INDEX,
                CREATE_BOOKINGS_LOCAL_UUID_PARTIAL_INDEX
            )
        }

        private fun ensurePartialIndex(
            db: SupportSQLiteDatabase,
            indexName: String,
            createSql: String
        ) {
            var existingSql: String? = null
            db.query(
                "SELECT sql FROM sqlite_master WHERE type = 'index' AND name = ?",
                arrayOf<Any>(indexName)
            ).use { c -> if (c.moveToFirst() && !c.isNull(0)) existingSql = c.getString(0) }
            // الجزئي الصحيح يُترك؛ غير الجزئي أو صيغة TRIM القديمة
            // (مرفوضة من SQLite أصلاً فلا توجد في قاعدة سليمة، احتياطاً)
            // يُستبدل.
            val sql = existingSql
            if (sql != null && sql.contains("WHERE", ignoreCase = true) &&
                !sql.contains("TRIM(", ignoreCase = true)
            ) return
            db.execSQL("DROP INDEX IF EXISTS $indexName")
            db.execSQL(createSql)
        }
    }

    @Provides
    @Singleton
    fun provideDatabase(@ApplicationContext context: Context): AppDatabase {
        return Room.databaseBuilder(
            context.applicationContext,
            AppDatabase::class.java,
            AppDatabase.DATABASE_NAME
        )
            .addMigrations(MIGRATION_70_71, MIGRATION_71_72, MIGRATION_72_73, MIGRATION_73_74, MIGRATION_74_75, MIGRATION_75_76, MIGRATION_76_77, MIGRATION_77_78, MIGRATION_78_79, MIGRATION_79_80, MIGRATION_80_81, MIGRATION_81_82, MIGRATION_82_83, MIGRATION_83_84, MIGRATION_84_85)
            .addCallback(BOOKING_NIGHT_PARTIAL_INDEX_CALLBACK)
            // Unknown historical versions fail closed; never erase financial data/Outbox.
            .build()
    }

    @Provides
    @Singleton
    fun provideRoomsDao(db: AppDatabase) = db.roomsDao()

    @Provides
    @Singleton
    fun provideBookingsDao(db: AppDatabase) = db.bookingsDao()

    @Provides
    @Singleton
    fun providePaymentsDao(db: AppDatabase) = db.paymentsDao()

    @Provides
    @Singleton
    fun provideEmployeesDao(db: AppDatabase) = db.employeesDao()

    @Provides
    @Singleton
    fun provideExpensesDao(db: AppDatabase) = db.expensesDao()

    @Provides
    @Singleton
    fun provideDebtsDao(db: AppDatabase) = db.debtsDao()

    @Provides
    @Singleton
    fun provideBookingNotesDao(db: AppDatabase) = db.bookingNotesDao()

    @Provides
    @Singleton
    fun provideShiftNotesDao(db: AppDatabase) = db.shiftNotesDao()

    @Provides
    @Singleton
    fun provideOutboxDao(db: AppDatabase) = db.outboxDao()

    @Provides
    @Singleton
    fun provideInventoryDao(db: AppDatabase) = db.inventoryDao()

    @Provides
    @Singleton
    fun provideSalaryWithdrawalsDao(db: AppDatabase) = db.salaryWithdrawalsDao()

    @Provides
    @Singleton
    fun provideBookingNightsDao(db: AppDatabase) = db.bookingNightsDao()

    @Provides
    @Singleton
    fun provideHotelDayLedgerDao(db: AppDatabase) = db.hotelDayLedgerDao()

    @Provides
    @Singleton
    fun providePriceAdjustmentsDao(db: AppDatabase) = db.priceAdjustmentsDao()

    @Provides
    @Singleton
    fun provideBookingPriceAdjustmentsDao(db: AppDatabase) = db.bookingPriceAdjustmentsDao()

    @Provides
    @Singleton
    fun providePaymentVoidsDao(db: AppDatabase) = db.paymentVoidsDao()

    @Provides
    @Singleton
    fun provideGuestInfosDao(db: AppDatabase) = db.guestInfosDao()

    @Provides
    @Singleton
    fun provideSalaryCyclesDao(db: AppDatabase) = db.salaryCyclesDao()

    @Provides
    @Singleton
    fun provideSalaryPaymentsDao(db: AppDatabase) = db.salaryPaymentsDao()

    @Provides
    @Singleton
    fun provideSalaryCarryOverLogsDao(db: AppDatabase) = db.salaryCarryOverLogsDao()

    @Provides
    @Singleton
    fun provideBlacklistEntriesDao(db: AppDatabase) = db.blacklistEntriesDao()

    @Provides
    @Singleton
    fun provideAuditLogsDao(db: AppDatabase) = db.auditLogsDao()

    @Provides
    @Singleton
    fun provideCashTransactionsDao(db: AppDatabase) = db.cashTransactionsDao()

    @Provides
    @Singleton
    fun provideAutoFixRunsDao(db: AppDatabase) = db.autoFixRunsDao()

    @Provides
    @Singleton
    fun provideIntegrityViolationsDao(db: AppDatabase) = db.integrityViolationsDao()

    @Provides
    @Singleton
    fun provideAppSessionsDao(db: AppDatabase) = db.appSessionsDao()

    @Provides
    @Singleton
    fun provideRestoreFixLogDao(db: AppDatabase) = db.restoreFixLogDao()

    @Provides
    @Singleton
    fun provideSyncQueueDao(db: AppDatabase) = db.syncQueueDao()

    @Provides
    @Singleton
    fun provideSyncLogDao(db: AppDatabase) = db.syncLogDao()

    @Provides
    @Singleton
    fun provideSyncConflictsDao(db: AppDatabase) = db.syncConflictsDao()

    @Provides
    @Singleton
    fun provideAncestorCacheDao(db: AppDatabase) = db.ancestorCacheDao()

    @Provides
    @Singleton
    fun provideSyncRemoteMetaDao(db: AppDatabase) = db.syncRemoteMetaDao()

    @Provides
    @Singleton
    fun provideAppUsersDao(db: AppDatabase) = db.appUsersDao()

    @Provides
    @Singleton
    fun provideDevicesDao(db: AppDatabase) = db.devicesDao()

    @Provides
    @Singleton
    fun provideCustomListsDao(db: AppDatabase) = db.customListsDao()
}
