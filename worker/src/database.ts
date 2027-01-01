// ═══════════════════════════════════════════════════════════════
//  database.ts — D1 Database Layer
//  Handles all SQL queries with parameterized statements (SQL injection safe)
// ═══════════════════════════════════════════════════════════════

import type { D1Database, D1Result } from '@cloudflare/workers-types';
import { expenseKind } from './expense-kind';
import {
  canPullEntity,
  sanitizeAuditPayload,
  sanitizeRecordForRole,
} from './access';
import type { PushActor } from './actor-access';
import { hotelDayKeyAden } from './daily-report';
import { countedPaymentExpr } from './counted-payment';

// ─── Types ────────────────────────────────────────────────────

export interface SyncRecord {
  id?: string;
  local_uuid: string;
  server_id?: string | null;
  created_at: number;
  updated_at: number;
  deleted_at?: number | null;
  version: number;
  device_id?: string;
  vector_clock?: string;
  origin?: string;
  idempotency_key?: string | null;
  [key: string]: unknown;
}

export interface PullResult {
  changes: SyncRecord[];
  cursor: number;
  /**
   * ✅ (مراجعة UUID 2026-12-30 — W7) المكوّن الثاني لمؤشر السحب المركّب:
   * local_uuid آخر صف سُلِّم في الصفحة. مع `cursor` يحدّد موضعًا لا يقطع
   * مجموعة صفوف تتشارك الطابع نفسه، فتُتصفَّح مجموعة من أي حجم بلا سقف.
   * null = المؤشر على حدّ طابع فقط (عقد cursor القديم، أو صفحة فارغة
   * من عميل لا يرسل cursor_uuid).
   */
  cursor_uuid: string | null;
  has_more: boolean;
  /**
   * ✅ (2026-09-10) طلب المستخدم: «مؤشر السحب الكامل يجب أن أعرف حجم
   * السحب والمتبقي». عدد الصفوف الباقية بعد cursor (عبر كل الجداول،
   * بنفس فلاتر الطلب) ناقص ما أعيد في هذه الصفحة.
   * null = لم يُطلب الحساب (include_remaining=1 فقط — السحب الكامل)
   * حتى تبقى delta pulls رخيصة بلا COUNT إضافي.
   */
  remaining: number | null;
  /**
   * Tables that failed this round (typically schema drift: a migration
   * applied to code but not to live D1). Their rows are skipped for now.
   * The mobile client treats a non-empty list as a failed sync and does not
   * advance its checkpoint, so fixing D1 and retrying backfills the rows.
   */
  errors: Array<{ entity: string; error: string }>;
}

export interface PushOperation {
  idempotencyKey: string;
  entity: string;
  operation: 'create' | 'update' | 'delete';
  data: Record<string, unknown>;
  vectorClock: string;
  updatedAt: number;
  deviceId?: string;
  /**
   * ✅ الدمج الثلاثي (2026-12-16، أمر المالك): لقطة القيم الجوهرية قبل
   * تعديل الجهاز (ما بدأ منه) — اختيارية ومتوافقة خلفياً. غيابها
   * (عملاء Dart/قدامى) يبقي حسم LWW الحالي كما هو؛ حضورها يجعل الخادم
   * يدمج حقلاً بحقل بدل أن يطمس last_write_wins تعديلاً بصمت.
   */
  base?: Record<string, unknown>;
  /**
   * منشئ العملية البشري على الجهاز (app_users.local_uuid + نسخة
   * اعتماداته لحظة الإنشاء) — اختياري ومتوافق خلفياً: غيابه/‏null
   * = السلوك الحالي تماماً (عملاء قدامى وحساب admin المدمج بلا
   * صف). حضوره يجعل handlePush يعيد فحص الحساب بحالته الحالية في
   * D1 قبل التنفيذ (actor-access.ts) فيرفض عملية حساسة سُحبت
   * صلاحية صاحبها أثناء الأوفلاين بـstatus:'permission_revoked'.
   * لا يدخل بصمة idempotency (entity/operation/data/base فقط)
   * فإعادة التشغيل بالمفتاح نفسه تعيد نتيجتها ولو تغيّر actor.
   */
  actor?: PushActor | null;
}

// ─── Entity table mapping ─────────────────────────────────────
// 1:1 mapping — entity name = D1 table name (matches Drift SQLite schema)
// 24 synced entities (plan D7/D8 + user directives 2026-09-05 / 2026-12-13):
//   * inventory_items / inventory_transactions / blacklist added — the
//     Appwrite contract (27 collections) includes them and omitting them
//     meant inventory & blacklist writes were silently lost.
//   * app_users added (user directive 2026-09-05: default sync scope
//     includes user_app with pull/push + outbox delta sync) — the entity
//     was synced via Appwrite Cloud (appwrite_config.dart:116,
//     outbox_dao.dart _entityTableMap, auth_local_store outbox ops) but
//     the Cloudflare layer dropped it entirely; local Drift table
//     AppUsers added (schemaVersion 66) as the pull landing zone.
//   * hotel_day_ledger re-added (owner directive 2026-12-13, reversing
//     plan D8's local-only decision): the daily ledger rejoins the sync
//     scope with pull/push + outbox delta. The D1 table exists since the
//     initial schema (schema.sql) but stayed empty because no client ever
//     uploaded the entity — Android now stamps + pushes it deterministically
//     (UUID v5 keyed by hotel_day_key) so all devices converge on one row
//     per hotel day.

const ENTITY_TABLES: Record<string, string> = {
  // Core hotel entities
  rooms: 'rooms',
  bookings: 'bookings',
  payments: 'payments',
  expenses: 'expenses',
  employees: 'employees',
  debts: 'debts',

  // Booking-related
  booking_notes: 'booking_notes',
  booking_nights: 'booking_nights',
  booking_price_adjustments: 'booking_price_adjustments',
  guest_infos: 'guest_infos',

  // Hotel day ledger (daily summary — owner directive 2026-12-13 reverses
  // plan D8's local-only decision; D1 table exists since schema.sql)
  hotel_day_ledger: 'hotel_day_ledger',

  // Shift & cash
  shift_notes: 'shift_notes',
  cash_transactions: 'cash_transactions',

  // Salary
  salary_cycles: 'salary_cycles',
  salary_payments: 'salary_payments',
  salary_withdrawals: 'salary_withdrawals',
  salary_carry_over_logs: 'salary_carry_over_logs',

  // Adjustments & audit
  price_adjustments: 'price_adjustments',
  audit_logs: 'audit_logs',
  payment_voids: 'payment_voids',

  // Inventory (gap closure — was silently missing)
  inventory_items: 'inventory_items',
  inventory_transactions: 'inventory_transactions',

  // App users (auth accounts — user directive 2026-09-05; local Drift
  // table AppUsers is the pull landing zone / push source)
  app_users: 'app_users',

  // Devices (device registry + FCM targets — user directive 2026-09-05:
  // devices joins the default sync scope with pull/push + outbox delta
  // sync; local Drift table Devices schemaVersion 67 replaces the
  // Appwrite devices collection; REST /api/devices/register upserts the
  // same row via local_uuid so both paths converge)
  // ✅ (2026-12-18 توجيه المالك «لا اريد سحب جدول devices»): الجدول
  // تضخّم تاريخيًا (3,968 صفًا حيًا في D1) وسحبه يثقل كل سحب كامل،
  // فخرج من نطاق السحب وحده (PULL_EXCLUDED_ENTITIES أدناه) — الرفع
  // وتسجيل الجهاز/الحضور وFCM كما هي، ولا حذف لبيانات D1.
  devices: 'devices',

  // Blacklist (guests blacklisted across devices — local Drift table
  // blacklist_entries client-side; D1 table keeps the entity name)
  blacklist: 'blacklist',

  // Custom list items (✅ 0019, gap #6): dynamic catalogs
  // (expense_type / id_type / payment_method …) edited in settings.
  // The client entity carried full sync fields but was never wired:
  // no D1 table, no ENTITY_TABLES entry. No numeric FK — rows are
  // referenced by local_uuid (e.g. expenses.category_uuid).
  custom_list_items: 'custom_list_items',
};

const VALID_ENTITIES = new Set(Object.keys(ENTITY_TABLES));

/**
 * ✅ (2026-12-18 توجيه المالك) كيانات صالحة للرفع/التسجيل لكنها لا
 * تُسحب أبدًا (دلتا ولا كامل ولا طلب صريح بالكيان): `devices` سجل
 * أجهزة/أهداف FCM تضخّم إلى آلاف الصفوف التاريخية، ولا يحتاج أي
 * جهاز نسخة من سجل الأجهزة كلها — التسجيل والحضور يمران بـ
 * `/api/devices/register` والرفع عبر outbox، وكلاهما باقٍ كما هو.
 * الاستبعاد هنا في الخادم يحمي حتى العملاء القدامى من ثقل السحب.
 */
const PULL_EXCLUDED_ENTITIES = new Set(['devices']);

/** صف D1 خام → سجل مزامنة منقّى بحسب الدور وموسوم بـ`_entity`. */
function mapPullRows(
  raw: Record<string, unknown>[],
  ent: string,
  role: string | undefined
): SyncRecord[] {
  return raw.map((row) => {
    // ✅ عزل الأدوار: password_hash لا يغادر أبداً، وpassword
    // لمدير/مشرف فقط (خدمة المزامنة تنشر الحسابات للأجهزة).
    const record = sanitizeRecordForRole(row, role) as unknown as SyncRecord;
    // ✅ أضف _entity لكل سجل ليتمكن Flutter من معرفة الجدول
    // بدون الحاجة لتخمين نوعه من الحقول
    (record as Record<string, unknown>)._entity = ent;
    return record;
  });
}

/**
 * ✅ W7: مقارنة ترتيب المفتاح المركّب (updated_at, local_uuid) بطريقة
 * تطابق SQL حرفياً. SQLite يرتّب TEXT بترتيب BINARY (بايتات UTF-8)،
 * ومقارنة نصوص JS (< / >) ترتّب وحدات UTF-16 — وهما الترتيب نفسه.
 * أما `localeCompare` فترتيب لغوي يخالف BINARY (مثلاً 'a' < 'B' لغوياً
 * و'B' < 'a' بايتياً)، فلو رُتّبت الصفحة به وقطعت على حدّه لَقطع
 * المفتاح المركّب صفوفاً تخطّاها الاستعلام التالي. تُستخدم حصراً في
 * وضع المفتاح المركّب؛ العقد القديم يُسلّم مجموعات كاملة فلا يتأثر
 * بترتيبها الداخلي.
 */
export function compareKeysetRows(a: SyncRecord, b: SyncRecord): number {
  const d = Number(a.updated_at) - Number(b.updated_at);
  if (d !== 0) return d;
  const x = String(a.local_uuid ?? '');
  const y = String(b.local_uuid ?? '');
  return x < y ? -1 : x > y ? 1 : 0;
}

export function isValidEntity(entity: string): boolean {
  return VALID_ENTITIES.has(entity);
}

export function getTableName(entity: string): string {
  const table = ENTITY_TABLES[entity];
  if (!table) {
    throw new Error(`Unknown entity: ${entity}`);
  }
  return table;
}

/** Every physical table the API touches (entities + infrastructure). */
export const ALL_TABLE_NAMES: string[] = [
  ...Object.keys(ENTITY_TABLES),
  'users',
  'rate_limits',
];

/** Physical table names that bulk migration may write to (entities only). */
export const SYNC_ENTITY_TABLES: readonly string[] = Object.values(ENTITY_TABLES);

/**
 * ✅ (0019, gap #9) Classify a push failure so the client can tell a
 * permanent natural-key collision from a transient error instead of
 * retrying to dead-letter:
 *   duplicate        — the same natural identity already exists
 *                      (local_uuid, UUID natural keys, device_id,
 *                      hotel_day_key, original_payment_uuid,
 *                      salary expense_uuid, custom list entry);
 *   conflict         — a human-meaningful value collides with a
 *                      DIFFERENT row (rooms.room_number,
 *                      inventory_items name);
 *   validation_error — NOT NULL / CHECK constraint (permanent).
 * Returns null for anything else (transient/internal — retryable).
 * Unique keys are UUID/natural only; no numeric-id constraint is
 * classified (or created) here.
 */
export function classifyPushError(
  message: string
): { status: 'duplicate' | 'conflict' | 'validation_error'; constraint: string } | null {
  const unique = /UNIQUE constraint failed:\s*([^\n]+)/.exec(message);
  if (unique) {
    const constraint = unique[1].trim();
    const duplicatePatterns = [
      'local_uuid',
      'original_payment_uuid',
      'idx_salary_withdrawals_active_expense',
      'idx_booking_nights_booking_uuid_day',
      'idx_salary_cycles_employee_uuid_cycle',
      'idx_custom_list_items_list_key_name',
      'custom_list_items.list_key',
      'salary_withdrawals.expense_uuid',
      'devices.device_id',
      'hotel_day_ledger.hotel_day_key',
      'booking_uuid_cache',
      'employee_uuid',
    ];
    const isDuplicate = duplicatePatterns.some((pat) => constraint.includes(pat));
    return { status: isDuplicate ? 'duplicate' : 'conflict', constraint };
  }
  const notNull = /NOT NULL constraint failed:\s*([^\n]+)/.exec(message);
  if (notNull) return { status: 'validation_error', constraint: notNull[1].trim() };
  const check = /CHECK constraint failed(?::\s*([^\n]+))?/.exec(message);
  if (check) {
    // ✅ 0022: named CHECKs (chk_bookings_calculated_nights …) surface
    // their name so the client sees WHICH bound it violated, not a
    // bare 'check'. Unnamed legacy CHECKs keep the old label.
    return { status: 'validation_error', constraint: check[1]?.trim() || 'check' };
  }
  if (/FOREIGN KEY constraint failed/.test(message)) {
    return { status: 'validation_error', constraint: 'foreign_key' };
  }
  // ✅ 0019 (gap #22): wire-contract validation raised by the
  // normalizers below (e.g. an unparseable withdraw_date) is a
  // permanent validation_error, never a retryable failure.
  if (/Invalid expense_kind/.test(message)) {
    return { status: 'validation_error', constraint: 'expenses.expense_kind' };
  }
  const wire = /validation_error:\s*([^\n]+)/.exec(message);
  if (wire) return { status: 'validation_error', constraint: wire[1].trim() };
  return null;
}

/**
 * ✅ (2026-12-23) نص خطأ العملية الآمن للعميل: رسالة D1 الخام تحمل
 * SQL وأسماء مخطط داخلية، فلا تغادر الخادم (تُسجَّل console.error
 * عند نقطة الالتقاط). العقد الذي يعتمد عليه العميل محفوظ حرفياً:
 * status + constraint (بند #9) فيبقى تصنيف الرفض/إعادة المحاولة
 * كما هو، ورسائل التحقق المقصودة للعميل (هوية UUID) تمر كما هي.
 */
export function publicPushErrorMessage(message: string): string {
  const classified = classifyPushError(message);
  if (classified) return `${classified.status}: ${classified.constraint}`;
  if (
    message.startsWith('Record is missing a valid local_uuid') ||
    message.startsWith('local_uuid too long')
  ) {
    return message;
  }
  return 'internal_error: operation failed';
}

/**
 * Wire-only control fields consumed by the normalizers — never stored,
 * never reported as dropped (gap #20).
 */
const WIRE_CONTROL_FIELDS = new Set([
  'clear_employee_link',
  // ✅ علم عميل محلي (صف ليلة يحمل إجماليات الحجز): يوجّه رفع العميل
  // فقط، فلا يُكتب عموداً ولا يُبلَّغ dropped_fields.
  '__upload_booking_totals',
]);

// ─── الدمج الثلاثي لكل حقل جوهري (2026-12-16، أمر المالك) ──────
//
// العميل يرسل `base` (القيم قبل تعديله) مع `data` (القيم بعده)،
// والخادم يقارن كل حقل جوهري بثلاث قيم: base / incoming / server.
//   • غيّره الجهاز فقط (server == base)      → يُطبَّق وارد الجهاز.
//   • غيّره الخادم فقط (incoming == base)    → يبقى الخادمي (يُحذف من
//     التحديث فلا تطمسه لقطة الجهاز القديمة — هذا هو الطمس الصامت
//     الذي كان يفعله LWW عند فوز الجهاز بالطابع الزمني).
//   • غيّره الطرفان لقيمة واحدة             → لا شيء (متفقان).
//   • غيّره الطرفان لقيمتين مختلفتين        → تعارض حقيقي: يبقى
//     الخادمي، ويُسجَّل في sync_conflicts، ويُرجَع اسم الحقل في
//     `merge_conflicts` فيسجّله العميل تعارضاً مرئياً — لا طمس صامت.
// الحقول غير الجوهرية (محسوبة/وصفية/روابط رقمية محلية) خارج الدمج:
// المحسوبة تُشتق محلياً على كل جهاز، والوصفية يختمها الخادم، والرقمي
// فضاء جهاز واحد (الربط بالـUUID حصراً — مبدأ المالك) ورفقاؤه الـUUID
// جوهرية وتدخل الدمج. التعريف نظير SyncConflictGate في Kotlin.

/** الحقول المحسوبة للحجز بصيغة snake_case (12 — HotelTimeEngine). */
const COMPUTED_BOOKING_FIELDS = new Set([
  'calculated_nights', 'total_nights_cached', 'stay_duration_iso',
  'last_night_epoch', 'is_overdue', 'needs_checkout_review',
  'total_due_cached', 'total_paid_cached', 'remaining_balance_cached',
  'is_fully_paid', 'hotel_day_checkin', 'hotel_day_checkout',
]);

const NON_SUBSTANTIVE_FIELDS = new Set([
  'id', 'local_uuid', 'server_id', 'version', 'vector_clock',
  'idempotency_key', 'origin', 'device_id', 'deleted_at',
  'clear_employee_link', 'employee_link_cleared',
  '__upload_booking_totals',
  // applied_by/at يختمهما الخادم من actor عند حدود sync — اختلافهما
  // عن لقطة الجهاز ليس تعديلاً جوهرياً يصدم الدمج.
  'applied_by', 'applied_at',
]);

/**
 * ✅ (2026-12-19 بند 11) حقول *_id النصية الجوهرية: ليست روابط رقمية
 * محلية بل أكواد/هويات يحررها المستخدم (كود الموظف، الرقم الوطني).
 * استبعادها من الدمج كان يمرّرها من لقطة الجهاز القديمة في مسار
 * التحديث الكامل فتطمس قيمة خادمية أحدث بلا حسم. القائمة صريحة —
 * أي *_id رقمي محلي آخر يبقى خارج الدمج ورفيقه *_uuid هو الجوهري.
 */
const SUBSTANTIVE_ID_FIELDS = new Set([
  'employee_id', 'national_id', 'guest_id_number', 'employee_i_d',
  'received_by_cloud_id', 'telegram_chat_id', 'wa_api_instance_id',
]);

export function isSubstantiveField(key: string, entity?: string): boolean {
  // origin ليلة الحجز جوهري عبر السلك: قبر cancelled-gap موسوم به
  // يمنع المستقبِل من إعادة بناء/فوترة أيام فجوة الإلغاء، فتجريده
  // في الدمج كان يحوّل فجوة 400 إلى 600. بقية الكيانات origin
  // وصفي يختمه الخادم كما كان.
  if (key === 'origin' && entity === 'booking_nights') return true;
  if (COMPUTED_BOOKING_FIELDS.has(key) || NON_SUBSTANTIVE_FIELDS.has(key)) return false;
  if (key.endsWith('_id') && !SUBSTANTIVE_ID_FIELDS.has(key)) return false;
  if (key.startsWith('created_at') || key.startsWith('updated_at') ||
      key.startsWith('last_modified') || key.startsWith('sync_')) return false;
  return true;
}

const MERGE_UUID_RE = /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/;
const MERGE_COMPACT_UUID_RE = /^[0-9a-fA-F]{32}$/;

/**
 * ✅ (2026-12-19 بند 12) مساواة دقيقة: "" ليست null (مسح مقصود لنص
 * يختلف عن مسح null الصريح)، و"00123" ليست 123 ولا "123" (أكواد
 * بصفر بادئ)، والمسافات الطرفية جزء من القيمة. الغائب (undefined
 * في base) وحده يُعامل كـnull لأن لقطة base قد تحذف الحقل الفارغ.
 * تبقى معادلتان تمثيليتان فقط لا تغيّران المعنى: علم boolean مقابل
 * 1/0 المخزّن في SQLite، وUUID بشرطات مقابل مدمج (هوية واحدة).
 * أي اختلاف تمثيل آخر = تغيير/تعارض يُحسم ويُسجَّل، لا طمس صامت.
 */
export function mergeValuesEqual(a: unknown, b: unknown): boolean {
  const left = a === undefined ? null : a;
  const right = b === undefined ? null : b;
  if (left === null || right === null) return left === null && right === null;
  if (typeof left === 'boolean' || typeof right === 'boolean') {
    const toFlag = (v: unknown): boolean | null =>
      typeof v === 'boolean' ? v
      : typeof v === 'number' && (v === 0 || v === 1) ? v === 1
      : null;
    const lf = toFlag(left);
    const rf = toFlag(right);
    return lf !== null && rf !== null && lf === rf;
  }
  if (typeof left === 'string' && typeof right === 'string') {
    if (left === right) return true;
    const uuidLike = (s: string) => MERGE_UUID_RE.test(s) || MERGE_COMPACT_UUID_RE.test(s);
    if (uuidLike(left) && uuidLike(right)) {
      return left.replace(/-/g, '').toLowerCase() === right.replace(/-/g, '').toLowerCase();
    }
    if ((left.startsWith('{') || left.startsWith('[')) && (right.startsWith('{') || right.startsWith('['))) {
      try {
        return mergeValuesEqual(JSON.parse(left), JSON.parse(right));
      } catch {
        return false;
      }
    }
    return false;
  }
  if (Array.isArray(left) && Array.isArray(right)) {
    return left.length === right.length &&
      left.every((item, i) => mergeValuesEqual(item, right[i]));
  }
  if (typeof left === 'object' && typeof right === 'object') {
    const l = left as Record<string, unknown>;
    const r = right as Record<string, unknown>;
    const keys = new Set([...Object.keys(l), ...Object.keys(r)]);
    return [...keys].every((k) => mergeValuesEqual(l[k], r[k]));
  }
  return left === right;
}

export interface ThreeWayMergePlan {
  /** الحمولة التي تُطبَّق فعلاً (الوارد منقّى من حقول الخادم/التعارض). */
  data: Record<string, unknown>;
  /** حقول غيّرها الجهاز وحده وستُطبَّق (+ محسوبة تختلف عن المخزّن). */
  appliedFields: string[];
  /** حقول غيّرها الخادم وحده وبقيت قيمته (كانت ستُطمس بـLWW). */
  serverKeptFields: string[];
  /** تعارضات حقيقية: غيّرها الطرفان لقيمتين مختلفتين — بقي الخادمي. */
  conflictFields: string[];
}

/**
 * خطة الدمج الثلاثي لحمولة تحديث. الحقول الجوهرية الحاضرة في الوارد
 * وحدها تُقارن (غياب حقل من الوارد = لا قصد تعديل؛ المسح الصريح مفتاح
 * حاضر بقيمة null). حقل غائب من base يُعامل أساسه غائباً/null — لقطة
 * base كاملة من العميل، فغيابه يعني أنه كان فارغاً عنده.
 */
/** قراعة متجهية آمنة من عمود vector_clock (نص JSON) — null إن لم تُقرأ. */
function parseClock(value: unknown): Record<string, number> | null {
  if (typeof value !== 'string' || value.length === 0) return null;
  try {
    const parsed: unknown = JSON.parse(value);
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return null;
    const out: Record<string, number> = {};
    for (const [node, count] of Object.entries(parsed as Record<string, unknown>)) {
      if (typeof count === 'number' && Number.isFinite(count)) out[node] = count;
    }
    return out;
  } catch {
    return null;
  }
}

/**
 * ✅ (2027-01-02 إصلاح جذري — تقرير تعارضات 120 صفًا) هل تغيّر صف الخادم
 * منذ لقطة base بكتابات **هذا الجهاز وحده**؟
 *
 * الجهاز يدفع تعديلين متتاليين للصف نفسه قبل اعتماد ردّ الأول (اعتماد
 * الفائز يؤجَّل عمداً عند وجود تعديل محلي أحدث، والـbase الثاني لا
 * يُحدَّث)، فيرى الخادم «تغيّر الطرفان منذ base» ويُبقي قيمته — أي قيمة
 * تعديل الجهاز السابق — ويسقط تعديله الأحدث. هذه ليست تعارضاً حقيقياً
 * بل مراجعة الجهاز لكتابته الخاصة.
 *
 * القاعدة: كل عدّاد تقدّم على الخادم منذ base يجب أن يعود لعُقدة هذا
 * الجهاز نفسه (device_id). تقدّم أي عقدة أخرى (جهاز آخر، d1_direct_upload)
 * يعني تزامناً حقيقياً فيُترك القرار كما كان. القراعة غير المقروءة أو
 * غياب device_id = السلوك القديم (لا تغيير).
 */
export function serverChangeIsSelfAuthored(
  existing: Record<string, unknown>,
  base: Record<string, unknown> | null | undefined,
  deviceId: string | null | undefined
): boolean {
  if (!deviceId) return false;
  const serverClock = parseClock(existing?.vector_clock);
  if (!serverClock) return false;
  const baseClock = parseClock(base?.vector_clock) ?? {};
  let selfAdvanced = false;
  for (const [node, count] of Object.entries(serverClock)) {
    if (count > (baseClock[node] ?? 0)) {
      if (node !== deviceId) return false;
      selfAdvanced = true;
    }
  }
  return selfAdvanced;
}

export function planThreeWayMerge(
  existing: Record<string, unknown>,
  incoming: Record<string, unknown>,
  base: Record<string, unknown>,
  entity?: string,
  deviceId?: string | null
): ThreeWayMergePlan {
  const data: Record<string, unknown> = { ...incoming };
  // ✅ (بند 11) الحقول غير الجوهرية لا تمر من مسار الدمج إطلاقاً:
  // deleted_at الوارد كان يحذف الصف متجاوزاً حسم الحذف، والروابط
  // الرقمية *_id من لقطة قديمة كانت تطمس ربطاً أحدث. المحسوبة
  // (كاش الحجز) وحدها تمر كما كانت — يشتقها الجهاز ويختمها.
  for (const key of Object.keys(data)) {
    if (!isSubstantiveField(key, entity) && !COMPUTED_BOOKING_FIELDS.has(key) &&
        key !== 'employee_link_cleared') {
      delete data[key];
    }
  }
  const appliedFields: string[] = [];
  const serverKeptFields: string[] = [];
  const conflictFields: string[] = [];
  // تغيّر الخادم منذ base بكتابات هذا الجهاز وحده: قيمة الجهاز الجديدة
  // مراجعة لكتابته السابقة فتُطبَّق ولا تُعدّ تعارضاً (انظر
  // serverChangeIsSelfAuthored). التعارض مع كاتب آخر يبقى كما كان.
  const selfAuthored = serverChangeIsSelfAuthored(existing, base, deviceId);
  for (const key of Object.keys(incoming)) {
    if (!isSubstantiveField(key, entity)) continue;
    const baseValue = base[key];
    const incomingValue = incoming[key];
    const serverValue = existing[key];
    const deviceChanged = !mergeValuesEqual(incomingValue, baseValue);
    const serverChanged = !mergeValuesEqual(serverValue, baseValue);
    if (!deviceChanged) {
      // الجهاز لم يغيّره: لقطته القديمة لا تطمس قيمة الخادم الأحدث.
      if (serverChanged) serverKeptFields.push(key);
      delete data[key];
    } else if (!serverChanged || selfAuthored ||
               mergeValuesEqual(incomingValue, serverValue)) {
      appliedFields.push(key);
    } else {
      conflictFields.push(key);
      delete data[key];
    }
  }
  // ✅ الحقول المحسوبة (كاش الحجز) تُحسم ثلاثياً كالجوهرية، لا
  // تُكتب لمجرد اختلافها عن المخزّن: جهاز قديم بمحسوبة قديمة لا
  // يطمس كاشاً أحدث صحيحاً كتبه جهاز آخر بعد لقطة base. غيّرها
  // الجهاز وحده عن base والخادم على base ← تُكتب فعلياً (وإلا
  // ابتلعها merged بلا كتابة فبقي الكاش قديماً). لم يغيّرها الجهاز
  // ← لقطته لا تطمس الأحدث. غيّرها الطرفان لقيمتين ← يبقى
  // الخادمي ويُبلَّغ تعارضاً مرئياً. المطابق للمخزّن noop.
  for (const key of Object.keys(data)) {
    if (!COMPUTED_BOOKING_FIELDS.has(key) || data[key] === undefined) {
      continue;
    }
    const baseValue = base[key];
    const incomingValue = data[key];
    const serverValue = existing[key];
    const deviceChanged = !mergeValuesEqual(incomingValue, baseValue);
    const serverChanged = !mergeValuesEqual(serverValue, baseValue);
    if (!deviceChanged) {
      if (serverChanged) serverKeptFields.push(key);
      delete data[key];
    } else if (!serverChanged) {
      if (!mergeValuesEqual(incomingValue, serverValue)) {
        appliedFields.push(key);
      }
    } else if (mergeValuesEqual(incomingValue, serverValue)) {
      delete data[key];
    } else if (selfAuthored) {
      appliedFields.push(key);
    } else {
      conflictFields.push(key);
      delete data[key];
    }
  }
  // علم الربط خادمي (بند 2): اختلافه عن المخزّن كتابة مقصودة بذاتها
  // (تصفير عند إعادة ربط / رفع عند مسح) فلا يُبتلع في دمج بلا كتابة.
  if (
    'employee_link_cleared' in data &&
    !mergeValuesEqual(data.employee_link_cleared, existing.employee_link_cleared)
  ) {
    appliedFields.push('employee_link_cleared');
  }
  return { data, appliedFields, serverKeptFields, conflictFields };
}

/** base صالحة؟ كائن عادي غير فارغ (الفارغة = لا أساس — LWW كالمعتاد). */
export function usableMergeBase(
  base: Record<string, unknown> | undefined
): Record<string, unknown> | null {
  if (!base || typeof base !== 'object' || Array.isArray(base)) return null;
  return Object.keys(base).length > 0 ? base : null;
}

/**
 * ✅ 0019 (gap #22): salary_withdrawals.withdraw_date wire contract is
 * a yyyy-MM-dd hotel-local date (Asia/Aden). Legacy forms accepted:
 * epoch milliseconds/seconds (number or digit string — the old Android
 * Long), ISO datetimes (instant converted to the Aden date; naive
 * datetimes keep their date part), and yyyy-MM-dd itself. Anything
 * else is a permanent validation_error — storing a mangled value
 * silently is exactly the gap being closed.
 */
export function normalizeWithdrawDate(value: unknown): string {
  const toAdenDate = (ms: number): string =>
    new Intl.DateTimeFormat('en-CA', {
      timeZone: 'Asia/Aden',
      year: 'numeric',
      month: '2-digit',
      day: '2-digit',
    }).format(new Date(ms));
  if (typeof value === 'number' && Number.isFinite(value) && value > 0) {
    return toAdenDate(value >= 1e12 ? value : value * 1000);
  }
  if (typeof value === 'string') {
    const v = value.trim();
    if (/^\d{4}-\d{2}-\d{2}$/.test(v)) return v;
    if (/^\d{10,13}$/.test(v)) {
      const n = Number(v);
      return toAdenDate(v.length >= 12 ? n : n * 1000);
    }
    const iso = /^(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2})/.exec(v);
    if (iso) {
      if (/[zZ]$|[+-]\d{2}:?\d{2}$/.test(v)) {
        const parsed = Date.parse(v);
        if (Number.isFinite(parsed)) return toAdenDate(parsed);
      }
      return iso[1];
    }
  }
  throw new Error(
    'validation_error: salary_withdrawals.withdraw_date must be yyyy-MM-dd (legacy epoch/ISO accepted)'
  );
}

/**
 * ✅ 0019 (gap #22): applied_at is epoch SECONDS. Legacy clients
 * stamped currentTimeMillis; any value past 2100-01-01 in seconds is
 * milliseconds and is divided down. Non-numeric values pass through
 * untouched (column affinity / NOT NULL handling decides).
 */
export function normalizeAppliedAtSeconds(value: unknown): unknown {
  const n = typeof value === 'string' && /^\d+$/.test(value.trim())
    ? Number(value.trim())
    : value;
  if (typeof n === 'number' && Number.isFinite(n) && n > 4102444800) {
    return Math.floor(n / 1000);
  }
  return n;
}

/**
 * ✅ تحقق الليالي والتواريخ عند حدود sync push (2027-01-01):
 *
 * المشكلة: مفاتيح اليوم الفندقي والتواريخ تُقارن في التقارير
 * نصياً (`BETWEEN '2026-01-01' AND …` و`substr(col,1,10)` —
 * hotelDayExpr في daily-report.ts)، فأي قيمة بأرقام عربية
 * (٢٠٢٦-٠١-٠١) أو صيغة فاسدة تُقبل وتُخزَّن ثم تختفي من كل
 * تقرير بصمت. و`calculated_nights` العبثي (999 / "abc" / سالب)
 * كان يمرّ: "abc" يبقى نصاً في عمود INTEGER (affinity لا تحوّله)
 * فيفسد متوسطات/إيرادات الليالي.
 *
 * العقد:
 *   * كل حقل `hotel_day*`/`*_hotel_day` (أي كيان): `yyyy-MM-dd`
 *     بأرقام ASCII وتاريخ تقويمي حقيقي، أو null/فارغ (= غير
 *     مضبوط؛ التقارير ترجع عندها لتاريخ الصف، وprice_adjustments
 *     يُشتق خادمياً — gap #23). الفارغ مرفوض فقط حيث المفتاح هوية
 *     أو NOT NULL بلا اشتقاق (ledger/booking_nights/audit/voids/
 *     effective_hotel_day).
 *   * تواريخ الحجوزات/الدفعات/الليالي: `yyyy-MM-dd` أو ISO
 *     datetime بأرقام ASCII (`T`/مسافة + HH:MM[:SS[.fff]][Z/offset])
 *     — العميل الشرعي يرسل الشكلين (formatIso / hotelDayKey).
 *     الفارغ مرفوض في الحقول الإلزامية (checkin/payment/night_*).
 *   * الليالي أعداد صحيحة 0..366: الحد سنة كبيسة كاملة — إقامة
 *     واحدة أطول من سنة تُجدَّد/تُقسَّم حجزاً جديداً، و999 ليلة
 *     (٢٫٧ سنة) فساد بيانات لا إقامة. (حدّ 3660 كان سيقبل 999
 *     المطلوب رفضها، فالحد الأدنى الموثق هو 366.)
 *   * أسعار الليالي (nightly/base/final_rate) أعداد ≥ 0؛
 *     `adjustment` وحده قد يسلب (خصم) فيُفحص نوعه فقط.
 *   * null يمرّ دائماً: عميل Kotlin بـserializeNulls يرسل كل
 *     اختياري غائب null، ومسح NOT NULL تحكمه حماية gap #10.
 *   * عمليات delete لا تُفحص (يجب أن يبقى دفن صف فاسد ممكناً)،
 *     و`base` لا تُفحص (لقطة مقارنة لا تُكتب).
 * الرفض رسالة validation_error صريحة باسم الحقل والقيمة، فيدخل
 * العميل dead-letter فوراً بدل إعادة محاولة عبثية أو قبول صامت.
 * طبقة D1 الثانية: CHECK في schema.sql (تثبيت جديد) ومشغّلات
 * RAISE(ABORT) في migration 0022 (قاعدة قائمة — SQLite لا يدعم
 * ADD CHECK وإعادة بناء الجداول الحية مخاطرة ببيانات قائمة).
 */
export const MAX_BOOKING_NIGHTS = 366;

const HOTEL_DAY_FIELD_RE = /(^|_)hotel_day(_|$)/;
const HOTEL_DAY_KEY_RE = /^(\d{4})-(\d{2})-(\d{2})$/;
const DATE_OR_DATETIME_RE =
  /^(\d{4})-(\d{2})-(\d{2})(?:[T ](\d{2}):(\d{2})(?::(\d{2})(?:\.\d{1,9})?)?(Z|([+-])(\d{2}):?(\d{2}))?)?$/;

/** حقول تاريخ إلزامية: الفارغ فيها فساد يختفي من التقارير. */
const REQUIRED_DATE_FIELDS: Record<string, readonly string[]> = {
  bookings: ['checkin_date'],
  payments: ['payment_date'],
  booking_nights: ['night_start', 'night_end'],
  price_adjustments: ['effective_date'],
  // مصروف/حركة صندوق بلا تاريخ صالح يختفيان من تقارير اليوم
  // الفندقي بصمت — إلزاميان بنفس عقد الدفعة.
  expenses: ['date'],
  cash_transactions: ['transaction_time'],
};

/** حقول تاريخ اختيارية: الفارغ/null = غير مضبوط، وغير الفارغ يُفحص. */
const OPTIONAL_DATE_FIELDS: Record<string, readonly string[]> = {
  bookings: ['checkout_date', 'actual_checkout', 'discount_start_date'],
  payments: ['discount_start_date'],
  debts: ['checkin_date', 'checkout_date', 'payment_date', 'due_date', 'date', 'date_recorded'],
  booking_price_adjustments: ['applied_date'],
  salary_payments: ['payment_date_iso'],
};

/** مفاتيح يوم فندقي الفارغ فيها مرفوض (هوية/NOT NULL بلا اشتقاق). */
const REQUIRED_HOTEL_DAY_FIELDS: Record<string, readonly string[]> = {
  hotel_day_ledger: ['hotel_day_key'],
  booking_nights: ['hotel_day_key'],
  audit_logs: ['hotel_day_key'],
  payment_voids: ['hotel_day_key'],
  booking_price_adjustments: ['effective_hotel_day'],
};

function isRealCalendarDate(year: number, month: number, day: number): boolean {
  if (month < 1 || month > 12 || day < 1) return false;
  const leap = year % 4 === 0 && (year % 100 !== 0 || year % 400 === 0);
  const daysInMonth = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
  return day <= daysInMonth[month - 1];
}

function isHotelDayKey(value: string): boolean {
  const m = HOTEL_DAY_KEY_RE.exec(value);
  return m !== null && isRealCalendarDate(Number(m[1]), Number(m[2]), Number(m[3]));
}

function isDateOrDateTime(value: string): boolean {
  const m = DATE_OR_DATETIME_RE.exec(value);
  if (m === null) return false;
  if (!isRealCalendarDate(Number(m[1]), Number(m[2]), Number(m[3]))) return false;
  if (m[4] !== undefined) {
    if (Number(m[4]) > 23 || Number(m[5]) > 59) return false;
    if (m[6] !== undefined && Number(m[6]) > 59) return false;
  }
  // إزاحة المنطقة: مدى واقعي -12:00..+14:00 ودقائق < 60 — قبل
  // هذا كان +99:99 يمرّ فيفسد اشتقاق اليوم الفندقي بصمت.
  if (m[8] !== undefined) {
    const offsetMinutes = Number(m[9]) * 60 + Number(m[10]);
    if (Number(m[10]) > 59) return false;
    if (m[8] === '+' && offsetMinutes > 14 * 60) return false;
    if (m[8] === '-' && offsetMinutes > 12 * 60) return false;
  }
  return true;
}

/**
 * تاريخ سحب راتب: العميل الشرعي يرسل epoch بالميلي (Long)،
 * والإرثي قد يكون ثوانٍ أو نصاً رقمياً أو ISO — نفس صيغ
 * normalizeWithdrawDate. ما عداه (أرقام عربية، تاريخ مستحيل،
 * epoch عبثي) يُرفض عند الحد بدل أن يرمي التطبيع لاحقاً أو
 * يختفي السحب من تقارير الرواتب.
 */
function isWithdrawDate(value: unknown): boolean {
  if (typeof value === 'number') {
    if (!Number.isFinite(value) || value <= 0) return false;
    const seconds = value > 4102444800 ? value / 1000 : value;
    return seconds >= 946684800 && seconds <= 4102444800; // 2000..2100
  }
  if (typeof value !== 'string') return false;
  const trimmed = value.trim();
  if (/^\d+$/.test(trimmed)) return isWithdrawDate(Number(trimmed));
  return isDateOrDateTime(trimmed);
}

function describeValue(value: unknown): string {
  if (typeof value === 'string') {
    const shown = value.length > 32 ? `${value.slice(0, 32)}…` : value;
    return JSON.stringify(shown);
  }
  return `${typeof value} ${String(value)}`;
}

/**
 * يفحص حقول الليالي/التواريخ/مفاتيح اليوم الفندقي في حمولة push.
 * يُرجع رسالة رفض صريحة أو null عند السلامة. يُستدعى من
 * validatePushOperation في sync.ts قبل أي كتابة.
 */
export function validatePushNightsAndDates(
  entity: string,
  operation: string,
  data: Record<string, unknown>
): string | null {
  if (operation === 'delete') return null;

  // ─── مفاتيح اليوم الفندقي (كل الكيانات) ─────────────────────
  const requiredHotelDay = new Set(REQUIRED_HOTEL_DAY_FIELDS[entity] ?? []);
  for (const [key, value] of Object.entries(data)) {
    if (!HOTEL_DAY_FIELD_RE.test(key)) continue;
    if (value === null || value === undefined) continue;
    if (typeof value === 'string' && value.trim() === '') {
      if (requiredHotelDay.has(key)) {
        return `Invalid ${entity}.${key}: hotel day key is required as yyyy-MM-dd (got empty)`;
      }
      continue; // فارغ = غير مضبوط؛ التقارير ترجع لتاريخ الصف
    }
    if (typeof value !== 'string' || !isHotelDayKey(value)) {
      return (
        `Invalid ${entity}.${key}: must be a yyyy-MM-dd hotel day key ` +
        `with ASCII digits (got ${describeValue(value)})`
      );
    }
  }

  // ─── تواريخ الحجوزات/الدفعات/الليالي ────────────────────────
  const dateFields: Array<{ field: string; required: boolean }> = [
    ...(REQUIRED_DATE_FIELDS[entity] ?? []).map((field) => ({ field, required: true })),
    ...(OPTIONAL_DATE_FIELDS[entity] ?? []).map((field) => ({ field, required: false })),
  ];
  for (const { field, required } of dateFields) {
    if (!(field in data)) continue;
    const value = data[field];
    if (value === null || value === undefined) continue;
    if (typeof value === 'string' && value.trim() === '') {
      if (required) {
        return `Invalid ${entity}.${field}: date is required as yyyy-MM-dd (got empty)`;
      }
      continue;
    }
    if (typeof value !== 'string' || !isDateOrDateTime(value)) {
      return (
        `Invalid ${entity}.${field}: must be yyyy-MM-dd or ISO datetime ` +
        `with ASCII digits (got ${describeValue(value)})`
      );
    }
  }

  // ─── تاريخ سحب الراتب (epoch/ISO) ────────────────────────────
  if (entity === 'salary_withdrawals' && 'withdraw_date' in data) {
    const value = data.withdraw_date;
    if (value !== null && value !== undefined) {
      if ((typeof value === 'string' && value.trim() === '') || !isWithdrawDate(value)) {
        return (
          `Invalid salary_withdrawals.withdraw_date: must be epoch ` +
          `seconds/millis or ISO date/datetime with ASCII digits ` +
          `(got ${describeValue(value)})`
        );
      }
    }
  }

  // ─── عدد الليالي ─────────────────────────────────────────────
  const nightCountFields =
    entity === 'bookings'
      ? ['calculated_nights', 'expected_nights', 'total_nights_cached']
      : entity === 'booking_nights'
        ? ['sequence']
        : [];
  for (const field of nightCountFields) {
    if (!(field in data)) continue;
    const value = data[field];
    if (value === null || value === undefined) continue;
    if (
      typeof value !== 'number' ||
      !Number.isInteger(value) ||
      value < 0 ||
      value > MAX_BOOKING_NIGHTS
    ) {
      return (
        `Invalid ${entity}.${field}: must be an integer between 0 and ` +
        `${MAX_BOOKING_NIGHTS} nights (got ${describeValue(value)})`
      );
    }
  }

  // ─── أسعار/مبالغ الليالي ────────────────────────────────────
  if (entity === 'booking_nights') {
    for (const field of ['nightly_rate', 'base_rate', 'final_rate']) {
      if (!(field in data)) continue;
      const value = data[field];
      if (value === null || value === undefined) continue;
      if (typeof value !== 'number' || !Number.isFinite(value) || value < 0) {
        return (
          `Invalid booking_nights.${field}: must be a non-negative number ` +
          `(got ${describeValue(value)})`
        );
      }
    }
    // adjustment قد يكون سالباً شرعياً (خصم على سعر الليلة) —
    // يُرفض النوع الفاسد فقط لا الإشارة.
    if ('adjustment' in data && data.adjustment != null) {
      const value = data.adjustment;
      if (typeof value !== 'number' || !Number.isFinite(value)) {
        return (
          `Invalid booking_nights.adjustment: must be a number ` +
          `(got ${describeValue(value)})`
        );
      }
    }
  }

  return null;
}

/**
 * ✅ طابع القبر في الحذف الناعم عبر update (deleted_at داخل حمولة
 * التحديث): العمود بثوانٍ كما يختمه الحذف الصريح. قيمة بالميلي
 * تُقسَّم، وكل ما لا يصلح طاباً (0، سالب، NaN، غير رقمي) يعيد null
 * ليختم الخادم القبر بوقته المخصَّص — لا قبر بطابع 0 يظنه العميل
 * حياً (deleted_at > 0) ولا طابع أطول 1000× من وحدة الأحذف الأخرى.
 */
export function normalizeSoftDeleteStamp(value: unknown): number | null {
  if (typeof value !== 'number' || !Number.isFinite(value) || value <= 0) {
    return null;
  }
  return value > 4102444800 ? Math.floor(value / 1000) : Math.floor(value);
}

/**
 * ✅ (2026-12-19 بند 7) بصمة حمولة idempotency: مفتاح واحد لحمولتين
 * مختلفتين ليس إعادة تشغيل بل تعديل جديد أعيد استعمال مفتاحه — كان
 * يُردّ عليه بنتيجة العملية الأولى بصمت فيضيع التعديل. البصمة على
 * (entity, operation, data, base) فقط: إعادة الإرسال الشرعية تحمل
 * الحمولة نفسها ولو اختلف deviceId/vectorClock/updatedAt.
 * تُخزَّن داخل JSON الرد المحفوظ (_idem_fp) فلا ترحيل D1 يلزم قبل
 * النشر؛ الردود القديمة بلا بصمة تُعاد كما كانت (لا يمكن التحقق).
 */
export function canonicalPayloadJson(value: unknown): string {
  if (value === null || typeof value !== 'object') {
    return JSON.stringify(value) ?? 'null';
  }
  if (Array.isArray(value)) {
    return `[${value.map(canonicalPayloadJson).join(',')}]`;
  }
  const entries = Object.entries(value as Record<string, unknown>)
    .filter(([, v]) => v !== undefined)
    .sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0));
  return `{${entries
    .map(([k, v]) => `${JSON.stringify(k)}:${canonicalPayloadJson(v)}`)
    .join(',')}}`;
}

export async function payloadFingerprint(op: PushOperation): Promise<string> {
  const canonical = canonicalPayloadJson({
    entity: op.entity,
    operation: op.operation,
    data: op.data,
    base: op.base ?? null,
  });
  const digest = await crypto.subtle.digest(
    'SHA-256',
    new TextEncoder().encode(canonical)
  );
  return [...new Uint8Array(digest)]
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('');
}

// ─── Database wrapper ─────────────────────────────────────────

export class Database {
  constructor(private readonly db: D1Database) {}

  /** Raw D1 access for narrowly scoped infrastructure queries. */
  get raw(): D1Database {
    return this.db;
  }

  // ─── Sync Clock (monotonic unique updated_at allocator) ───────

  /**
   * Allocate a globally-unique, strictly-monotonic `updated_at` (seconds).
   * Single atomic statement against the sync_clock singleton; two concurrent
   * writes can therefore never share the same updated_at, which is what
   * makes the integer pull cursor lossless.
   */
  async allocateUpdatedAt(): Promise<number> {
    const now = Math.floor(Date.now() / 1000);
    const result = await this.db
      .prepare(
        'UPDATE sync_clock SET last_ts = MAX(last_ts + 1, ?) WHERE id = 1 RETURNING last_ts'
      )
      .bind(now)
      .first<{ last_ts: number }>();

    if (result && typeof result.last_ts === 'number') {
      return result.last_ts;
    }

    // Singleton row missing (DB created before seeding) — seed and retry once.
    await this.db
      .prepare('INSERT OR IGNORE INTO sync_clock (id, last_ts) VALUES (1, ?)')
      .bind(now)
      .run();
    const retry = await this.db
      .prepare(
        'UPDATE sync_clock SET last_ts = MAX(last_ts + 1, ?) WHERE id = 1 RETURNING last_ts'
      )
      .bind(now)
      .first<{ last_ts: number }>();
    if (retry && typeof retry.last_ts === 'number') {
      return retry.last_ts;
    }
    throw new Error('sync_clock allocation failed');
  }

  /** Advance the sync clock past a foreign timestamp (e.g. after bulk migration). */
  async advanceSyncClock(minTs: number): Promise<void> {
    if (!Number.isFinite(minTs) || minTs <= 0) return;
    // ✅ (fix W-M1 → 2026-09-17 تعميم) حارس نطاق لكلا صنفي التسمم: طابع
    // الميلي (>1e11) أو الـ sentinel المستقبلي (9999999999) تسلّل من عميل
    // ترحيل/استعادة قديم يجب ألا يُسمّم الساعة الخادمية — وإلا صارت كل
    // الطوابع الجديدة مسمومة بدورها (‎last_ts+1 فوق 1e10) فيعمى كل جهاز
    // بسحبها، وnormalizeTimestamps لا يستطيع التمييز لأن القيم تحت 1e11.
    // نتجاهل القيمة: الإصلاح الذاتي في pullChanges + normalizeTimestamps
    // (المُعمّم بمعامل عتبة) مسؤولان عن إعادة ختم هذه الصفوف للثواني.
    if (minTs > Database.FUTURE_TIMESTAMP_THRESHOLD) return;
    // ✅ (2026-12-25) UPSERT لا UPDATE وحده: UPDATE على صف مفقود
    // (استعادة غير متسقة/جدول أُعيد إنشاؤه بلا بذرة) ينجح بصفر
    // صفوف متأثرة فيبدو التقدّم ناجحاً والساعة غير موجودة أصلاً —
    // فشل صامت يترك مؤشرات السحب تقفز فوق كتابات لاحقة. الـUPSERT
    // يزرع الصف عند غيابه ويرفع last_ts رتيباً عند وجوده، وأي فشل
    // حقيقي (جدول مفقود/قاعدة مقطوعة) يرمي للمستدعي بدل ابتلاعه.
    await this.db
      .prepare(
        'INSERT INTO sync_clock (id, last_ts) VALUES (1, ?) ' +
          'ON CONFLICT(id) DO UPDATE SET last_ts = MAX(last_ts, excluded.last_ts)'
      )
      .bind(Math.floor(minTs))
      .run();
  }

  /** MAX(updated_at) across every synced entity table. */
  async maxUpdatedAtAcrossEntities(): Promise<number> {
    // One MAX query per table — a single `SELECT MAX(m) FROM (…22 UNION ALL…)`
    // trips D1's compound-SELECT term limit ("too many terms in compound
    // SELECT"), which silently broke sync_clock advancement after every
    // migration. Per-table queries + a JS max are immune.
    let max = 0;
    for (const table of Object.values(ENTITY_TABLES)) {
      const row = await this.db
        .prepare(`SELECT MAX(updated_at) AS m FROM ${table}`)
        .first<{ m: number | string | null }>();
      const v = Number(row?.m ?? 0);
      if (Number.isFinite(v) && v > max) max = v;
    }
    return max;
  }

  // ─── Delta Pull ────────────────────────────────────────────

  /**
   * ✅ W7: نافذة صفوف جدول واحد «بعد (afterTs, afterUuid)» بترتيب SQL
   * (updated_at ASC, local_uuid ASC). يُستفيد من فهرس الترجيل 0021
   * (updated_at, local_uuid) في الشرطين معاً. القراءة فقط — لا تُمسّ
   * أي صفوف D1.
   */
  private fetchKeysetWindow(
    table: string,
    afterTs: number,
    afterUuid: string,
    delClause: string,
    excludeDevice: string | null,
    limit: number,
    snapshotH: number
  ): Promise<D1Result<Record<string, unknown>>> {
    const devFilter = excludeDevice
      ? ' AND (device_id IS NULL OR device_id != ?)'
      : '';
    // حد لقطة السحب H: لا صف سليم فوقه في هذه الصفحة مهما التزم
    // أثناء الجلب؛ مسار السم (> FUTURE) وحده مفتوح للشفاء الذاتي.
    const sql =
      `SELECT * FROM ${table} WHERE ${delClause}` +
      '(updated_at > ? OR (updated_at = ? AND local_uuid > ?))' +
      ' AND (updated_at <= ? OR updated_at > ?)' +
      `${devFilter} ORDER BY updated_at ASC, local_uuid ASC LIMIT ?`;
    return excludeDevice
      ? this.db
          .prepare(sql)
          .bind(
            afterTs, afterTs, afterUuid, snapshotH,
            Database.FUTURE_TIMESTAMP_THRESHOLD, excludeDevice, limit
          )
          .all<Record<string, unknown>>()
      : this.db
          .prepare(sql)
          .bind(
            afterTs, afterTs, afterUuid, snapshotH,
            Database.FUTURE_TIMESTAMP_THRESHOLD, limit
          )
          .all<Record<string, unknown>>();
  }

  /**
   * ✅ W7: كل صفوف الجدول عند زوج (ts, uuid) بعينه — إكمال «تعادل»
   * عبر الجداول: لو تساوى صفّان في جدولين مختلفين في الطابع والـUUID
   * معاً وقُطعت الصفحة بينهما لتخطّى الاستعلام التالي الثاني (شرطه
   * local_uuid > uuid). الحل: لا يُقطع داخل مجموعة التعادل، وهذه
   * الدالة تجلب ما قد يكون خارج نافذة الجدول منها. UNIQUE(local_uuid)
   * يمنع التعادل داخل الجدول الواحد، فالمجموعة صغيرة بالضرورة.
   */
  private fetchKeysetTieRows(
    table: string,
    ts: number,
    uuid: string,
    delClause: string,
    excludeDevice: string | null
  ): Promise<D1Result<Record<string, unknown>>> {
    const devFilter = excludeDevice
      ? ' AND (device_id IS NULL OR device_id != ?)'
      : '';
    const sql =
      `SELECT * FROM ${table} WHERE ${delClause}` +
      'updated_at = ? AND local_uuid = ?' +
      `${devFilter} ORDER BY id ASC LIMIT 1001`;
    return excludeDevice
      ? this.db.prepare(sql).bind(ts, uuid, excludeDevice).all<Record<string, unknown>>()
      : this.db.prepare(sql).bind(ts, uuid).all<Record<string, unknown>>();
  }

  async pullChanges(
    entity: string | null,
    cursor: number,
    limit: number = 200,
    excludeDeviceId?: string,
    /** ✅ مراجعة #1: مسح تقارب لمرة واحدة — يجلب الحذفيات فقط (tombstones)
     *  ليتصحح الجهاز ما فاته أثناء نافذة العقد القديم بأقل كلفة بيانات. */
    tombstonesOnly: boolean = false,
    /** ✅ (2026-09-10) مؤشر تقدم السحب الكامل: COUNT فهرسي واحد عبر
     *  batch لكل الجداول — السحب الكامل يطلبه، الدلتا لا (صفر كلفة). */
    includeRemaining: boolean = false,
    /**
     * ✅ عزل الأدوار (2026-12-18): دور طالب السحب. الكيانات الحساسة
     * (app_users/الرواتب/التدقيق) لا تُسحب لغير مدير/مشرف، واعتمادات
     * الصفوف تُحجب بحسب الدور. غياب الدور = الأقل امتيازاً (موظف) —
     * معالج HTTP يمرر دور JWT دائماً، وخدمة المزامنة مدير فلا تنكسر.
     */
    role?: string,
    /**
     * ✅ (مراجعة UUID 2026-12-30 — W7) مؤشر مركّب (updated_at, local_uuid):
     * يُرسله عميل يخزّن المكوّن الثاني. حين يكون نصًا غير فارغ تُجلب كل
     * صفحة بمفتاح «بعد (cursor, cursor_uuid)» بدل «بعد cursor وحسب»،
     * فيجوز قطع الصفحة داخل مجموعة الطابع الواحد بلا سقف MAX_PULL_WINDOW
     * وبلا أي تعديل على صفوف D1. غيابه = العقد القديم كاملًا كما هو.
     */
    cursorUuid: string | null = null
  ): Promise<PullResult> {
    const keyset = typeof cursorUuid === 'string' && cursorUuid.length > 0;
    const keysetUuid = keyset ? (cursorUuid as string) : '';
    // ✅ (2026-12-18) devices خارج السحب حتى بطلب صريح بالكيان —
    // صفحة فارغة بلا خطأ، فلا يتعطل عميل قديم يطلبه. والكيانات
    // الحساسة خارج سحب غير المدير/المشرف (طلبها صراحةً يرفضه
    // المعالج بـ403 قبل الوصول هنا؛ السحب الشامل يتخطاها بصمت
    // كي تستمر دلتا الموظف في الكيانات التشغيلية).
    const entities = (entity ? [entity] : Object.keys(ENTITY_TABLES)).filter(
      (ent) => !PULL_EXCLUDED_ENTITIES.has(ent) && canPullEntity(role, ent)
    );
    const baseLimit = Math.max(1, limit);
    // ─── حد لقطة السحب H ──────────────────────────────────────
    // يُقرأ sync_clock.last_ts قبل جلب أي جدول ويُقيَّد كل جلب به:
    // تعديل يُدفع أثناء السحب يأخذ طابعاً > H فيُستبعد من هذه
    // الصفحة كلها (لا يظهر في جدول متأخر ويرفع المؤشر فوق تعديل
    // فات جدولاً جُلب قبله) ويصل كاملاً في السحب التالي.
    // صفوف إرثية سليمة فوق الساعة (زرع مباشر/ترحيل لم يتقدم
    // بالساعة) لا تُخفى: H يرتفع إلى أحدث طابع سليم قائم وتتقدم
    // الساعة إليه قبل الجلب فتبقى التخصيصات اللاحقة فوقه.
    // الصفوف المسمومة (> FUTURE) خارج H لكنها تمر بمسار الشفاء
    // الذاتي القائم: تُكتشف وتُعاد ختمها ولا تُقدَّم أبداً.
    // حدّ متبقٍّ صريح: عملية خصّصت طابعها قبل قراءة H ولم تلتزم
    // إلا بعد جلب جدولها قد تقع خلف مؤشر تقدّم بصفوف أحدث منها؛
    // إغلاقه يتطلب تخصيص الطابع داخل batch الالتزام نفسه.
    const snapshotErrors: Array<{ entity: string; error: string }> = [];
    let snapshotH = cursor;
    {
      let clockLast = 0;
      try {
        const clockRow = await this.db
          .prepare('SELECT last_ts FROM sync_clock WHERE id = 1')
          .first<{ last_ts: number }>();
        clockLast = Number(clockRow?.last_ts ?? 0) || 0;
      } catch (err) {
        console.error('[SYNC/PULL] sync_clock read failed:', String(err).slice(0, 200));
        snapshotErrors.push({ entity: 'sync_clock', error: 'snapshot bound unavailable' });
      }
      const maxResults = await Promise.allSettled(
        entities.map((ent) =>
          this.db
            .prepare(
              `SELECT MAX(updated_at) AS m FROM ${ENTITY_TABLES[ent]} ` +
                'WHERE updated_at <= ?'
            )
            .bind(Database.FUTURE_TIMESTAMP_THRESHOLD)
            .first<{ m: number | null }>()
        )
      );
      let maxSane = 0;
      for (const result of maxResults) {
        if (result.status === 'fulfilled') {
          maxSane = Math.max(maxSane, Number(result.value?.m ?? 0) || 0);
        }
      }
      // ساعة صفر مع بيانات قائمة = استعادة جزئية: حارس epoch
      // يدور ويعيد زرع الساعة قبل أن يقدّمها حد اللقطة فيطمس
      // إشارة الاستعادة.
      if (!(clockLast > 0) && maxSane > 0) {
        await this.getSyncEpoch();
        try {
          const reseeded = await this.db
            .prepare('SELECT last_ts FROM sync_clock WHERE id = 1')
            .first<{ last_ts: number }>();
          clockLast = Number(reseeded?.last_ts ?? 0) || 0;
        } catch {
          clockLast = 0;
        }
      }
      snapshotH = Math.max(clockLast, maxSane);
      if (snapshotH > clockLast) {
        try {
          const advanced = await this.db
            .prepare(
              'UPDATE sync_clock SET last_ts = MAX(last_ts, ?) WHERE id = 1'
            )
            .bind(snapshotH)
            .run();
          if ((advanced.meta?.changes ?? 0) === 0) {
            await this.db
              .prepare('INSERT OR IGNORE INTO sync_clock (id, last_ts) VALUES (1, ?)')
              .bind(snapshotH)
              .run();
            await this.db
              .prepare(
                'UPDATE sync_clock SET last_ts = MAX(last_ts, ?) WHERE id = 1'
              )
              .bind(snapshotH)
              .run();
          }
        } catch (err) {
          console.error('[SYNC/PULL] sync_clock advance failed:', String(err).slice(0, 200));
          snapshotErrors.push({ entity: 'sync_clock', error: 'snapshot bound unavailable' });
        }
      }
    }
    const allChanges: SyncRecord[] = [];
    const delClause = tombstonesOnly ? 'deleted_at IS NOT NULL AND ' : '';

    // Echo filter (plan 2.5): a device that already applied its own push
    // must not receive its own rows back — skipping them removes the
    // guaranteed-empty delta cycle after every local change. Server-written
    // rows (device_id '') are never excluded.
    const excludeDevice =
      excludeDeviceId && excludeDeviceId.length > 0 ? excludeDeviceId : null;
    const errors: Array<{ entity: string; error: string }> = [...snapshotErrors];
    let windowTruncated = false;

    // Safety cap for the group-completion loop below. A legacy dataset
    // whose rows share one updated_at can force large windows; past this
    // point we accept the (logged) truncation rather than grow forever.
    const MAX_PULL_WINDOW = 20_000;
    // نافذة الجلب لكل جدول: limit + صف استقصاء يكشف وجود المزيد.
    const window = baseLimit + 1;

    // ✅ (2026-09-22 تسريع full sync) الحلقة كانت تنتظر كل جدول قبل بدء
    // التالي (await متسلسل داخل for) — 24 جدولاً × ~32 صفحة full sync
    // = ~768 رحلة شبكية متتالية إلى D1. لا اعتماد بين الجداول (كل
    // استعلام مستقل تماماً بمؤشر/فلتر جهاز واحد)، فمعالجتها بالتوازي
    // عبر Promise.all (نفس نمط db.batch المستخدم أصلاً لـ`remaining`
    // أدناه) تُخفي زمن الرحلة الشبكية لـ23 جدولاً خلف الجدول الأبطأ
    // بدل جمع أزمنتها التسلسلية. المنطق الداخلي لكل جدول (نافذة
    // group-completion) لم يتغيّر حرفياً — فقط غُلّف بدالة تُستدعى
    // بالتوازي بدل جسم for تسلسلي.
    type TableFetchResult = {
      ent: string;
      rows: SyncRecord[];
      error?: { entity: string; error: string };
      windowTruncated?: boolean;
    };

    const fetchTableChanges = async (ent: string): Promise<TableFetchResult> => {
      const table = ENTITY_TABLES[ent];
      let tableWindowTruncated = false;
      let tableError: { entity: string; error: string } | undefined;
      try {
        // ── Group-complete fetch window (live rows + tombstones) ──
        // ✅ إصلاح «الحذف لا يصل إلى الأجهزة الأخرى» (مراجعة 2026-09-09
        //    #1 — تناقض deleteRecord ↔ pullChanges): deleteRecord يُنشئ
        //    tombstone بـ updated_at مُخصَّص «ليسطح مرة واحدة في كل دلتا»
        //    بينما هذا الاستعلام كان يفلتره بـ deleted_at IS NULL — فلا
        //    يتعلم جهاز آخر الحذف أبداً ويبقى الصف حياً عليه إلى الأبد.
        //    العقد المصحح: tombstone يُبَث في الترتيب الزمني نفسه بجوار
        //    الصفوف الحية، والعميل يطبّقه كحذف محلي (عقد موثق في
        //    cloudflare_sync_manager.dart _applyChange).
        // NOTE: cross-device deletion propagation now rides the regular
        // delta stream — tombstones are pullable exactly like live rows.
        //
        // The SQL window is limit+1: the extra probe row tells us whether
        // more rows exist. Because equal-updated_at rows are CONTIGUOUS in
        // the (updated_at, local_uuid) ordering, the group at the window
        // edge is provably complete when either (a) the window exhausted
        // the table, or (b) the probe row's timestamp differs from the
        // last used row's timestamp. If probe.ts == last.ts the group
        // continues beyond the window — we complete THAT group only via a
        // COUNT-guarded equality fetch plus one beyond-probe row (the old
        // double-and-refetch ladder re-scanned full rows on every step and
        // blew Worker CPU/memory limits → HTTP 503 / error 1102).
        // Skipping completion let a
        // group larger than the window be cut by the SQL LIMIT itself:
        // has_more went false while same-ts rows were still unfetched,
        // and the strict `>` cursor skipped them forever (the exact
        // data-loss this page guard exists to prevent).
        const window = baseLimit + 1;
        const devFilter = excludeDevice
          ? ' AND (device_id IS NULL OR device_id != ?)'
          : '';
        const devBind: unknown[] = excludeDevice ? [excludeDevice] : [];
        if (keyset) {
          // ── ✅ W7: صفحة بمفتاح مركّب (updated_at, local_uuid) ──
          // «بعد (cursor, cursor_uuid)» حصراً وفق ترتيب SQL نفسه
          // (updated_at ASC, local_uuid ASC = BINARY). القطع داخل مجموعة
          // الطابع الواحد مشروع هنا لأن الصفحة التالية تستأنف من الصف
          // الأخير بالضبط، فلا سقف على حجم المجموعة ولا إعادة ختم لأي
          // صف. النافذة limit+1: صف الاستقصاء يكشف وجود المزيد.
          const keysetRows = await this.fetchKeysetWindow(
            table, cursor, keysetUuid, delClause, excludeDevice, window,
            snapshotH
          );
          return {
            ent,
            rows: mapPullRows(keysetRows.results, ent, role),
            windowTruncated: undefined,
          };
        }
        const fullFetch = (afterTs: number, lim: number) =>
          excludeDevice
            ? this.db
                .prepare(
                  `SELECT * FROM ${table} WHERE ${delClause}updated_at > ? AND (updated_at <= ? OR updated_at > ?)${devFilter} ORDER BY updated_at ASC, local_uuid ASC LIMIT ?`
                )
                .bind(afterTs, snapshotH, Database.FUTURE_TIMESTAMP_THRESHOLD, ...devBind, lim)
                .all<Record<string, unknown>>()
            : this.db
                .prepare(
                  `SELECT * FROM ${table} WHERE ${delClause}updated_at > ? AND (updated_at <= ? OR updated_at > ?) ORDER BY updated_at ASC, local_uuid ASC LIMIT ?`
                )
                .bind(afterTs, snapshotH, Database.FUTURE_TIMESTAMP_THRESHOLD, lim)
                .all<Record<string, unknown>>();
        let tableRows: Record<string, unknown>[] = [];
        const first = await fullFetch(cursor, window);
        if (first.results.length < window) {
          tableRows = first.results; // table exhausted
        } else {
          const n = first.results.length;
          const lastTs = Number(first.results[n - 1].updated_at);
          const prevTs = Number(first.results[n - 2].updated_at);
          if (lastTs !== prevTs) {
            tableRows = first.results; // edge group fully contained
          } else {
            // Window cuts inside the equal-ts group `lastTs` — complete
            // that group only, guarded by MAX_PULL_WINDOW.
            const before = first.results.filter(
              (r) => Number(r.updated_at) < lastTs
            );
            const cntRow = excludeDevice
              ? await this.db
                  .prepare(
                    `SELECT COUNT(*) AS c FROM ${table} WHERE ${delClause}updated_at = ?${devFilter}`
                  )
                  .bind(lastTs, ...devBind)
                  .first<{ c: number }>()
              : await this.db
                  .prepare(
                    `SELECT COUNT(*) AS c FROM ${table} WHERE ${delClause}updated_at = ?`
                  )
                  .bind(lastTs)
                  .first<{ c: number }>();
            const groupCount = Number(cntRow?.c ?? 0);
            if (groupCount > MAX_PULL_WINDOW) {
              console.error(
                `[SYNC/PULL] table ${table}: duplicate-ts group exceeds ` +
                  `${MAX_PULL_WINDOW} rows — page may truncate mid-group`
              );
              tableWindowTruncated = true;
              tableError = {
                entity: ent,
                error: `duplicate updated_at group exceeds ${MAX_PULL_WINDOW} rows`,
              };
              tableRows = before;
            } else {
              const group = excludeDevice
                ? await this.db
                    .prepare(
                      `SELECT * FROM ${table} WHERE ${delClause}updated_at = ?${devFilter} ORDER BY local_uuid ASC LIMIT ?`
                    )
                    .bind(lastTs, ...devBind, groupCount + 1)
                    .all<Record<string, unknown>>()
                : await this.db
                    .prepare(
                      `SELECT * FROM ${table} WHERE ${delClause}updated_at = ? ORDER BY local_uuid ASC LIMIT ?`
                    )
                    .bind(lastTs, groupCount + 1)
                    .all<Record<string, unknown>>();
              // One row beyond the group (if any) preserves the probe
              // semantics for has_more detection downstream.
              const beyond = await fullFetch(lastTs, 1);
              tableRows = [...before, ...group.results, ...beyond.results];
            }
          }
        }
        const rows: SyncRecord[] = mapPullRows(tableRows, ent, role);
        return {
          ent,
          rows,
          error: tableError,
          windowTruncated: tableWindowTruncated || undefined,
        };
      } catch (err) {
        // Per-table isolation: one broken table (missed D1 migration —
        // missing table or column) must not fail the entire pull for all
        // devices. Skip it this round and name it in `errors` so clients
        // and server logs point at the exact table to fix.
        const msg = String(err).slice(0, 300);
        console.error(`[SYNC/PULL] table ${table} failed, skipping:`, msg);
        // ✅ (2026-12-23) اسم الكيان يكفي العميل لمنع تقدم المؤشر؛
        // نص SQL الخام في السجل الخادمي أعلاه فقط.
        return { ent, rows: [], error: { entity: ent, error: 'table pull failed' } };
      }
    };

    // كل الجداول بالتوازي — انتظار واحد بدل تسلسل 24 انتظاراً.
    const tableResults = await Promise.all(entities.map(fetchTableChanges));
    for (const result of tableResults) {
      for (const record of result.rows) {
        allChanges.push(record);
      }
      if (result.error) errors.push(result.error);
      if (result.windowTruncated) windowTruncated = true;
    }

    let cut = 0;
    if (keyset) {
      // ─── ✅ W7: قصّ صفحة المفتاح المركّب ───
      // القطع عند limit بالضبط مشروع هنا: الصفحة التالية تستأنف بعد
      // آخر صف سُلِّم (updated_at, local_uuid) بترتيب SQL نفسه. الاستثناء
      // الوحيد: تعادل صفّين في جدولين مختلفين في الطابع والـUUID معاً —
      // لا يُقطع بينهما (سيُتخطى الثاني)، وتُكمل المجموعة من الجداول
      // التي انتهت نافذتها عندها تحديداً.
      allChanges.sort(compareKeysetRows);
      cut = Math.min(baseLimit, allChanges.length);
      const tieKey = (r: SyncRecord): string =>
        `${Number(r.updated_at)}\u0000${String(r.local_uuid ?? '')}`;
      const tieCompleted = new Set<string>();
      for (let guard = 0; guard < 4 && cut > 0; guard++) {
        const boundary = tieKey(allChanges[cut - 1]);
        while (cut < allChanges.length && tieKey(allChanges[cut]) === boundary) {
          cut++;
        }
        const hidden = tableResults.filter(
          (r) =>
            r.rows.length === window &&
            !tieCompleted.has(`${r.ent}\u0000${boundary}`) &&
            r.rows.length > 0 &&
            tieKey(r.rows[r.rows.length - 1]) === boundary
        );
        if (hidden.length === 0) break;
        const seen = new Set(allChanges.map((r) => `${String(r._entity)}\u0000${String(r.id)}`));
        let added = 0;
        for (const r of hidden) {
          tieCompleted.add(`${r.ent}\u0000${boundary}`);
          const table = ENTITY_TABLES[r.ent];
          if (!table) continue;
          const [bt, bu] = boundary.split('\u0000');
          try {
            const ties = await this.fetchKeysetTieRows(
              table, Number(bt), bu, delClause, excludeDevice
            );
            for (const row of ties.results) {
              const key = `${r.ent}\u0000${String(row.id)}`;
              if (seen.has(key)) continue;
              seen.add(key);
              allChanges.push(...mapPullRows([row], r.ent, role));
              added++;
            }
          } catch (err) {
            // فشل إكمال التعادل يُفسد الصفحة تحفظاً: المؤشر لا يتقدم
            // والعميل يعيد الدورة — لا يُخاطَر بتخطّي صف.
            console.error(`[SYNC/PULL] keyset tie completion failed for ${table}:`, String(err).slice(0, 200));
            errors.push({ entity: r.ent, error: 'keyset tie completion failed' });
          }
        }
        if (added === 0) break;
        allChanges.sort(compareKeysetRows);
      }
    } else {
    // Global deterministic order across tables.
    // updated_at is unique for server-written rows (sync_clock allocator);
    // local_uuid is the tie-breaker for any legacy rows.
    allChanges.sort((a, b) => {
      if (a.updated_at !== b.updated_at) return a.updated_at - b.updated_at;
      return String(a.local_uuid).localeCompare(String(b.local_uuid));
    });

    // ─── Page cut with boundary-extension (duplicate-ts loss guard) ───
    // The integer watermark cursor (WHERE updated_at > cursor) can only be
    // lossless if a page NEVER cuts inside a group of rows sharing the same
    // updated_at: rows beyond the cut but equal to the boundary timestamp
    // would be skipped forever by the next page's strict `>` comparison.
    // Server-written rows have allocator-unique timestamps, but legacy
    // migration data can contain duplicates — so we extend the page to
    // carry the whole boundary group together. With unique timestamps this
    // is a no-op (group size 1).
    cut = Math.min(baseLimit, allChanges.length);
    if (cut > 0) {
      const boundaryTs = allChanges[cut - 1].updated_at;
      while (
        cut < allChanges.length &&
        allChanges[cut].updated_at === boundaryTs
      ) {
        cut++;
      }
    }
    }
    const page = allChanges.slice(0, cut);

    // ─── ✅ (2026-09-17) الإصلاح الذاتي: صف مسموم لا يصل عميلاً أبداً ───
    // صف updated_at فوق FUTURE_TIMESTAMP_THRESHOLD (sentinel 9999999999 أو
    // ميلي) لو قُدّم لعميل ثبت مؤشره عليه فعمي للأبد (كل كتابة لاحقة
    // ~1.79e9 دونه). الاكتشاف مجاني — مسح رقمي على الصفحة في الذاكرة —
    // والإصلاح يعيد ختم الصفوف المسمومة بطوابع ثوانٍ جديدة مخصصة من
    // sync_clock (تصبح الأحدث فتصل كل جهاز مرة واحدة بالضبط عبر
    // دلتا عادية). الصفوف المُصلحة تُحذف من هذه الصفحة والمؤشر المعاد
    // يقف عند آخر صف سليم؛ has_more تبقى true فتسحبها الدورة التالية فوراً.
    let healedPoison = 0;
    let servedPage = page;
    const poisoned = page.filter(
      (r) => Number(r.updated_at) > Database.FUTURE_TIMESTAMP_THRESHOLD
    );
    if (poisoned.length > 0) {
      servedPage = page.filter(
        (r) => Number(r.updated_at) <= Database.FUTURE_TIMESTAMP_THRESHOLD
      );
      const byEntity = new Map<string, SyncRecord[]>();
      for (const rec of poisoned) {
        const ent = String((rec as Record<string, unknown>)._entity ?? '');
        if (!ent) continue;
        const list = byEntity.get(ent);
        if (list) list.push(rec);
        else byEntity.set(ent, [rec]);
      }
      for (const [ent, recs] of byEntity) {
        const table = ENTITY_TABLES[ent];
        if (!table) continue;
        try {
          healedPoison += await this.reStampPoisoned(table, recs);
        } catch (err) {
          // فشل الإصلاح يُفسد الدورة تحفظياً: السم استُبعد من الصفحة
          // بالفعل، والمؤشر لا يتقدم (errors غير فارغة)، والعميل يعيد
          // المحاولة في دورته التالية حتى يُشفي الخادم.
          console.error(`[SYNC/PULL] poison self-heal failed for ${ent}:`, String(err).slice(0, 200));
          errors.push({
            entity: ent,
            error: 'poison self-heal failed',
          });
        }
      }
      if (healedPoison > 0) {
        console.log(
          `[SYNC/PULL] self-healed ${healedPoison} poisoned row(s) ` +
            `(updated_at > ${Database.FUTURE_TIMESTAMP_THRESHOLD}) — ` +
            `re-stamped to fresh sync_clock seconds`
        );
      }
    }

    const safeToAdvance = errors.length === 0 && !windowTruncated;
    // ✅ W7: في وضع المفتاح المركّب، نافذة ممتلئة (limit+1 صف) في أي
    // جدول تعني صفوفاً أبعد من صفحة واحدة، حتى لو استوعب امتداد التعادل
    // كل صفوفها في هذه الصفحة.
    const hasMoreRows =
      allChanges.length > cut ||
      (keyset && tableResults.some((r) => r.rows.length === window));
    // healedPoison > 0 → has_more true حتى لو نفدت الصفوف: النسخ المُصلحة
    // (الأحدث الآن) تُسلَّم للعميل في الصفحة التالية فوراً بدل انتظار دورة.
    // دفعٌ التزم أثناء الجلب رفع الساعة فوق H: صفوفه خارج هذه
    // اللقطة لكنها تنتظر فوراً — has_more حتى لا ينام العميل
    // حتى دورته الدورية والمؤشر لم يتجاوزها.
    let clockAdvancedDuringPull = false;
    if (safeToAdvance && !hasMoreRows && healedPoison === 0) {
      try {
        const clockRow = await this.db
          .prepare('SELECT last_ts FROM sync_clock WHERE id = 1')
          .first<{ last_ts: number }>();
        clockAdvancedDuringPull = Number(clockRow?.last_ts ?? 0) > snapshotH;
      } catch {
        clockAdvancedDuringPull = false;
      }
    }
    const hasMore =
      safeToAdvance &&
      (hasMoreRows || healedPoison > 0 || clockAdvancedDuringPull);

    // ✅ CRITICAL FIX: cursor must be the updated_at of the LAST SANE record
    // actually returned in this page — never the max across all fetched
    // rows (the old code returned the global max, permanently skipping
    // every record between the page boundary and that max), and never a
    // poisoned stamp (2026-09-17: servedPage excludes healed rows).
    // Never advance across an incomplete page: a client that only persists
    // the numeric cursor must not skip rows from a failed/truncated table.
    // Replaying successful rows is safe because local application is idempotent.
    const nextCursor =
      safeToAdvance && servedPage.length > 0
        ? servedPage[servedPage.length - 1].updated_at
        : cursor;

    // ✅ W7: المكوّن الثاني للمؤشر — local_uuid آخر صف سليم سُلِّم.
    //  • المفتاح المركّب: هو الصف الأخير في ترتيب BINARY نفسه.
    //  • العقد القديم: أكبر UUID (بترتيب BINARY) بين صفوف طابع المؤشر،
    //    لأن الصفحة مجموعة كاملة لكن ترتيبها الداخلي لغوي؛ بهذا ينتقل
    //    عميل حديث من المؤشر الرقمي إلى المركّب بلا تكرار ولا تخطٍّ.
    //  • صفحة فارغة في الوضع المركّب: يُثبت الموضع كما هو.
    //  • لا صفوف والعقد القديم: null (لا مكوّن ثانٍ).
    let nextCursorUuid: string | null = null;
    if (safeToAdvance && servedPage.length > 0) {
      const lastServed = servedPage[servedPage.length - 1];
      let uuid = String(lastServed.local_uuid ?? '');
      if (!keyset) {
        for (const r of servedPage) {
          if (Number(r.updated_at) !== Number(nextCursor)) continue;
          const candidate = String(r.local_uuid ?? '');
          if (candidate > uuid) uuid = candidate;
        }
      }
      nextCursorUuid = uuid.length > 0 ? uuid : null;
    } else if (keyset) {
      nextCursorUuid = keysetUuid;
    }

    // ─── ✅ (2026-09-10) remaining للمؤشر التقدمي ───
    // COUNT فهرسي عبر batch (مرور شبكي واحد) على كل الجداول بنفس شروط
    // الجلب (cursor + exclude_device + tombstones). remaining = الإجمالي
    // ناقص الصفحة المعادة — دقيق لمحمل البيانات أثناء الطلب نفسه.
    // الدلتا (بلا include_remaining) تحصل على null بلا أي كلفة.
    let remaining: number | null = null;
    if (includeRemaining) {
      try {
        // ✅ (2026-12-18) عدّاد المتبقي بنفس نطاق السحب — devices
        // المستبعد لا يُحسب وإلا لم يصل المؤشر التقدمي إلى صفر أبدًا.
        const tables = Object.entries(ENTITY_TABLES)
          .filter(([ent]) => !PULL_EXCLUDED_ENTITIES.has(ent) && canPullEntity(role, ent))
          .map(([, table]) => table);
        // ✅ W7: العدّ بنفس نقطة الاستئناف — في الوضع المركّب تُستبعد
        // صفوف الطابق (updated_at = cursor) التي سبقت cursor_uuid أيضاً.
        const afterClause =
          (keyset
            ? '(updated_at > ? OR (updated_at = ? AND local_uuid > ?))'
            : 'updated_at > ?') +
          ' AND (updated_at <= ? OR updated_at > ?)';
        const cursorBinds: unknown[] = keyset
          ? [cursor, cursor, keysetUuid, snapshotH, Database.FUTURE_TIMESTAMP_THRESHOLD]
          : [cursor, snapshotH, Database.FUTURE_TIMESTAMP_THRESHOLD];
        const counts = await this.db.batch(
          tables.map((t) =>
            excludeDevice
              ? this.db
                  .prepare(
                    `SELECT COUNT(*) AS c FROM ${t} WHERE ${delClause}${afterClause} AND (device_id IS NULL OR device_id != ?)`
                  )
                  .bind(...cursorBinds, excludeDevice)
              : this.db
                  .prepare(`SELECT COUNT(*) AS c FROM ${t} WHERE ${delClause}${afterClause}`)
                  .bind(...cursorBinds)
          )
        );
        const totalPending = counts.reduce<number>(
          (sum, r) => sum + Number((r.results?.[0] as { c?: number } | undefined)?.c ?? 0),
          0
        );
        // المتبقي = الإجمالي ناقص ما سُلِّم فعلاً: الصفوف المسمومة
        // المُصلحة لم تُسلَّم في هذه الصفحة (أُعيد ختمها بطوابع أحدث
        // فتصل في الصفحة التالية)، فكان خصمها من المتبقي يجعل المؤشر
        // يرتفع من جديد بعد أن بلغ الصفر.
        // المُصلحة أُعيد ختمها فوق H فخرجت من عدّ اللقطة وهي
        // تنتظر الصفحة التالية — تُضاف حتى لا يبلغ المؤشر صفراً
        // ثم يرتفع.
        remaining =
          Math.max(0, totalPending - servedPage.length) + healedPoison;
      } catch (err) {
        // فشل العدّاد لا يُفسد السحب أبداً — المؤشر يعمل بلا remaining.
        console.error('[SYNC/PULL] remaining count failed (pull continues):', err);
        remaining = null;
      }
    }

    return {
      changes: servedPage,
      cursor: nextCursor,
      cursor_uuid: nextCursorUuid,
      has_more: hasMore,
      remaining,
      errors,
    };
  }

  /**
   * ✅ نقطة جلب صف التسوية (2026-12-18، بند 9): صف واحد بالـUUID
   * حصراً ليتبنّى العميل نسخة الخادم بعد تعارض/رفض بدل مسح أقدم
   * 100 صف عبر كل الجداول. devices خارجها (لا يُسحب أصلاً، ويحمل
   * FCM tokens)، والكيانات الحساسة لمدير/مشرف فقط، والاعتمادات
   * منقّاة بحسب الدور كالسحب. يعيد null إن غاب الصف أو حُجب.
   */
  async getRecordByUuid(
    entity: string,
    localUuid: string,
    role?: string
  ): Promise<SyncRecord | null> {
    if (PULL_EXCLUDED_ENTITIES.has(entity) || !canPullEntity(role, entity)) {
      return null;
    }
    const table = getTableName(entity);
    const row = await this.db
      .prepare(`SELECT * FROM ${table} WHERE local_uuid = ?`)
      .bind(localUuid)
      .first<Record<string, unknown>>();
    if (!row) return null;
    const record = sanitizeRecordForRole(row, role) as unknown as SyncRecord;
    (record as Record<string, unknown>)._entity = entity;
    return record;
  }

  // ─── Legacy timestamp normalization (ms → seconds) ───────────

  /**
   * Threshold separating SECONDS-epoch timestamps from MILLISECOND-epoch
   * ones. Current seconds epoch (~1.79e9) stays below 1e11 until year ~5138;
   * any value above 1e11 is a millisecond stamp leaked by a legacy migration
   * client. Mixed units poison the integer pull cursor permanently: once a
   * cursor lands on a ms value, every later seconds-based row is invisible
   * to `WHERE updated_at > cursor` — new pushes would never sync to anyone.
   */
  static readonly MS_TIMESTAMP_THRESHOLD = 100_000_000_000; // 1e11

  /**
   * ✅ (2026-09-17) الفاصل بين الثواني السليمة والطوابع المسمومة كلا صنفيها
   * (sentinel 9999999999 من سكربت appwrite_cloud_restore.py القديم، وطوابع
   * الميلي 1.78e12 معاً): الحقبة الحالية بالثواني (~1.79e9) تظل تحت 2e9
   * حتى سنة 2033 — أي updated_at فوق هذا الحد مسموم بلا لباسة، ومؤشر
   * دلتا يستقر عليه (WHERE updated_at > cursor) يعمي الجهاز للأبد لأن كل
   * كتابة مستقبلية (~1.79e9) دونه. الحارس هنا + الإصلاح الذاتي في
   * pullChanges (أدناه) يمنعان وصول السم لأي عميل مهما كان مصدره.
   */
  static readonly FUTURE_TIMESTAMP_THRESHOLD = 2_000_000_000;

  /**
   * ✅ (F2 2026-09-22) سماحية انحراف ساعة الجهاز عن ساعة الخادم (بالثواني).
   *
   * part (أ): قصّ الطابع الوارد — incoming = min(clientTs, serverNow + N).
   * جهاز ساعته أسرع لا يستطيع ختم تعديله في المستقبل البعيد ليحسم كل
   * تعارضات النافذة القادمة (قاعدة LWW الخام كانت تجعل +30 دقيقة ساعة
   * تعني فوزاً مضموناً لمدة 30 دقيقة على كل الأجهزة السليمة).
   * part (ب): داخل النافذة، version يحسم بدل الطابع — جهاز ساعته أبطأ
   * قد يحمل تعديلاً أحدث فعلاً (version أعلى) بطابع أدنى بثوانٍ؛ خارج
   * النافذة الزمن يحكم كما كان (تعديل عتيق حقيقي وليس انحراف ساعة).
   */
  static readonly CLOCK_SKEW_ALLOWANCE_S = 90;

  // ─── Sync epoch (data generation) ─────────────────────────
  // ✅ (2026-09-29) انظر migrations/0010_sync_meta.sql.

  /**
   * جيل بيانات المزامنة الحالي. يُزرع كسولاً (INSERT OR IGNORE — آمن
   * تحت التزامن) إن غاب. يعيد null إن تعذّر (جدول غائب في نشر لم يطبّق
   * الترحيل): السحب يستمر بلا epoch والعميل يتجاهله — لا يُكسر السحب
   * أبداً بسبب هذه الميزة.
   *
   * ✅ (0019, gap #18) حدود الكشف التلقائي عن استعادة D1 — صريحة:
   * استعادة متّسقة (Time Travel / نسخة كاملة) تُعيد sync_meta و
   * sync_clock مع البيانات، فلا توجد أي إشارة داخل القاعدة المستعادة
   * تميّزها عن حالتها لحظة النسخ — الكشف الكلي مستحيل بلا مرساة
   * خارجية. لذلك إجراء الاستعادة الإلزامي: تدوير epoch يدوياً فوراً
   * بعد أي استعادة (POST /api/admin/sync/rotate-epoch — انظر README).
   * ما يُكشف تلقائياً هنا هو الاستعادة غير المتّسقة فقط: epoch موجود
   * بينما sync_clock مفقود/صفر وبيانات الكيانات موجودة (استيراد جزئي
   * أو استعادة بلا جداول البنية) — عندها يُدوَّر epoch مرة واحدة
   * ويُزرع sync_clock فوق أحدث updated_at فتتوقف الحالة. وغياب
   * sync_meta أصلاً يزرع epoch جديداً (تدوير فعلي) كما كان.
   */
  async getSyncEpoch(): Promise<string | null> {
    try {
      const row = await this.db
        .prepare("SELECT v FROM sync_meta WHERE k = 'epoch'")
        .first<{ v: string }>();
      if (row?.v) {
        // ✅ 0019 inconsistent-restore guard (see docblock): epoch
        // present but the monotonic clock missing/zero while entity
        // data exists ⇒ partial restore/import. Rotate once and
        // re-seed the clock past the newest row so this fires once.
        try {
          let clock: { last_ts: number } | null = null;
          try {
            clock = await this.db
              .prepare('SELECT last_ts FROM sync_clock WHERE id = 1')
              .first<{ last_ts: number }>();
          } catch {
            clock = null; // sync_clock table itself missing
          }
          if (!clock || !(Number(clock.last_ts) > 0)) {
            const maxUpdated = await this.maxUpdatedAtAcrossEntities();
            if (maxUpdated > 0) {
              console.warn(
                '[SYNC] inconsistent restore detected (epoch present, ' +
                  'sync_clock missing/zero, entity data present) — ' +
                  'rotating epoch and re-seeding sync_clock'
              );
              await this.db
                .prepare('INSERT OR IGNORE INTO sync_clock (id, last_ts) VALUES (1, ?)')
                .bind(maxUpdated)
                .run();
              await this.advanceSyncClock(maxUpdated);
              return await this.rotateSyncEpoch();
            }
          }
        } catch (guardErr) {
          // Guard failure (e.g. a table not yet migrated) must never
          // break pull or rotate spuriously.
          console.warn('[SYNC] epoch restore guard skipped:', guardErr);
        }
        return row.v;
      }
      await this.db
        .prepare("INSERT OR IGNORE INTO sync_meta (k, v) VALUES ('epoch', ?)")
        .bind(crypto.randomUUID().replace(/-/g, ''))
        .run();
      const seeded = await this.db
        .prepare("SELECT v FROM sync_meta WHERE k = 'epoch'")
        .first<{ v: string }>();
      return seeded?.v ?? null;
    } catch (err) {
      console.warn('[SYNC] epoch unavailable (pull continues without it):', err);
      return null;
    }
  }

  /** تدوير الجيل — كل جهاز يرى القيمة الجديدة يعيد السحب من الصفر. */
  async rotateSyncEpoch(): Promise<string> {
    const epoch = crypto.randomUUID().replace(/-/g, '');
    await this.db
      .prepare(
        "INSERT INTO sync_meta (k, v, updated_at) VALUES ('epoch', ?, unixepoch()) " +
          'ON CONFLICT (k) DO UPDATE SET v = excluded.v, updated_at = excluded.updated_at',
      )
      .bind(epoch)
      .run();
    return epoch;
  }

  /**
   * Progressively repair poisoned timestamps in entity tables.
   *
   * ✅ (2026-09-17) مُعمّم بمعامل `threshold`: العتبة الافتراضية
   * MS_TIMESTAMP_THRESHOLD (1e11) تحافظ على عقد 2026-09-15 (مسح طوابع
   * الميلي فقط عند normalize_timestamps=1 الصريح)، بينما عتبة
   * FUTURE_TIMESTAMP_THRESHOLD (2e9) يمررها الإصلاح الذاتي داخل
   * pullChanges تشمل الـ sentinel (9999999999) أيضاً.
   *
   * Re-stamps up to `maxRows` poisoned rows per call with fresh, strictly
   * increasing SECOND-based values allocated past the sync clock (order
   * preserving), so repeated calls eventually drain all bad rows. Idempotent
   * and safe under concurrency: the final clock advance uses MAX(), matching
   * the allocator's monotonic guarantee.
   *
   * Why re-stamp instead of dividing by 1000? Dividing would collide
   * thousands of rows onto the same second (recreating the page-boundary
   * loss the pull guard defends against) and shrink values below existing
   * cursors. Fresh allocator values keep every row globally unique, make the
   * repaired rows the newest (so all devices re-pull them as a delta), and
   * return the cursor domain to pure seconds — delta sync works forever.
   *
   * Called lazily from the pull handler so a deploy self-heals the data
   * over a few requests without a manual maintenance step.
   */
  async normalizeTimestamps(
    maxRows: number = 500,
    threshold: number = Database.MS_TIMESTAMP_THRESHOLD
  ): Promise<{
    normalized: number;
    remaining: number;
    perTable: Record<string, number>;
  }> {
    const perTable: Record<string, number> = {};
    let normalized = 0;
    let remainingTotal = 0;

    for (const [ent, table] of Object.entries(ENTITY_TABLES)) {
      // ✅ (2026-12-18) devices لا يُسحب فلا معنى لشفاء طوابعه —
      // إعادة ختمه تستهلك ميزانية maxRows وتؤخر شفاء الجداول المسحوبة.
      if (PULL_EXCLUDED_ENTITIES.has(ent)) continue;
      try {
        // Indexed by idx_<table>_updated → cheap COUNT on every pull.
        const countRow = await this.db
          .prepare(
            `SELECT COUNT(*) AS c FROM ${table} WHERE updated_at > ?`
          )
          .bind(threshold)
          .first<{ c: number }>();
        const bad = countRow?.c ?? 0;
        if (bad > 0) {
          remainingTotal += bad;
        }
        // ✅ (2026-12-18) تفريغ كامل بدفعات داخلية: السحب الكامل يمرر
        // ميزانية كبيرة فيشفي كل الصفوف في تشغيل واحد (طلب المالك:
        // «يفترض من اول سحب كامل»)، والدفعات 1000/جدول تحمي من
        // استعلام واحد ضخم. الميزانية الصغيرة (500) تبقى حدًّا كما هي.
        let badLeft = bad;
        while (badLeft > 0 && normalized < maxRows) {
          const take = Math.min(maxRows - normalized, badLeft, 1000);
          const rows = await this.db
            .prepare(
              `SELECT local_uuid, updated_at, last_modified FROM ${table}
               WHERE updated_at > ?
               ORDER BY updated_at ASC, local_uuid ASC LIMIT ?`
            )
            .bind(threshold, take)
            .all<{ local_uuid: string; updated_at: number; last_modified: number | null }>();

          if (rows.results.length > 0) {
            // ✅ (2026-09-17) نفس ميكانيكية إعادة الختم المشتركة مع الإصلاح
            // الذاتي في pullChanges — التخصيص الذري (‎UPDATE…RETURNING) للنطاق
            // المتزايد الصارم فوق الساعة يبقى كما هو، وlast_modified يُعاد
            // ختمه فقط إذا كان هو نفسه فوق عتبة التسميم FUTURE (الثواني
            // السليمة ~1.79e9 تبقى محفوظة دائماً).
            const fixed = await this.reStampPoisoned(table, rows.results);
            normalized += fixed;
            perTable[table] = (perTable[table] ?? 0) + fixed;
            remainingTotal = Math.max(0, remainingTotal - fixed);
            badLeft -= fixed;
            if (fixed === 0) break;
          } else {
            break;
          }
        }

        // ✅ (2026-12-17) شفاء تباعد last_modified > updated_at: رفع Dart
        // المباشر إلى D1 كان يختم last_modified بوقت الرفع دون updated_at،
        // ودلتا السحب مفتاحها updated_at > cursor وحده — فبقي التعديل
        // خلف مؤشر الأجهزة الأخرى غير مرئي رغم وصوله D1 (712 صفاً عند
        // التشخيص، منها 690 دفعة). إعادة ختم updated_at بطابع مخصّص
        // جديد تُسطح الصف مرة واحدة في كل دلتا، وlast_modified السليم
        // يبقى كما هو. ضمن ميزانية maxRows نفسها وidempotent: الصف
        // المشفي لم يعد يطابق المرشّح.
        const divergentRow = await this.db
          .prepare(
            `SELECT COUNT(*) AS c FROM ${table}
             WHERE last_modified > updated_at
               AND last_modified <= ?
               AND updated_at <= ?`
          )
          .bind(Database.FUTURE_TIMESTAMP_THRESHOLD, threshold)
          .first<{ c: number }>();
        const divergent = divergentRow?.c ?? 0;
        if (divergent > 0) {
          remainingTotal += divergent;
        }
        let divergentLeft = divergent;
        while (divergentLeft > 0 && normalized < maxRows) {
          const take = Math.min(maxRows - normalized, divergentLeft, 1000);
          const rows = await this.db
            .prepare(
              `SELECT local_uuid, updated_at, last_modified FROM ${table}
               WHERE last_modified > updated_at
                 AND last_modified <= ?
                 AND updated_at <= ?
               ORDER BY last_modified ASC, local_uuid ASC LIMIT ?`
            )
            .bind(Database.FUTURE_TIMESTAMP_THRESHOLD, threshold, take)
            .all<{ local_uuid: string; updated_at: number; last_modified: number | null }>();
          if (rows.results.length > 0) {
            const fixed = await this.reStampPoisoned(table, rows.results);
            normalized += fixed;
            perTable[table] = (perTable[table] ?? 0) + fixed;
            remainingTotal = Math.max(0, remainingTotal - fixed);
            divergentLeft -= fixed;
            if (fixed === 0) break;
          } else {
            break;
          }
        }
      } catch (err) {
        // Normalization is best-effort repair — never block the pull.
        console.error(`[SYNC/PULL] normalize ${table} failed:`, String(err).slice(0, 200));
      }
    }

    return { normalized, remaining: remainingTotal, perTable };
  }

  /**
   * ✅ (2026-09-17) إعادة ختم الصفوف المسمومة بطوابع ثوانٍ جديدة — الميكانيكية
   * المشتركة بين normalizeTimestamps (مسح الصيانة) والإصلاح الذاتي داخل
   * pullChanges (الصفوف التي صادفتها الصفحة فعلاً).
   *
   * تحجز نطاقاً متزايداً صارماً فوق sync_clock ذرياً (عبارة واحدة
   * ‎RETURNING واحدة — لا يمكن لطلبي سحب متزامنين أن يتقاسا النطاق نفسه
   * فتنشأ طوابع مكررة)، ثم تعيد ختم updated_at لكل صف ضمن النطاق و
   * last_modified فقط إذا كان هو نفسه مسموماً (فوق 2e9). الدفعات
   * بـ db.batch ذرّية (50 عبارة/دفعة) — إعادة المحاولة آمنة: صف خُتم
   * فعلاً لم يعد يطابق مرشّح السم فلا يُلمس مجدداً (idempotent).
   */
  private async reStampPoisoned(
    table: string,
    rows: ReadonlyArray<{ local_uuid: unknown }>
  ): Promise<number> {
    const targets = rows
      .map((r) => String(r.local_uuid ?? ''))
      .filter((u) => u.length > 0);
    if (targets.length === 0) return 0;

    // Allocate a contiguous, strictly-increasing second-based range past
    // the current clock — ATOMICALLY (single UPDATE … RETURNING): two
    // concurrent healers could otherwise read the same clock base and
    // assign overlapping timestamps (the duplicate-ts disease).
    // ملاحظة بند 9: طابع مشترك واحد جُرّب ورُفض — يمدّد صفحة السحب
    // فوق حدّها. النطاق يبقى حتى قرار مؤشر مركّب.
    let alloc = await this.db
      .prepare(
        'UPDATE sync_clock SET last_ts = MAX(last_ts, ?) + ? WHERE id = 1 RETURNING last_ts'
      )
      .bind(Math.floor(Date.now() / 1000), targets.length)
      .first<{ last_ts: number }>();
    if (!alloc || typeof alloc.last_ts !== 'number') {
      await this.db
        .prepare('INSERT OR IGNORE INTO sync_clock (id, last_ts) VALUES (1, ?)')
        .bind(Math.floor(Date.now() / 1000))
        .run();
      alloc = await this.db
        .prepare(
          'UPDATE sync_clock SET last_ts = MAX(last_ts, ?) + ? WHERE id = 1 RETURNING last_ts'
        )
        .bind(Math.floor(Date.now() / 1000), targets.length)
        .first<{ last_ts: number }>();
    }
    if (!alloc || typeof alloc.last_ts !== 'number') {
      throw new Error('sync_clock allocation failed (poison re-stamp)');
    }
    const rangeStart = alloc.last_ts - targets.length + 1;

    const statements: D1PreparedStatement[] = targets.map((uuid, i) => {
      const newTs = rangeStart + i;
      // last_modified يُعاد ختمه فقط إذا كان هو نفسه مسموماً — الثواني
      // السليمة (مخرجات المخصّص الخادمي) تبقى كما هي.
      return this.db
        .prepare(
          `UPDATE ${table}
           SET updated_at = ?,
               last_modified = CASE WHEN last_modified > ? THEN ? ELSE last_modified END
           WHERE local_uuid = ?`
        )
        .bind(newTs, Database.FUTURE_TIMESTAMP_THRESHOLD, newTs, uuid);
    });

    // D1 batch is atomic per call — 50 statements per batch mirrors the
    // migrate handler's chunking. Re-stamping is idempotent per batch: a
    // retried batch re-stamps already-repaired rows only if they still
    // exceed the poison filter, which they no longer do.
    for (let start = 0; start < statements.length; start += 50) {
      await this.db.batch(statements.slice(start, start + 50));
    }
    return targets.length;
  }

  // ─── Push: Create ──────────────────────────────────────────

  // Cache: table name → column metadata (avoids repeated PRAGMA queries)
  private _tableColumnsCache: Map<
    string,
    Map<string, { notnull: number; dflt_value: string | null; type: string }>
  > = new Map();

  /** Column metadata for a table (name → NOT NULL / default / type). */
  async getTableColumnMeta(
    table: string
  ): Promise<Map<string, { notnull: number; dflt_value: string | null; type: string }>> {
    const cached = this._tableColumnsCache.get(table);
    if (cached) return cached;

    const result = await this.db
      .prepare(`PRAGMA table_info(${table})`)
      .all<{ name: string; notnull: number; dflt_value: string | null; type: string }>();

    const cols = new Map<string, { notnull: number; dflt_value: string | null; type: string }>();
    for (const row of result.results) {
      cols.set(row.name, {
        notnull: row.notnull,
        dflt_value: row.dflt_value,
        type: row.type,
      });
    }
    this._tableColumnsCache.set(table, cols);
    return cols;
  }

  /**
   * Get the set of valid column names for a table.
   * Cached to avoid repeated PRAGMA queries.
   */
  async getTableColumns(table: string): Promise<Set<string>> {
    return new Set((await this.getTableColumnMeta(table)).keys());
  }

  /**
   * ✅ (0019, gaps #1/#24) Mirror aliased column pairs on every write
   * so Android-canonical and legacy/Flutter names never diverge:
   *   inventory_items.current_quantity        <-> quantity
   *   inventory_transactions.transaction_type <-> movement_type
   *   employees.employee_id <-> employee_i_d (+ position default)
   *   salary_withdrawals.withdraw_date -> yyyy-MM-dd (gap #22)
   *   price adjustments: defaults + applied_at seconds (#22/#23)
   *   blacklist name/phone/national_id/active/reported_by
   *     -> guest_name/guest_phone/guest_id_number/is_active/added_by
   *     (+ added_date derived from created_at_iso when absent)
   * The canonical (Android) field wins when present; a legacy-only
   * payload fills the canonical field. Explicit null mirrors too
   * (null-clearing, gap #10) — NOT NULL protection happens later in
   * the statement builders. Mutates and returns `data` (callers pass
   * a copy). Columns absent from a not-yet-migrated D1 are dropped
   * by the whitelist downstream, so this is safe pre-0019.
   */
  private mirrorAliasedFields(
    table: string,
    data: Record<string, unknown>
  ): Record<string, unknown> {
    const mirrorPair = (canonical: string, legacy: string): void => {
      if (canonical in data && data[canonical] !== undefined) {
        data[legacy] = data[canonical];
      } else if (legacy in data && data[legacy] !== undefined) {
        data[canonical] = data[legacy];
      }
    };
    if (table === 'employees') {
      // ✅ 0019 (gap #24): legacy employee_i_d mirrors employee_id.
      mirrorPair('employee_id', 'employee_i_d');
      // ✅ 0019 (gap #23): position default 'موظف' — an explicit
      // null/empty clear lands on the default, never a NOT NULL fail.
      if ('position' in data && (data.position === null || data.position === '')) {
        data.position = 'موظف';
      }
    } else if (table === 'salary_withdrawals') {
      // ✅ 0019 (gap #22): withdraw_date wire contract is yyyy-MM-dd.
      // Explicit null stays null: update drops+reports the NOT NULL
      // clear (#10/#20), insert fails NOT NULL classified (#9).
      if (
        'withdraw_date' in data &&
        data.withdraw_date !== undefined &&
        data.withdraw_date !== null
      ) {
        data.withdraw_date = normalizeWithdrawDate(data.withdraw_date);
      }
    } else if (table === 'booking_price_adjustments') {
      // ✅ 0019 (gap #23): nullable client fields land on the D1
      // defaults instead of failing NOT NULL on explicit null.
      if ('adjustment_type' in data && data.adjustment_type === null) {
        data.adjustment_type = 0;
      }
      if (
        'adjustment_mode' in data &&
        (data.adjustment_mode === null || data.adjustment_mode === '')
      ) {
        data.adjustment_mode = 'per_night';
      }
      // ✅ 0019 (gap #22): applied_at is epoch SECONDS on the wire;
      // legacy millisecond values are normalized down.
      if ('applied_at' in data && data.applied_at != null) {
        data.applied_at = normalizeAppliedAtSeconds(data.applied_at);
      }
    } else if (table === 'price_adjustments') {
      // ✅ 0019 (gap #23): hotel_day_key is non-nullable; derive from
      // effective_date or applied_at (14:01 Asia/Aden) when omitted/null.
      if (
        'hotel_day_key' in data &&
        (data.hotel_day_key === null ||
          (typeof data.hotel_day_key === 'string' &&
            data.hotel_day_key.trim() === ''))
      ) {
        const eff =
          typeof data.effective_date === 'string'
            ? data.effective_date.trim()
            : '';
        const appliedSec =
          typeof data.applied_at === 'number' && Number.isFinite(data.applied_at)
            ? normalizeAppliedAtSeconds(data.applied_at)
            : NaN;
        if (/^\d{4}-\d{2}-\d{2}$/.test(eff)) {
          // Date-only denotes that hotel day itself (do not shift 00:00Z back a day).
          data.hotel_day_key = eff;
        } else {
          const effMs = eff ? Date.parse(eff) : NaN;
          if (!Number.isNaN(effMs)) {
            data.hotel_day_key = hotelDayKeyAden(effMs);
          } else if (/^\d{4}-\d{2}-\d{2}/.test(eff)) {
            data.hotel_day_key = eff.slice(0, 10);
          } else if (
            typeof appliedSec === 'number' &&
            Number.isFinite(appliedSec) &&
            appliedSec > 0
          ) {
            data.hotel_day_key = hotelDayKeyAden(appliedSec * 1000);
          } else {
            data.hotel_day_key = '';
          }
        }
      }
      if (
        'adjustment_mode' in data &&
        (data.adjustment_mode === null || data.adjustment_mode === '')
      ) {
        data.adjustment_mode = 'per_night';
      }
      if ('applied_at' in data && data.applied_at != null) {
        data.applied_at = normalizeAppliedAtSeconds(data.applied_at);
      }
    } else if (table === 'inventory_items') {
      mirrorPair('current_quantity', 'quantity');
    } else if (table === 'inventory_transactions') {
      mirrorPair('transaction_type', 'movement_type');
    } else if (table === 'blacklist') {
      mirrorPair('name', 'guest_name');
      mirrorPair('phone', 'guest_phone');
      mirrorPair('national_id', 'guest_id_number');
      mirrorPair('active', 'is_active');
      mirrorPair('reported_by', 'added_by');
      if (
        !('added_date' in data) &&
        typeof data.created_at_iso === 'string' &&
        data.created_at_iso.length >= 10
      ) {
        data.added_date = data.created_at_iso.slice(0, 10);
      }
    }
    return data;
  }

  /**
   * Whitelist an insert row against the real table schema and make it
   * constraint-safe (shared by createRecord + prepareInsertRow):
   *   * unknown columns dropped (different-entity fields, pre-migration
   *     columns — never a "no such column" failure);
   *   * explicit null on a NOT NULL column is KEPT so the INSERT
   *     fails with a NOT NULL constraint (classified
   *     validation_error, gap #9) and the atomic batch rolls back —
   *     silently filling 0/'' would turn e.g. a payment with
   *     amount=null into a successful zero payment. Null-clearing
   *     (gap #10) is an UPDATE semantic for nullable columns; the
   *     Android client strips explicit nulls on create.
   *   * NOT NULL columns absent from the payload and without
   *     defaults are filled with 0 / '' (pre-existing behaviour).
   */
  private async cleanInsertRecord(
    table: string,
    record: Record<string, unknown>
  ): Promise<{ cleanRecord: Record<string, unknown>; droppedFields: string[] }> {
    const colMeta = await this.getTableColumnMeta(table);
    const cleanRecord: Record<string, unknown> = {};
    // ✅ 0019 (gap #20): never drop a payload field silently — unknown
    // columns are collected and surfaced to the client in the push
    // result (dropped_fields) + server log, so a client field with no
    // D1 column is visible instead of "syncing" into the void. The op
    // still succeeds (forward compatibility); the warning is the fix.
    const droppedFields: string[] = [];
    for (const [key, value] of Object.entries(record)) {
      if (value === undefined) continue;
      const meta = colMeta.get(key);
      if (!meta) {
        if (!WIRE_CONTROL_FIELDS.has(key)) droppedFields.push(key);
        continue;
      }
      cleanRecord[key] = value;
    }
    for (const [name, meta] of colMeta) {
      if (meta.dflt_value !== null) continue;
      if (meta.notnull === 0) continue;
      if (name === 'id' || name === 'local_uuid') continue;
      if (name in cleanRecord) continue;
      const typeLower = meta.type.toLowerCase();
      cleanRecord[name] =
        typeLower === 'integer' || typeLower === 'real' || typeLower === 'numeric'
          ? 0
          : '';
    }
    return { cleanRecord, droppedFields };
  }

  /**
   * Parity unification: normalises the wire-side `expenses` fields so the
   * server owns `employee_link_cleared` and translates the legacy
   * `clear_employee_link=1` instruction (sent by the Android
   * PushWireContract when a user unlinks an employee from an expense)
   * into a NULL `employee_uuid` + `related_id` plus the persisted
   * `employee_link_cleared=1` flag. Mirrors branch3 worker/src/database.ts
   * `normalizePushReferences` at L952-997; the only simplification here is
   * that B2 does not (yet) own a `findEmployeeByUuid` helper — the
   * employee_uuid resolution is left to the existing client→server
   * `employees` lookup the Flutter adapter already performs before push.
   *
   * Server-owned metadata (`employee_link_cleared`) is always stripped
   * from incoming client data and recomputed here so a misbehaving client
   * cannot flip it back to 0 after an explicit unlink.
   */
  private normalizeExpenseFields(
    data: Record<string, unknown>,
    mode: 'create' | 'update'
  ): Record<string, unknown> {
    const normalized = { ...data };
    const clearLink =
      mode === 'update' &&
      this.isExplicitLinkClear(normalized.clear_employee_link);
    delete normalized.clear_employee_link;
    // Server-owned; never trust a client value for this column.
    delete normalized.employee_link_cleared;
    if (clearLink) {
      normalized.employee_uuid = null;
      normalized.related_id = null;
      normalized.employee_link_cleared = 1;
      return normalized;
    }
    // ✅ (2026-12-19 بند 2) إعادة الربط تُصفِّر العلم خادمياً: تحديث
    // يحمل employee_uuid غير فارغ هو ربط جديد، وبقاء العلم=1 كان
    // يجعل الأجهزة تمسح الربط عند السحب. غياب الحقل (تحديث جزئي)
    // لا يمس العلم، والمسح الصريح وحده يرفعه أعلاه.
    const relinked =
      typeof normalized.employee_uuid === 'string' &&
      normalized.employee_uuid.length > 0;
    if (mode === 'create' || relinked) {
      normalized.employee_link_cleared = 0;
    }
    return normalized;
  }

  private isExplicitLinkClear(value: unknown): boolean {
    if (value === 1 || value === '1' || value === true) return true;
    return false;
  }

  async createRecord(
    entity: string,
    data: Record<string, unknown>,
    deviceId: string,
    clientVectorClock?: string
  ): Promise<SyncRecord> {
    const table = getTableName(entity);
    const now = Math.floor(Date.now() / 1000);

    // Parity unification: normalise expense_kind + employee_link_cleared on
    // the wire before storage (mirrors branch3 worker/src/database.ts
    // createRecord expense_kind derivation at L1043-1044 and the
    // normalizePushReferences clear_employee_link translation at L952-997).
    // The server owns `employee_link_cleared`; clients may send only the
    // `clear_employee_link` instruction (legacy synonym used by the
    // Android PushWireContract when an explicit unlink is requested).
    const normalized = this.mirrorAliasedFields(
      table,
      entity === 'expenses'
        ? this.normalizeExpenseFields({ ...data }, 'create')
        : { ...data }
    );
    if (entity === 'expenses') {
      // Derive the canonical kind: explicit client value wins (validated),
      // otherwise the conservative legacy classifier fills it in. Throws
      // on an invalid non-null kind, which surfaces as a 500 → callers
      // translate to validation_error if it reaches the push pipeline.
      normalized.expense_kind = expenseKind(data.expense_kind, data);
    }

    // Use local_uuid as the primary identifier — D1 tables use INTEGER autoIncrement for id
    const localUuid = (normalized.local_uuid as string) || crypto.randomUUID();

    // ✅ Globally-unique updated_at (keeps the pull cursor lossless)
    const serverUpdatedAt = await this.allocateUpdatedAt();

    // ✅ Respect the client's vector clock when it is a valid object;
    // otherwise seed a fresh clock for this device.
    const clientVc = this.parseVectorClock(clientVectorClock || '{}');
    const vectorClockJson =
      Object.keys(clientVc).length > 0
        ? JSON.stringify(clientVc)
        : JSON.stringify({ [deviceId]: 1 });

    const createdAtNum = Number(normalized.created_at);

    const record: SyncRecord = {
      ...normalized,
      local_uuid: localUuid,
      server_id: null,
      created_at:
        Number.isFinite(createdAtNum) && createdAtNum > 0
          ? Math.floor(createdAtNum)
          : now,
      updated_at: serverUpdatedAt,
      // قبر وارد (deleted_at رقمي) يُحفظ قبراً لا يُبعث حياً —
      // قبر cancelled-gap لليلة غائبة خادمياً يجب أن يصل المستقبِل.
      deleted_at:
        typeof normalized.deleted_at === 'number'
          ? normalizeSoftDeleteStamp(normalized.deleted_at) ?? serverUpdatedAt
          : null,
      version: this.incomingCreateVersion(normalized),
      // ✅ 0019 (gap #16): devices.device_id is the row's own identity,
      // not "last writer" — never overwrite a supplied identity with
      // the pusher's (that collided/hijacked other devices' rows).
      device_id:
        table === 'devices' &&
        typeof normalized.device_id === 'string' &&
        normalized.device_id.length > 0
          ? normalized.device_id
          : deviceId,
      vector_clock: vectorClockJson,
      // origin الليلة عقد سلكي (cancelled-gap/derived) يُحفظ كما
      // ورد؛ بقية الكيانات يختمها الخادم cloud كما كان.
      origin:
        entity === 'booking_nights' &&
        typeof normalized.origin === 'string' &&
        normalized.origin.length > 0
          ? normalized.origin
          : 'cloud',
    };

    // Remove 'id' — D1 INTEGER autoIncrement will generate it
    delete (record as Record<string, unknown>).id;

    // Fill NOT NULL fields with defaults if not provided
    if (!record.last_modified) (record as Record<string, unknown>).last_modified = now;
    if (!record.created_at_epoch) (record as Record<string, unknown>).created_at_epoch = 0;
    if (!record.last_modified_epoch) (record as Record<string, unknown>).last_modified_epoch = 0;

    const { cleanRecord, droppedFields } = await this.cleanInsertRecord(
      table,
      record as Record<string, unknown>
    );
    if (droppedFields.length > 0) {
      console.warn(
        `[SYNC/PUSH] dropped unknown fields on create ${table}: ${droppedFields.join(', ')}`
      );
      (record as Record<string, unknown>).dropped_fields = droppedFields;
    }

    const columns = Object.keys(cleanRecord);
    const placeholders = columns.map(() => '?').join(', ');
    const values = columns.map((col) => cleanRecord[col]);

    // ✅ Explicit conflict arbiter = the sync UUID only. Never
    // INSERT OR REPLACE here: REPLACE deletes the conflicting row and
    // reinserts it, which would fire ON DELETE CASCADE on children
    // (booking_nights/payments) if FKs are ever added to D1 — a
    // booking "update" must never be able to wipe its children.
    // Bare INSERT OR IGNORE is also wrong: it silently swallows a
    // collision on a DIFFERENT unique key (rooms.room_number,
    // booking_nights booking_uuid+day, …) and merges two distinct
    // records. ON CONFLICT(local_uuid) DO NOTHING makes duplicate
    // UUID an idempotent skip while every other unique/NOT NULL
    // violation throws explicitly (classified by classifyPushError).
    const insertResult = await this.db
      .prepare(
        `INSERT INTO ${table} (${columns.join(', ')}) VALUES (${placeholders}) ` +
          'ON CONFLICT(local_uuid) DO NOTHING'
      )
      .bind(...values)
      .run();

    // If no rows were written, the local_uuid already exists
    // (idempotent skip). The plain-INSERT retry below is defensive
    // only: with the explicit arbiter above, any other constraint
    // violation has already thrown instead of being ignored.
    // غياب meta.changes نتيجة لا يمكن التحقق منها — تأكيد إنشاء
    // هنا تخمين قد يُسلّم صفاً لم يُكتب؛ فشل صريح يعيد المحاولة.
    if (typeof insertResult.meta?.changes !== 'number') {
      throw new Error(
        'D1 insert result missing meta.changes — create outcome unverifiable'
      );
    }
    if (insertResult.meta.changes === 0) {
      const existing = await this.db
        .prepare(`SELECT local_uuid FROM ${table} WHERE local_uuid = ?`)
        .bind(localUuid)
        .first<{ local_uuid: string }>();

      if (!existing) {
        // Not a duplicate — a constraint was silently violated.
        // Retry with a plain INSERT to surface the actual error.
        console.error(`[CREATE] Silent insert failure for ${entity}/${localUuid}. Retrying with plain INSERT to surface error.`);
        await this.db
          .prepare(`INSERT INTO ${table} (${columns.join(', ')}) VALUES (${placeholders})`)
          .bind(...values)
          .run();
      }
    }

    // Log to sync_log — use local_uuid as entity_id
    await this.logSync(entity, localUuid, 'create', record.version, deviceId, record);

    return record;
  }

  // ─── Push: Update ──────────────────────────────────────────

  async updateRecord(
    entity: string,
    recordId: string,
    data: Record<string, unknown>,
    vectorClock: string,
    deviceId: string,
    fallbackUpdatedAt?: number,
    base?: Record<string, unknown>
  ): Promise<SyncRecord> {
    const table = getTableName(entity);

    // Fetch existing record by local_uuid (not id — id is autoIncrement)
    const existing = await this.db
      .prepare(`SELECT * FROM ${table} WHERE local_uuid = ?`)
      .bind(recordId)
      .first<SyncRecord>();

    if (!existing) {
      // Record doesn't exist — create it instead
      return this.createRecord(entity, { ...data, local_uuid: recordId }, deviceId, vectorClock);
    }

    // Parity unification: normalise expense fields BEFORE the LWW decision
    // so the conflict-audit row reflects what the server would actually
    // persist (mirrors branch3 worker/src/database.ts `updateRecord`
    // expense_kind preservation at L1227 + normalizePushReferences at
    // L1224). For `expenses` only — other entities pass through untouched.
    let normalizedData = data;
    if (entity === 'expenses') {
      normalizedData = this.normalizeExpenseFields({ ...data, local_uuid: recordId }, 'update');
      // Missing/null on an old client must never erase or re-infer an
      // existing kind — once written, the kind is authoritative across
      // free-text description edits (worker/test/expense-kind.test.ts
      // "preserves installment after a legacy client edits free text").
      normalizedData.expense_kind = expenseKind(
        normalizedData.expense_kind ?? existing.expense_kind,
        existing
      );
    }

    // ✅ (F1 2026-09-22) عقد delete-vs-update — الحذف يفوز حتماً:
    // تعديل يصل إلى صف محذوف ناعماً يُرفض بوعي (وليس القبول الصامت الذي
    // كان يحدّث محتوى tombstone = صف محدّث ومحذوف في آن واحد ويقنع
    // العميل بالنجاح ثم يمحو نسخته عند السحب بلا سجل تعارض).
    // saveConflict يُكتب هنا دائماً (الخسارة مرئية في التدقيق)،
    // والناتج يحمل opStatus:'deleted' (يرفعه handlePush) ليُوقف
    // العميل إعادة المحاولة ويُطابق نسخته المحلية مع الحذف.
    if (existing.deleted_at != null) {
      // ✅ (بند 5) إحياء آمن: وارد مهيمن الساعة أو فائز حداثة/نسخة
      // يُحيي القبر؛ القديم يخسر deleted صريحاً كما كان.
      const reviveDecision = this.resolveLwwDecision(
        existing, normalizedData, vectorClock, fallbackUpdatedAt
      );
      if (reviveDecision.conflict !== 'remote_newer') {
        await this.saveConflict(
          entity,
          recordId,
          existing,
          normalizedData,
          existing.vector_clock ?? '{}',
          vectorClock,
          'edit_on_deleted',
          deviceId
        );
        return { ...existing, opStatus: 'deleted' };
      }
      const reviveNow = await this.allocateUpdatedAt();
      const reviveBuild = await this.buildUpdateStatement(
        table, existing, normalizedData, reviveDecision.mergedVc,
        reviveDecision.newVersion, deviceId, reviveNow
      );
      const revived = await this.db
        .prepare(
          `UPDATE ${table} SET ${reviveBuild.setClauses}, deleted_at = NULL ` +
            'WHERE local_uuid = ? AND version = ? AND deleted_at IS ?'
        )
        .bind(...reviveBuild.values, recordId, existing.version, existing.deleted_at)
        .run();
      if ((revived.meta.changes ?? 0) === 0) {
        const current = await this.db
          .prepare(`SELECT * FROM ${table} WHERE local_uuid = ?`)
          .bind(recordId)
          .first<SyncRecord>();
        return { ...(current ?? existing), opStatus: 'lost_race' };
      }
      await this.logSync(entity, recordId, 'revive', reviveDecision.newVersion, deviceId, reviveBuild.cleanUpdate);
      return {
        ...existing,
        ...reviveBuild.cleanUpdate,
        deleted_at: null,
        opStatus: 'revived',
        ...(reviveBuild.droppedFields.length > 0
          ? { dropped_fields: reviveBuild.droppedFields }
          : {}),
      } as SyncRecord;
    }

    // ─── Conflict Detection + LWW decision (shared with the atomic
    // push executor — single source of truth for the resolution rules).
    const decision = this.resolveLwwDecision(existing, normalizedData, vectorClock, fallbackUpdatedAt);

    // ✅ الدمج الثلاثي (نفس عقد المسار الذري): بحضور base يُدمج حقلاً
    // بحقل بدل رفض/قبول LWW الجملي، والتصادم الحقيقي يُسجَّل ويُرجَع
    // في merge_conflicts على الصف المرجَع.
    // طابع القبر مطبَّع بثوانٍ، وغير الصالح يُختم بوقت الخادم المخصَّص
    // (نفس عقد المسار الذري — normalizeSoftDeleteStamp).
    const softDeleteRequested = typeof normalizedData.deleted_at === 'number';
    const softDeleteStamp = softDeleteRequested
      ? normalizeSoftDeleteStamp(normalizedData.deleted_at)
      : null;
    const mergeBase = softDeleteRequested ? null : usableMergeBase(base);
    if (mergeBase) {
      const merge = planThreeWayMerge(existing, normalizedData, mergeBase, entity);
      if (merge.conflictFields.length > 0) {
        await this.saveConflict(
          entity, recordId, existing, normalizedData,
          existing.vector_clock ?? '{}', vectorClock, 'three_way_merge'
        );
      }
      if (merge.appliedFields.length === 0) {
        return {
          ...existing,
          ...(merge.conflictFields.length > 0
            ? { merge_conflicts: merge.conflictFields }
            : {}),
        } as SyncRecord;
      }
      const mergeNow = await this.allocateUpdatedAt();
      const mergeBuild = await this.buildUpdateStatement(
        table, existing, merge.data, decision.mergedVc, decision.newVersion, deviceId, mergeNow
      );
      const mergeResult = await this.db
        .prepare(`UPDATE ${table} SET ${mergeBuild.setClauses} WHERE local_uuid = ?`)
        .bind(...mergeBuild.values, recordId)
        .run();
      if (typeof mergeResult.meta?.changes !== 'number' || mergeResult.meta.changes === 0) {
        throw new Error(
          'D1 merge update outcome unverifiable — no row confirmed written'
        );
      }
      await this.logSync(entity, recordId, 'update', decision.newVersion, deviceId, mergeBuild.cleanUpdate);
      return {
        ...existing,
        ...mergeBuild.cleanUpdate,
        ...(mergeBuild.droppedFields.length > 0
          ? { dropped_fields: mergeBuild.droppedFields }
          : {}),
        ...(merge.conflictFields.length > 0
          ? { merge_conflicts: merge.conflictFields }
          : {}),
      } as SyncRecord;
    }

    if (decision.conflict === 'concurrent' || decision.conflict === 'equal') {
      // Save conflict for audit (✅ بند 10: مساواة الساعة القديمة تُسجَّل)
      if (decision.conflict === 'concurrent' || decision.timestampLoss) {
        await this.saveConflict(
          entity, recordId, existing, normalizedData,
          existing.vector_clock ?? '{}', vectorClock,
          decision.conflict === 'equal' ? 'equal_clock_stale' : 'last_write_wins',
          deviceId
        );
      }
      if (decision.timestampLoss) {
        // Server copy is newer — reject incoming
        return { ...existing, opStatus: 'superseded' };
      }
    } else if (decision.conflict === 'local_newer') {
      // ✅ FIX: server state strictly dominates the client clock — the edit
      // was made against stale data. The old code fell through and APPLIED
      // it, regressing fields the server had already superseded. Apply only
      // if the client demonstrably edited later (later timestamp, or an
      // equal timestamp with a strictly higher version); otherwise reject.
      if (decision.timestampLoss) {
        return existing;
      }
    }
    // 'equal' | 'remote_newer' → apply

    // ─── Apply update (statement building shared with the atomic executor)
    const now = await this.allocateUpdatedAt();
    const build = await this.buildUpdateStatement(
      table, existing, normalizedData, decision.mergedVc, decision.newVersion, deviceId, now
    );

    if (build.droppedFields.length > 0) {
      console.warn(
        `[SYNC/PUSH] dropped fields on update ${table}: ${build.droppedFields.join(', ')}`
      );
    }
    const updateResult = await this.db
      .prepare(
        softDeleteRequested
          ? `UPDATE ${table} SET ${build.setClauses}, deleted_at = ? WHERE local_uuid = ?`
          : `UPDATE ${table} SET ${build.setClauses} WHERE local_uuid = ?`
      )
      .bind(
        ...build.values,
        ...(softDeleteRequested ? [softDeleteStamp ?? now] : []),
        recordId
      )
      .run();
    if (typeof updateResult.meta?.changes !== 'number' || updateResult.meta.changes === 0) {
      throw new Error(
        'D1 update outcome unverifiable — no row confirmed written'
      );
    }

    // Log to sync_log
    await this.logSync(entity, recordId, softDeleteRequested ? 'delete' : 'update', decision.newVersion, deviceId, build.cleanUpdate);

    // Return updated record
    return {
      ...existing,
      ...build.cleanUpdate,
      ...(softDeleteRequested ? { deleted_at: softDeleteStamp ?? now } : {}),
      ...(build.droppedFields.length > 0
        ? { dropped_fields: build.droppedFields }
        : {}),
    } as SyncRecord;
  }

  /**
   * ✅ P0 review (2026-09-24): the LWW + vector-clock decision extracted
   * verbatim from updateRecord so the legacy path and the new atomic push
   * executor share ONE source of truth for conflict resolution.
   * Handles: op-level updatedAt precedence, F2 forward clock-skew clamp,
   * plan-2.4 version tie-break, F2(ب) within-window version rule.
   */
  private resolveLwwDecision(
    existing: SyncRecord,
    data: Record<string, unknown>,
    vectorClock: string,
    fallbackUpdatedAt?: number
  ): {
    conflict: 'equal' | 'local_newer' | 'remote_newer' | 'concurrent';
    timestampLoss: boolean;
    mergedVc: string;
    newVersion: number;
  } {
    const conflict = this.detectConflict(existing.vector_clock || '{}', vectorClock);
    // LWW input precedence (fix proven by test + client code): the op-level
    // `updatedAt` (outbox clientTs, cloudflare_sync_manager.dart:857) is the
    // authoritative edit timestamp of the operation; `data.updated_at` is a
    // row snapshot that can be stale relative to the edit. The protocol
    // field wins; the row field is the legacy fallback.
    const incomingTimestampRaw =
      fallbackUpdatedAt !== undefined && Number.isFinite(fallbackUpdatedAt)
        ? Math.floor(fallbackUpdatedAt)
        : Number(data.updated_at) || Math.floor(Date.now() / 1000);

    // ✅ (F2 2026-09-22) part (أ): قصّ انحراف الساعة للأمام —
    // incoming = min(clientTs, serverReceiveTime + سماحية). طابع المستقبل
    // البعيد (ساعة أسرع) يُقص إلى سقف السماحية فلا يهيمن على تعارضات
    // كل النافذة اللاحقة.
    const serverNow = Math.floor(Date.now() / 1000);
    const incomingTimestamp = Math.min(
      incomingTimestampRaw,
      serverNow + Database.CLOCK_SKEW_ALLOWANCE_S
    );

    // LWW resolution (plan 2.4 + F2 part ب): wall-clock timestamps are not
    // monotonic across devices. Beyond the skew window the timestamp still
    // dominates (a genuinely old edit must not resurrect via version);
    // WITHIN the window the monotonic `version` decides — a slow-clock
    // device carrying a genuinely newer edit (higher version) wins instead
    // of being silently dropped, and the equal-timestamp tie-break below
    // is the zero-width case of the same rule.
    const incomingDelta = incomingTimestamp - existing.updated_at;
    const existingVersion = this.sanitizeVersion(existing.version);
    const timestampLoss =
      incomingDelta > 0
        ? false
        : incomingDelta === 0
          ? !this.incomingVersionWins(existingVersion, data.version)
          : -incomingDelta > Database.CLOCK_SKEW_ALLOWANCE_S ||
            !this.incomingVersionWins(existingVersion, data.version);

    return {
      conflict,
      timestampLoss,
      mergedVc: this.mergeVectorClocks(existing.vector_clock || '{}', vectorClock),
      newVersion: this.sanitizeVersion(existing.version) + 1,
    };
  }

  /**
   * ✅ P0 review (2026-09-24): UPDATE SET-clause builder extracted verbatim
   * from updateRecord (column whitelist + sync-field stamping) so the
   * legacy path and the atomic push executor produce identical rows.
   */
  private async buildUpdateStatement(
    table: string,
    _existing: SyncRecord,
    data: Record<string, unknown>,
    mergedVc: string,
    newVersion: number,
    deviceId: string,
    now: number
  ): Promise<{ cleanUpdate: Record<string, unknown>; setClauses: string; values: unknown[]; droppedFields: string[] }> {
    // Build UPDATE SET clause (mirrored aliases first — gaps #1/#24)
    const updateFields = this.mirrorAliasedFields(table, { ...data });
    updateFields.updated_at = now;
    // ✅ 0019 (gap #21): stamp last_modified with the same allocated
    // server timestamp — the client ingestor resolves LWW by it, and
    // an unstamped update could be skipped on other devices.
    updateFields.last_modified = now;
    updateFields.version = newVersion;
    updateFields.vector_clock = mergedVc;
    if (table === 'devices') {
      // ✅ 0019 (gap #16): device_id is this row's identity, not the
      // writer. Apply it only when the payload explicitly carries a
      // non-empty identity; otherwise keep the existing row's.
      if (
        typeof updateFields.device_id !== 'string' ||
        updateFields.device_id.length === 0
      ) {
        delete updateFields.device_id;
      }
    } else {
      updateFields.device_id = deviceId;
    }

    // Remove fields that shouldn't be updated
    delete updateFields.id;
    delete updateFields.local_uuid;
    delete updateFields.created_at;
    delete updateFields.server_id;
    // ✅ (بند 11) deleted_at ملك الخادم: الحذف يمر بعملية delete
    // المحسومة فقط، والإحياء يضيفه صراحة في عبارة الإحياء — تحديث
    // عادي يحمل deleted_at لا يحذف ولا يحيي متجاوزاً الحسم.
    delete updateFields.deleted_at;
    delete updateFields.deleted_at_iso;

    // ✅ SECURITY FIX: whitelist column names against the real table schema.
    // `data` keys were previously interpolated raw into the SET clause — a
    // malicious client could craft keys containing SQL (balancing '?'
    // placeholders and commenting out the trailing WHERE) to run arbitrary
    // UPDATE logic. Values stay bound; identifiers must come from
    // PRAGMA table_info only.
    const colMeta = await this.getTableColumnMeta(table);
    const cleanUpdate: Record<string, unknown> = {};
    // ✅ 0019 (gap #20): dropped fields are reported, never silent —
    // unknown columns and NOT NULL null-clears both land here.
    const droppedFields: string[] = [];
    for (const [key, value] of Object.entries(updateFields)) {
      if (value === undefined) continue;
      const meta = colMeta.get(key);
      if (!meta) {
        if (!WIRE_CONTROL_FIELDS.has(key)) droppedFields.push(key);
        continue;
      }
      // ✅ 0019 (gap #10): a present key with explicit null CLEARS the
      // column — except NOT NULL columns, where the clear is dropped
      // (existing value kept) instead of failing the whole op with an
      // unclassified constraint error retried to dead-letter. The
      // dropped clear is reported in dropped_fields (gap #20).
      if (value === null && meta.notnull === 1) {
        droppedFields.push(key);
        continue;
      }
      cleanUpdate[key] = value;
    }

    const setClauses = Object.keys(cleanUpdate)
      .map((col) => `${col} = ?`)
      .join(', ');
    const values = Object.keys(cleanUpdate).map((col) => cleanUpdate[col]);
    return { cleanUpdate, setClauses, values, droppedFields };
  }

  /**
   * ✅ P0 review (2026-09-24): INSERT row builder extracted verbatim from
   * createRecord (NOT NULL fill + column whitelist) — shared with the
   * atomic push executor so both paths produce identical rows.
   */
  private async prepareInsertRow(
    table: string,
    data: Record<string, unknown>,
    deviceId: string,
    serverUpdatedAt: number,
    clientVectorClock: string | undefined
  ): Promise<{ localUuid: string; cleanRecord: Record<string, unknown>; columns: string[]; values: unknown[]; droppedFields: string[] }> {
    const now = Math.floor(Date.now() / 1000);

    // Use local_uuid as the primary identifier — D1 tables use INTEGER autoIncrement for id
    const localUuid = (data.local_uuid as string) || crypto.randomUUID();

    // ✅ Respect the client's vector clock when it is a valid object;
    // otherwise seed a fresh clock for this device.
    const clientVc = this.parseVectorClock(clientVectorClock || '{}');
    const vectorClockJson =
      Object.keys(clientVc).length > 0
        ? JSON.stringify(clientVc)
        : JSON.stringify({ [deviceId]: 1 });

    const mirrored = this.mirrorAliasedFields(table, { ...data });
    const createdAtNum = Number(mirrored.created_at);

    const record: SyncRecord = {
      ...mirrored,
      local_uuid: localUuid,
      server_id: null,
      created_at:
        Number.isFinite(createdAtNum) && createdAtNum > 0
          ? Math.floor(createdAtNum)
          : now,
      updated_at: serverUpdatedAt,
      deleted_at:
        typeof mirrored.deleted_at === 'number'
          ? normalizeSoftDeleteStamp(mirrored.deleted_at) ?? serverUpdatedAt
          : null,
      version: this.incomingCreateVersion(mirrored),
      // ✅ 0019 (gap #16): devices identity exception — see createRecord.
      device_id:
        table === 'devices' &&
        typeof mirrored.device_id === 'string' &&
        mirrored.device_id.length > 0
          ? mirrored.device_id
          : deviceId,
      vector_clock: vectorClockJson,
      origin:
        table === 'booking_nights' &&
        typeof mirrored.origin === 'string' &&
        mirrored.origin.length > 0
          ? mirrored.origin
          : 'cloud',
    };

    // Remove 'id' — D1 INTEGER autoIncrement will generate it
    delete (record as Record<string, unknown>).id;

    // Fill NOT NULL fields with defaults if not provided
    if (!record.last_modified) (record as Record<string, unknown>).last_modified = now;
    if (!record.created_at_epoch) (record as Record<string, unknown>).created_at_epoch = 0;
    if (!record.last_modified_epoch) (record as Record<string, unknown>).last_modified_epoch = 0;

    const { cleanRecord, droppedFields } = await this.cleanInsertRecord(
      table,
      record as Record<string, unknown>
    );

    const columns = Object.keys(cleanRecord);
    const values = columns.map((col) => cleanRecord[col]);
    return { localUuid, cleanRecord, columns, values, droppedFields };
  }

  /**
   * ✅ P0 (2026-09-24): atomic push-operation executor.
   *
   * Fixes the check-then-act idempotency race in the old handlePush flow
   * (checkIdempotency → mutation → saveIdempotency were three independent
   * D1 round-trips: two devices racing the same idempotencyKey could both
   * pass the check and double-apply the mutation).
   *
   * Design (D1 has no interactive BEGIN/COMMIT across await points; the
   * atomic unit is db.batch() — "batched statements are SQL transactions;
   * if a statement fails the whole batch rolls back"):
   *
   *   1. PLAN  (read-only): resolve the record identity (local_uuid →
   *      server_id → legacy id), read the current row, run the SHARED
   *      vector-clock/LWW decision, and build every write statement.
   *   2. COMMIT (atomic db.batch):
   *        [0] claim  — plain INSERT INTO idempotency_log … (key = PK).
   *                     A duplicate key THROWS → whole batch rolls back
   *                     → the mutation can never run twice for one key.
   *                     The row already carries the final response JSON,
   *                     so commit == claim + mutation + saved response.
   *        [1..n] mutation — guarded INSERT / version-checked UPDATE
   *                     (AND version = expected AND deleted_at IS NULL) /
   *                     tombstone UPDATE, plus sync_log + sync_conflicts.
   *   3. REPLAY — on the UNIQUE violation, the stored response is returned
   *      (skipped: true) exactly like a retry after timeout/disconnect.
   *
   * Guarantees: same key ⇒ exactly-once effect; failed mutation ⇒ no
   * idempotency record (rolled back together); retry after timeout ⇒
   * previous response replayed; D1 stays the single source of truth —
   * SyncLockDO/Realtime are never consulted for correctness.
   */
  async executeOperationAtomically(
    op: PushOperation,
    deviceId: string,
    /** دور الدافع — يحكم تنقية record من الاعتمادات فقط؛
     *  بوابة الكيانات الحساسة في handlePush قبل الوصول هنا. */
    role?: string,
    opts?: {
      attempt?: number;
      /** حارس actor ذري (actor-access.ts): شرط SQL على app_users
       *  الحالي يُدمج في المطالبة، والطفرة مشروطة بالمطالبة. */
      actorGuard?: { sql: string; binds: unknown[] };
      /** بصمة العملية الأصلية كما يرسلها العميل. تحملها إعادة التوجيه
       *  الداخلية (update على صف غائب ← create) كي تُخزَّن بصمة الطلب
       *  نفسه لا بصمة الصيغة المحوّلة: إعادة محاولة العميل تحمل الطلب
       *  الأصلي، ومقارنتها ببصمة create كانت تُقصيها كمفتاح مُعاد
       *  استعماله لحمولة مختلفة (idempotency_key_payload_mismatch)
       *  فتُدفن العملية رغم أنها طُبِّقت. */
      fingerprint?: string;
    }
  ): Promise<
    | { kind: 'applied'; entityId: string; response: unknown }
    | { kind: 'replayed'; response: unknown }
    | { kind: 'noop'; entityId: string; note: string; response: unknown }
    | {
        kind: 'failed';
        error: string;
        /** ✅ 0019 (gap #9): explicit permanent-failure classification. */
        status?: 'duplicate' | 'conflict' | 'validation_error' | 'permission_revoked';
        constraint?: string;
      }
  > {
    const table = getTableName(op.entity);
    const now = Math.floor(Date.now() / 1000);
    const attempt = opts?.attempt ?? 0;
    // ✅ (بند 7) بصمة الحمولة الأصلية قبل أي تطبيع خادمي، وفحص مبكر:
    // إعادة تشغيل مطابقة تُرد فوراً (لا تخطيط ولا حرق sync_clock —
    // بند 9)، ومفتاح معاد استعماله لحمولة مختلفة يُرفض صراحة.
    // إعادة التوجيه الداخلية تمرّر بصمة الطلب الأصلي (انظر opts.fingerprint).
    const fingerprint = opts?.fingerprint ?? (await payloadFingerprint(op));
    const prior = await this.checkIdempotency(op.idempotencyKey);
    if (prior.exists) {
      const savedFp = (prior.response as { _idem_fp?: string } | null)?._idem_fp;
      if (savedFp && savedFp !== fingerprint) {
        return {
          kind: 'failed',
          status: 'conflict',
          constraint: 'idempotency_key_payload_mismatch',
          error:
            'idempotencyKey already used for a different payload — ' +
            'a new edit must carry a new idempotencyKey',
        };
      }
      const pendingResolved = await this.resolvePendingReplay(
        op,
        table,
        prior.response,
        fingerprint,
        deviceId,
        role
      );
      if (pendingResolved) return pendingResolved;
      return { kind: 'replayed', response: prior.response };
    }
    // ✅ (2026-12-24) مطالبة pending لفروع الطفرة المحروسة: المطالبة
    // تُكتب في الـbatch نفسه قبل معرفة نتيجة الطفرة (0 صف عند خسارة
    // سباق)، فحملها ردّ نجاح نهائياً كان يعني أن فشل تصحيحها بعد
    // الالتزام يجعل إعادة المحاولة بالمفتاح نفسه تردّ نجاحاً لم يحدث
    // فيحذف العميل صف outbox لم يصل D1. الآن تحمل _idem_state:'pending'
    // وبصمة الانتقال (version+updated_at اللذين تكتبهما الطفرة وحدها)،
    // ولا يخرج تأكيد نجاح إلا بعد التزام الـbatch وتثبيت الرد النهائي؛
    // وإعادة تشغيل pending تُحسم بفحص الصف نفسه (resolvePendingReplay).
    let pendingTransition: { version: number; updated_at: number } | null =
      null;
    const claim = (
      entityId: string,
      response: Record<string, unknown>,
      guard?: { sql: string; binds: unknown[] },
      pending?: { version: number; updated_at: number }
    ): D1PreparedStatement => {
      if (pending) pendingTransition = pending;
      // حارس actor يُدمج مع حارس الصف في المطالبة نفسها: سحب
      // الصلاحية/تعطيل الحساب/تقدم نسخته بين الفحص المسبق
      // والالتزام يجعل المطالبة 0 صف، والطفرة مشروطة بالمطالبة
      // أدناه فلا تُكتب — الحسم ذري لا فحص-ثم-فعل.
      const actorGuard = opts?.actorGuard;
      const mergedGuard =
        guard && actorGuard
          ? {
              sql: `(${guard.sql}) AND (${actorGuard.sql})`,
              binds: [...guard.binds, ...actorGuard.binds],
            }
          : (guard ?? actorGuard);
      if (actorGuard) claimActorGuarded = true;
      return this.claimStatement(
        op,
        entityId,
        {
          ...response,
          _idem_fp: fingerprint,
          ...(pending
            ? { _idem_state: 'pending', _idem_transition: pending }
            : {}),
        },
        mergedGuard
      );
    };
    // ✅ (بند 6) حارس انتقال للنتائج بلا كتابة: المطالبة نفسها مشروطة
    // ببقاء الصف كما خُطط له (version+updated_at+deleted_at) داخل
    // الـbatch الذري — تغيّر الصف بين التخطيط والالتزام يجعل
    // المطالبة 0 صف فيُعاد التخطيط على الحالة الجديدة بدل تثبيت
    // قرار قديم (duplicate/merged/superseded/deleted) بلا تحقق.
    const rowGuard = (row: SyncRecord): { sql: string; binds: unknown[] } => ({
      sql:
        `EXISTS (SELECT 1 FROM ${table} WHERE local_uuid = ? ` +
        'AND version = ? AND updated_at = ? AND deleted_at IS ?)',
      binds: [row.local_uuid, row.version, row.updated_at, row.deleted_at ?? null],
    });
    const absentGuard = (uuid: string): { sql: string; binds: unknown[] } => ({
      sql: `NOT EXISTS (SELECT 1 FROM ${table} WHERE local_uuid = ?)`,
      binds: [uuid],
    });
    let claimGuarded = false;
    let claimActorGuarded = false;
    // شرط وجود المطالبة للطفرات: بلا مطالبة (حارس actor/صف رفض)
    // لا طفرة — وإلا كُتبت الطفرة في الـbatch رغم فشل المطالبة.
    const claimExistsSql =
      'EXISTS (SELECT 1 FROM idempotency_log WHERE key = ?)';
    const mutationClaimGuard = (): string =>
      claimActorGuarded ? ` AND ${claimExistsSql}` : '';
    const mutationClaimBinds = (): unknown[] =>
      claimActorGuarded ? [op.idempotencyKey] : [];

    // ✅ اعتماد نسخة الخادم (2026-12-18، بند 2): كل نتيجة لم تُطبِّق
    // وارد الجهاز كما هو (superseded/merged/duplicate/deleted/
    // lost_race) تحمل الصف الفائز كاملاً في record ليتبنّاه
    // العميل فوراً — السحب التالي لا يصلحه (استبعاد جهازنا ومؤشر
    // تجاوز الطابع). الاعتمادات منقّاة بحسب دور الدافع كالسحب.
    const serverRecord = (
      row: Record<string, unknown>
    ): Record<string, unknown> => ({
      ...sanitizeRecordForRole(row, role),
      _entity: op.entity,
    });

    // Parity unification: normalise expense fields on the atomic push path
    // (the production code path used by handlePush) so `expense_kind`
    // derivation + `clear_employee_link` translation run for every push
    // op, not only the legacy `createRecord`/`updateRecord` paths.
    // Mirrors branch3 worker/src/database.ts createRecord L1042-1044 +
    // updateRecord L1224-1228 normalization. We operate on a local copy
    // so the caller's `op.data` reference is untouched. The `expense_kind`
    // preservation for `update` (use existing if incoming is null) happens
    // after the existing row is fetched, below.
    if (op.entity === 'expenses' && op.operation !== 'delete') {
      const normalized = this.normalizeExpenseFields({ ...op.data }, op.operation);
      if (op.operation === 'create') {
        normalized.expense_kind = expenseKind(op.data.expense_kind, op.data);
      }
      op = { ...op, data: normalized };
    }

    try {
      // ─── PLAN (read-only) ──────────────────────────────────
      // `local_uuid` is the only portable entity identity. Local integer
      // columns (`id`, `server_id`, `employee_id`, `expense_id`) must never
      // become a cross-device lookup key.
      const dataLocalUuid = typeof op.data.local_uuid === 'string' &&
          op.data.local_uuid.length > 0 &&
          op.data.local_uuid.trim() === op.data.local_uuid
        ? op.data.local_uuid
        : null;
      if (!dataLocalUuid) {
        return { kind: 'failed', error: 'Error: Record is missing a valid local_uuid' };
      }
      const identity = { where: 'local_uuid', bind: dataLocalUuid };

      // Pre-read the existing row for update/delete decisions.
      let existing: SyncRecord | null = null;
      if (op.operation !== 'create') {
        existing = await this.db
          .prepare(`SELECT * FROM ${table} WHERE ${identity.where} = ?`)
          .bind(identity.bind as string | number)
          .first<SyncRecord>();
      }

      // Parity unification: preserve `expense_kind` for `expenses` updates —
      // a missing/null kind on an old client must never erase an existing
      // kind (worker/test/expense-kind.test.ts "preserves installment after
      // a legacy client edits free text or omits/nulls kind"). The check
      // runs here, after `existing` is known, so we can fall back to its
      // kind when the incoming payload omits the field. Mirrors branch3
      // worker/src/database.ts updateRecord L1227.
      if (op.entity === 'expenses' && op.operation === 'update' && existing) {
        op = {
          ...op,
          data: {
            ...op.data,
            expense_kind: expenseKind(op.data.expense_kind ?? existing.expense_kind, existing),
          },
        };
      }

      // Op-level response payload (stored inside the claim row itself).
      let responsePayload: Record<string, unknown> = {};
      let statements: D1PreparedStatement[] = [];
      let entityId = '';

      // ✅ (2026-12-19 بند 5) إحياء/تطبيق إنشاء على صف قائم بالـUUID:
      // وارد أحدث (ساعة مهيمنة أو فوز حداثة/نسخة) يُطبَّق على القبر
      // فيحييه (deleted_at=NULL) أو على الحي فيحدّثه، بحارس ذري على
      // (version, deleted_at) المخططين — سباق متزامن يجعله 0 صف
      // فيتحول lost_race صريحاً كأي تحديث. الوارد القديم لا يحيي.
      const planApplyToExisting = async (
        row: SyncRecord,
        decision: ReturnType<Database['resolveLwwDecision']>
      ): Promise<void> => {
        const serverUpdatedAt = await this.allocateUpdatedAt();
        const build = await this.buildUpdateStatement(
          table, row, op.data, decision.mergedVc, decision.newVersion,
          deviceId, serverUpdatedAt
        );
        entityId = row.local_uuid;
        const revived = row.deleted_at != null;
        responsePayload = {
          entity: op.entity,
          entityId,
          operation: op.operation,
          ...(revived ? { status: 'revived', revived: true } : {}),
          ...(build.droppedFields.length > 0
            ? {
                dropped_fields: build.droppedFields,
                // ✅ (بند 13) الإسقاط يُعاد معه الصف كما خُزّن فعلاً.
                record: serverRecord({
                  ...(row as Record<string, unknown>),
                  ...build.cleanUpdate,
                  deleted_at: null,
                }),
              }
            : {}),
        };
        statements = [
          claim(entityId, responsePayload, undefined, {
            version: decision.newVersion,
            updated_at: serverUpdatedAt,
          }),
          this.db
            .prepare(
              `UPDATE ${table} SET ${build.setClauses}, deleted_at = NULL ` +
                'WHERE local_uuid = ? AND version = ? AND deleted_at IS ?' +
                mutationClaimGuard()
            )
            .bind(...build.values, entityId, row.version, row.deleted_at ?? null, ...mutationClaimBinds()),
          this.db
            .prepare(
              `INSERT INTO sync_log (entity, entity_id, operation, version, device_id, timestamp, payload)
               SELECT ?, ?, ?, ?, ?, ?, ?
               WHERE EXISTS (SELECT 1 FROM ${table} WHERE local_uuid = ? AND version = ? AND updated_at = ? AND deleted_at IS NULL)`
            )
            .bind(op.entity, entityId, revived ? 'revive' : 'update', decision.newVersion, deviceId, now, JSON.stringify(sanitizeAuditPayload(build.cleanUpdate)), entityId, decision.newVersion, serverUpdatedAt),
        ];
      };
      // قبر وارد عبر create/update (deleted_at رقمي في الحمولة):
      // لا يُبعث حياً أبداً. على قبر قائم تُرقّى وسمة cancelled-gap
      // بطابع جديد؛ وعلى حي يُدفن بحسم حداثة كالحذف الصريح.
      const incomingTombstone =
        op.operation !== 'delete' && typeof op.data.deleted_at === 'number';
      const gapOrigin =
        op.entity === 'booking_nights' &&
        op.data.origin === 'cancelled-gap';
      const planOriginUpgrade = async (row: SyncRecord): Promise<void> => {
        const decision = this.resolveLwwDecision(
          row, op.data, op.vectorClock, op.updatedAt
        );
        const newVersion = this.sanitizeVersion(row.version) + 1;
        const serverUpdatedAt = await this.allocateUpdatedAt();
        entityId = row.local_uuid;
        responsePayload = {
          entity: op.entity,
          entityId,
          operation: op.operation,
          status: 'deleted',
          deleted: true,
          record: serverRecord({
            ...(row as Record<string, unknown>),
            origin: 'cancelled-gap',
            version: newVersion,
            updated_at: serverUpdatedAt,
          }),
        };
        statements = [
          claim(entityId, responsePayload, undefined, {
            version: newVersion,
            updated_at: serverUpdatedAt,
          }),
          this.db
            .prepare(
              `UPDATE ${table} SET origin = 'cancelled-gap', updated_at = ?, last_modified = ?, version = ?, device_id = ?, vector_clock = ? WHERE local_uuid = ? AND version = ? AND deleted_at IS NOT NULL` +
                mutationClaimGuard()
            )
            .bind(serverUpdatedAt, serverUpdatedAt, newVersion, deviceId, decision.mergedVc, entityId, row.version, ...mutationClaimBinds()),
          this.db
            .prepare(
              `INSERT INTO sync_log (entity, entity_id, operation, version, device_id, timestamp, payload)
               SELECT ?, ?, 'delete', ?, ?, ?, NULL
               WHERE EXISTS (SELECT 1 FROM ${table} WHERE local_uuid = ? AND version = ? AND updated_at = ? AND deleted_at IS NOT NULL)`
            )
            .bind(op.entity, entityId, newVersion, deviceId, now, entityId, newVersion, serverUpdatedAt),
        ];
      };
      const planBuryExisting = async (
        row: SyncRecord,
        decision: ReturnType<Database['resolveLwwDecision']>
      ): Promise<void> => {
        const serverUpdatedAt = await this.allocateUpdatedAt();
        const build = await this.buildUpdateStatement(
          table, row, op.data, decision.mergedVc, decision.newVersion,
          deviceId, serverUpdatedAt
        );
        const stamp =
          normalizeSoftDeleteStamp(op.data.deleted_at) ?? serverUpdatedAt;
        entityId = row.local_uuid;
        responsePayload = {
          entity: op.entity,
          entityId,
          operation: op.operation,
          status: 'deleted',
          deleted: true,
          ...(build.droppedFields.length > 0
            ? { dropped_fields: build.droppedFields }
            : {}),
        };
        statements = [
          claim(entityId, responsePayload, undefined, {
            version: decision.newVersion,
            updated_at: serverUpdatedAt,
          }),
          this.db
            .prepare(
              `UPDATE ${table} SET ${build.setClauses}, deleted_at = ? ` +
                'WHERE local_uuid = ? AND version = ? AND deleted_at IS NULL' +
                mutationClaimGuard()
            )
            .bind(...build.values, stamp, entityId, row.version, ...mutationClaimBinds()),
          this.db
            .prepare(
              `INSERT INTO sync_log (entity, entity_id, operation, version, device_id, timestamp, payload)
               SELECT ?, ?, 'delete', ?, ?, ?, NULL
               WHERE EXISTS (SELECT 1 FROM ${table} WHERE local_uuid = ? AND version = ? AND updated_at = ? AND deleted_at IS NOT NULL)`
            )
            .bind(op.entity, entityId, decision.newVersion, deviceId, now, entityId, decision.newVersion, serverUpdatedAt),
        ];
      };
      const incomingWinsOver = (
        row: SyncRecord,
        decision: ReturnType<Database['resolveLwwDecision']>
      ): boolean =>
        decision.conflict === 'remote_newer' || !decision.timestampLoss;

      if (op.operation === 'create') {
        // Pre-check duplicate local_uuid (old INSERT OR IGNORE semantics:
        // a different key carrying an existing local_uuid is a silent skip).
        const dupLocalUuid = dataLocalUuid
          ? await this.db
              .prepare(`SELECT * FROM ${table} WHERE local_uuid = ?`)
              .bind(dataLocalUuid)
              .first<SyncRecord>()
          : null;
        if (dupLocalUuid) {
          entityId = dataLocalUuid!;
          const decision = this.resolveLwwDecision(
            dupLocalUuid, op.data, op.vectorClock, op.updatedAt
          );
          if (incomingTombstone && dupLocalUuid.deleted_at != null) {
            if (gapOrigin && dupLocalUuid.origin !== 'cancelled-gap') {
              await planOriginUpgrade(dupLocalUuid);
            } else {
              responsePayload = {
                entity: op.entity,
                entityId,
                operation: 'create',
                status: 'deleted',
                deleted: true,
                record: serverRecord(dupLocalUuid as Record<string, unknown>),
              };
              claimGuarded = true;
              statements = [claim(entityId, responsePayload, rowGuard(dupLocalUuid))];
            }
          } else if (incomingTombstone) {
            // قبر وارد على صف حي: دفن بحسم حداثة لا إحياء/تحديث حي.
            if (
              decision.conflict === 'remote_newer' ||
              !decision.timestampLoss
            ) {
              await planBuryExisting(dupLocalUuid, decision);
            } else {
              responsePayload = {
                entity: op.entity,
                entityId,
                operation: 'create',
                status: 'duplicate',
                record: serverRecord(dupLocalUuid as Record<string, unknown>),
              };
              claimGuarded = true;
              statements = [claim(entityId, responsePayload, rowGuard(dupLocalUuid))];
            }
          } else if (incomingWinsOver(dupLocalUuid, decision)) {
            // ✅ (بند 5) إنشاء أحدث على قبر/قائم: إحياء/تحديث آمن
            // بالـUUID بدل duplicate يجمّد التباعد للأبد.
            await planApplyToExisting(dupLocalUuid, decision);
          } else {
            // وارد قديم: duplicate صريح + الصف الفائز، بمطالبة
            // محروسة بحالة الصف (بند 6) وسجل عند رفض إحياء قبر.
            responsePayload = {
              entity: op.entity,
              entityId,
              operation: 'create',
              status: 'duplicate',
              record: serverRecord(dupLocalUuid as Record<string, unknown>),
            };
            claimGuarded = true;
            statements = [claim(entityId, responsePayload, rowGuard(dupLocalUuid))];
            if (dupLocalUuid.deleted_at != null) {
              statements.push(
                this.conflictStatement(
                  op.entity, entityId, dupLocalUuid, op.data,
                  dupLocalUuid.vector_clock ?? '{}', op.vectorClock,
                  'revive_rejected_stale', undefined,
                  { deviceId, claimKey: op.idempotencyKey }
                )
              );
            }
          }
        } else {
          const serverUpdatedAt = await this.allocateUpdatedAt();
          const row = await this.prepareInsertRow(table, op.data, deviceId, serverUpdatedAt, op.vectorClock);
          entityId = row.localUuid;
          responsePayload = {
            entity: op.entity,
            entityId,
            operation: 'create',
            // ✅ 0019 (gap #20): report dropped unknown fields.
            // ✅ (بند 13) مع الصف كما خُزّن فعلاً عند أي إسقاط.
            ...(row.droppedFields.length > 0
              ? {
                  dropped_fields: row.droppedFields,
                  record: serverRecord(row.cleanRecord),
                }
              : {}),
          };
          if (row.droppedFields.length > 0) {
            console.warn(
              `[SYNC/PUSH] dropped unknown fields on create ${table}: ${row.droppedFields.join(', ')}`
            );
          }
          // ✅ (بند 6) إنشاء محروس بالغياب داخل الـbatch: صف ظهر
          // بين التخطيط والالتزام يجعل المطالبة والإدراج 0 صف
          // فيُعاد التخطيط (duplicate/إحياء) بدل فشل UNIQUE.
          // المطالبة pending ببصمة الانتقال كبقية الطفرات: ردّ
          // نجاح نهائي قبل معرفة نتيجة الإدراج كان يمرّ عند غياب
          // meta.changes أو فشل التثبيت فيُؤكَّد إنشاء لم يحدث.
          claimGuarded = true;
          statements = [
            claim(entityId, responsePayload, absentGuard(entityId), {
              version: Number(row.cleanRecord.version ?? 1),
              updated_at: serverUpdatedAt,
            }),
            this.db
              .prepare(
                `INSERT INTO ${table} (${row.columns.join(', ')}) ` +
                  `SELECT ${row.columns.map(() => '?').join(', ')} ` +
                  `WHERE NOT EXISTS (SELECT 1 FROM ${table} WHERE local_uuid = ?)` +
                  mutationClaimGuard()
              )
              .bind(...row.values, entityId, ...mutationClaimBinds()),
            this.db
              .prepare(
                'INSERT INTO sync_log (entity, entity_id, operation, version, device_id, timestamp, payload) ' +
                  'SELECT ?, ?, ?, ?, ?, ?, ? ' +
                  `WHERE EXISTS (SELECT 1 FROM ${table} WHERE local_uuid = ? AND version = ? AND updated_at = ?)`
              )
              .bind(op.entity, entityId, 'create', Number(row.cleanRecord.version ?? 1), deviceId, now, JSON.stringify(sanitizeAuditPayload(row.cleanRecord)), entityId, Number(row.cleanRecord.version ?? 1), serverUpdatedAt),
          ];
        }
      } else if (op.operation === 'update') {
        if (!existing) {
          // Update of a missing local_uuid retains the established idempotent
          // create behavior, but it never falls back to a numeric identifier.
          // The stored idempotency fingerprint stays the one of the request
          // the client actually sent (the update), so a retry of that exact
          // request replays instead of failing with a payload mismatch.
          return this.executeOperationAtomically(
            { ...op, operation: 'create', data: { ...op.data, local_uuid: dataLocalUuid } },
            deviceId,
            role,
            { ...opts, fingerprint }
          );
        }

        // ✅ (بند 5) تحديث على قبر: الأحدث (مهيمن الساعة أو فائز
        // حداثة/نسخة) يُحيي الصف بالـUUID بحارس ذري؛ القديم يخسر
        // deleted صريحاً كما كان (F1) بمطالبة محروسة (بند 6).
        if (existing.deleted_at != null) {
          entityId = existing.local_uuid;
          const decision = this.resolveLwwDecision(
            existing, op.data, op.vectorClock, op.updatedAt
          );
          // تحديث متزامن لم يرَ الحذف لا يُحيي ولو طابعه أحدث
          // (عقد F1: الحذف يفوز) — الإحياء بالتحديث للمهيمن على
          // ساعة القبر وحده (رأى الحذف ثم أعاد الإنشاء)، والإنشاء
          // الصريح على قبر يكفيه فوز الحداثة أعلاه.
          if (incomingTombstone && gapOrigin && existing.origin !== 'cancelled-gap') {
            await planOriginUpgrade(existing);
          } else if (incomingTombstone) {
            responsePayload = {
              entity: op.entity,
              entityId,
              operation: 'update',
              status: 'deleted',
              deleted: true,
              record: serverRecord(existing as Record<string, unknown>),
            };
            claimGuarded = true;
            statements = [claim(entityId, responsePayload, rowGuard(existing))];
          } else if (decision.conflict === 'remote_newer') {
            await planApplyToExisting(existing, decision);
          } else {
            responsePayload = {
              entity: op.entity,
              entityId,
              operation: 'update',
              status: 'deleted',
              record: serverRecord(existing as Record<string, unknown>),
            };
            claimGuarded = true;
            statements = [
              claim(entityId, responsePayload, rowGuard(existing)),
              this.conflictStatement(
                op.entity, entityId, existing, op.data,
                existing.vector_clock ?? '{}', op.vectorClock,
                'edit_on_deleted', undefined,
                { deviceId, claimKey: op.idempotencyKey }
              ),
            ];
          }
        } else {
          const decision = this.resolveLwwDecision(existing, op.data, op.vectorClock, op.updatedAt);
          // ✅ الدمج الثلاثي: بحضور base صالحة لا يُرفض التحديث جملةً
          // بخسارة LWW ولا يُطبَّق جملةً بفوزه — يُدمج حقلاً بحقل.
          // تعديل جهاز على حقول لم يمسّها الخادم يُطبَّق ولو كان طابعه
          // أقدم، وحقول غيّرها الخادم وحده تبقى، والتصادم الحقيقي
          // وحده يُسجَّل ويُرجَع في merge_conflicts.
          // ✅ تحديث يحمل deleted_at هو حذف ناعم بآلية العميل
          // القائمة: يُحسم كحذف (حداثة/ساعة) ولا يمر من الدمج
          // متجاوزاً الحسم (بند 11) — الخاسر superseded والرابح
          // يختم القبر بقيمة العميل وجهازه وساعته المدمجة. القيمة
          // مطبَّعة بثوانٍ (normalizeSoftDeleteStamp)؛ وغير الصالحة
          // منها يُختم بها بوقت الخادم المخصَّص كالحذف الصريح.
          const softDeleteRequested = typeof op.data.deleted_at === 'number';
          const softDeleteStamp = softDeleteRequested
            ? normalizeSoftDeleteStamp(op.data.deleted_at)
            : null;
          const mergeBase = softDeleteRequested ? null : usableMergeBase(op.base);
          const merge = mergeBase
            ? planThreeWayMerge(existing, op.data, mergeBase, op.entity, deviceId)
            : null;
          // ✅ (بند 10) مساواة الساعات لا تعني حداثة: وارد قديم بساعة
          // مساوية كان يُطبَّق بلا حسم. الآن يخسر superseded كغيره،
          // والمهيمن وحده (remote_newer) يتجاوز خسارة الطابع.
          const rejectExisting =
            !merge && decision.timestampLoss &&
            decision.conflict !== 'remote_newer';
          if (rejectExisting) {
            // Server copy wins. ✅ بند 2: لم يعد نجاحاً صامتاً بلا
            // حالة — status:'superseded' صريحة + الصف الفائز كاملاً
            // ليتبنّاه العميل (السحب التالي يستبعد جهازنا والمؤشر
            // تجاوز الطابع، فبلا هذا يبقى التباعد بلا مسار إغلاق).
            // Concurrent loss is recorded as before.
            entityId = existing.local_uuid;
            responsePayload = {
              entity: op.entity,
              entityId,
              operation: 'update',
              status: 'superseded',
              record: serverRecord(existing as Record<string, unknown>),
            };
            claimGuarded = true;
            statements = [claim(entityId, responsePayload, rowGuard(existing))];
            if (decision.conflict === 'concurrent' || decision.conflict === 'equal') {
              statements.push(
                this.conflictStatement(
                  op.entity, entityId, existing, op.data,
                  existing.vector_clock ?? '{}', op.vectorClock,
                  decision.conflict === 'equal'
                    ? 'equal_clock_stale'
                    : 'last_write_wins',
                  undefined,
                  { deviceId, claimKey: op.idempotencyKey }
                )
              );
            }
          } else if (merge && merge.appliedFields.length === 0) {
            // دمج بلا أي حقل يُطبَّق: الجهاز لم يغيّر شيئاً جوهرياً لم
            // يغيّره الخادم، أو كل تغييراته صدمت تغييرات خادمية. لا
            // كتابة ولا رفع version/طابع (لا ضجيج سحب) — التعارض
            // الحقيقي وحده يُسجَّل ويُرجَع للعميل.
            entityId = existing.local_uuid;
            responsePayload = {
              entity: op.entity,
              entityId,
              operation: 'update',
              status: 'merged',
              // ✅ بند 2: بلا كتابة لا يتحرك الطابع فلا يصل الصف
              // بالسحب — يعود هنا ليتبنّى العميل قيم الخادم.
              record: serverRecord(existing as Record<string, unknown>),
              ...(merge.conflictFields.length > 0
                ? { merge_conflicts: merge.conflictFields }
                : {}),
            };
            claimGuarded = true;
            statements = [claim(entityId, responsePayload, rowGuard(existing))];
            if (merge.conflictFields.length > 0) {
              statements.push(
                this.conflictStatement(
                  op.entity, entityId, existing, op.data,
                  existing.vector_clock ?? '{}', op.vectorClock,
                  'three_way_merge', undefined,
                  { deviceId, claimKey: op.idempotencyKey }
                )
              );
            }
          } else {
            const serverUpdatedAt = await this.allocateUpdatedAt();
            const build = await this.buildUpdateStatement(
              table, existing, merge ? merge.data : op.data, decision.mergedVc, decision.newVersion, deviceId, serverUpdatedAt
            );
            entityId = existing.local_uuid;
            responsePayload = {
              entity: op.entity,
              entityId,
              operation: 'update',
              ...(softDeleteRequested
                ? { status: 'deleted', deleted: true }
                : {}),
              // ✅ 0019 (gap #20): report dropped fields (unknown
              // columns / NOT NULL null-clears).
              ...(build.droppedFields.length > 0
                ? { dropped_fields: build.droppedFields }
                : {}),
              // ✅ الدمج الثلاثي: حقول صدمت تغييراً خادمياً وبقيت
              // قيمتها الخادمية — تُرجَع صراحة لا تُطمس بصمت.
              ...(merge && merge.conflictFields.length > 0
                ? { merge_conflicts: merge.conflictFields }
                : {}),
              // ✅ بند 2: دمج جزئي (حقول خادمية محفوظة/متعارضة)
              // يعيد الصف بعد الدمج ليتبنّى العميل ما لم يُطبَّق
              // من واردِه — استبعاد الجهاز في السحب يمنع وصوله.
              // ✅ (بند 13) دمج جزئي أو إسقاط حقول: الصف بعد التطبيق
              // يعود ليتبنّى العميل ما لم يُطبَّق من وارده كما خُزّن.
              ...((merge &&
                (merge.conflictFields.length > 0 || merge.serverKeptFields.length > 0)) ||
              build.droppedFields.length > 0
                ? {
                    record: serverRecord({
                      ...(existing as Record<string, unknown>),
                      ...build.cleanUpdate,
                    }),
                  }
                : {}),
            };
            if (build.droppedFields.length > 0) {
              console.warn(
                `[SYNC/PUSH] dropped fields on update ${table}: ${build.droppedFields.join(', ')}`
              );
            }
            // ✅ Optimistic concurrency (user contract: "D1 transaction +
            // optimistic concurrency يجب أن يبقيا الحماية الأساسية"):
            // the UPDATE only fires when the row still carries the version
            // we decided against AND is still live. A racing writer between
            // plan and commit makes this a 0-row no-op (verified post-commit
            // via batch results → conflict recorded, current row returned).
            statements = [
              claim(entityId, responsePayload, undefined, {
                version: decision.newVersion,
                updated_at: serverUpdatedAt,
              }),
              this.db
                .prepare(
                  (softDeleteRequested
                    ? `UPDATE ${table} SET ${build.setClauses}, deleted_at = ? WHERE local_uuid = ? AND version = ? AND deleted_at IS NULL`
                    : `UPDATE ${table} SET ${build.setClauses} WHERE local_uuid = ? AND version = ? AND deleted_at IS NULL`) +
                    mutationClaimGuard()
                )
                // ✅ بند 1 (حرجة الغرف): الحارس يُربط بالنسخة الفعلية
                // المخزنة لا المطهَّرة — صف ملوث (version>1e6 كغرف
                // الإنتاج 1e12+n) كان يصيب 0 صف دائماً فيخسر كل
                // تحديث سباقاً وهمياً. الكتابة نفسها تحمل
                // sanitize+1 (decision.newVersion) فتُشفى النسخة.
                .bind(
                  ...build.values,
                  ...(softDeleteRequested
                    ? [softDeleteStamp ?? serverUpdatedAt]
                    : []),
                  entityId,
                  existing.version,
                  ...mutationClaimBinds()
                ),
              // ✅ حارس الانتقال (transition_id): version وحده لا يكفي —
              // الفائز المتزامن يرفعه إلى newVersion نفسها التي خطط لها
              // الخاسر، فيمرّ حارسه ويكتب sync_log ثانياً زائفاً.
              // serverUpdatedAt تخصيص ذرّي فريد لكل عملية وتكتبه الطفرة
              // في updated_at، فاشتراطه يجعل الأثر اللاحق للفائز وحده
              // داخل الـbatch غير المتفرع.
              this.db
                .prepare(
                  `INSERT INTO sync_log (entity, entity_id, operation, version, device_id, timestamp, payload)
                   SELECT ?, ?, ?, ?, ?, ?, ?
                   WHERE EXISTS (SELECT 1 FROM ${table} WHERE local_uuid = ? AND version = ? AND updated_at = ?)`
                )
                // الحذف الناعم يُسجَّل حذفاً في سجل المزامنة: كان يُسجَّل
                // 'update' فلا يميز سجلُّ القبر عن تعديل عادي.
                .bind(op.entity, entityId, softDeleteRequested ? 'delete' : 'update', decision.newVersion, deviceId, now, JSON.stringify(sanitizeAuditPayload(build.cleanUpdate)), entityId, decision.newVersion, serverUpdatedAt),
            ];
            if (merge) {
              // دمج منفصل الحقول ليس تعارضاً — لا تسجيل وهمي. التصادم
              // الحقيقي وحده يُسجَّل بحسمه الصريح، ومشروطاً بحارس
              // الانتقال: إن خسرت الطفرة سباقاً متزامناً لا يكتب الخاسر
              // تعارضاً داخل الـbatch، ويبقى lost_race وحده بعد الالتزام.
              if (merge.conflictFields.length > 0) {
                statements.push(
                  this.conflictStatement(op.entity, entityId, existing, op.data, existing.vector_clock ?? '{}', op.vectorClock, 'three_way_merge',
                    { table, version: decision.newVersion, updatedAt: serverUpdatedAt },
                    { deviceId })
                );
              }
            } else if (decision.conflict === 'concurrent') {
              statements.push(
                this.conflictStatement(op.entity, entityId, existing, op.data, existing.vector_clock ?? '{}', op.vectorClock, 'last_write_wins',
                  { table, version: decision.newVersion, updatedAt: serverUpdatedAt },
                  // جهاز الكاتب الخاسر يُنسب كسجله الشقيق three_way_merge —
                  // كان يُترك فارغاً فلا يعرف مراجع التعارض من أحدث.
                  { deviceId })
              );
            }
          }
        }
      } else {
        // ─── delete ───
        // قبر cancelled-gap موسوم: غياب الصف خادمياً لا يعني نجاحاً
        // بلا أثر — المستقبِل يحتاج القبر الموسوم نفسه ليستبعد يوم
        // الفجوة، فغيابه كان نجاحاً وهمياً يعيد فوترة اليوم.
        const gapTombstone =
          op.entity === 'booking_nights' &&
          op.data.origin === 'cancelled-gap';
        if (!existing && gapTombstone) {
          const serverUpdatedAt = await this.allocateUpdatedAt();
          const row = await this.prepareInsertRow(
            table,
            { ...op.data, deleted_at: serverUpdatedAt },
            deviceId,
            serverUpdatedAt,
            op.vectorClock
          );
          entityId = row.localUuid;
          responsePayload = {
            entity: op.entity,
            entityId,
            operation: 'delete',
            status: 'deleted',
            deleted: true,
            record: serverRecord(row.cleanRecord),
          };
          claimGuarded = true;
          statements = [
            claim(entityId, responsePayload, absentGuard(entityId), {
              version: Number(row.cleanRecord.version ?? 1),
              updated_at: serverUpdatedAt,
            }),
            this.db
              .prepare(
                `INSERT INTO ${table} (${row.columns.join(', ')}) ` +
                  `SELECT ${row.columns.map(() => '?').join(', ')} ` +
                  `WHERE NOT EXISTS (SELECT 1 FROM ${table} WHERE local_uuid = ?)` +
                  mutationClaimGuard()
              )
              .bind(...row.values, entityId, ...mutationClaimBinds()),
            this.db
              .prepare(
                'INSERT INTO sync_log (entity, entity_id, operation, version, device_id, timestamp, payload) ' +
                  'SELECT ?, ?, ?, ?, ?, ?, NULL ' +
                  `WHERE EXISTS (SELECT 1 FROM ${table} WHERE local_uuid = ? AND version = ? AND updated_at = ? AND deleted_at IS NOT NULL)`
              )
              .bind(op.entity, entityId, 'delete', Number(row.cleanRecord.version ?? 1), deviceId, now, entityId, Number(row.cleanRecord.version ?? 1), serverUpdatedAt),
          ];
        } else if (!existing) {
          // ✅ بند 6: حذف غائب/محذوف أصلاً نجاح deleted صريح —
          // الهدف (غياب الصف) متحقق، فلا lost_race ولا تعارض وهمي.
          // (الرد مسجل idempotency فتعيده إعادة المحاولة كما هو.)
          entityId = String(identity.bind);
          responsePayload = {
            entity: op.entity,
            entityId,
            operation: 'delete',
            status: 'deleted',
            deleted: true,
          };
          claimGuarded = true;
          statements = [claim(entityId, responsePayload, absentGuard(entityId))];
        } else if (
          existing.deleted_at != null &&
          gapTombstone &&
          existing.origin !== 'cancelled-gap'
        ) {
          // قبر قائم بلا وسم + حذف موسوم: ترقية الوسم بطابع جديد
          // حتى يصل المستقبِل — بلا ذلك يبقى يوم الفجوة قابلاً
          // لإعادة البناء عنده.
          entityId = existing.local_uuid;
          const newVersion = this.sanitizeVersion(existing.version) + 1;
          const serverUpdatedAt = await this.allocateUpdatedAt();
          const decision = this.resolveLwwDecision(
            existing, op.data, op.vectorClock, op.updatedAt
          );
          responsePayload = {
            entity: op.entity,
            entityId,
            operation: 'delete',
            status: 'deleted',
            deleted: true,
            record: serverRecord({
              ...(existing as Record<string, unknown>),
              origin: 'cancelled-gap',
              version: newVersion,
              updated_at: serverUpdatedAt,
            }),
          };
          statements = [
            claim(entityId, responsePayload, undefined, {
              version: newVersion,
              updated_at: serverUpdatedAt,
            }),
            this.db
              .prepare(
                `UPDATE ${table} SET origin = 'cancelled-gap', updated_at = ?, last_modified = ?, version = ?, device_id = ?, vector_clock = ? WHERE local_uuid = ? AND version = ? AND deleted_at IS NOT NULL` +
                  mutationClaimGuard()
              )
              .bind(serverUpdatedAt, serverUpdatedAt, newVersion, deviceId, decision.mergedVc, entityId, existing.version, ...mutationClaimBinds()),
            this.db
              .prepare(
                `INSERT INTO sync_log (entity, entity_id, operation, version, device_id, timestamp, payload)
                 SELECT ?, ?, ?, ?, ?, ?, NULL
                 WHERE EXISTS (SELECT 1 FROM ${table} WHERE local_uuid = ? AND version = ? AND updated_at = ? AND deleted_at IS NOT NULL)`
              )
              .bind(op.entity, entityId, 'delete', newVersion, deviceId, now, entityId, newVersion, serverUpdatedAt),
          ];
        } else if (existing.deleted_at != null) {
          // ✅ بند 6: قبر قائم — نجاح deleted صريح بلا رفع نسخة/
          // طابع وبلا سجل تعارض، والقبر يعود ليتبنّاه العميل.
          entityId = existing.local_uuid;
          responsePayload = {
            entity: op.entity,
            entityId,
            operation: 'delete',
            status: 'deleted',
            deleted: true,
            record: serverRecord(existing as Record<string, unknown>),
          };
          claimGuarded = true;
          statements = [claim(entityId, responsePayload, rowGuard(existing))];
        } else {
          entityId = existing.local_uuid;
          // ✅ بند 6: الحذف يُحسم بالحداثة كالتحديث تماماً (نفس
          // resolveLwwDecision: ساعة متجهة + طابع + كسر تعادل
          // بالنسخة داخل نافذة الانحراف). حذف قديم offline لا
          // يطمس تعديلاً أحدث لم يره الحاذف؛ يخسر superseded
          // صريحاً مع الصف الفائز وسجل delete_vs_update. حذف
          // متزامن رابح يُطبَّق ويُسجَّل كذلك — لا حذف صامت
          // لتعديل متزامن. الحذف المتسلسل النظيف (ساعة الحاذف
          // مهيمنة/مساوية) يُطبَّق كما كان بلا سجل.
          const decision = this.resolveLwwDecision(
            existing,
            op.data,
            op.vectorClock,
            op.updatedAt
          );
          // ✅ (بند 10) حذف بساعة مساوية وطابع قديم يخسر كذلك.
          const deleteLoses =
            decision.timestampLoss &&
            decision.conflict !== 'remote_newer';
          if (deleteLoses) {
            responsePayload = {
              entity: op.entity,
              entityId,
              operation: 'delete',
              status: 'superseded',
              deleted: false,
              record: serverRecord(existing as Record<string, unknown>),
            };
            claimGuarded = true;
            statements = [
              claim(entityId, responsePayload, rowGuard(existing)),
              this.conflictStatement(
                op.entity,
                entityId,
                existing,
                op.data,
                existing.vector_clock ?? '{}',
                op.vectorClock,
                'delete_vs_update',
                undefined,
                { deviceId, claimKey: op.idempotencyKey }
              ),
            ];
          } else {
            const newVersion = this.sanitizeVersion(existing.version) + 1;
            const serverUpdatedAt = await this.allocateUpdatedAt();
            responsePayload = {
              entity: op.entity,
              entityId,
              operation: 'delete',
              status: 'deleted',
              deleted: true,
            };
            // ✅ Optimistic guard: version-checked tombstone (idempotent for
            // replays — the claim row replays first anyway; the guard covers a
            // racing delete/update from a DIFFERENT key between plan & commit).
            // ✅ بند 1: الحارس بالنسخة الفعلية لا المطهَّرة (غرف
            // ملوثة 1e12 كانت تخسر كل حذف)، والكتابة sanitize+1.
            statements = [
              claim(entityId, responsePayload, undefined, {
                version: newVersion,
                updated_at: serverUpdatedAt,
              }),
              this.db
                .prepare(
                  // ✅ 0019 (gap #21): last_modified stamped on delete too.
                  // ✅ (بند 1) القبر يختم جهاز الحاذف وساعته المدمجة:
                  // بلا ذلك لا يتعلم آخر كاتب أن الحذف تجاوزه فتخسر
                  // إعادة إحيائه/تعديله حسم الساعة. devices استثناء
                  // هوية: device_id هوية الصف لا الكاتب.
                  (table === 'devices'
                    ? `UPDATE ${table} SET deleted_at = ?, updated_at = ?, last_modified = ?, version = ?, vector_clock = ? WHERE local_uuid = ? AND version = ? AND deleted_at IS NULL`
                    : gapTombstone
                      ? `UPDATE ${table} SET deleted_at = ?, updated_at = ?, last_modified = ?, version = ?, device_id = ?, vector_clock = ?, origin = 'cancelled-gap' WHERE local_uuid = ? AND version = ? AND deleted_at IS NULL`
                      : `UPDATE ${table} SET deleted_at = ?, updated_at = ?, last_modified = ?, version = ?, device_id = ?, vector_clock = ? WHERE local_uuid = ? AND version = ? AND deleted_at IS NULL`) +
                    mutationClaimGuard()
                )
                .bind(
                  ...(table === 'devices'
                    ? [serverUpdatedAt, serverUpdatedAt, serverUpdatedAt, newVersion, decision.mergedVc, entityId, existing.version]
                    : [serverUpdatedAt, serverUpdatedAt, serverUpdatedAt, newVersion, deviceId, decision.mergedVc, entityId, existing.version]),
                  ...mutationClaimBinds()
                ),
              this.db
                .prepare(
                  `INSERT INTO sync_log (entity, entity_id, operation, version, device_id, timestamp, payload)
                   SELECT ?, ?, ?, ?, ?, ?, NULL
                   WHERE EXISTS (SELECT 1 FROM ${table} WHERE local_uuid = ? AND version = ? AND updated_at = ? AND deleted_at IS NOT NULL)`
                )
                .bind(op.entity, entityId, 'delete', newVersion, deviceId, now, entityId, newVersion, serverUpdatedAt),
            ];
            if (decision.conflict === 'concurrent') {
              // حذف رابح على تعديل متزامن: يُسجَّل مشروطاً بحارس
              // الانتقال فلا يكتب خاسر سباقٍ متزامن سجلاً ثانياً.
              statements.push(
                this.conflictStatement(
                  op.entity,
                  entityId,
                  existing,
                  op.data,
                  existing.vector_clock ?? '{}',
                  op.vectorClock,
                  'delete_vs_update',
                  { table, version: newVersion, updatedAt: serverUpdatedAt },
                  { deviceId }
                )
              );
            }
          }
        }
      }

      // ─── COMMIT (atomic) ───────────────────────────────────
      const batchResults = await this.db.batch(statements);

      // غياب meta.changes للمطالبة نفسها نتيجة لا يمكن التحقق
      // منها (محروسة كانت أم لا): تأكيد النجاح تخمين. فشل صريح
      // تبقى معه المطالبة — إن كُتبت فعلاً — فتحسم إعادة المحاولة
      // بالمفتاح نفسه من حالتها، وإن لم تُكتب أعادت التخطيط.
      const claimChanges = (batchResults[0] as { meta?: { changes?: number } })
        ?.meta?.changes;
      if (typeof claimChanges !== 'number') {
        throw new Error(
          'D1 batch result missing meta.changes — claim outcome unverifiable'
        );
      }
      if (claimChanges === 0) {
        // مطالبة محروسة لم تُكتب: إما سباق التزم بالمفتاح نفسه
        // (تُعاد نتيجته)، أو سُحبت صلاحية actor لحظة الالتزام
        // (حارسه الذري رفض)، أو تغيّر الصف بين التخطيط والالتزام
        // فيُعاد التخطيط على الحالة الجديدة (مرتين كحد أقصى) بدل
        // تثبيت duplicate/merged/superseded/deleted قديم. الطفرة
        // مشروطة بالمطالبة فلا أثر كُتب في أيٍّ منها.
        const raced = await this.checkIdempotency(op.idempotencyKey);
        if (raced.exists) {
          return this.executeOperationAtomically(op, deviceId, role, opts);
        }
        if (claimActorGuarded && opts?.actorGuard) {
          const guardNow = await this.db
            .prepare(`SELECT (${opts.actorGuard.sql}) AS ok`)
            .bind(...opts.actorGuard.binds)
            .first<{ ok: number }>();
          if (!guardNow || Number(guardNow.ok) !== 1) {
            // سحبٌ لحظة الالتزام: رفض permission_revoked مع سجل
            // تدقيق — بلا مطالبة، فإعادة المنح تجعل إعادة
            // المحاولة بالمفتاح نفسه تنجح.
            try {
              await this.saveConflict(
                op.entity,
                entityId,
                { actor: op.actor ?? null, gate: 'commit_guard' },
                op.data,
                '{}',
                op.vectorClock,
                'permission_revoked',
                deviceId
              );
            } catch (auditErr) {
              console.error(
                `[SYNC/PUSH] permission_revoked audit failed (${op.idempotencyKey}):`,
                auditErr
              );
            }
            return {
              kind: 'failed',
              status: 'permission_revoked',
              error:
                'رُفضت العملية: سُحبت صلاحية حساب المستخدم الذي أنشأها ' +
                'أو عُطّل أو تغيّرت اعتماداته قبل التزامها — لم تُحفظ العملية',
            };
          }
        }
        if (attempt < 2) {
          return this.executeOperationAtomically(op, deviceId, role, {
            ...opts,
            attempt: attempt + 1,
          });
        }
        return {
          kind: 'failed',
          error: 'row changed repeatedly during push planning — retry',
        };
      }

      // تثبيت/تصحيح رد المطالبة مع أي أثر مصاحب في batch واحد:
      // فشل أيٍّ منهما يرمي فتبقى المطالبة pending وتحسم إعادة
      // المحاولة — لا رد نهائي بلا سجل تعارضه ولا سجل مكرر.
      const finalizeClaim = async (
        response: Record<string, unknown>,
        extra: D1PreparedStatement[] = []
      ): Promise<void> => {
        const results = await this.db.batch([
          this.db
            .prepare('UPDATE idempotency_log SET response = ? WHERE key = ?')
            .bind(JSON.stringify(response), op.idempotencyKey),
          ...extra,
        ]);
        const changes = (results[0] as { meta?: { changes?: number } })
          ?.meta?.changes;
        if (typeof changes !== 'number' || changes === 0) {
          throw new Error(
            'idempotency claim finalize unverifiable — outcome not confirmed'
          );
        }
      };

      // Optimistic-concurrency verification: a 0-row guarded mutation
      // means a racing writer won between plan and commit.
      const mutationResult = batchResults[1];
      const mutationChanges = (
        mutationResult as { meta?: { changes?: number } } | undefined
      )?.meta?.changes;
      // طفرة محروسة بلا meta.changes = نتيجة لا يمكن التحقق منها؛
      // تأكيد النجاح هنا تخمين. نرمي فيخرج فشل صريح وتبقى المطالبة
      // pending، فتحسم إعادة المحاولة بالمفتاح نفسه من الصف نفسه.
      if (pendingTransition && typeof mutationChanges !== 'number') {
        throw new Error(
          'D1 batch result missing meta.changes — mutation outcome unverifiable'
        );
      }
      if (pendingTransition && mutationChanges === 0) {
        const current = await this.db
          .prepare(`SELECT * FROM ${table} WHERE local_uuid = ?`)
          .bind(entityId)
          .first<SyncRecord>();
        // ✅ بند 6: حذف خسر سباقاً لفائزٍ حذفه أصلاً — الهدف متحقق،
        // فنجاح deleted صريح (يُصحَّح رد المطالبة) بلا تعارض وهمي.
        if (op.operation === 'delete' && current && current.deleted_at != null) {
          const deletedResponse = {
            entity: op.entity,
            entityId,
            operation: 'delete',
            status: 'deleted',
            deleted: true,
            record: serverRecord(current as Record<string, unknown>),
            _idem_fp: fingerprint,
          };
          await finalizeClaim(deletedResponse);
          return { kind: 'applied', entityId, response: deletedResponse };
        }
        // إنشاء خسر سباق الظهور: الصف قائم بكتابة غيرنا — duplicate
        // صريح مع الصف الفائز، لا نجاح إنشاء لم يحدث ولا lost_race.
        if (op.operation === 'create' && current) {
          const duplicateResponse = {
            entity: op.entity,
            entityId,
            operation: 'create',
            status: 'duplicate',
            record: serverRecord(current as Record<string, unknown>),
            _idem_fp: fingerprint,
          };
          await finalizeClaim(duplicateResponse);
          return { kind: 'applied', entityId, response: duplicateResponse };
        }
        // ✅ تصحيح صف المطالبة: الردّ المحفوظ يصبح lost_race
        // صريحاً — بلا dropped_fields/merge_conflicts/deleted لأن
        // الطفرة لم تُطبَّق أصلاً — وسجل التعارض معه في batch
        // واحد، ففشل السجل لا يترك رداً نهائياً بلا تدقيق ولا
        // تتكرر كتابته عند إعادة المحاولة (المطالبة pending).
        const lostRaceResponse = {
          entity: op.entity,
          entityId,
          operation: op.operation,
          status: 'lost_race',
          _idem_fp: fingerprint,
          ...(current
            ? { record: serverRecord(current as Record<string, unknown>) }
            : {}),
        };
        await finalizeClaim(lostRaceResponse, [
          this.conflictStatement(
            op.entity,
            entityId,
            existing ?? current,
            op.data,
            existing?.vector_clock ?? current?.vector_clock ?? '{}',
            op.vectorClock,
            'lost_race_optimistic_guard',
            undefined,
            { deviceId }
          ),
        ]);
        console.warn(`[SYNC/PUSH] ${op.entity}/${entityId} lost an optimistic-guard race — server row returned`);
        return { kind: 'noop', entityId, note: 'lost_race_optimistic_guard', response: lostRaceResponse };
      }

      // ✅ تثبيت الرد النهائي قبل تأكيد النجاح: فشل هذا التحديث يرمي
      // فيخرج فشل صريح (لا تأكيد)، وتبقى المطالبة pending فتحسمها
      // إعادة المحاولة ببصمة الانتقال — الطفرة ملتزمة في D1 أصلاً.
      if (pendingTransition) {
        await finalizeClaim({ ...responsePayload, _idem_fp: fingerprint });
      }
      return { kind: 'applied', entityId, response: responsePayload };
    } catch (err) {
      const msg = String(err);
      // Claim collision → the op already ran (timeout retry / concurrent
      // duplicate). Replay the stored response — exactly-once effect.
      if (/UNIQUE constraint failed[\s\S]*idempotency_log/.test(msg) || /PRIMARY KEY[\s\S]*idempotency_log/.test(msg)) {
        const saved = await this.checkIdempotency(op.idempotencyKey);
        if (saved.exists) {
          const savedFp = (saved.response as { _idem_fp?: string } | null)?._idem_fp;
          if (savedFp && savedFp !== fingerprint) {
            return {
              kind: 'failed',
              status: 'conflict',
              constraint: 'idempotency_key_payload_mismatch',
              error:
                'idempotencyKey already used for a different payload — ' +
                'a new edit must carry a new idempotencyKey',
            };
          }
          const pendingResolved = await this.resolvePendingReplay(
            op,
            table,
            saved.response,
            fingerprint,
            deviceId,
            role
          );
          if (pendingResolved) return pendingResolved;
          return { kind: 'replayed', response: saved.response };
        }
      }
      console.error(`[SYNC/PUSH] atomic op failed (${op.idempotencyKey}):`, msg.slice(0, 300));
      const classified = classifyPushError(msg);
      // ✅ (2026-12-23) الخام سُجّل أعلاه؛ العميل يأخذ status/constraint
      // ونصاً عاماً آمناً (publicPushErrorMessage) لا رسالة D1.
      return classified
        ? { kind: 'failed', error: publicPushErrorMessage(msg), status: classified.status, constraint: classified.constraint }
        : { kind: 'failed', error: publicPushErrorMessage(msg) };
    }
  }

  /**
   * ✅ (2026-12-24) حسم مطالبة pending عند إعادة التشغيل بالمفتاح نفسه.
   * المطالبة كُتبت مع الطفرة المحروسة في batch واحد قبل معرفة نتيجتها،
   * وتصحيحها/تثبيتها بعد الالتزام فشل أو انقطع الرد قبل وصوله.
   * الحسم من الصف نفسه لا من الرد المخطط:
   * - الصف يحمل بصمة الانتقال (version+updated_at الفريد) أو سجل
   *   sync_log المشروط بالانتقال نفسه قائم ⇒ الطفرة التزمت فعلاً
   *   ولو تجاوزها تعديل لاحق غيّر بصمة الصف ⇒ تأكيد النجاح
   *   المخطط مشروع (مطابقة البصمة وحدها كانت تردّ lost_race
   *   كاذباً لطفرة ملتزمة تجاوزها تعديل أحدث).
   * - غير ذلك ⇒ الطفرة لم تُطبَّق (خسارة سباق) ⇒ lost_race صريح
   *   مع الصف الفائز، أو deleted إن كان حذفاً والقبر قائماً، أو
   *   duplicate إن كان إنشاءً والصف ظهر بكتابة غيرنا — لا نجاح
   *   لم يحدث أبداً. التثبيت وسجل التعارض في batch واحد قبل
   *   التأكيد: فشلهما يرمي فتعيد المحاولة الحسم بلا سجل ضائع
   *   ولا مكرر.
   * يعيد null إن لم تكن المطالبة pending أصلاً.
   */
  private async resolvePendingReplay(
    op: PushOperation,
    table: string,
    savedResponse: unknown,
    fingerprint: string,
    deviceId: string,
    role?: string
  ): Promise<
    | { kind: 'replayed'; response: unknown }
    | null
  > {
    const saved = (savedResponse ?? {}) as Record<string, unknown>;
    if (saved._idem_state !== 'pending') return null;
    const transition = saved._idem_transition as
      | { version?: unknown; updated_at?: unknown }
      | undefined;
    const entityId = String(saved.entityId ?? '');
    const row = entityId
      ? await this.db
          .prepare(`SELECT * FROM ${table} WHERE local_uuid = ?`)
          .bind(entityId)
          .first<SyncRecord>()
      : null;
    const {
      _idem_state: _state,
      _idem_transition: _transition,
      ...planned
    } = saved;
    const transitionVersion = Number(transition?.version);
    const transitionUpdatedAt = Number(transition?.updated_at);
    const hasTransition =
      transition !== undefined &&
      Number.isInteger(transitionVersion) &&
      Number.isInteger(transitionUpdatedAt);
    let committed =
      row !== null &&
      hasTransition &&
      Number(row.version) === transitionVersion &&
      Number(row.updated_at) === transitionUpdatedAt;
    if (!committed && hasTransition && entityId) {
      // دليل الالتزام الباقي بعد تجاوز تعديل لاحق للصف: سجل
      // sync_log كُتب في الـbatch نفسه مشروطاً ببصمة الانتقال
      // (حمولته تحمل updated_at الفريد للطفرة؛ والحذف حمولته
      // فارغة ونسخته بصمته). فائز سباق بنفس النسخة سجلُّه يحمل
      // updated_at مختلفاً فلا يُحتسب دليلاً زائفاً.
      // الحدفان:
      //  • الفرع `(delete AND payload IS NULL)` دليل لحذفٍ نحن أصحابه
      //    فقط: تحديث خسر سباقاً أمام حذف مُلتزم بنفس النسخة كان يجد
      //    سجلَّ ذلك الحذف فيُقيَّم كأنه التزم، فيُردّ له نجاح مخطَّط
      //    والصف في D1 قبرٌ — يُردّ الآن lost_race كما وقع فعلاً.
      //  • updated_at يُطابق بفاصل نهاية (`,` أو `}`) فلا يطابق رقماً
      //    أطول يبدأ بنفس الأرقام (1700000001 مقابل 17000000010).
      const evidence = await this.db
        .prepare(
          'SELECT 1 AS ok FROM sync_log WHERE entity = ? AND entity_id = ? ' +
            'AND version = ? AND (payload LIKE ? OR payload LIKE ?' +
            " OR (operation = 'delete' AND payload IS NULL AND ? = 'delete')) LIMIT 1"
        )
        .bind(
          op.entity,
          entityId,
          transitionVersion,
          `%"updated_at":${transitionUpdatedAt},%`,
          `%"updated_at":${transitionUpdatedAt}}%`,
          op.operation
        )
        .first<{ ok: number }>();
      committed = evidence != null;
    }
    const serverRow = row
      ? {
          ...sanitizeRecordForRole(row as Record<string, unknown>, role),
          _entity: op.entity,
        }
      : null;
    let finalResponse: Record<string, unknown>;
    if (committed) {
      finalResponse = { ...planned, _idem_fp: fingerprint };
    } else if (op.operation === 'delete' && row && row.deleted_at != null) {
      finalResponse = {
        entity: op.entity,
        entityId,
        operation: 'delete',
        status: 'deleted',
        deleted: true,
        ...(serverRow ? { record: serverRow } : {}),
        _idem_fp: fingerprint,
      };
    } else if (op.operation === 'create' && row) {
      finalResponse = {
        entity: op.entity,
        entityId,
        operation: 'create',
        status: 'duplicate',
        ...(serverRow ? { record: serverRow } : {}),
        _idem_fp: fingerprint,
      };
    } else {
      finalResponse = {
        entity: op.entity,
        entityId,
        operation: op.operation,
        status: 'lost_race',
        ...(serverRow ? { record: serverRow } : {}),
        _idem_fp: fingerprint,
      };
    }
    // التثبيت وسجل تعارض lost_race في batch ذري واحد قبل
    // التأكيد: فشله يرمي فيخرج فشل صريح وتبقى المطالبة pending
    // فتحسم إعادة المحاولة من جديد — لا رد نهائي بسجل ضائع ولا
    // سجل مكرر مع كل إعادة تشغيل.
    const finalizeStatements: D1PreparedStatement[] = [
      this.db
        .prepare('UPDATE idempotency_log SET response = ? WHERE key = ?')
        .bind(JSON.stringify(finalResponse), op.idempotencyKey),
    ];
    if (!committed && finalResponse.status === 'lost_race') {
      finalizeStatements.push(
        this.conflictStatement(
          op.entity,
          entityId,
          row,
          op.data,
          row?.vector_clock ?? '{}',
          op.vectorClock,
          'lost_race_optimistic_guard',
          undefined,
          { deviceId }
        )
      );
    }
    const finalizeResults = await this.db.batch(finalizeStatements);
    const finalizeChanges = (
      finalizeResults[0] as { meta?: { changes?: number } }
    )?.meta?.changes;
    if (typeof finalizeChanges !== 'number' || finalizeChanges === 0) {
      throw new Error(
        'pending claim finalize unverifiable — outcome not confirmed'
      );
    }
    return { kind: 'replayed', response: finalResponse };
  }

  /** The claim row — plain INSERT so a duplicate key aborts the whole batch. */
  private claimStatement(
    op: PushOperation,
    entityId: string,
    response: unknown,
    guard?: { sql: string; binds: unknown[] }
  ): D1PreparedStatement {
    const binds: unknown[] = [
      op.idempotencyKey,
      op.entity,
      op.operation,
      entityId,
      Math.floor(Date.now() / 1000),
      JSON.stringify(response),
    ];
    if (guard) {
      // ✅ (بند 6) مطالبة مشروطة بحالة الصف المخططة — 0 صف عند
      // تغيّره، فيكتشف المنفّذ ذلك بعد الالتزام ويعيد التخطيط.
      return this.db
        .prepare(
          'INSERT INTO idempotency_log (key, entity, operation, entity_id, processed_at, response) ' +
            `SELECT ?, ?, ?, ?, ?, ? WHERE ${guard.sql}`
        )
        .bind(...binds, ...guard.binds);
    }
    return this.db
      .prepare(
        'INSERT INTO idempotency_log (key, entity, operation, entity_id, processed_at, response) VALUES (?, ?, ?, ?, ?, ?)'
      )
      .bind(...binds);
  }

  private conflictStatement(
    entity: string,
    entityId: string,
    localRecord: unknown,
    remoteData: unknown,
    localVc: string,
    remoteVc: string,
    resolution: string = 'last_write_wins',
    // ✅ حارس الانتقال: في مسار التطبيق (طفرة + آثار لاحقة داخل batch
    // واحد لا يتفرع) يُشترط أن يحمل الصف version وupdated_at اللذين
    // كتبتهما طفرة هذا الطلب نفسه، فلا يكتب الخاسر المتزامن سجلاً.
    // مسارات بلا طفرة (رفض LWW، دمج بلا كتابة، تعديل على محذوف) تبقى
    // بلا حارس لأن التعارض فيها هو الأثر المقصود نفسه.
    transitionGuard?: { table: string; version: number; updatedAt: number },
    opts?: { deviceId?: string; claimKey?: string }
  ): D1PreparedStatement {
    const now = Math.floor(Date.now() / 1000);
    const columns =
      'entity, entity_id, local_payload, remote_payload, local_vector_clock, remote_vector_clock, resolution, resolved_at, created_at, device_id';
    const values: unknown[] = [
      entity,
      entityId,
      JSON.stringify(sanitizeAuditPayload(localRecord)),
      JSON.stringify(sanitizeAuditPayload(remoteData)),
      localVc,
      remoteVc,
      resolution,
      now,
      now,
      // ✅ (بند 1) سجل التعارض يحمل جهاز الكاتب لا فراغاً.
      opts?.deviceId ?? '',
    ];
    if (transitionGuard) {
      return this.db
        .prepare(
          `INSERT INTO sync_conflicts (${columns})
           SELECT ?, ?, ?, ?, ?, ?, ?, ?, ?, ?
           WHERE EXISTS (SELECT 1 FROM ${transitionGuard.table} WHERE local_uuid = ? AND version = ? AND updated_at = ?)`
        )
        .bind(...values, entityId, transitionGuard.version, transitionGuard.updatedAt);
    }
    if (opts?.claimKey) {
      // ✅ (بند 6) أثر بلا كتابة مشروط بنجاح المطالبة المحروسة:
      // إن تغيّر الصف فلم تُكتب المطالبة، لا يُكتب تعارض لقرار قديم.
      return this.db
        .prepare(
          `INSERT INTO sync_conflicts (${columns})
           SELECT ?, ?, ?, ?, ?, ?, ?, ?, ?, ?
           WHERE EXISTS (SELECT 1 FROM idempotency_log WHERE key = ?)`
        )
        .bind(...values, opts.claimKey);
    }
    return this.db
      .prepare(
        `INSERT INTO sync_conflicts (${columns})
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`
      )
      .bind(...values);
  }

  // ─── Push: Delete guard — «الحذف يتيّم التاريخ المالي» ──────

  /**
   * ✅ (2026-09-21) حارس يتيم الموظفين — «لفصل موظف استخدم إنهاء
   * الخدمة من التطبيق (تغيّر الحالة فقط)؛ أما الحذف فيتيّم تاريخه
   * المالي على بقية الأجهزة».
   *
   * الجذر: tombstone الأب يُسلَّم للأجهزة الجديدة كصف no-op فلا
   * يُبنى لها ظل server_id المحلي — فتعلّق أبناؤه الأحياء إلى الأبد
   * (حذف ستة موظفين خادمياً في 2026-09 علّق 299 سحباً حياً، ومنها
   * الـ 100 المُبلَّغ عنها في sync:pull-apply).
   *
   * عقد الربط (✅ 0019 — توجيه المالك «لا اعتماد على id»):
   * - employee_uuid حصراً — dash-insensitive (الإنتاج يحوي الشكلين).
   * - أُزيل المسك الرقمي (employee_id/related_id = e.id) نهائياً:
   *   الرقم محلي على جهاز المصدر ومصادفته عبر الأجهزة قد تحجب حذف
   *   موظف آخر أو تُفلت تاريخاً حقيقياً. صفوف قديمة بلا employee_uuid
   *   لا تُحتسب هنا حتى تُردم/تُعاد كتابتها بالـUUID من العميل —
   *   هذا مقصود وموثّق، لا سقوط رقمي صامت.
   * - tombstones تُحتسب: التاريخ المحذوف ناعماً قابلٌ للإحياء (رفعنا
   *   حذف الستة في 2026-09-20 بلا أي فقد).
   *
   * @returns خريطة عدد السجلات المالية لكل جدول، أو null إن لم يوجد
   * الموظف أصلاً (حذفه حينها no-op — انظر deleteRecord).
   */
  async employeeFinancialHistoryCount(
    employeeUuid: string
  ): Promise<Record<string, number> | null> {
    // ✅ (مراجعة 2026-12-30) المطابقة بصيغتي الـUUID (بشرطات/بلا) بدل
    // REPLACE على العمود: الدالة على العمود تعطّل كل فهرس employee_uuid /
    // local_uuid فتمسح الجداول الخمسة كاملة عند كل حذف موظف.
    const dashed = String(employeeUuid);
    const dashless = dashed.replace(/-/g, '');
    const matches = (alias: string, column: string): string =>
      `(${alias}.${column} = ? OR ${alias}.${column} = ?)`;
    return await this.db
      .prepare(
        `SELECT
          (SELECT COUNT(*) FROM salary_withdrawals w WHERE
             w.employee_uuid IS NOT NULL AND ${matches('w', 'employee_uuid')}) AS withdrawals,
          (SELECT COUNT(*) FROM salary_cycles c WHERE
             c.employee_uuid IS NOT NULL AND ${matches('c', 'employee_uuid')}) AS cycles,
          (SELECT COUNT(*) FROM salary_payments p WHERE
             p.employee_uuid IS NOT NULL AND ${matches('p', 'employee_uuid')}) AS payments,
          (SELECT COUNT(*) FROM salary_carry_over_logs k WHERE
             k.employee_uuid IS NOT NULL AND ${matches('k', 'employee_uuid')}) AS carryovers,
          (SELECT COUNT(*) FROM expenses x WHERE
             x.employee_uuid IS NOT NULL AND ${matches('x', 'employee_uuid')}) AS expenses
        FROM employees e
        WHERE ${matches('e', 'local_uuid')}`
      )
      .bind(dashed, dashless, dashed, dashless, dashed, dashless, dashed, dashless, dashed, dashless, dashed, dashless)
      .first<Record<string, number>>();
  }

  // ─── Push: Delete (soft delete) ────────────────────────────

  async deleteRecord(
    entity: string,
    recordId: string,
    deviceId: string,
    vectorClock?: string
  ): Promise<{ deleted: boolean }> {
    const table = getTableName(entity);
    const existing = await this.db
      .prepare(`SELECT version, deleted_at, vector_clock FROM ${table} WHERE local_uuid = ?`)
      .bind(recordId)
      .first<{ version: number; deleted_at: number | null; vector_clock: string | null }>();

    if (!existing) {
      return { deleted: false };
    }
    if (existing.deleted_at != null) {
      return { deleted: true }; // قبر قائم — لا إعادة ختم
    }

    // ✅ Tombstones must be pullable too — allocate a unique updated_at so
    // the deletion surfaces exactly once in every client's delta stream.
    const now = await this.allocateUpdatedAt();
    const newVersion = this.sanitizeVersion(existing.version) + 1;
    // ✅ (بند 1) ختم جهاز الحاذف ودمج ساعته في القبر.
    const mergedVc = this.mergeVectorClocks(
      existing.vector_clock || '{}',
      vectorClock || '{}'
    );
    const res = await this.db
      .prepare(
        table === 'devices'
          ? `UPDATE ${table} SET deleted_at = ?, updated_at = ?, last_modified = ?, version = ?, vector_clock = ? WHERE local_uuid = ? AND version = ? AND deleted_at IS NULL`
          : `UPDATE ${table} SET deleted_at = ?, updated_at = ?, last_modified = ?, version = ?, device_id = ?, vector_clock = ? WHERE local_uuid = ? AND version = ? AND deleted_at IS NULL`
      )
      .bind(
        ...(table === 'devices'
          ? [now, now, now, newVersion, mergedVc, recordId, existing.version]
          : [now, now, now, newVersion, deviceId, mergedVc, recordId, existing.version])
      )
      .run();
    if ((res.meta.changes ?? 0) === 0) {
      const current = await this.db
        .prepare(`SELECT deleted_at FROM ${table} WHERE local_uuid = ?`)
        .bind(recordId)
        .first<{ deleted_at: number | null }>();
      return { deleted: current?.deleted_at != null };
    }

    await this.logSync(entity, recordId, 'delete', newVersion, deviceId, null);

    return { deleted: true };
  }

  // ─── Idempotency Check ─────────────────────────────────────

  async checkIdempotency(key: string): Promise<{ exists: boolean; response?: unknown }> {
    const result = await this.db
      .prepare('SELECT response FROM idempotency_log WHERE key = ?')
      .bind(key)
      .first<{ response: string }>();

    if (result) {
      return { exists: true, response: JSON.parse(result.response) };
    }
    return { exists: false };
  }

  async saveIdempotency(key: string, entity: string, operation: string, entityId: string, response: unknown): Promise<void> {
    const now = Math.floor(Date.now() / 1000);
    await this.db
      .prepare(
        'INSERT OR IGNORE INTO idempotency_log (key, entity, operation, entity_id, processed_at, response) VALUES (?, ?, ?, ?, ?, ?)'
      )
      .bind(key, entity, operation, entityId, now, JSON.stringify(response))
      .run();
  }

  // ─── Sync Log ──────────────────────────────────────────────

  async logSync(
    entity: string,
    entityId: string,
    operation: string,
    version: number,
    deviceId: string,
    payload: unknown
  ): Promise<void> {
    const now = Math.floor(Date.now() / 1000);
    await this.db
      .prepare(
        'INSERT INTO sync_log (entity, entity_id, operation, version, device_id, timestamp, payload) VALUES (?, ?, ?, ?, ?, ?, ?)'
      )
      .bind(entity, entityId, operation, version, deviceId, now, payload ? JSON.stringify(sanitizeAuditPayload(payload)) : null)
      .run();
  }

  // ─── Sync Log / Conflicts queries (typed, no private-field hacks) ─

  async getSyncLog(limit: number, offset: number): Promise<unknown[]> {
    // ✅ (fix W-min2) LIMIT سالب في SQLite = بلا حدّ — نقيّد إجبارياً [1, 500]
    const safeLimit = Math.max(1, Math.min(Math.floor(limit) || 50, 500));
    const result = await this.db
      .prepare('SELECT * FROM sync_log ORDER BY timestamp DESC, id DESC LIMIT ? OFFSET ?')
      .bind(safeLimit, offset)
      .all();
    return result.results;
  }

  async getConflicts(limit: number): Promise<unknown[]> {
    // ✅ (fix W-min2) نفس حارس LIMIT السالب
    const safeLimit = Math.max(1, Math.min(Math.floor(limit) || 50, 500));
    const result = await this.db
      .prepare('SELECT * FROM sync_conflicts ORDER BY created_at DESC, id DESC LIMIT ?')
      .bind(safeLimit)
      .all();
    return result.results;
  }

  // ─── Conflict Handling ─────────────────────────────────────

  private detectConflict(localVc: string, remoteVc: string): 'equal' | 'local_newer' | 'remote_newer' | 'concurrent' {
    const local = this.parseVectorClock(localVc);
    const remote = this.parseVectorClock(remoteVc);

    let localNewer = false;
    let remoteNewer = false;

    const allKeys = new Set([...Object.keys(local), ...Object.keys(remote)]);
    for (const key of allKeys) {
      const l = local[key] || 0;
      const r = remote[key] || 0;
      if (l > r) localNewer = true;
      if (r > l) remoteNewer = true;
    }

    if (localNewer && remoteNewer) return 'concurrent';
    if (localNewer) return 'local_newer';
    if (remoteNewer) return 'remote_newer';
    return 'equal';
  }

  private async saveConflict(
    entity: string,
    entityId: string,
    localRecord: unknown,
    remoteData: unknown,
    localVc: string,
    remoteVc: string,
    resolution: string = 'last_write_wins',
    deviceId: string = ''
  ): Promise<void> {
    const now = Math.floor(Date.now() / 1000);
    await this.db
      .prepare(
        `INSERT INTO sync_conflicts (entity, entity_id, local_payload, remote_payload, local_vector_clock, remote_vector_clock, resolution, resolved_at, created_at, device_id)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`
      )
      .bind(
        entity,
        entityId,
        JSON.stringify(sanitizeAuditPayload(localRecord)),
        JSON.stringify(sanitizeAuditPayload(remoteData)),
        localVc,
        remoteVc,
        resolution,
        now,
        now,
        deviceId
      )
      .run();
  }

  /**
   * Tie-breaker for equal `updated_at` (plan 2.4): the incoming edit wins
   * only with a strictly higher version. Absent/invalid version loses —
   * old clients without version semantics keep the previous behaviour
   * (server copy wins ties).
   */
  private incomingVersionWins(
    existingVersion: number,
    incomingVersion: unknown
  ): boolean {
    const v = Number(incomingVersion);
    return Number.isFinite(v) && v > existingVersion;
  }

  /**
   * ✅ (2026-09-17 مراجعة Delta Sync × Cloudflare بند #5،
   * DELTA_SYNC_CLOUDFLARE_REVIEW.md): سقف عقلاني لـ `version` قبل زيادته.
   *
   * فحص حي على قاعدة الإنتاج كشف أن 100% من صفوف جدول `rooms` (20/20) —
   * وصفوفاً متفرقة في `payments`/`bookings` — تحمل قيم `version` اصطناعية
   * مستديرة تماماً (9999, 10000, 1,000,000,000+n)، بينما `createRecord`/
   * `updateRecord` في هذا الملف يفرضان `version` الخادم دائماً (السطر يُكتب
   * بعد `...data spread` فيتجاوز أي قيمة عميل) — أي أن الحقن الفعلي جاء من
   * مسار مختلف تماماً: `handleMigrate` (sync.ts) ينفّذ عبارات `INSERT`
   * الخام من العميل حرفياً (سرعة الترحيل الأولي) بلا أي تحقق من قيم
   * الأعمدة، بما فيها `version`.
   *
   * `version` هو كاسر التعادل الوحيد في `detectConflict`/`incomingVersionWins`
   * عند تساوي `updated_at` — قيمة ملوَّثة تبقى صحيحة حسابياً (ضمن
   * Number.MAX_SAFE_INTEGER) لكنها تُفسد قراءة "عدد التعديلات الحقيقي"
   * للأبد إن استمر البناء عليها بلا نهاية. هذا الحارس يلتقط أي صف ملوَّث
   * تلقائياً عند أول تعديل شرعي لاحق عبر `/api/sync/push` (المسار الوحيد
   * الذي يستدعي updateRecord/deleteRecord) ويعيد تعيين النسخة لبداية سليمة
   * — تعافٍ تدريجي بلا أي لمسة SQL يدوية على بيانات الإنتاج الحالية.
   *
   * ملاحظة نطاق: العتبة عمداً أعلى بكثير من أعلى `version` شرعي رُصد فعلياً
   * (128 لحجز) لتكون حاسمة فقط مع فساد لا لبس فيه (rooms: 1,000,077 —
   * 1,000,000,000,070). القيم الحدّية الأصغر المرصودة (9999 في 12 دفعة،
   * 10000 في حجز واحد) تبقى دون هذه العتبة عمداً — ليست خطيرة حسابياً
   * ويُفضَّل عدم المخاطرة بلمس أي `version` قد يكون شرعياً ضمن نطاق غامض.
   */
  private static readonly MAX_SANE_VERSION = 1_000_000;

  private sanitizeVersion(v: number): number {
    // ✅ (2026-12-19) التلوث لا يُصفَّر إلى 1: كان يخسر كاسر التعادل
    // أمام أي وارد قديم بنسخة 2+ داخل نافذة الانحراف فيطمس الصف.
    // يُثبَّت عند السقف فيبقى رابحاً للتعادل، والكتابة التالية
    // MAX+1 (هضبة ثابتة للصفوف الملوثة سابقاً، لا تراجع أبداً).
    if (!Number.isFinite(v) || v < 1) return 1;
    return Math.min(Math.floor(v), Database.MAX_SANE_VERSION);
  }

  /** نسخة إنشاء واردة محفوظة بسقف العقل — لا فرض 1 يخسر التعادل. */
  private incomingCreateVersion(data: Record<string, unknown>): number {
    const v = Number(data.version);
    return Number.isFinite(v) && v >= 1 ? this.sanitizeVersion(v) : 1;
  }

  /**
   * ✅ (ملحق مراجعة 2026-09-17 — تمريرة ما بعد الترحيل الخام):
   * `handleMigrate` كان ينفّذ `INSERT OR REPLACE` (مرفوض منذ
   * 2026-12-19؛ الباقي INSERT [OR IGNORE]) بقيم أعمدة العميل حرفياً،
   * بما فيها `version` — محصّنٌ من التطهير الذاتي الذي يفعله
   * `updateRecord`/`deleteRecord` عبر `sanitizeVersion()` (الحقن الأصلي
   * لجدول `rooms` جاء من هنا: 1e12+n، ودليل حي 2026-09-17 01:27 UTC
   * أعاد حقن `version=9999` في 12 دفعة بلا أي أثر في `sync_log`).
   * هذه التمريرة تُطبِّق نفس عتبة `MAX_SANE_VERSION` بعد كل دفعة
   * ترحيل ناجحة (تحديث واحد لكل جدول ملموس) كي لا يعاد تلويث الصفوف
   * التي صُحِّحت يدوياً. القيم دون العتبة (9999/10000) تبقى كما هي —
   * نفس سياسة `sanitizeVersion` المتعمَّدة.
   */
  async sanitizeMigrateVersions(tables: string[]): Promise<number> {
    let sanitized = 0;
    for (const table of tables) {
      // Defense-in-depth: never interpolate an unvalidated name into SQL.
      if (!SYNC_ENTITY_TABLES.includes(table)) continue;
      const res = await this.db
        .prepare(`UPDATE ${table} SET version = ? WHERE version > ?`)
        .bind(Database.MAX_SANE_VERSION, Database.MAX_SANE_VERSION)
        .run();
      sanitized += res.meta.changes ?? 0;
    }
    return sanitized;
  }

  private parseVectorClock(vc: string): Record<string, number> {
    try {
      const parsed: unknown = JSON.parse(vc);
      if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
        return {};
      }
      const out: Record<string, number> = {};
      for (const [key, value] of Object.entries(parsed as Record<string, unknown>)) {
        // ✅ تحقق أنواع صارم: عدّاد ساعة متجهة عدد صحيح غير سالب
        // فقط — نص/سالب/كسري/ضخم يُسقط المدخل لا يُحوَّل بصمت.
        if (
          key.length > 0 && key.length <= 128 &&
          typeof value === 'number' && Number.isInteger(value) &&
          value >= 0 && value <= 1_000_000_000
        ) {
          out[key] = value;
        }
      }
      return out;
    } catch {
      return {};
    }
  }

  private mergeVectorClocks(local: string, remote: string): string {
    const l = this.parseVectorClock(local);
    const r = this.parseVectorClock(remote);
    const merged: Record<string, number> = { ...l };
    for (const [key, val] of Object.entries(r)) {
      merged[key] = Math.max(merged[key] || 0, val);
    }
    return JSON.stringify(merged);
  }

  /**
   * ✅ (2026-12-19) إعادة حساب كاش مدفوعات الحجوزات النشطة — أداة
   * آمنة لا تُنفَّذ على إنتاج إلا بقرار صريح: dry-run افتراضي يعيد
   * الفروق فقط، والتطبيق يشترط confirm ويكتب total_paid_cached
   * وحده (لا يخترع دلالة remaining/is_fully_paid) بحارس version
   * وطابع مشترك واحد فتصل كل الأجهزة بالدلتا. المحسوب: مسند
   * counted-payment.ts الموحّد (أي علامة إبطال/معلّقة/رد مغادرة
   * لحجز نشط تُستبعد) مرتبطة بالـUUID حصراً (booking_uuid_cache)
   * وبريال كامل. لا اعتماد على id رقمي إطلاقاً.
   */
  async recomputeActiveBookingPaidCache(opts?: {
    apply?: boolean;
    limit?: number;
  }): Promise<{
    dryRun: boolean;
    scanned: number;
    mismatched: number;
    updated: number;
    diffs: Array<{
      local_uuid: string;
      room_number: string;
      status: string;
      cached: number;
      computed: number;
      payments: number;
    }>;
  }> {
    const limit = Math.max(1, Math.min(opts?.limit ?? 500, 2000));
    const rows = await this.db
      .prepare(
        `SELECT b.local_uuid, b.room_number, b.status, b.version,
                COALESCE(b.total_paid_cached, 0) AS cached,
                COALESCE(SUM(CASE WHEN p.local_uuid IS NOT NULL
                  THEN ROUND(p.amount) ELSE 0 END), 0) AS computed,
                COUNT(p.local_uuid) AS payments
         FROM bookings b
         LEFT JOIN payments p
           ON LOWER(REPLACE(p.booking_uuid_cache, '-', '')) = LOWER(REPLACE(b.local_uuid, '-', ''))
          AND ${countedPaymentExpr('p')}
         WHERE b.deleted_at IS NULL
           AND LOWER(COALESCE(b.status, '')) NOT IN
             ('checked_out', 'checkout', 'cancelled', 'canceled', 'completed')
         GROUP BY b.local_uuid
         ORDER BY b.room_number
         LIMIT ?`
      )
      .bind(limit)
      .all<{
        local_uuid: string;
        room_number: string;
        status: string;
        version: number;
        cached: number;
        computed: number;
        payments: number;
      }>();
    const diffs = rows.results
      .filter((r) => Math.round(Number(r.cached)) !== Math.round(Number(r.computed)))
      .map((r) => ({
        local_uuid: r.local_uuid,
        room_number: r.room_number,
        status: r.status,
        cached: Math.round(Number(r.cached)),
        computed: Math.round(Number(r.computed)),
        payments: Number(r.payments),
      }));
    let updated = 0;
    if (opts?.apply && diffs.length > 0) {
      const ts = await this.allocateUpdatedAt();
      const byUuid = new Map(rows.results.map((r) => [r.local_uuid, r]));
      const statements = diffs.map((d) =>
        this.db
          .prepare(
            `UPDATE bookings
             SET total_paid_cached = ?, updated_at = ?, last_modified = ?,
                 version = ?, device_id = 'server-recompute'
             WHERE local_uuid = ? AND version = ? AND deleted_at IS NULL`
          )
          .bind(
            d.computed, ts, ts,
            this.sanitizeVersion(Number(byUuid.get(d.local_uuid)?.version ?? 1)) + 1,
            d.local_uuid,
            byUuid.get(d.local_uuid)?.version
          )
      );
      for (let i = 0; i < statements.length; i += 50) {
        const results = await this.db.batch(statements.slice(i, i + 50));
        updated += results.reduce(
          (sum, r) => sum + ((r as { meta?: { changes?: number } }).meta?.changes ?? 0),
          0
        );
      }
    }
    return {
      dryRun: !opts?.apply,
      scanned: rows.results.length,
      mismatched: diffs.length,
      updated,
      diffs,
    };
  }

  // ─── User Auth ─────────────────────────────────────────────

  async getUser(username: string): Promise<{ id: string; password_hash: string; role: string } | null> {
    return this.db
      .prepare('SELECT id, password_hash, role FROM users WHERE username = ? AND deleted_at IS NULL')
      .bind(username)
      .first<{ id: string; password_hash: string; role: string }>();
  }

  async countActiveUsers(): Promise<number> {
    const row = await this.db
      .prepare('SELECT COUNT(*) AS count FROM users WHERE deleted_at IS NULL')
      .first<{ count: number | string }>();
    return Number(row?.count ?? 0);
  }

  async createUser(username: string, passwordHash: string, role: string): Promise<string> {
    const id = crypto.randomUUID();
    const now = Math.floor(Date.now() / 1000);
    await this.db
      .prepare('INSERT INTO users (id, username, password_hash, role, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?)')
      .bind(id, username, passwordHash, role, now, now)
      .run();
    return id;
  }

  // ─── Device Management (for FCM) ────────────────────────────

  async registerDevice(
    deviceId: string,
    fcmToken: string | null,
    deviceName?: string,
    platform?: string,
    localUuid?: string
  ): Promise<void> {
    // ✅ (بند 9) devices خارج السحب بقرار المالك، فلا حاجة لحرق ثانية
    // sync_clock في كل تسجيل/نبضة حضور — طابع جداري يكفي سجل الجهاز
    // ولا يمس مؤشر سحب أي كيان.
    const now = Math.floor(Date.now() / 1000);
    // Ensure devices table exists (shape matches schema.sql / 0004 —
    // sync-entity shape with SyncFields mirror; device_id is BOTH the
    // device identity and the SyncFields writer column, unified).
    await this.db.prepare(
      `CREATE TABLE IF NOT EXISTS devices (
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
      )`
    ).run();

    // Upsert by device_id; local_uuid anchors the sync protocol so REST
    // registration and outbox pushes converge on a single row.
    await this.db.prepare(
      `INSERT INTO devices (local_uuid, device_id, fcm_token, status,
         device_name, platform, last_active, created_at, updated_at,
         last_modified, last_modified_epoch, origin)
       VALUES (?, ?, ?, 'active', ?, ?, ?, ?, ?, ?, ?, 'local')
       ON CONFLICT(device_id) DO UPDATE SET
         fcm_token = COALESCE(excluded.fcm_token, devices.fcm_token),
         status = 'active',
         device_name = COALESCE(excluded.device_name, devices.device_name),
         platform = COALESCE(excluded.platform, devices.platform),
         last_active = excluded.last_active,
         updated_at = excluded.updated_at,
         last_modified = excluded.last_modified,
         last_modified_epoch = excluded.last_modified_epoch`
    ).bind(
      localUuid || deviceId,
      deviceId,
      fcmToken,
      // ⚠️ device_name is NOT NULL DEFAULT '' — an explicit NULL bind
      // bypasses the column DEFAULT (SQLite semantics) and fails the
      // constraint (caught by auth.test.ts device-B with no name).
      deviceName || '',
      platform || null,
      now,
      now,
      now,
      now,
      now
    ).run();
  }

  async getDeviceTokens(excludeDeviceId?: string): Promise<string[]> {
    const stmt = excludeDeviceId
      ? this.db.prepare('SELECT fcm_token FROM devices WHERE status = ? AND fcm_token IS NOT NULL AND fcm_token != ? AND device_id != ?')
      : this.db.prepare('SELECT fcm_token FROM devices WHERE status = ? AND fcm_token IS NOT NULL');

    const result = excludeDeviceId
      ? await stmt.bind('active', '', excludeDeviceId).all()
      : await stmt.bind('active').all();

    return result.results
      .map((r) => (r as { fcm_token?: string }).fcm_token)
      .filter((t): t is string => !!t && t.length > 0);
  }

  async setDeviceFcmToken(deviceId: string, fcmToken: string): Promise<void> {
    // ✅ (بند 9) كتسجيل الجهاز: لا حرق لثانية sync_clock (لا سحب).
    const now = Math.floor(Date.now() / 1000);
    await this.db.prepare(
      `UPDATE devices SET fcm_token = ?, updated_at = ?, last_modified = ?, last_modified_epoch = ? WHERE device_id = ?`
    ).bind(fcmToken, now, now, now, deviceId).run();
  }
}
