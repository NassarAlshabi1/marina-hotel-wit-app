-- ═══════════════════════════════════════════════════════════════
--  0018 — app_settings + إصلاحات بيانات (employee_id, action)
--
--  تدقيق D1 الحي (2026-12-10): الناقص فعلياً في القاعدة الحية:
--    1. جدول app_settings غير موجود.
--    2. 9 صفوف في employees تحمل المعرف في العمود القديم
--       employee_i_d فقط و employee_id فارغ.
--    3. 4 صفوف في audit_logs لها operation_type ممتلئ و action فارغ.
--    4. (اختياري — معلَّق) تعبئة sync_origin من origin: تحفّظ التدقيق
--       على الدلالة؛ لا يُنفَّذ الآن.
--
--  بقية الفروق (sync_timestamp/sync_origin في 19 جدولاً، والأعمدة
--  الإضافية في payments/employees/booking_price_adjustments/guest_infos/
--  salary_withdrawals) موجودة في D1 الحي أصلاً — ناقصة فقط من
--  worker/schema.sql (مشكلة إعادة إنشاء) وعولجت هناك مباشرة.
--
--  الترقيم: 0017 محجوز مسبقاً لـ 0017_guest_infos_entry_date.sql؛
--  هذا الترحيل يُطبَّق بعده.
--
--  التشغيل: npm run db:migrate:app-settings:remote   (على D1 الحي)
--           npm run db:migrate:app-settings          (محلياً)
--
--  التحقق بعد التطبيق (يجب 0 / 0 / 1):
--    SELECT COUNT(*) FROM employees
--     WHERE (employee_id IS NULL OR employee_id = '')
--       AND employee_i_d IS NOT NULL AND employee_i_d != '';
--    SELECT COUNT(*) FROM audit_logs
--     WHERE (action IS NULL OR action = '')
--       AND operation_type IS NOT NULL;
--    SELECT COUNT(*) FROM sqlite_master
--     WHERE type='table' AND name='app_settings';
-- ═══════════════════════════════════════════════════════════════

PRAGMA foreign_keys = OFF;

-- ─── app_settings (كان غير موجود في D1 الحي) ───────────────────────
-- مطابق لعقد Drift/الموبايل (مفاتيح WhatsApp/Telegram/الفندق) مع
-- أعمدة SyncFields كأي جدول أعمال. ليس كيان مزامنة D1 حالياً —
-- ينشأ للتطابق ولأي تفعيل مستقبلي.
CREATE TABLE IF NOT EXISTS app_settings (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  local_uuid TEXT NOT NULL UNIQUE,
  key TEXT,
  value TEXT,
  hotel_name TEXT,
  hotel_cutoff_hour INTEGER,
  dark_mode INTEGER,
  wa_api_type TEXT,
  wa_api_base_url TEXT,
  wa_api_instance_id TEXT,
  wa_custom_url_template TEXT,
  wa_sendzen_api_key TEXT,
  wa_sendzen_from_number TEXT,
  telegram_enabled INTEGER,
  telegram_chat_id TEXT,
  telegram_notifications_enabled INTEGER,
  telegram_daily_report_enabled INTEGER,
  telegram_daily_report_time TEXT,
  appwrite_sync_interval INTEGER,
  -- SyncFields (مطابق لباقي الجداول)
  server_id INTEGER,
  created_at INTEGER NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL DEFAULT 0,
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
CREATE INDEX IF NOT EXISTS idx_app_settings_key ON app_settings("key");
CREATE INDEX IF NOT EXISTS idx_app_settings_updated ON app_settings(updated_at);
CREATE INDEX IF NOT EXISTS idx_app_settings_deleted ON app_settings(deleted_at);

-- ─── إصلاح بيانات: employee_i_d → employee_id ─────────────────
-- 9 سجلات من 17 تحمل القيمة في العمود القديم فقط.
-- العمود القديم يبقى (legacy) للتوافق والرجوع.
-- نرفع updated_at/last_modified/version للصفوف التي تغيّرت فعلاً حتى
-- يلتقطها السحب الدلتا بدلاً من أن تبقى التصحيحات محلية على الخادم فقط.
UPDATE employees
   SET employee_id = employee_i_d,
       updated_at = CAST(strftime('%s', 'now') AS INTEGER),
       updated_at_iso = strftime('%Y-%m-%dT%H:%M:%fZ', 'now'),
       last_modified = CAST(strftime('%s', 'now') AS INTEGER),
       last_modified_epoch = CAST(strftime('%s', 'now') AS INTEGER),
       version = COALESCE(version, 1) + 1
 WHERE (employee_id IS NULL OR employee_id = '')
   AND employee_i_d IS NOT NULL
   AND employee_i_d != '';

-- ─── إصلاح بيانات: operation_type → action في audit_logs ──────
-- 4 سجلات لها operation_type ممتلئ و action فارغ.
-- action هو العمود التوافقي المستخدم من عملاء الإبلاغ.
UPDATE audit_logs
   SET action = operation_type,
       updated_at = CAST(strftime('%s', 'now') AS INTEGER),
       updated_at_iso = strftime('%Y-%m-%dT%H:%M:%fZ', 'now'),
       last_modified = CAST(strftime('%s', 'now') AS INTEGER),
       last_modified_epoch = CAST(strftime('%s', 'now') AS INTEGER),
       version = COALESCE(version, 1) + 1
 WHERE (action IS NULL OR action = '')
   AND operation_type IS NOT NULL
   AND operation_type != '';

-- ─── (اختياري — معلَّق) تعبئة sync_origin من origin ───────────
-- التدقيق تحفّظ على الدلالة؛ يُنفَّذ فقط إذا اعتُمد أن origin
-- و sync_origin يحملان نفس المعنى.
-- UPDATE rooms            SET sync_origin = origin WHERE sync_origin IS NULL AND origin IS NOT NULL;
-- UPDATE bookings         SET sync_origin = origin WHERE sync_origin IS NULL AND origin IS NOT NULL;
-- UPDATE payments         SET sync_origin = origin WHERE sync_origin IS NULL AND origin IS NOT NULL;
-- UPDATE expenses         SET sync_origin = origin WHERE sync_origin IS NULL AND origin IS NOT NULL;
-- UPDATE debts            SET sync_origin = origin WHERE sync_origin IS NULL AND origin IS NOT NULL;
-- UPDATE employees        SET sync_origin = origin WHERE sync_origin IS NULL AND origin IS NOT NULL;
-- UPDATE booking_notes    SET sync_origin = origin WHERE sync_origin IS NULL AND origin IS NOT NULL;
-- UPDATE booking_nights   SET sync_origin = origin WHERE sync_origin IS NULL AND origin IS NOT NULL;
-- UPDATE cash_transactions SET sync_origin = origin WHERE sync_origin IS NULL AND origin IS NOT NULL;
-- UPDATE booking_price_adjustments SET sync_origin = origin WHERE sync_origin IS NULL AND origin IS NOT NULL;
-- UPDATE audit_logs       SET sync_origin = origin WHERE sync_origin IS NULL AND origin IS NOT NULL;
-- UPDATE payment_voids    SET sync_origin = origin WHERE sync_origin IS NULL AND origin IS NOT NULL;
-- UPDATE guest_infos      SET sync_origin = origin WHERE sync_origin IS NULL AND origin IS NOT NULL;
-- UPDATE price_adjustments SET sync_origin = origin WHERE sync_origin IS NULL AND origin IS NOT NULL;
-- UPDATE salary_cycles    SET sync_origin = origin WHERE sync_origin IS NULL AND origin IS NOT NULL;
-- UPDATE salary_payments  SET sync_origin = origin WHERE sync_origin IS NULL AND origin IS NOT NULL;
-- UPDATE salary_withdrawals SET sync_origin = origin WHERE sync_origin IS NULL AND origin IS NOT NULL;
-- UPDATE salary_carry_over_logs SET sync_origin = origin WHERE sync_origin IS NULL AND origin IS NOT NULL;
-- UPDATE shift_notes      SET sync_origin = origin WHERE sync_origin IS NULL AND origin IS NOT NULL;
-- UPDATE blacklist        SET sync_origin = origin WHERE sync_origin IS NULL AND origin IS NOT NULL;
