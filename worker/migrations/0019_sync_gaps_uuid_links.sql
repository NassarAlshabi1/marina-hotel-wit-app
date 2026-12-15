-- ═══════════════════════════════════════════════════════════════
--  0019 — إغلاق فجوات المزامنة (Worker/D1) + ربط الجداول بالـUUID
--  (2026-12-13/15) — البنود: #1 #6 #8 #9(كود) #10(كود) #14 #16(كود)
--  #18 #20 #21(كود) #22 #23 #24 + applied_at بالثواني
--
--  مبدأ المالك الحاكم: «يجب أن لا يتم الاعتماد على id» — الـid الرقمي
--  مفتاح داخلي محلي فقط؛ هوية المزامنة وربط الجداول والقيود الفريدة
--  وإزالة التكرار بالـlocal_uuid ورفقاء *_uuid حصراً. server_id ظل
--  تشخيصي لا يدخل أي قرار. لذلك:
--    * قيدا booking_nights/salary_cycles ينتقلان من الرقم المحلي
--      إلى مفتاح UUID طبيعي (فهرس فريد جزئي على الصفوف الحية ذات
--      UUID؛ صفوف قديمة بلا UUID تبقى غير مقيدة حتى يعيد العميل
--      دفعها بالرفيق — لا تخمين رقمي).
--    * رفقاء *_uuid جدد لروابط بند 14 (توافق رجعي: أعمدة قابلة
--      للـNULL، الأعمدة الرقمية تبقى ظلالاً لا تُقرأ قرارياً).
--    * الردم (backfill) من سلاسل UUID قائمة فقط — لا ربط رقمي.
--
--  ترتيب النشر الإلزامي: طبّق هذا الترحيل على D1 الحي قبل نشر
--  الـWorker الجديد (custom_list_items يدخل ENTITY_TABLES؛ سحب قبل
--  الترحيل يبلّغ خطأ الجدول ولا يتقدم مؤشر العميل حتى يُطبَّق).
--
--  ⚠️ القسم الأخير (§9) وحده قد يفشل بـ"duplicate column" على D1
--  الحي لأن sync_timestamp/sync_origin موجودان فيه أصلاً في
--  blacklist/price_adjustments (تدقيق 0018) بينما لا ترحيل ينشئهما
--  لقاعدة تُبنى بالترحيلات فقط. قبل التشغيل افحص:
--    PRAGMA table_info(blacklist); PRAGMA table_info(price_adjustments);
--  إن وُجدت الأعمدة الأربعة، احذف §9 من نسخة التنفيذ قبل التشغيل
--  (بعض منفّذي D1 يلفّون الملف بمعاملة واحدة فيرتدّ الترحيل كله
--  عند أول خطأ) — الحالة المطلوبة متحققة أصلاً عندها.
--
--  التشغيل: npm run db:migrate:sync-gaps:remote  (على D1 الحي)
--           npm run db:migrate:sync-gaps         (محلياً)
--
--  التحقق بعد التطبيق:
--    SELECT name FROM sqlite_master WHERE type='table'
--      AND name='custom_list_items';                       -- 1 صف
--    SELECT sql FROM sqlite_master WHERE name IN
--      ('idx_booking_nights_booking_uuid_day',
--       'idx_salary_cycles_employee_uuid_cycle');          -- فهرسان
--    SELECT COUNT(*) FROM booking_nights WHERE deleted_at IS NULL
--      AND booking_uuid_cache IS NOT NULL AND booking_uuid_cache!=''
--      GROUP BY booking_uuid_cache, hotel_day_key
--      HAVING COUNT(*)>1;                                  -- 0 صفوف
--    SELECT COUNT(*) FROM salary_cycles WHERE deleted_at IS NULL
--      AND employee_uuid IS NOT NULL AND employee_uuid!=''
--      GROUP BY employee_uuid, cycle_key HAVING COUNT(*)>1;-- 0 صفوف
-- ═══════════════════════════════════════════════════════════════

PRAGMA foreign_keys = OFF;

-- ─── §1 custom_list_items (#6) ────────────────────────────────
-- أعمدة العميل (CustomListItemEntity) + حقول الأساس. لا FK رقمي:
-- القوائم بمفتاح list_key نصي والصفوف تُشار إليها بـlocal_uuid
-- (مثل expenses.category_uuid).
CREATE TABLE IF NOT EXISTS custom_list_items (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  list_key TEXT NOT NULL,
  name TEXT NOT NULL,
  sort_order INTEGER NOT NULL DEFAULT 0,
  is_active INTEGER NOT NULL DEFAULT 1,
  is_system INTEGER NOT NULL DEFAULT 0,
  local_uuid TEXT NOT NULL UNIQUE,
  server_id INTEGER,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  deleted_at INTEGER,
  last_modified INTEGER NOT NULL DEFAULT 0,
  created_at_iso TEXT,
  updated_at_iso TEXT,
  deleted_at_iso TEXT,
  created_at_epoch INTEGER NOT NULL DEFAULT 0,
  last_modified_epoch INTEGER NOT NULL DEFAULT 0,
  version INTEGER NOT NULL DEFAULT 1,
  origin TEXT NOT NULL DEFAULT 'local',
  vector_clock TEXT NOT NULL DEFAULT '{}',
  device_id TEXT NOT NULL DEFAULT '',
  idempotency_key TEXT,
  sync_timestamp INTEGER,
  sync_origin TEXT
);
CREATE INDEX IF NOT EXISTS idx_custom_list_items_updated ON custom_list_items(updated_at);
CREATE INDEX IF NOT EXISTS idx_custom_list_items_key_order ON custom_list_items(list_key, sort_order);
CREATE INDEX IF NOT EXISTS idx_custom_list_items_deleted ON custom_list_items(deleted_at);
CREATE UNIQUE INDEX IF NOT EXISTS idx_custom_list_items_list_key_name
  ON custom_list_items(list_key, name) WHERE deleted_at IS NULL;

-- ─── §2 أعمدة مخزون (#1) + sync_timestamp/sync_origin (#20) ───
-- إضافة لا إعادة تسمية: quantity/movement_type يبقيان لتوافق
-- Flutter، والـWorker يرآة القيمتين عند كل كتابة.
ALTER TABLE inventory_items ADD COLUMN current_quantity REAL NOT NULL DEFAULT 0;
ALTER TABLE inventory_items ADD COLUMN sync_timestamp INTEGER;
ALTER TABLE inventory_items ADD COLUMN sync_origin TEXT;
ALTER TABLE inventory_transactions ADD COLUMN transaction_type TEXT;
ALTER TABLE inventory_transactions ADD COLUMN transaction_time INTEGER;
ALTER TABLE inventory_transactions ADD COLUMN sync_timestamp INTEGER;
ALTER TABLE inventory_transactions ADD COLUMN sync_origin TEXT;
ALTER TABLE app_users ADD COLUMN sync_timestamp INTEGER;
ALTER TABLE app_users ADD COLUMN sync_origin TEXT;
ALTER TABLE devices ADD COLUMN sync_timestamp INTEGER;
ALTER TABLE devices ADD COLUMN sync_origin TEXT;
ALTER TABLE hotel_day_ledger ADD COLUMN sync_timestamp INTEGER;
ALTER TABLE hotel_day_ledger ADD COLUMN sync_origin TEXT;

-- ردم المرآة من القيم الإرثية القائمة (بلا رفع updated_at عمداً:
-- كمية أندرويد لم تصل الخادم أصلاً فالقيمة الخادمية قديمة؛ رفع
-- الطابع كان سيجعلها تكسب LWW على نسخة الجهاز الأصح. تتقارب
-- الصفوف عند أول كتابة تالية أو سحب كامل).
UPDATE inventory_items SET current_quantity = quantity;
UPDATE inventory_transactions
   SET transaction_type = movement_type
 WHERE transaction_type IS NULL;

-- ─── §3 رفقاء *_uuid لروابط بند 14 ────────────────────────────
-- الموجود أصلاً (لا يُعاد): salary_withdrawals.expense_uuid،
-- payment_voids.original_payment_uuid/booking_uuid،
-- expenses.employee_uuid/category_uuid، payments/debts/
-- booking_notes/booking_nights.booking_uuid_cache،
-- booking_price_adjustments.booking_local_uuid،
-- salary_*.employee_uuid، salary_payments.cycle_uuid،
-- inventory_transactions.item_local_uuid، audit_logs.entity_uuid.
-- الناقص يُضاف هنا؛ العميل يملؤه عند الدفع والخادم يخزنه ويسحبه.
ALTER TABLE expenses ADD COLUMN cash_transaction_uuid TEXT;
ALTER TABLE payments ADD COLUMN cash_transaction_uuid TEXT;
ALTER TABLE payments ADD COLUMN received_by_user_uuid TEXT;
ALTER TABLE cash_transactions ADD COLUMN reference_uuid TEXT;
ALTER TABLE cash_transactions ADD COLUMN register_uuid TEXT;
ALTER TABLE cash_transactions ADD COLUMN created_by_uuid TEXT;
ALTER TABLE inventory_transactions ADD COLUMN user_uuid TEXT;
CREATE INDEX IF NOT EXISTS idx_expenses_cash_tx_uuid ON expenses(cash_transaction_uuid);
CREATE INDEX IF NOT EXISTS idx_payments_cash_tx_uuid ON payments(cash_transaction_uuid);
CREATE INDEX IF NOT EXISTS idx_payments_received_by_uuid ON payments(received_by_user_uuid);
CREATE INDEX IF NOT EXISTS idx_cash_trans_reference_uuid ON cash_transactions(reference_uuid);

-- ردم UUID فقط: received_by_cloud_id إن طابق local_uuid لمستخدم
-- تطبيق قائم فهو هوية UUID أصلاً — انسخه للرفيق الجديد.
UPDATE payments
   SET received_by_user_uuid = received_by_cloud_id
 WHERE received_by_user_uuid IS NULL
   AND received_by_cloud_id IS NOT NULL
   AND EXISTS (SELECT 1 FROM app_users u
                WHERE u.local_uuid = payments.received_by_cloud_id);
-- بقية الرفقاء لا سلسلة UUID تاريخية لها (الربط كان رقمياً فقط)
-- فتبقى NULL للصفوف القديمة حتى يعيد العميل دفعها بالرفيق؛ لا
-- استنتاج من الرقم المحلي إطلاقاً (مبدأ المالك).

-- ─── §4 مرآة blacklist الإرثية (#24) ──────────────────────────
-- صفوف أندرويد وصلت بأعمدة guest_* فارغة؛ املأها من الحقول الحالية
-- (الـWorker يرآة عند كل كتابة لاحقة). بلا رفع updated_at (نفس
-- منطق §2 — قارئ Flutter يراها عند سحبه الكامل/التالي للصف).
UPDATE blacklist SET guest_name = name
 WHERE (guest_name IS NULL OR guest_name = '') AND name IS NOT NULL;
UPDATE blacklist SET guest_phone = phone
 WHERE guest_phone IS NULL AND phone IS NOT NULL;
UPDATE blacklist SET guest_id_number = national_id
 WHERE guest_id_number IS NULL AND national_id IS NOT NULL;
UPDATE blacklist SET is_active = active;
UPDATE blacklist SET added_by = reported_by
 WHERE (added_by IS NULL OR added_by = '') AND reported_by IS NOT NULL;
UPDATE blacklist SET added_date = substr(created_at_iso, 1, 10)
 WHERE added_date IS NULL AND created_at_iso IS NOT NULL
   AND length(created_at_iso) >= 10;

-- ─── §5 ردم مفاتيح UUID الطبيعية من سلاسل UUID قائمة (#8) ────
-- تطبيع الفراغ إلى NULL حتى دلالة الفهرس الجزئي نظيفة.
UPDATE booking_nights SET booking_uuid_cache = NULL
 WHERE booking_uuid_cache = '';
UPDATE salary_cycles SET employee_uuid = NULL
 WHERE employee_uuid = '';

-- booking_nights: عبر تعديل السعر المطبق (applied_adjustment_uuid
-- = booking_price_adjustments.local_uuid وله booking_local_uuid).
UPDATE booking_nights
   SET booking_uuid_cache = (
     SELECT a.booking_local_uuid FROM booking_price_adjustments a
      WHERE a.local_uuid = booking_nights.applied_adjustment_uuid
   )
 WHERE booking_uuid_cache IS NULL
   AND applied_adjustment_uuid IS NOT NULL
   AND (SELECT COUNT(DISTINCT a2.booking_local_uuid)
          FROM booking_price_adjustments a2
         WHERE a2.local_uuid = booking_nights.applied_adjustment_uuid
           AND a2.booking_local_uuid IS NOT NULL
           AND a2.booking_local_uuid != '') = 1;

-- salary_cycles: عبر مدفوعات الدورة (cycle_uuid = local_uuid
-- للدورة وتحمل employee_uuid).
UPDATE salary_cycles
   SET employee_uuid = (
     SELECT p.employee_uuid FROM salary_payments p
      WHERE p.cycle_uuid = salary_cycles.local_uuid
        AND p.employee_uuid IS NOT NULL AND p.employee_uuid != ''
      LIMIT 1
   )
 WHERE employee_uuid IS NULL
   AND (SELECT COUNT(DISTINCT p2.employee_uuid)
          FROM salary_payments p2
         WHERE p2.cycle_uuid = salary_cycles.local_uuid
           AND p2.employee_uuid IS NOT NULL
           AND p2.employee_uuid != '') = 1;
-- ما لم يُردم يبقى NULL: غير مقيد بالفهرس الفريد، ويُقيد فور أن
-- يدفعه العميل بـemployee_uuid/booking_uuid_cache.

-- ─── §6 إزالة تكرار المفتاح الطبيعي قبل فرض الفهرس (#8) ──────
-- صفوف حية مكررة لنفس (UUID, مفتاح): يبقى الأحدث
-- (updated_at ثم version ثم local_uuid — لا id في القرار)،
-- والباقي حذف ناعم بطابع مخصص فوق sync_clock كي يصل tombstone
-- لكل جهاز عبر الدلتا. لا حذف صلب ولا فقد صامت: الصف باقٍ قابلاً
-- للفحص/الإحياء.
WITH ranked AS (
  SELECT local_uuid,
         ROW_NUMBER() OVER (
           PARTITION BY booking_uuid_cache, hotel_day_key
           ORDER BY updated_at DESC, version DESC, local_uuid ASC
         ) AS rn
    FROM booking_nights
   WHERE deleted_at IS NULL
     AND booking_uuid_cache IS NOT NULL AND booking_uuid_cache != ''
), losers AS (
  SELECT local_uuid, ROW_NUMBER() OVER (ORDER BY local_uuid) AS seq
    FROM ranked WHERE rn > 1
)
UPDATE booking_nights
   SET deleted_at = (SELECT MAX(COALESCE((SELECT last_ts FROM sync_clock WHERE id = 1), 0),
                                 CAST(strftime('%s', 'now') AS INTEGER))) + losers.seq,
       updated_at = (SELECT MAX(COALESCE((SELECT last_ts FROM sync_clock WHERE id = 1), 0),
                                 CAST(strftime('%s', 'now') AS INTEGER))) + losers.seq,
       last_modified = (SELECT MAX(COALESCE((SELECT last_ts FROM sync_clock WHERE id = 1), 0),
                                    CAST(strftime('%s', 'now') AS INTEGER))) + losers.seq,
       version = version + 1
  FROM losers
 WHERE booking_nights.local_uuid = losers.local_uuid;

WITH ranked AS (
  SELECT local_uuid,
         ROW_NUMBER() OVER (
           PARTITION BY employee_uuid, cycle_key
           ORDER BY updated_at DESC, version DESC, local_uuid ASC
         ) AS rn
    FROM salary_cycles
   WHERE deleted_at IS NULL
     AND employee_uuid IS NOT NULL AND employee_uuid != ''
), losers AS (
  SELECT local_uuid, ROW_NUMBER() OVER (ORDER BY local_uuid) AS seq
    FROM ranked WHERE rn > 1
)
UPDATE salary_cycles
   SET deleted_at = (SELECT MAX(COALESCE((SELECT last_ts FROM sync_clock WHERE id = 1), 0),
                                 CAST(strftime('%s', 'now') AS INTEGER))) + losers.seq,
       updated_at = (SELECT MAX(COALESCE((SELECT last_ts FROM sync_clock WHERE id = 1), 0),
                                 CAST(strftime('%s', 'now') AS INTEGER))) + losers.seq,
       last_modified = (SELECT MAX(COALESCE((SELECT last_ts FROM sync_clock WHERE id = 1), 0),
                                    CAST(strftime('%s', 'now') AS INTEGER))) + losers.seq,
       version = version + 1
  FROM losers
 WHERE salary_cycles.local_uuid = losers.local_uuid;

-- تقدّم ساعة المزامنة فوق طوابع tombstones المخصصة أعلاه.
UPDATE sync_clock
   SET last_ts = MAX(last_ts,
                     COALESCE((SELECT MAX(updated_at) FROM booking_nights), 0),
                     COALESCE((SELECT MAX(updated_at) FROM salary_cycles), 0))
 WHERE id = 1;

-- ─── §7 إعادة بناء الجدولين بلا قيد رقمي (#8) ─────────────────
-- UNIQUE(booking_local_id, hotel_day_key) و
-- UNIQUE(employee_id, cycle_key) قيدا جدول لا يُحذفان بـALTER —
-- إعادة بناء بنفس الأعمدة حرفياً ثم فهرس UUID فريد جزئي.
CREATE TABLE booking_nights_new (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  booking_local_id INTEGER NOT NULL,
  hotel_day_key TEXT NOT NULL,
  night_start TEXT NOT NULL,
  night_end TEXT NOT NULL,
  nightly_rate REAL NOT NULL DEFAULT 0,
  sequence INTEGER NOT NULL DEFAULT 0,
  is_processed_by_auto_fix INTEGER NOT NULL DEFAULT 0,
  base_rate REAL NOT NULL DEFAULT 0,
  adjustment REAL NOT NULL DEFAULT 0,
  final_rate REAL NOT NULL DEFAULT 0,
  applied_adjustment_uuid TEXT,
  applied_adjustments_json TEXT,
  booking_uuid_cache TEXT,
  server_booking_id INTEGER,
  local_uuid TEXT NOT NULL UNIQUE,
  server_id INTEGER,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  deleted_at INTEGER,
  last_modified INTEGER NOT NULL DEFAULT 0,
  created_at_iso TEXT,
  updated_at_iso TEXT,
  deleted_at_iso TEXT,
  created_at_epoch INTEGER NOT NULL DEFAULT 0,
  last_modified_epoch INTEGER NOT NULL DEFAULT 0,
  version INTEGER NOT NULL DEFAULT 1,
  origin TEXT NOT NULL DEFAULT 'local',
  vector_clock TEXT NOT NULL DEFAULT '{}',
  device_id TEXT NOT NULL DEFAULT '',
  idempotency_key TEXT,
  sync_timestamp INTEGER,
  sync_origin TEXT
);
INSERT INTO booking_nights_new (
  id, booking_local_id, hotel_day_key, night_start, night_end,
  nightly_rate, sequence, is_processed_by_auto_fix, base_rate,
  adjustment, final_rate, applied_adjustment_uuid,
  applied_adjustments_json, booking_uuid_cache, server_booking_id,
  local_uuid, server_id, created_at, updated_at, deleted_at,
  last_modified, created_at_iso, updated_at_iso, deleted_at_iso,
  created_at_epoch, last_modified_epoch, version, origin,
  vector_clock, device_id, idempotency_key, sync_timestamp, sync_origin
)
SELECT
  id, booking_local_id, hotel_day_key, night_start, night_end,
  nightly_rate, sequence, is_processed_by_auto_fix, base_rate,
  adjustment, final_rate, applied_adjustment_uuid,
  applied_adjustments_json, booking_uuid_cache, server_booking_id,
  local_uuid, server_id, created_at, updated_at, deleted_at,
  last_modified, created_at_iso, updated_at_iso, deleted_at_iso,
  created_at_epoch, last_modified_epoch, version, origin,
  vector_clock, device_id, idempotency_key, sync_timestamp, sync_origin
FROM booking_nights;
DROP TABLE booking_nights;
ALTER TABLE booking_nights_new RENAME TO booking_nights;
CREATE INDEX IF NOT EXISTS idx_booking_nights_updated ON booking_nights(updated_at);
CREATE INDEX IF NOT EXISTS idx_booking_nights_booking ON booking_nights(booking_local_id);
CREATE INDEX IF NOT EXISTS idx_booking_nights_booking_uuid ON booking_nights(booking_uuid_cache);
CREATE UNIQUE INDEX IF NOT EXISTS idx_booking_nights_booking_uuid_day
  ON booking_nights(booking_uuid_cache, hotel_day_key)
  WHERE deleted_at IS NULL
    AND booking_uuid_cache IS NOT NULL AND booking_uuid_cache != '';

CREATE TABLE salary_cycles_new (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  employee_id INTEGER NOT NULL,
  employee_uuid TEXT,
  cycle_key TEXT NOT NULL,
  hotel_day_start TEXT,
  hotel_day_end TEXT,
  expected_amount INTEGER NOT NULL DEFAULT 0,
  actual_paid INTEGER NOT NULL DEFAULT 0,
  remaining_amount INTEGER NOT NULL DEFAULT 0,
  status TEXT NOT NULL DEFAULT 'draft',
  local_uuid TEXT NOT NULL UNIQUE,
  server_id INTEGER,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  deleted_at INTEGER,
  last_modified INTEGER NOT NULL DEFAULT 0,
  created_at_iso TEXT,
  updated_at_iso TEXT,
  deleted_at_iso TEXT,
  created_at_epoch INTEGER NOT NULL DEFAULT 0,
  last_modified_epoch INTEGER NOT NULL DEFAULT 0,
  version INTEGER NOT NULL DEFAULT 1,
  origin TEXT NOT NULL DEFAULT 'local',
  vector_clock TEXT NOT NULL DEFAULT '{}',
  device_id TEXT NOT NULL DEFAULT '',
  idempotency_key TEXT,
  sync_timestamp INTEGER,
  sync_origin TEXT
);
INSERT INTO salary_cycles_new (
  id, employee_id, employee_uuid, cycle_key, hotel_day_start,
  hotel_day_end, expected_amount, actual_paid, remaining_amount,
  status, local_uuid, server_id, created_at, updated_at, deleted_at,
  last_modified, created_at_iso, updated_at_iso, deleted_at_iso,
  created_at_epoch, last_modified_epoch, version, origin,
  vector_clock, device_id, idempotency_key, sync_timestamp, sync_origin
)
SELECT
  id, employee_id, employee_uuid, cycle_key, hotel_day_start,
  hotel_day_end, expected_amount, actual_paid, remaining_amount,
  status, local_uuid, server_id, created_at, updated_at, deleted_at,
  last_modified, created_at_iso, updated_at_iso, deleted_at_iso,
  created_at_epoch, last_modified_epoch, version, origin,
  vector_clock, device_id, idempotency_key, sync_timestamp, sync_origin
FROM salary_cycles;
DROP TABLE salary_cycles;
ALTER TABLE salary_cycles_new RENAME TO salary_cycles;
CREATE INDEX IF NOT EXISTS idx_salary_cycles_updated ON salary_cycles(updated_at);
CREATE INDEX IF NOT EXISTS idx_salary_cycles_employee_uuid ON salary_cycles(employee_uuid);
CREATE UNIQUE INDEX IF NOT EXISTS idx_salary_cycles_employee_uuid_cycle
  ON salary_cycles(employee_uuid, cycle_key)
  WHERE deleted_at IS NULL
    AND employee_uuid IS NOT NULL AND employee_uuid != '';

-- ─── §8 sync_meta ضمان وجود (#18) ─────────────────────────────
-- وجود الجدول/الصف شرط عمل epoch؛ الزرع هنا لا يغيّر جيلاً قائماً.
-- تذكير إجرائي: بعد أي استعادة D1 دوّر epoch يدوياً فوراً
-- (POST /api/admin/sync/rotate-epoch) — الاستعادة المتسقة لا
-- تُكشف من داخل القاعدة (انظر README وdatabase.ts getSyncEpoch).
CREATE TABLE IF NOT EXISTS sync_meta (
  k TEXT PRIMARY KEY,
  v TEXT NOT NULL,
  updated_at INTEGER NOT NULL DEFAULT (unixepoch())
);
INSERT OR IGNORE INTO sync_meta (k, v)
VALUES ('epoch', lower(hex(randomblob(16))));

-- ─── §8.5 تطبيع إرثي: withdraw_date/applied_at/افتراضيات/مرايا ──
-- (#20 employee_name، #22، #23، #24 employee_i_d)
ALTER TABLE salary_withdrawals ADD COLUMN employee_name TEXT;
-- ردم employee_name من الموظف المرتبط بالـUUID حصراً (لا رقم محلي)
UPDATE salary_withdrawals
   SET employee_name = (
     SELECT e.name FROM employees e
      WHERE REPLACE(e.local_uuid, '-', '') =
            REPLACE(salary_withdrawals.employee_uuid, '-', '')
      LIMIT 1
   )
 WHERE employee_name IS NULL AND employee_uuid IS NOT NULL;

-- مرآة employee_i_d الإرثية (#24): employee_id هو الحالي
UPDATE employees SET employee_id = employee_i_d
 WHERE (employee_id IS NULL OR employee_id = '')
   AND employee_i_d IS NOT NULL AND employee_i_d != '';
UPDATE employees SET employee_i_d = employee_id
 WHERE employee_id IS NOT NULL
   AND (employee_i_d IS NULL OR employee_i_d != employee_id);

-- withdraw_date (#22): عقد السلك yyyy-MM-dd بتوقيت الفندق
-- (Asia/Aden = UTC+3). الصيغ الإرثية: أرقام ميلي/ثوانٍ، ISO كامل.
UPDATE salary_withdrawals
   SET withdraw_date = date(CAST(withdraw_date AS INTEGER) / 1000,
                            'unixepoch', '+3 hours')
 WHERE withdraw_date GLOB '[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]*'
   AND length(withdraw_date) >= 12
   AND withdraw_date NOT GLOB '*[^0-9]*';
UPDATE salary_withdrawals
   SET withdraw_date = date(CAST(withdraw_date AS INTEGER),
                            'unixepoch', '+3 hours')
 WHERE withdraw_date GLOB '[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]*'
   AND length(withdraw_date) IN (10, 11)
   AND withdraw_date NOT GLOB '*[^0-9]*';
UPDATE salary_withdrawals
   SET withdraw_date = date(strftime('%s', withdraw_date),
                            'unixepoch', '+3 hours')
 WHERE length(withdraw_date) > 10
   AND substr(withdraw_date, 5, 1) = '-'
   AND strftime('%s', withdraw_date) IS NOT NULL;

-- applied_at بالثواني (#22): قيم ميلي إرثية (> 2100 بالثواني) تُقسّم
UPDATE booking_price_adjustments
   SET applied_at = applied_at / 1000
 WHERE applied_at > 4102444800;
UPDATE price_adjustments
   SET applied_at = applied_at / 1000
 WHERE applied_at > 4102444800;

-- افتراضيات #23 على الصفوف القائمة (الكتابة الجديدة يطبّعها
-- الـWorker؛ DEFAULT '' لـhotel_day_key في schema.sql للجديد،
-- ولا إعادة بناء لجدول price_adjustments على الحي تفادياً لفقد
-- أعمدة حية غير موثقة — التطبيع عند حدود السلك هو العقد الفعلي)
UPDATE price_adjustments SET adjustment_mode = 'per_night'
 WHERE adjustment_mode = '';
UPDATE booking_price_adjustments SET adjustment_mode = 'per_night'
 WHERE adjustment_mode = '';
UPDATE employees SET position = 'موظف' WHERE position = '';

-- ─── §9 sync_* في blacklist/price_adjustments (#20) ───────────
-- في schema.sql وD1 الحي أصلاً، لكن لا ترحيل ينشئهما لقاعدة تُبنى
-- بالترحيلات فقط. أخيراً عمداً: "duplicate column" هنا على الحي
-- تعني الحالة متحققة — تحقق بـPRAGMA واعتبر القسم مطبقاً (انظر
-- رأس الملف). لا يسبقه شيء يعتمد عليه.
ALTER TABLE blacklist ADD COLUMN sync_timestamp INTEGER;
ALTER TABLE blacklist ADD COLUMN sync_origin TEXT;
ALTER TABLE price_adjustments ADD COLUMN sync_timestamp INTEGER;
ALTER TABLE price_adjustments ADD COLUMN sync_origin TEXT;
