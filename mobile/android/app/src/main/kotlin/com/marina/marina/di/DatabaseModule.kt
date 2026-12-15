package com.marina.marina.di

import android.content.Context
import androidx.room.Room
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

    /** Add stable UUID references for salary-payment cycles and carry-over employees. */
    val MIGRATION_70_71 = object : Migration(70, 71) {
        override fun migrate(db: SupportSQLiteDatabase) {
            db.execSQL("ALTER TABLE salary_payments ADD COLUMN cycle_uuid TEXT")
            db.execSQL("ALTER TABLE salary_carry_over_logs ADD COLUMN employee_uuid TEXT")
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
            db.execSQL("ALTER TABLE salary_withdrawals ADD COLUMN expense_uuid TEXT")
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
            db.execSQL("ALTER TABLE expenses ADD COLUMN expense_kind TEXT")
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
            db.execSQL("ALTER TABLE expenses ADD COLUMN employee_link_cleared INTEGER NOT NULL DEFAULT 0")
            db.execSQL("ALTER TABLE salary_withdrawals ADD COLUMN expense_id INTEGER")
            db.execSQL("ALTER TABLE inventory_items ADD COLUMN is_active INTEGER NOT NULL DEFAULT 1")
            db.execSQL("ALTER TABLE inventory_transactions ADD COLUMN item_local_uuid TEXT")
            db.execSQL("ALTER TABLE inventory_transactions ADD COLUMN user_id INTEGER")
            db.execSQL("ALTER TABLE inventory_transactions ADD COLUMN user_name TEXT")
            db.execSQL("ALTER TABLE blacklist_entries ADD COLUMN added_by TEXT")
            db.execSQL("ALTER TABLE blacklist_entries ADD COLUMN added_date TEXT")
            // حجر السحب: عدّاد المحاولات وعمر أول عزل — يقودان الشفاء الدوري
            // وإخلاء السقف الأقدم-أولاً (نظير Dart pull_quarantine).
            db.execSQL("ALTER TABLE sync_quarantine ADD COLUMN attempts INTEGER NOT NULL DEFAULT 1")
            db.execSQL("ALTER TABLE sync_quarantine ADD COLUMN firstSeen INTEGER NOT NULL DEFAULT 0")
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
            db.execSQL("ALTER TABLE expenses ADD COLUMN withdrawal_uuid TEXT")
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
            db.execSQL(
                "ALTER TABLE booking_notes ADD COLUMN booking_uuid_cache TEXT"
            )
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
                db.execSQL("ALTER TABLE $table ADD COLUMN sync_origin TEXT")
            }
            db.execSQL("ALTER TABLE guest_infos ADD COLUMN entry_date TEXT")
            db.execSQL("ALTER TABLE payments ADD COLUMN deleted_by_device TEXT")
            db.execSQL("ALTER TABLE payments ADD COLUMN deleted_by_name TEXT")
            db.execSQL("ALTER TABLE salary_withdrawals ADD COLUMN recorder_name TEXT")
            db.execSQL("ALTER TABLE audit_logs ADD COLUMN action TEXT")
            // Backfill توافقي — مطابق لهجرة D1 0018 (operation_type → action).
            db.execSQL(
                "UPDATE audit_logs SET action = operation_type " +
                    "WHERE action IS NULL AND operation_type IS NOT NULL AND operation_type != ''"
            )
            db.execSQL("ALTER TABLE booking_price_adjustments ADD COLUMN applied_date TEXT")
            db.execSQL("ALTER TABLE booking_price_adjustments ADD COLUMN hotel_day_key TEXT")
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
     *    الخادم — وكل مكرر لاحق أو فارغ يأخذ هوية إصلاح فريدة
     *    `repair:<table>:<id>` فيُزامَن كصف جديد بدل أن يُبتلع صامتاً عند
     *    الدفع (سلوك الخادم السابق مع التكرار). محتوى الصفوف لا يُمس.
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
                db.execSQL(
                    "UPDATE $table SET local_uuid = 'repair:$table:' || id " +
                        "WHERE TRIM(local_uuid) = '' " +
                        "OR id NOT IN (SELECT MIN(id) FROM $table GROUP BY local_uuid)"
                )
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
                db.execSQL("ALTER TABLE $table ADD COLUMN $column TEXT")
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
            for ((table, uuidColumn, numericColumn, target) in backfills) {
                db.execSQL(
                    "UPDATE $table SET $uuidColumn = " +
                        "(SELECT local_uuid FROM $target WHERE $target.id = $table.$numericColumn) " +
                        "WHERE ($uuidColumn IS NULL OR TRIM($uuidColumn) = '') " +
                        "AND $numericColumn IS NOT NULL " +
                        "AND EXISTS (SELECT 1 FROM $target WHERE $target.id = $table.$numericColumn " +
                        "AND TRIM($target.local_uuid) <> '')"
                )
            }
            // expenses.related_id هو رقم الموظف ورفيقه employee_uuid القائم —
            // بلا إحياء ربط فُصل صراحةً (employee_link_cleared).
            db.execSQL(
                "UPDATE expenses SET employee_uuid = " +
                    "(SELECT local_uuid FROM employees WHERE employees.id = expenses.related_id) " +
                    "WHERE (employee_uuid IS NULL OR TRIM(employee_uuid) = '') " +
                    "AND related_id IS NOT NULL AND employee_link_cleared = 0 " +
                    "AND EXISTS (SELECT 1 FROM employees WHERE employees.id = expenses.related_id " +
                    "AND TRIM(employees.local_uuid) <> '')"
            )
            // salary_payments بلا رقم موظف — يُشتق من دورته بعد تعبئتها أعلاه.
            db.execSQL(
                "UPDATE salary_payments SET employee_uuid = " +
                    "(SELECT employee_uuid FROM salary_cycles WHERE salary_cycles.id = salary_payments.cycle_id) " +
                    "WHERE (employee_uuid IS NULL OR TRIM(employee_uuid) = '') " +
                    "AND EXISTS (SELECT 1 FROM salary_cycles WHERE salary_cycles.id = salary_payments.cycle_id " +
                    "AND salary_cycles.employee_uuid IS NOT NULL AND TRIM(salary_cycles.employee_uuid) <> '')"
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
                db.execSQL(
                    "UPDATE cash_transactions SET reference_uuid = " +
                        "(SELECT local_uuid FROM $target WHERE $target.id = cash_transactions.reference_id) " +
                        "WHERE (reference_uuid IS NULL OR TRIM(reference_uuid) = '') " +
                        "AND reference_type = '$type' AND reference_id IS NOT NULL " +
                        "AND EXISTS (SELECT 1 FROM $target WHERE $target.id = cash_transactions.reference_id " +
                        "AND TRIM($target.local_uuid) <> '')"
                )
                db.execSQL(
                    "UPDATE audit_logs SET entity_uuid = " +
                        "(SELECT local_uuid FROM $target WHERE $target.id = audit_logs.entity_id) " +
                        "WHERE TRIM(entity_uuid) = '' " +
                        "AND entity_type = '$type' AND entity_id IS NOT NULL " +
                        "AND EXISTS (SELECT 1 FROM $target WHERE $target.id = audit_logs.entity_id " +
                        "AND TRIM($target.local_uuid) <> '')"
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

    @Provides
    @Singleton
    fun provideDatabase(@ApplicationContext context: Context): AppDatabase {
        return Room.databaseBuilder(
            context.applicationContext,
            AppDatabase::class.java,
            AppDatabase.DATABASE_NAME
        )
            .addMigrations(MIGRATION_70_71, MIGRATION_71_72, MIGRATION_72_73, MIGRATION_73_74, MIGRATION_74_75, MIGRATION_75_76, MIGRATION_76_77, MIGRATION_77_78, MIGRATION_78_79, MIGRATION_79_80, MIGRATION_80_81)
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
