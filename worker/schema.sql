-- ═══════════════════════════════════════════════════════════════
--  Marina Hotel — Cloudflare D1 Database Schema (v2 — aligned)
--  Fully aligned with mobile/lib/services/local_db.dart (Drift):
--    * every synced table carries local_uuid TEXT NOT NULL UNIQUE
--      (the client identity used by pull/push/migrate)
--    * id INTEGER PRIMARY KEY AUTOINCREMENT (server-generated,
--      never referenced by clients — clients strip `id` on pull)
--    * SyncFields columns identical to the Drift mixin
--    * ✅ Audit (2026-12-10): sync_timestamp/sync_origin on all 20
--      business tables + app_settings table + legacy/compat columns
--      (employee_i_d, action, deleted_by_device, deleted_by_name,
--      applied_date, hotel_day_key, recorder_name) — matching live D1
--    * NO FOREIGN KEY constraints: the migration client intentionally
--      sends reference columns as-is and D1 enforces FKs by default;
--      referential integrity is owned by the app layer.
--  ✅ (2026-12-13, migration 0019): custom_list_items entity,
--      inventory current_quantity/transaction_type mirrors,
--      UUID natural-key uniques (booking_nights/salary_cycles),
--      *_uuid link companions, sync_timestamp/sync_origin parity.
--      Owner principle: numeric id is a local internal PK only —
--      sync identity/relations/uniques are local_uuid / *_uuid.
--  Apply with: npm run db:init
-- ═══════════════════════════════════════════════════════════════

PRAGMA foreign_keys = OFF;

-- ─── Users (JWT auth) ─────────────────────────────────────────
CREATE TABLE IF NOT EXISTS users (
  id TEXT PRIMARY KEY,
  username TEXT NOT NULL UNIQUE,
  password_hash TEXT NOT NULL,
  role TEXT NOT NULL DEFAULT 'staff', -- 'admin' | 'manager' | 'staff'
  device_id TEXT,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  deleted_at INTEGER
);
CREATE INDEX IF NOT EXISTS idx_users_username ON users(username);

-- ─── Global sync clock (monotonic unique updated_at allocator) ─
-- Guarantees every server-written updated_at is strictly greater
-- than every previous one, making the integer pull cursor lossless.
CREATE TABLE IF NOT EXISTS sync_clock (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  last_ts INTEGER NOT NULL
);
INSERT OR IGNORE INTO sync_clock (id, last_ts) VALUES (1, 0);

-- ─── Rate limiting (D1-based; no KV daily-write cap) ──────────
CREATE TABLE IF NOT EXISTS rate_limits (
  client_id TEXT NOT NULL,
  window_start INTEGER NOT NULL,
  count INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (client_id, window_start)
);

-- ─── Devices (device registry + FCM targets — sync entity) ───
-- User directive 2026-09-05: devices joins the default sync scope with
-- pull/push + outbox delta sync. Columns mirror the local Drift table
-- Devices (local_db.dart, schemaVersion 67) which mirrors the live
-- Appwrite devices collection in snake_case. device_id is BOTH the
-- device identity and the SyncFields writer column (unified — for a
-- device row, the writer IS the device).
CREATE TABLE IF NOT EXISTS devices (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  local_uuid TEXT NOT NULL UNIQUE,
  device_id TEXT NOT NULL UNIQUE,
  device_name TEXT NOT NULL DEFAULT '',
  device_model TEXT,
  device_type TEXT,
  os_version TEXT,
  platform TEXT,
  app_version TEXT,
  fcm_token TEXT,
  status TEXT NOT NULL DEFAULT 'active',
  is_active INTEGER NOT NULL DEFAULT 1,
  last_seen TEXT,
  last_active INTEGER,
  -- SyncFields (Drift mixin mirror)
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
  idempotency_key TEXT,
  sync_timestamp INTEGER,
  sync_origin TEXT
);
CREATE INDEX IF NOT EXISTS idx_devices_status ON devices(status);
CREATE INDEX IF NOT EXISTS idx_devices_updated ON devices(updated_at);
CREATE INDEX IF NOT EXISTS idx_devices_deleted ON devices(deleted_at);

-- ─── Sync Log (audit trail) ───────────────────────────────────
CREATE TABLE IF NOT EXISTS sync_log (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  entity TEXT NOT NULL,
  entity_id TEXT NOT NULL,
  operation TEXT NOT NULL, -- 'create' | 'update' | 'delete'
  version INTEGER NOT NULL,
  device_id TEXT,
  timestamp INTEGER NOT NULL,
  payload TEXT
);
CREATE INDEX IF NOT EXISTS idx_sync_log_entity ON sync_log(entity, entity_id);
CREATE INDEX IF NOT EXISTS idx_sync_log_timestamp ON sync_log(timestamp);

-- ─── Sync Conflicts ───────────────────────────────────────────
CREATE TABLE IF NOT EXISTS sync_conflicts (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  entity TEXT NOT NULL,
  entity_id TEXT NOT NULL,
  local_payload TEXT NOT NULL,
  remote_payload TEXT NOT NULL,
  local_vector_clock TEXT,
  remote_vector_clock TEXT,
  resolution TEXT NOT NULL,
  resolved_at INTEGER,
  created_at INTEGER NOT NULL,
  device_id TEXT
);
CREATE INDEX IF NOT EXISTS idx_conflicts_entity ON sync_conflicts(entity, entity_id);
CREATE INDEX IF NOT EXISTS idx_conflicts_created ON sync_conflicts(created_at);

-- ─── Idempotency Log ──────────────────────────────────────────
CREATE TABLE IF NOT EXISTS idempotency_log (
  key TEXT PRIMARY KEY,
  entity TEXT NOT NULL,
  operation TEXT NOT NULL,
  entity_id TEXT,
  processed_at INTEGER NOT NULL,
  response TEXT
);
CREATE INDEX IF NOT EXISTS idx_idempotency_entity ON idempotency_log(entity, entity_id);
-- ✅ (2026-09-24) فهرس TTL — يحذف به الـ cleanup اليومي (maintenance.ts)
-- الصفوف المنتهية ببحث فهرسي بدل مسح الجدول كاملاً (ترحيل 0008).
CREATE INDEX IF NOT EXISTS idx_idempotency_processed_at ON idempotency_log(processed_at);

-- ═══════════════════════════════════════════════════════════════
--  Synced entity tables (columns = Drift tables + SyncFields)
-- ═══════════════════════════════════════════════════════════════

-- ─── Rooms ────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS rooms (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  room_number TEXT NOT NULL UNIQUE,
  type TEXT NOT NULL,
  price REAL NOT NULL,
  status TEXT NOT NULL,
  image_url TEXT,
  cleaning_status TEXT NOT NULL DEFAULT 'clean',
  last_cleaned_hotel_day TEXT,
  last_occupied_hotel_day TEXT,
  requires_maintenance INTEGER NOT NULL DEFAULT 0,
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
CREATE INDEX IF NOT EXISTS idx_rooms_updated ON rooms(updated_at);
CREATE INDEX IF NOT EXISTS idx_rooms_status ON rooms(status, cleaning_status);
CREATE INDEX IF NOT EXISTS idx_rooms_deleted ON rooms(deleted_at);

-- ─── Employees ────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS employees (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  name TEXT NOT NULL,
  basic_salary REAL NOT NULL,
  position TEXT NOT NULL DEFAULT 'موظف',
  phone TEXT NOT NULL DEFAULT '',
  hire_date TEXT NOT NULL DEFAULT '',
  status TEXT NOT NULL,
  termination_date TEXT,
  termination_reason TEXT,
  employee_id TEXT,
  -- ✅ Audit (2026-12-10): العمود القديم (legacy) — بيانات 9 صفوف
  -- رُحِّلت إلى employee_id في migration 0018؛ يبقى للتوافق والرجوع
  employee_i_d TEXT,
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
CREATE INDEX IF NOT EXISTS idx_employees_updated ON employees(updated_at);
CREATE INDEX IF NOT EXISTS idx_employees_name ON employees(name);
CREATE INDEX IF NOT EXISTS idx_employees_status ON employees(status);
CREATE INDEX IF NOT EXISTS idx_employees_deleted ON employees(deleted_at);

-- ─── Salary Cycles ────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS salary_cycles (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  employee_id INTEGER NOT NULL,
  -- ✅ (2026-09-19) مرجع الموظف المستقر عبر الأجهزة — migration 0007.
  -- employee_id وحده رقم محلي على جهاز المصدر ولا يحل عبر الأجهزة.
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
CREATE INDEX IF NOT EXISTS idx_salary_cycles_updated ON salary_cycles(updated_at);
CREATE INDEX IF NOT EXISTS idx_salary_cycles_employee_uuid ON salary_cycles(employee_uuid);
-- ✅ 0019: natural key is the employee UUID, never the device-local
-- numeric employee_id. Partial: legacy rows without employee_uuid
-- stay unconstrained until a client re-push carries the UUID.
CREATE UNIQUE INDEX IF NOT EXISTS idx_salary_cycles_employee_uuid_cycle
  ON salary_cycles(employee_uuid, cycle_key)
  WHERE deleted_at IS NULL AND employee_uuid IS NOT NULL AND employee_uuid != '';

-- ─── Cash Transactions ────────────────────────────────────────
CREATE TABLE IF NOT EXISTS cash_transactions (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  register_id INTEGER,
  transaction_type TEXT NOT NULL,
  amount REAL NOT NULL,
  reference_type TEXT,
  reference_id INTEGER,
  description TEXT,
  transaction_time TEXT NOT NULL,
  created_by INTEGER,
  -- ✅ 0019: UUID link companions (numeric columns above are legacy
  -- device-local shadows, never cross-device keys)
  reference_uuid TEXT,
  register_uuid TEXT,
  created_by_uuid TEXT,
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
CREATE INDEX IF NOT EXISTS idx_cash_trans_updated ON cash_transactions(updated_at);
CREATE INDEX IF NOT EXISTS idx_cash_trans_type_time ON cash_transactions(transaction_type, transaction_time);
CREATE INDEX IF NOT EXISTS idx_cash_trans_ref ON cash_transactions(reference_type, reference_id);
CREATE INDEX IF NOT EXISTS idx_cash_trans_reference_uuid ON cash_transactions(reference_uuid);

-- ─── Bookings ─────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS bookings (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  server_booking_id INTEGER,
  room_number TEXT NOT NULL,
  guest_name TEXT NOT NULL,
  guest_phone TEXT NOT NULL,
  guest_id_type TEXT NOT NULL DEFAULT 'بطاقة شخصية',
  guest_id_number TEXT NOT NULL DEFAULT '',
  guest_id_issue_date TEXT,
  guest_id_issue_place TEXT,
  guest_nationality TEXT NOT NULL,
  guest_email TEXT,
  guest_address TEXT,
  checkin_date TEXT NOT NULL,
  checkout_date TEXT,
  actual_checkout TEXT,
  status TEXT NOT NULL,
  notes TEXT,
  discount REAL NOT NULL DEFAULT 0,
  discount_type TEXT NOT NULL DEFAULT 'per_night',
  discount_start_date TEXT,
  expected_nights INTEGER NOT NULL DEFAULT 1,
  calculated_nights INTEGER NOT NULL DEFAULT 1,
  total_nights_cached INTEGER NOT NULL DEFAULT 0,
  stay_duration_iso TEXT,
  last_night_epoch INTEGER,
  is_overdue INTEGER NOT NULL DEFAULT 0,
  needs_checkout_review INTEGER NOT NULL DEFAULT 0,
  total_due_cached REAL NOT NULL DEFAULT 0,
  total_paid_cached REAL NOT NULL DEFAULT 0,
  remaining_balance_cached REAL NOT NULL DEFAULT 0,
  is_fully_paid INTEGER NOT NULL DEFAULT 0,
  hotel_day_checkin TEXT,
  hotel_day_checkout TEXT,
  -- ✅ Parity (2026-09-05): Drift Bookings — تجميد مالي
  financial_frozen_at INTEGER,
  financial_hash TEXT,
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
  sync_origin TEXT,
  -- ✅ 0022: ليالٍ/تواريخ/مفاتيح يوم فندقي صالحة الصيغة (ASCII
  -- yyyy-MM-dd حقيقي؛ الليالي 0..366 = سنة كبيسة). القيم بأرقام
  -- عربية أو الفاسدة كانت تختفي من التقارير النصية بصمت.
  -- تحقق التطبيق (validatePushNightsAndDates) هو الأساس برسالة
  -- صريحة، وهذه القيود طبقة D1 الثانية للتثبيت الجديد؛ القاعدة
  -- القائمة تحصل على مشغّلات مكافئة في migration 0022 لأن
  -- SQLite لا يدعم ADD CHECK.
  CONSTRAINT chk_bookings_checkin_date CHECK (
    substr(checkin_date, 1, 10) GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'
    AND date(substr(checkin_date, 1, 10)) = substr(checkin_date, 1, 10)
    AND (length(checkin_date) = 10 OR substr(checkin_date, 11, 1) IN ('T', ' '))
  ),
  CONSTRAINT chk_bookings_checkout_date CHECK (
    checkout_date IS NULL OR TRIM(checkout_date) = ''
    OR (substr(checkout_date, 1, 10) GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'
      AND date(substr(checkout_date, 1, 10)) = substr(checkout_date, 1, 10)
      AND (length(checkout_date) = 10 OR substr(checkout_date, 11, 1) IN ('T', ' ')))
  ),
  CONSTRAINT chk_bookings_actual_checkout CHECK (
    actual_checkout IS NULL OR TRIM(actual_checkout) = ''
    OR (substr(actual_checkout, 1, 10) GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'
      AND date(substr(actual_checkout, 1, 10)) = substr(actual_checkout, 1, 10)
      AND (length(actual_checkout) = 10 OR substr(actual_checkout, 11, 1) IN ('T', ' ')))
  ),
  CONSTRAINT chk_bookings_expected_nights CHECK (
    typeof(expected_nights) = 'integer' AND expected_nights BETWEEN 0 AND 366
  ),
  CONSTRAINT chk_bookings_calculated_nights CHECK (
    typeof(calculated_nights) = 'integer' AND calculated_nights BETWEEN 0 AND 366
  ),
  CONSTRAINT chk_bookings_total_nights_cached CHECK (
    typeof(total_nights_cached) = 'integer' AND total_nights_cached BETWEEN 0 AND 366
  ),
  CONSTRAINT chk_bookings_hotel_day_checkin CHECK (
    hotel_day_checkin IS NULL OR TRIM(hotel_day_checkin) = ''
    OR (hotel_day_checkin GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'
      AND date(hotel_day_checkin) = hotel_day_checkin)
  ),
  CONSTRAINT chk_bookings_hotel_day_checkout CHECK (
    hotel_day_checkout IS NULL OR TRIM(hotel_day_checkout) = ''
    OR (hotel_day_checkout GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'
      AND date(hotel_day_checkout) = hotel_day_checkout)
  )
);
CREATE INDEX IF NOT EXISTS idx_bookings_updated ON bookings(updated_at);
CREATE INDEX IF NOT EXISTS idx_bookings_status_day ON bookings(status, hotel_day_checkin);
CREATE INDEX IF NOT EXISTS idx_bookings_room ON bookings(room_number);
CREATE INDEX IF NOT EXISTS idx_bookings_guest ON bookings(guest_name);
CREATE INDEX IF NOT EXISTS idx_bookings_deleted ON bookings(deleted_at);
CREATE INDEX IF NOT EXISTS idx_bookings_checkin ON bookings(checkin_date);

-- ─── Guest Infos ──────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS guest_infos (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  room_number TEXT NOT NULL,
  guest_name TEXT NOT NULL,
  nationality TEXT NOT NULL,
  id_number TEXT NOT NULL,
  id_type TEXT NOT NULL DEFAULT 'بطاقة شخصية',
  issue_date TEXT,
  issue_place TEXT,
  governorate TEXT,
  notes TEXT,
  entry_date TEXT,
  -- ✅ Parity (2026-09-05): Drift GuestInfos
  guest_phone TEXT,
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
CREATE INDEX IF NOT EXISTS idx_guest_infos_updated ON guest_infos(updated_at);
CREATE INDEX IF NOT EXISTS idx_guest_infos_room ON guest_infos(room_number);

-- ─── Booking Notes ────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS booking_notes (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  booking_id INTEGER NOT NULL,
  note_text TEXT NOT NULL,
  alert_type TEXT NOT NULL,
  alert_until TEXT,
  is_active INTEGER NOT NULL DEFAULT 1,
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
  sync_origin TEXT,
  booking_uuid_cache TEXT
);
CREATE INDEX IF NOT EXISTS idx_booking_notes_updated ON booking_notes(updated_at);
CREATE INDEX IF NOT EXISTS idx_booking_notes_booking ON booking_notes(booking_id);
CREATE INDEX IF NOT EXISTS idx_booking_notes_uuid_cache ON booking_notes(booking_uuid_cache);

-- ─── Booking Nights ───────────────────────────────────────────
CREATE TABLE IF NOT EXISTS booking_nights (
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
  -- ✅ Parity (2026-09-05): Drift BookingNights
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
  sync_origin TEXT,
  -- ✅ 0022: مفتاح اليوم وتواريخ الليلة ASCII yyyy-MM-dd،
  -- والأسعار غير سالبة (adjustment وحده قد يسلب: خصم).
  CONSTRAINT chk_booking_nights_hotel_day_key CHECK (
    hotel_day_key GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'
    AND date(hotel_day_key) = hotel_day_key
  ),
  CONSTRAINT chk_booking_nights_night_start CHECK (
    substr(night_start, 1, 10) GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'
    AND date(substr(night_start, 1, 10)) = substr(night_start, 1, 10)
    AND (length(night_start) = 10 OR substr(night_start, 11, 1) IN ('T', ' '))
  ),
  CONSTRAINT chk_booking_nights_night_end CHECK (
    substr(night_end, 1, 10) GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'
    AND date(substr(night_end, 1, 10)) = substr(night_end, 1, 10)
    AND (length(night_end) = 10 OR substr(night_end, 11, 1) IN ('T', ' '))
  ),
  CONSTRAINT chk_booking_nights_sequence CHECK (
    typeof(sequence) = 'integer' AND sequence BETWEEN 0 AND 366
  ),
  CONSTRAINT chk_booking_nights_nightly_rate CHECK (
    typeof(nightly_rate) IN ('integer', 'real') AND nightly_rate >= 0
  ),
  CONSTRAINT chk_booking_nights_base_rate CHECK (
    typeof(base_rate) IN ('integer', 'real') AND base_rate >= 0
  ),
  CONSTRAINT chk_booking_nights_final_rate CHECK (
    typeof(final_rate) IN ('integer', 'real') AND final_rate >= 0
  )
);
CREATE INDEX IF NOT EXISTS idx_booking_nights_updated ON booking_nights(updated_at);
CREATE INDEX IF NOT EXISTS idx_booking_nights_booking ON booking_nights(booking_local_id);
-- ✅ 0019: natural key is the booking UUID, never booking_local_id.
CREATE UNIQUE INDEX IF NOT EXISTS idx_booking_nights_booking_uuid_day
  ON booking_nights(booking_uuid_cache, hotel_day_key)
  WHERE deleted_at IS NULL AND booking_uuid_cache IS NOT NULL AND booking_uuid_cache != '';
CREATE INDEX IF NOT EXISTS idx_booking_nights_booking_uuid ON booking_nights(booking_uuid_cache);

-- ─── Booking Price Adjustments ────────────────────────────────
CREATE TABLE IF NOT EXISTS booking_price_adjustments (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  booking_local_uuid TEXT NOT NULL,
  booking_local_id INTEGER,
  room_number TEXT,
  adjustment_type INTEGER NOT NULL DEFAULT 0,
  adjustment_mode TEXT NOT NULL DEFAULT 'per_night',
  amount REAL NOT NULL DEFAULT 0,
  effective_hotel_day TEXT NOT NULL,
  end_hotel_day TEXT,
  is_active INTEGER NOT NULL DEFAULT 1,
  reason TEXT,
  applied_by TEXT,
  cancelled_at TEXT,
  cancelled_by TEXT,
  -- ✅ Parity (2026-09-05): Drift BookingPriceAdjustments
  booking_uuid TEXT,
  applied_at INTEGER,
  -- ✅ Audit (2026-12-10): موجودة في D1 الحي
  applied_date TEXT,
  hotel_day_key TEXT,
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
  sync_origin TEXT,
  -- ✅ 0022: أيام فندقية ASCII yyyy-MM-dd (الفارغ في الاختياري
  -- = غير مضبوط؛ effective إلزامي الصيغة).
  CONSTRAINT chk_bpa_effective_hotel_day CHECK (
    effective_hotel_day GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'
    AND date(effective_hotel_day) = effective_hotel_day
  ),
  CONSTRAINT chk_bpa_end_hotel_day CHECK (
    end_hotel_day IS NULL OR TRIM(end_hotel_day) = ''
    OR (end_hotel_day GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'
      AND date(end_hotel_day) = end_hotel_day)
  ),
  CONSTRAINT chk_bpa_hotel_day_key CHECK (
    hotel_day_key IS NULL OR TRIM(hotel_day_key) = ''
    OR (hotel_day_key GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'
      AND date(hotel_day_key) = hotel_day_key)
  )
);
CREATE INDEX IF NOT EXISTS idx_bpa_updated ON booking_price_adjustments(updated_at);
CREATE INDEX IF NOT EXISTS idx_bpa_booking ON booking_price_adjustments(booking_local_uuid, is_active);
CREATE INDEX IF NOT EXISTS idx_bpa_dates ON booking_price_adjustments(effective_hotel_day, end_hotel_day);

-- ─── Payments ─────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS payments (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  server_payment_id INTEGER,
  booking_local_id INTEGER,
  server_booking_id INTEGER,
  room_number TEXT,
  amount REAL NOT NULL,
  payment_date TEXT NOT NULL,
  notes TEXT,
  payment_method TEXT NOT NULL,
  revenue_type TEXT NOT NULL,
  cash_transaction_local_id INTEGER,
  cash_transaction_server_id INTEGER,
  reference_number TEXT,
  hotel_day_key TEXT,
  is_pending_balance INTEGER NOT NULL DEFAULT 0,
  linked_debt_uuid TEXT,
  booking_uuid_cache TEXT,
  discount_amount REAL,
  discount_start_date TEXT,
  is_voided INTEGER NOT NULL DEFAULT 0,
  voided_at INTEGER,
  voided_by TEXT,
  -- ✅ Parity (2026-09-05): Drift Payments — بيانات الإبطال
  -- الكاملة وهوية المستلم (الخيار A) لعرض استلامات النوبات
  -- عبر الأجهزة (dashboards منسوبة للمستخدم الصحيح)
  void_reason TEXT,
  is_immutable INTEGER NOT NULL DEFAULT 0,
  received_by_user_id INTEGER,
  received_by_name TEXT,
  received_session_uuid TEXT,
  received_by_cloud_id TEXT,
  -- ✅ Audit (2026-12-10): موجودة في D1 الحي — هوية منفّذ الحذف الناعم
  deleted_by_device TEXT,
  deleted_by_name TEXT,
  -- ✅ 0019: UUID link companions for cash_transaction_local_id /
  -- received_by_user_id (numeric shadows only)
  cash_transaction_uuid TEXT,
  received_by_user_uuid TEXT,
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
  sync_origin TEXT,
  -- ✅ 0022: تاريخ الدفعة ومفتاح يومها ASCII yyyy-MM-dd
  -- (المفتاح الفارغ/null = يُشتق من التاريخ في التقارير).
  CONSTRAINT chk_payments_payment_date CHECK (
    substr(payment_date, 1, 10) GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'
    AND date(substr(payment_date, 1, 10)) = substr(payment_date, 1, 10)
    AND (length(payment_date) = 10 OR substr(payment_date, 11, 1) IN ('T', ' '))
  ),
  CONSTRAINT chk_payments_hotel_day_key CHECK (
    hotel_day_key IS NULL OR TRIM(hotel_day_key) = ''
    OR (hotel_day_key GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'
      AND date(hotel_day_key) = hotel_day_key)
  )
);
CREATE INDEX IF NOT EXISTS idx_payments_updated ON payments(updated_at);
CREATE INDEX IF NOT EXISTS idx_payments_booking ON payments(booking_local_id, hotel_day_key);
CREATE INDEX IF NOT EXISTS idx_payments_room_day ON payments(room_number, hotel_day_key);
CREATE INDEX IF NOT EXISTS idx_payments_date ON payments(payment_date);
CREATE INDEX IF NOT EXISTS idx_payments_revenue ON payments(revenue_type, hotel_day_key);
CREATE INDEX IF NOT EXISTS idx_payments_void ON payments(is_voided);
CREATE INDEX IF NOT EXISTS idx_payments_deleted ON payments(deleted_at);
CREATE INDEX IF NOT EXISTS idx_payments_cash_tx_uuid ON payments(cash_transaction_uuid);
CREATE INDEX IF NOT EXISTS idx_payments_received_by_uuid ON payments(received_by_user_uuid);

-- ─── Expenses ─────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS expenses (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  expense_type TEXT NOT NULL,
  expense_kind TEXT CHECK (expense_kind IS NULL OR expense_kind IN ('normal','salary_advance','salary_installment','salary_withdrawal','salary_deduction','unclassified')),
  related_id INTEGER,
  description TEXT NOT NULL,
  amount REAL NOT NULL,
  date TEXT NOT NULL,
  cash_transaction_id INTEGER,
  hotel_day_key TEXT,
  category_uuid TEXT,
  cash_flow_uuid TEXT,
  is_auto_generated INTEGER NOT NULL DEFAULT 0,
  employee_uuid TEXT,
  withdrawal_uuid TEXT,
  employee_link_cleared INTEGER NOT NULL DEFAULT 0,
  -- ✅ 0019: UUID companion for cash_transaction_id
  cash_transaction_uuid TEXT,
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
CREATE INDEX IF NOT EXISTS idx_expenses_updated ON expenses(updated_at);
CREATE INDEX IF NOT EXISTS idx_expenses_hotel_day ON expenses(hotel_day_key);
CREATE INDEX IF NOT EXISTS idx_expenses_category ON expenses(category_uuid);
CREATE INDEX IF NOT EXISTS idx_expenses_date ON expenses(date);
CREATE INDEX IF NOT EXISTS idx_expenses_deleted ON expenses(deleted_at);
CREATE INDEX IF NOT EXISTS idx_expenses_withdrawal_uuid ON expenses(withdrawal_uuid);
CREATE INDEX IF NOT EXISTS idx_expenses_cash_tx_uuid ON expenses(cash_transaction_uuid);

-- ─── Debts ────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS debts (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  booking_local_id INTEGER,
  guest_name TEXT NOT NULL,
  checkin_date TEXT NOT NULL,
  checkout_date TEXT NOT NULL,
  date_recorded TEXT NOT NULL DEFAULT '',
  debt_reason TEXT NOT NULL DEFAULT '',
  total_amount REAL NOT NULL,
  paid_amount REAL NOT NULL,
  remaining_amount REAL NOT NULL,
  payment_date TEXT NOT NULL,
  is_settled INTEGER NOT NULL DEFAULT 0,
  pledge TEXT,
  pledge_type TEXT,
  note TEXT,
  debt_uuid TEXT,
  hotel_day_opened TEXT,
  hotel_day_closed TEXT,
  is_from_auto_fix INTEGER NOT NULL DEFAULT 0,
  settlement_confirmed INTEGER NOT NULL DEFAULT 0,
  -- ✅ Parity (2026-09-05): Drift Debts Wave-6 — أعمدة عقد
  -- Appwrite (appwrite_sync_utils.dart:362-411)
  guest_phone TEXT,
  description TEXT,
  status TEXT,
  due_date TEXT,
  booking_uuid_cache TEXT,
  debtor_name TEXT,
  amount REAL,
  date TEXT,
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
CREATE INDEX IF NOT EXISTS idx_debts_updated ON debts(updated_at);
CREATE INDEX IF NOT EXISTS idx_debts_status ON debts(is_settled, is_from_auto_fix);
CREATE INDEX IF NOT EXISTS idx_debts_guest ON debts(guest_name);
CREATE INDEX IF NOT EXISTS idx_debts_booking ON debts(booking_local_id);
CREATE INDEX IF NOT EXISTS idx_debts_payment_date ON debts(payment_date);
CREATE INDEX IF NOT EXISTS idx_debts_deleted ON debts(deleted_at);

-- ─── Salary Payments ──────────────────────────────────────────
CREATE TABLE IF NOT EXISTS salary_payments (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  cycle_id INTEGER NOT NULL,
  -- ✅ (2026-09-19) مرجع الموظف المستقر عبر الأجهزة — migration 0007
  -- (مُردَّم من دورة الدفع salary_cycles عبر employee_uuid).
  employee_uuid TEXT,
  cycle_uuid TEXT,
  amount INTEGER NOT NULL DEFAULT 0,
  hotel_day_key TEXT,
  payment_date_iso TEXT NOT NULL,
  method TEXT,
  is_auto_generated INTEGER NOT NULL DEFAULT 0,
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
CREATE INDEX IF NOT EXISTS idx_salary_payments_updated ON salary_payments(updated_at);
CREATE INDEX IF NOT EXISTS idx_salary_payments_employee_uuid ON salary_payments(employee_uuid);
CREATE INDEX IF NOT EXISTS idx_salary_payments_cycle ON salary_payments(cycle_id, hotel_day_key);
CREATE INDEX IF NOT EXISTS idx_salary_payments_cycle_uuid ON salary_payments(cycle_uuid);

-- ─── Salary Withdrawals ───────────────────────────────────────
CREATE TABLE IF NOT EXISTS salary_withdrawals (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  employee_id INTEGER NOT NULL,
  -- ✅ (2026-09-10) مرجع الأب المستقر عبر الأجهزة — migration 0006.
  -- employee_id وحده رقمي محلي على جهاز المصدر ولا يحل عبر الأجهزة.
  employee_uuid TEXT,
  amount REAL NOT NULL,
  withdraw_date TEXT NOT NULL,
  reason TEXT,
  hotel_day_key TEXT,
  withdrawal_type TEXT,
  description TEXT,
  -- ✅ Audit (2026-12-10): موجودة في D1 الحي
  recorder_name TEXT,
  -- ✅ 0019 (gap #20): client employee_name was silently dropped
  employee_name TEXT,
  expense_id INTEGER,
  expense_uuid TEXT,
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
CREATE INDEX IF NOT EXISTS idx_salary_withdrawals_updated ON salary_withdrawals(updated_at);
CREATE INDEX IF NOT EXISTS idx_salary_withdrawals_employee ON salary_withdrawals(employee_id);
CREATE INDEX IF NOT EXISTS idx_salary_withdrawals_expense ON salary_withdrawals(expense_id);
CREATE INDEX IF NOT EXISTS idx_salary_withdrawals_expense_uuid ON salary_withdrawals(expense_uuid);
CREATE INDEX IF NOT EXISTS idx_salary_withdrawals_hotel_day ON salary_withdrawals(hotel_day_key);

-- ─── Salary Carry-Over Logs ───────────────────────────────────
CREATE TABLE IF NOT EXISTS salary_carry_over_logs (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  employee_id INTEGER NOT NULL,
  employee_uuid TEXT,
  amount REAL NOT NULL,
  previous_cycle_start TEXT NOT NULL,
  previous_cycle_end TEXT NOT NULL,
  new_cycle_start TEXT NOT NULL,
  new_cycle_end TEXT NOT NULL,
  reason TEXT NOT NULL,
  carried_at INTEGER NOT NULL,
  -- ✅ Parity (2026-09-05): Drift SalaryCarryOverLogs
  from_cycle_id TEXT,
  to_cycle_id TEXT,
  carry_date TEXT,
  performed_by TEXT,
  hotel_day_key TEXT,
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
CREATE INDEX IF NOT EXISTS idx_salary_carryover_updated ON salary_carry_over_logs(updated_at);
CREATE INDEX IF NOT EXISTS idx_salary_carryover_employee ON salary_carry_over_logs(employee_id);
CREATE INDEX IF NOT EXISTS idx_salary_carryover_employee_uuid ON salary_carry_over_logs(employee_uuid);

-- ─── Shift Notes ──────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS shift_notes (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  title TEXT NOT NULL,
  content TEXT NOT NULL,
  priority TEXT NOT NULL DEFAULT 'medium',
  shift_type TEXT NOT NULL DEFAULT 'all',
  is_read INTEGER NOT NULL DEFAULT 0,
  expires_at TEXT,
  created_by TEXT NOT NULL DEFAULT 'user',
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
CREATE INDEX IF NOT EXISTS idx_shift_notes_updated ON shift_notes(updated_at);
CREATE INDEX IF NOT EXISTS idx_shift_notes_created_by ON shift_notes(created_by);
CREATE INDEX IF NOT EXISTS idx_shift_notes_read ON shift_notes(is_read);
CREATE INDEX IF NOT EXISTS idx_shift_notes_priority ON shift_notes(priority);
CREATE INDEX IF NOT EXISTS idx_shift_notes_shift_type ON shift_notes(shift_type);

-- ─── Hotel Day Ledger ─────────────────────────────────────────
CREATE TABLE IF NOT EXISTS hotel_day_ledger (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  hotel_day_key TEXT NOT NULL UNIQUE,
  total_income REAL NOT NULL DEFAULT 0,
  total_expenses REAL NOT NULL DEFAULT 0,
  pending_balances REAL NOT NULL DEFAULT 0,
  occupancy_rate REAL NOT NULL DEFAULT 0,
  bookings_processed INTEGER NOT NULL DEFAULT 0,
  payments_processed INTEGER NOT NULL DEFAULT 0,
  debts_processed INTEGER NOT NULL DEFAULT 0,
  expenses_processed INTEGER NOT NULL DEFAULT 0,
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
  sync_origin TEXT,
  -- ✅ 0022: مفتاح اليوم هو هوية الصف — ASCII yyyy-MM-dd حصراً.
  CONSTRAINT chk_hotel_day_ledger_hotel_day_key CHECK (
    hotel_day_key GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'
    AND date(hotel_day_key) = hotel_day_key
  )
);
CREATE INDEX IF NOT EXISTS idx_hotel_day_ledger_updated ON hotel_day_ledger(updated_at);

-- ─── Price Adjustments ────────────────────────────────────────
CREATE TABLE IF NOT EXISTS price_adjustments (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  target_type TEXT NOT NULL,
  target_uuid TEXT NOT NULL,
  adjustment_type TEXT NOT NULL,
  -- ✅ Type fix (2026-09-05): Wave 6b غيّر Drift إلى RealColumn
  -- (عقد السحابة double — منع اقتطاع 1500.75) ولم يُحدَّث هنا.
  previous_value REAL NOT NULL,
  new_value REAL NOT NULL,
  reason TEXT,
  effective_date TEXT NOT NULL,
  applied_by TEXT NOT NULL,
  -- ✅ 0019 (gap #23): non-nullable with '' default (client contract)
  hotel_day_key TEXT NOT NULL DEFAULT '',
  is_reversed INTEGER NOT NULL DEFAULT 0,
  reversed_at TEXT,
  reversed_by TEXT,
  -- ✅ Parity (2026-09-05): Drift PriceAdjustments
  adjustment_mode TEXT NOT NULL DEFAULT 'per_night',
  booking_uuid TEXT,
  applied_at INTEGER,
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
  sync_origin TEXT,
  -- ✅ 0022: effective_date ASCII، ومفتاح اليوم إما فارغ
  -- (يُشتق خادمياً — gap #23) أو ASCII yyyy-MM-dd.
  CONSTRAINT chk_price_adjustments_effective_date CHECK (
    substr(effective_date, 1, 10) GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'
    AND date(substr(effective_date, 1, 10)) = substr(effective_date, 1, 10)
    AND (length(effective_date) = 10 OR substr(effective_date, 11, 1) IN ('T', ' '))
  ),
  CONSTRAINT chk_price_adjustments_hotel_day_key CHECK (
    TRIM(hotel_day_key) = ''
    OR (hotel_day_key GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'
      AND date(hotel_day_key) = hotel_day_key)
  )
);
CREATE INDEX IF NOT EXISTS idx_price_adj_updated ON price_adjustments(updated_at);
CREATE INDEX IF NOT EXISTS idx_price_adj_target ON price_adjustments(target_type, target_uuid);
CREATE INDEX IF NOT EXISTS idx_price_adj_day ON price_adjustments(hotel_day_key);

-- ─── Audit Logs ───────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS audit_logs (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  operation_type TEXT NOT NULL,
  -- ✅ Audit (2026-12-10): العمود التوافقي — عُبِّئ من operation_type
  -- في migration 0018
  action TEXT,
  entity_type TEXT NOT NULL,
  entity_uuid TEXT NOT NULL,
  entity_id INTEGER,
  previous_state TEXT,
  new_state TEXT,
  changed_fields TEXT,
  performed_by TEXT NOT NULL,
  ip_address TEXT,
  hotel_day_key TEXT NOT NULL,
  timestamp INTEGER NOT NULL,
  timestamp_iso TEXT NOT NULL,
  is_financial INTEGER NOT NULL DEFAULT 0,
  amount_impact INTEGER,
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
CREATE INDEX IF NOT EXISTS idx_audit_updated ON audit_logs(updated_at);
CREATE INDEX IF NOT EXISTS idx_audit_entity ON audit_logs(entity_type, entity_uuid);
CREATE INDEX IF NOT EXISTS idx_audit_timestamp ON audit_logs(timestamp);
CREATE INDEX IF NOT EXISTS idx_audit_financial ON audit_logs(is_financial, hotel_day_key);

-- ─── Payment Voids ────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS payment_voids (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  original_payment_uuid TEXT NOT NULL UNIQUE,
  original_payment_id INTEGER NOT NULL,
  booking_uuid TEXT NOT NULL,
  voided_amount INTEGER NOT NULL,
  void_reason TEXT NOT NULL,
  voided_by TEXT NOT NULL,
  voided_at INTEGER NOT NULL,
  voided_at_iso TEXT NOT NULL,
  hotel_day_key TEXT NOT NULL,
  reversal_payment_uuid TEXT,
  approved_by TEXT,
  note TEXT,
  original_amount REAL,
  payment_uuid TEXT,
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
CREATE INDEX IF NOT EXISTS idx_payment_voids_updated ON payment_voids(updated_at);
CREATE INDEX IF NOT EXISTS idx_void_booking ON payment_voids(booking_uuid);
CREATE INDEX IF NOT EXISTS idx_void_day ON payment_voids(hotel_day_key);
--        whitelist) converted camelCase → snake_case.
--
--  Conventions identical to schema.sql (booleans stored as INTEGER NOT
--  NULL DEFAULT 0/1; last_modified NOT NULL DEFAULT 0;
--  idx_<table>_updated / idx_<table>_deleted).
--  ✅ Audit (2026-12-10): sync_timestamp/sync_origin أضيفت لاحقاً إلى
--  جداول الأعمال (بما فيها blacklist) لمطابقة D1 الحي — عمودان
--  قابلان للـ NULL خارج عقد Drift SyncFields الأساسي.
--
--    * id INTEGER PRIMARY KEY AUTOINCREMENT (server-generated)
--    * local_uuid TEXT NOT NULL UNIQUE (client identity)
--    * SyncFields columns identical to the Drift mixin
--    * NO FOREIGN KEY constraints — referential integrity is owned by
--      the app layer (migration client sends references as-is)
--
--  Apply with: npm run db:migrate
-- ═══════════════════════════════════════════════════════════════

-- ─── inventory_items ─────────────────────────────────────────
CREATE TABLE IF NOT EXISTS inventory_items (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  local_uuid TEXT NOT NULL UNIQUE,
  name TEXT NOT NULL,
  unit TEXT NOT NULL DEFAULT 'قطعة',
  category TEXT,
  quantity INTEGER NOT NULL DEFAULT 0,
  -- ✅ 0019: Android/Drift canonical name; Worker mirrors
  -- current_quantity <-> quantity on every write (Flutter compat)
  current_quantity REAL NOT NULL DEFAULT 0,
  minimum_quantity INTEGER NOT NULL DEFAULT 0,
  is_active INTEGER NOT NULL DEFAULT 1,
  -- SyncFields (Drift mixin mirror)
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
CREATE INDEX IF NOT EXISTS idx_inventory_items_updated ON inventory_items(updated_at);
CREATE INDEX IF NOT EXISTS idx_inventory_items_deleted ON inventory_items(deleted_at);
CREATE INDEX IF NOT EXISTS idx_inventory_items_active_name ON inventory_items(is_active, name);
CREATE UNIQUE INDEX IF NOT EXISTS idx_inventory_items_name ON inventory_items(name) WHERE deleted_at IS NULL;

-- ─── inventory_transactions ──────────────────────────────────
CREATE TABLE IF NOT EXISTS inventory_transactions (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  local_uuid TEXT NOT NULL UNIQUE,
  item_local_uuid TEXT,
  item_id INTEGER NOT NULL,
  movement_type TEXT NOT NULL,
  -- ✅ 0019: Android canonical name, mirrored with movement_type;
  -- transaction_time (ms) and user_uuid companion for user_id
  transaction_type TEXT,
  transaction_time INTEGER,
  user_uuid TEXT,
  quantity INTEGER NOT NULL,
  balance_after INTEGER NOT NULL,
  note TEXT,
  user_id INTEGER,
  user_name TEXT,
  -- SyncFields (Drift mixin mirror)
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
CREATE INDEX IF NOT EXISTS idx_inventory_transactions_updated ON inventory_transactions(updated_at);
CREATE INDEX IF NOT EXISTS idx_inventory_transactions_deleted ON inventory_transactions(deleted_at);
CREATE INDEX IF NOT EXISTS idx_inventory_transactions_item_date ON inventory_transactions(item_id, created_at DESC);

-- ─── blacklist ───────────────────────────────────────────────
-- Guests blacklisted across devices. Local landing zone is the
-- blacklist_entries Drift table (Android + Flutter schemaVersion 73+);
-- entity name in the sync protocol stays `blacklist`.
CREATE TABLE IF NOT EXISTS blacklist (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  local_uuid TEXT NOT NULL UNIQUE,
  name TEXT NOT NULL,
  nationality TEXT NOT NULL DEFAULT '',
  national_id TEXT,
  phone TEXT,
  reason TEXT,
  notes TEXT,
  reported_by TEXT,
  active INTEGER NOT NULL DEFAULT 1,
  guest_name TEXT,
  guest_phone TEXT,
  guest_id_number TEXT,
  is_active INTEGER NOT NULL DEFAULT 1,
  added_date TEXT,
  added_by TEXT,
  -- SyncFields (Drift mixin mirror)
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
CREATE INDEX IF NOT EXISTS idx_blacklist_updated ON blacklist(updated_at);
CREATE INDEX IF NOT EXISTS idx_blacklist_deleted ON blacklist(deleted_at);
CREATE INDEX IF NOT EXISTS idx_blacklist_national_id ON blacklist(national_id);
CREATE INDEX IF NOT EXISTS idx_blacklist_guest_id_number ON blacklist(guest_id_number);

-- ─── app_settings ─────────────────────────────────────────────
-- إعدادات التطبيق (مفاتيح WhatsApp/Telegram/الفندق + SyncFields).
-- ✅ Audit (2026-12-10): أُضيفت لمطابقة D1 الحي (migration 0018)؛
-- ليست كيان مزامنة D1 في ENTITY_TABLES حالياً — تنشأ للتطابق ولأي
-- تفعيل مستقبلي.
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

-- ─── app_users ──────────────────────────────────────────────
-- App users (auth accounts) — user directive 2026-09-05: default sync
-- scope includes user_app with pull/push + outbox delta sync. Columns
-- mirror the local Drift table AppUsers (local_db.dart, schemaVersion 66)
-- which mirrors the live Appwrite app_users collection
-- (schema_extract.json validFieldsPerCollection) in snake_case; the
-- collection's duplicate userType/user_type pair maps to one user_type
-- column (the creating code always writes identical values).
CREATE TABLE IF NOT EXISTS app_users (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  local_uuid TEXT NOT NULL UNIQUE,
  username TEXT NOT NULL,
  password TEXT,
  full_name TEXT NOT NULL DEFAULT '',
  user_type TEXT NOT NULL DEFAULT '',
  permissions TEXT,
  active INTEGER NOT NULL DEFAULT 1,
  last_login INTEGER,
  credentials_version INTEGER NOT NULL DEFAULT 0,
  role TEXT,
  -- SyncFields (Drift mixin mirror)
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
CREATE INDEX IF NOT EXISTS idx_app_users_updated ON app_users(updated_at);
CREATE INDEX IF NOT EXISTS idx_app_users_deleted ON app_users(deleted_at);
CREATE INDEX IF NOT EXISTS idx_app_users_username ON app_users(username);
-- ─── custom_list_items (✅ 0019 — dynamic catalogs) ───────────
-- Client columns (CustomListItemEntity) + base sync fields.
-- No numeric FK: catalogs are keyed by list_key text and rows are
-- referenced elsewhere (e.g. expenses.category_uuid) by local_uuid.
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
-- Natural key (mirrors the client unique index, live rows only so a
-- deleted catalog entry can be recreated under a new local_uuid).
CREATE UNIQUE INDEX IF NOT EXISTS idx_custom_list_items_list_key_name
  ON custom_list_items(list_key, name) WHERE deleted_at IS NULL;

-- ═══════════════════════════════════════════════════════════════
--  0009 — finance_snapshots: اعتماد نسخة أسبوعية من نموذج التدفقات
--
--  خطوات التحديث الأسبوعي (§8): عند اعتماد نسخة النموذج يُحفظ توقع
--  الـ13 أسبوعاً كاملاً (forecast_json) مع ملخصه الرقمي، ثم تُقارن
--  الأسابيع المنتهية فعلياً بحركات D1 الحية عبر /api/finance/variance
--  بإنذارات 5% (أخضر) / 10% (أصفر) / >10% (أحمر).
--
--  النسخ للقراءة فقط (append-only): لا UPDATE ولا DELETE من API —
--  سجل الحوكمة يبقى سليماً؛ الحجم نمو أسبوعي واحد (~10KB) ضئيل.
-- ═══════════════════════════════════════════════════════════════

CREATE TABLE IF NOT EXISTS finance_snapshots (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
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
);
CREATE INDEX IF NOT EXISTS idx_finance_snapshots_approved
  ON finance_snapshots(approved_at DESC);
CREATE INDEX IF NOT EXISTS idx_finance_snapshots_scenario
  ON finance_snapshots(scenario_key, approved_at DESC);

-- ═══════════════════════════════════════════════════════════════
--  0010 — sync_meta: جيل بيانات المزامنة (epoch) — انظر migrations/0010_sync_meta.sql
-- ═══════════════════════════════════════════════════════════════
CREATE TABLE IF NOT EXISTS sync_meta (
  k TEXT PRIMARY KEY,
  v TEXT NOT NULL,
  updated_at INTEGER NOT NULL DEFAULT (unixepoch())
);

INSERT OR IGNORE INTO sync_meta (k, v) VALUES ('epoch', lower(hex(randomblob(16))));

-- ═══════════════════════════════════════════════════════════════
--  Parity unification — additional schema parity with branch3
-- ═══════════════════════════════════════════════════════════════

-- 0013 — partial unique index on salary_withdrawals.expense_uuid so the
-- mirror row is unique per active source expense. NULLs are allowed
-- (legacy direct withdrawals + soft-deleted mirrors).
CREATE UNIQUE INDEX IF NOT EXISTS idx_salary_withdrawals_active_expense
  ON salary_withdrawals(expense_uuid) WHERE deleted_at IS NULL AND expense_uuid IS NOT NULL;

-- 0014 — wall-clock conflict timestamps. Restore this table alongside
-- entity data; rotate epoch after a server restore.
CREATE TABLE IF NOT EXISTS sync_write_times (
  entity TEXT NOT NULL,
  local_uuid TEXT NOT NULL,
  edited_at INTEGER NOT NULL,
  PRIMARY KEY (entity, local_uuid)
);

-- ═══════════════════════════════════════════════════════════════
--  0020 — إعداد Telegram المركزي المشفَّر (انظر
--  migrations/0020_telegram_config.sql وsrc/telegram-config.ts):
--  صف وحيد بنص مشفر AES-GCM فقط، خارج كيانات المزامنة عمداً —
--  لا pull/push/outbox. التدقيق بلا قيم.
-- ═══════════════════════════════════════════════════════════════
CREATE TABLE IF NOT EXISTS telegram_config (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  ciphertext TEXT NOT NULL,
  iv TEXT NOT NULL,
  key_version INTEGER NOT NULL DEFAULT 1,
  updated_at INTEGER NOT NULL,
  updated_by TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS telegram_config_audit (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  action TEXT NOT NULL,
  actor_username TEXT NOT NULL,
  actor_role TEXT NOT NULL,
  created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_telegram_config_audit_created
  ON telegram_config_audit(created_at);

-- ═══════════════════════════════════════════════════════════════
--  فهارس استعلامات السحب (migration 0021) — تُنشأ أيضاً في التثبيت الجديد
-- ═══════════════════════════════════════════════════════════════
CREATE INDEX IF NOT EXISTS idx_rooms_updated_uuid ON rooms(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_bookings_updated_uuid ON bookings(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_payments_updated_uuid ON payments(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_expenses_updated_uuid ON expenses(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_employees_updated_uuid ON employees(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_debts_updated_uuid ON debts(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_booking_notes_updated_uuid ON booking_notes(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_booking_nights_updated_uuid ON booking_nights(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_booking_price_adjustments_updated_uuid ON booking_price_adjustments(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_guest_infos_updated_uuid ON guest_infos(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_hotel_day_ledger_updated_uuid ON hotel_day_ledger(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_shift_notes_updated_uuid ON shift_notes(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_cash_transactions_updated_uuid ON cash_transactions(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_salary_cycles_updated_uuid ON salary_cycles(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_salary_payments_updated_uuid ON salary_payments(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_salary_withdrawals_updated_uuid ON salary_withdrawals(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_salary_carry_over_logs_updated_uuid ON salary_carry_over_logs(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_price_adjustments_updated_uuid ON price_adjustments(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_audit_logs_updated_uuid ON audit_logs(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_payment_voids_updated_uuid ON payment_voids(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_inventory_items_updated_uuid ON inventory_items(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_inventory_transactions_updated_uuid ON inventory_transactions(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_app_users_updated_uuid ON app_users(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_devices_updated_uuid ON devices(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_blacklist_updated_uuid ON blacklist(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_custom_list_items_updated_uuid ON custom_list_items(updated_at, local_uuid);

CREATE INDEX IF NOT EXISTS idx_booking_notes_deleted ON booking_notes(deleted_at);
CREATE INDEX IF NOT EXISTS idx_booking_nights_deleted ON booking_nights(deleted_at);
CREATE INDEX IF NOT EXISTS idx_booking_price_adjustments_deleted ON booking_price_adjustments(deleted_at);
CREATE INDEX IF NOT EXISTS idx_guest_infos_deleted ON guest_infos(deleted_at);
CREATE INDEX IF NOT EXISTS idx_hotel_day_ledger_deleted ON hotel_day_ledger(deleted_at);
CREATE INDEX IF NOT EXISTS idx_shift_notes_deleted ON shift_notes(deleted_at);
CREATE INDEX IF NOT EXISTS idx_cash_transactions_deleted ON cash_transactions(deleted_at);
CREATE INDEX IF NOT EXISTS idx_salary_cycles_deleted ON salary_cycles(deleted_at);
CREATE INDEX IF NOT EXISTS idx_salary_payments_deleted ON salary_payments(deleted_at);
CREATE INDEX IF NOT EXISTS idx_salary_withdrawals_deleted ON salary_withdrawals(deleted_at);
CREATE INDEX IF NOT EXISTS idx_salary_carry_over_logs_deleted ON salary_carry_over_logs(deleted_at);
CREATE INDEX IF NOT EXISTS idx_price_adjustments_deleted ON price_adjustments(deleted_at);
CREATE INDEX IF NOT EXISTS idx_audit_logs_deleted ON audit_logs(deleted_at);
CREATE INDEX IF NOT EXISTS idx_payment_voids_deleted ON payment_voids(deleted_at);
