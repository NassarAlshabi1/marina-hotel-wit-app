// ═══════════════════════════════════════════════════════════════
//  sync.ts — Sync Pull/Push Handlers
//  Delta sync + idempotent push + conflict resolution (LWW + VC)
// ═══════════════════════════════════════════════════════════════

import { EXPENSE_KINDS } from './expense-kind';
import type { Database, PushOperation, SyncRecord } from './database';
import { classifyPushError, getTableName, isValidEntity, publicPushErrorMessage, SYNC_ENTITY_TABLES, validatePushNightsAndDates } from './database';
import type { AuthContext } from './auth';
import type { RealtimeMessage } from './sync-lock';
import {
  canPullEntity,
  canPushEntity,
  canUsePrivilegedEndpoint,
  isPrivilegedRole,
  isTestDeviceIdentity,
  sanitizeAuditPayload,
} from './access';
import {
  actorGatesForOperation,
  buildActorCommitGuard,
  evaluateActorAccess,
  validateActorShape,
  type ActorAccountRow,
} from './actor-access';
import { validatePushSemantics } from './push-semantics';

/**
 * Best-effort realtime change notifier (plan phase 3): after a successful
 * push the worker notifies the SyncLockDO WebSocket hub so OTHER devices
 * trigger an immediate delta pull instead of waiting for auto-sync.
 * Implementation lives in index.ts (it owns the DO namespace binding);
 * sync.ts stays decoupled from bindings.
 */
export type RealtimeBroadcast = (msg: RealtimeMessage) => Promise<void>;

// ─── Validation ───────────────────────────────────────────────

const MAX_BATCH_SIZE = 100;

/** كيانات لها بوابة actor — وحدها تُقرأ حالتها في D1 قبل التنفيذ. */
const ACTOR_GATE_ENTITIES: ReadonlySet<string> = new Set([
  'booking_price_adjustments',
  'price_adjustments',
  'payment_voids',
  'salary_withdrawals',
  'expenses',
  'payments',
  'debts',
  'booking_notes',
  'shift_notes',
  'bookings',
  // 2027-01-02: أسعار الغرف والرواتب صارت مُبوَّبة فتُقرأ حالتها المخزنة.
  'rooms', 'employees',
]);
const MAX_PAYLOAD_SIZE = 5 * 1024 * 1024; // 5MB

// ✅ (2026-09-09) سقف صفحة السحب مستقل عن الرفع — طلب المستخدم
// «تسريع السحب الكامل عند أول تثبيت»: 7,300 صف ≈ 15 طلباً بدل 73
// (العميل يطلب 400/صفحة للسحب الكامل و100 للدلتا). الرفع يبقى 100
// عملية/دفعة لأن كل عملية تتكلف كتابات D1 متعددة.
const MAX_PULL_BATCH_SIZE = 500;

/**
 * Device attribution for pushed rows (fix discovered by test): the op
 * carries the device that produced it (cloudflare_sync_manager sends
 * `deviceId` per operation), while the JWT device_id is whatever was
 * present at LOGIN time — often empty for bootstrap-registered users.
 * The op value wins; the JWT value is the fallback.
 *
 * ✅ مراجعة 2026-09-09 #18: كلا المصدرين قد يكونان فارغين (توكن بلا
 * device_id claim وop بلا deviceId) — عندها كان الصف يُختم '' والبث
 * الواقعي يُرسل deviceId:'' فلا يستطيع أي عميل تمييز الصدى الذاتي
 * (فلتر msg.deviceId == _currentDeviceId) ويعيد السحب هدراً. نضمن
 * الآن أصلاً غير فارغ دائماً — الصفوف ذات الأصل المجهول تُختم
 * 'unknown-origin' ولا تُبث أصلاً بهوية فارغة.
 */
function opDeviceId(op: PushOperation, ctx: AuthContext): string {
  if (typeof op.deviceId === 'string' && op.deviceId.length > 0) return op.deviceId;
  if (typeof ctx.deviceId === 'string' && ctx.deviceId.length > 0) return ctx.deviceId;
  return 'unknown-origin';
}

// ✅ P1 (2026-09-24) حدود الحقول القادمة من العميل — تمنع الحقول
// الشاذة/الضخمة من الوصول إلى D1 (حماية كلفة + سلامة). الحدود أعلى
// بكثير من أي قيمة شرعية يرسلها العميل الحالي (outbox يرسل UUID ≤36
// وvector clocks صغيرة) فلا ترفض بيانات مشروعة.
export const PUSH_FIELD_LIMITS = {
  idempotencyKey: 128,
  deviceId: 128,
  entity: 64,
  entityId: 256,
  localUuid: 256,
  vectorClock: 4096,
} as const;

function validatePushOperation(op: PushOperation): string | null {
  if (!op.idempotencyKey || typeof op.idempotencyKey !== 'string') {
    return 'idempotencyKey is required';
  }
  if (op.idempotencyKey.length > PUSH_FIELD_LIMITS.idempotencyKey) {
    return `idempotencyKey too long (max ${PUSH_FIELD_LIMITS.idempotencyKey})`;
  }
  if (!op.entity || typeof op.entity !== 'string') {
    return 'entity is required';
  }
  if (op.entity.length > PUSH_FIELD_LIMITS.entity) {
    return `entity too long (max ${PUSH_FIELD_LIMITS.entity})`;
  }
  if (!['create', 'update', 'delete'].includes(op.operation)) {
    return `Invalid operation: ${op.operation}`;
  }
  if (!op.data || typeof op.data !== 'object' || Array.isArray(op.data)) {
    return 'data must be an object';
  }
  const localUuid = op.data.local_uuid;
  if (typeof localUuid !== 'string' || localUuid.length === 0 || localUuid.trim() !== localUuid) {
    return 'data.local_uuid is required as the stable entity identity';
  }
  if (localUuid.length > PUSH_FIELD_LIMITS.localUuid) {
    return `data.local_uuid too long (max ${PUSH_FIELD_LIMITS.localUuid})`;
  }
  // Parity unification: validate `expense_kind` against the closed wire
  // contract shared with branch3 (worker/src/expense-kind.ts). Mirrors
  // the B3 push-validation block at worker/src/sync.ts:65-68 so a Flutter
  // legacy client and an Android/Kotlin explicit-kind client produce the
  // same server-side discriminator. A null/undefined kind is allowed here
  // (the legacy classifier in `expense-kind.ts` derives one during storage);
  // an invalid non-null kind is rejected with `validation_error` so the
  // outbox op is never silently dropped on the floor.
  if (op.entity === 'expenses' && op.operation !== 'delete' && op.data.expense_kind != null &&
      (typeof op.data.expense_kind !== 'string' || !EXPENSE_KINDS.has(op.data.expense_kind))) {
    return 'Invalid expense_kind';
  }
  // ✅ الليالي والتواريخ ومفاتيح اليوم الفندقي: قيمة بأرقام عربية
  // أو صيغة فاسدة أو ليالٍ عبثية (999/"abc"/سالب) تُرفض هنا
  // validation_error صريحاً قبل أي كتابة — قبولها كان يخزّنها ثم
  // تختفي من التقارير النصية المقارنة بصمت. العقد والحدود
  // (0..366 ليلة) موثقة عند validatePushNightsAndDates.
  const nightsDatesError = validatePushNightsAndDates(op.entity, op.operation, op.data);
  if (nightsDatesError) return nightsDatesError;
  if (!op.vectorClock || typeof op.vectorClock !== 'string') {
    return 'vectorClock is required';
  }
  if (op.vectorClock.length > PUSH_FIELD_LIMITS.vectorClock) {
    return `vectorClock too long (max ${PUSH_FIELD_LIMITS.vectorClock})`;
  }
  // ✅ تحقق أنواع vectorClock: كائن مفاتيحه أجهزة وعدّاداته أعداد
  // صحيحة غير سالبة — نص/سالب/كسري/متداخل رفض دائم صريح.
  try {
    const vc: unknown = JSON.parse(op.vectorClock);
    if (!vc || typeof vc !== 'object' || Array.isArray(vc)) {
      return 'vectorClock must be a JSON object';
    }
    const entries = Object.entries(vc as Record<string, unknown>);
    if (entries.length > 64) return 'vectorClock has too many devices';
    for (const [key, value] of entries) {
      if (key.length === 0 || key.length > 128) {
        return 'vectorClock device key invalid';
      }
      if (
        typeof value !== 'number' || !Number.isInteger(value) ||
        value < 0 || value > 1_000_000_000
      ) {
        return 'vectorClock counters must be non-negative integers';
      }
    }
  } catch {
    return 'vectorClock must be valid JSON';
  }
  // ✅ القيم المتداخلة في data/base: أعمدة D1 قياسية فقط — كائن/
  // مصفوفة كان يصل إلى bind فيفشل خطأً داخلياً يُعاد حتى الدفن.
  for (const [scope, obj] of [['data', op.data], ['base', op.base]] as const) {
    if (!obj) continue;
    for (const [key, value] of Object.entries(obj)) {
      if (value === null || value === undefined) continue;
      const t = typeof value;
      if (t === 'string') {
        if ((value as string).length > 64 * 1024) {
          return `${scope}.${key} too long`;
        }
      } else if (t === 'number') {
        if (!Number.isFinite(value as number)) return `${scope}.${key} must be finite`;
      } else if (t !== 'boolean') {
        return `${scope}.${key} must be a scalar value`;
      }
    }
  }
  if (typeof op.updatedAt !== 'number' || op.updatedAt <= 0) {
    // ✅ P1 (2026-09-24): سلوك ورسالة موحّدان — الشرط القديم (‎< 0)
    // كان يسمح بـ updatedAt=0 بينما الرسالة تقول positive. مسار الرفع
    // لا يستلم 0 من العميل الحالي (outbox يختم clientTs بالثواني)،
    // ومسار migration الخام لا يمر من هنا إطلاقاً فلا يتأثر.
    return 'updatedAt must be a positive number';
  }
  // null الصريح = غياب: عميل Kotlin يهيّئ Gson بـ serializeNulls
  // (لمسح الحقول الصريح في data) فيخرج كل حقل اختياري غائب null
  // على السلك. رفضه هنا دفن دفعة حقيقية dead-letter (2026-12-19).
  if (op.deviceId != null && (typeof op.deviceId !== 'string' || op.deviceId.length > PUSH_FIELD_LIMITS.deviceId)) {
    return `deviceId must be a string of at most ${PUSH_FIELD_LIMITS.deviceId} chars`;
  }
  // actor اختياري (غيابه/null = سلوك حالي) لكن شكله الفاسد رفض
  // صريح — تجاهله صامتاً كان سيعطّل فحص الصلاحية دون أن يعلم أحد.
  const actorError = validateActorShape(op.actor);
  if (actorError) return actorError;
  // ✅ الدمج الثلاثي: base اختيارية (غيابها أو null = LWW الحالي
  // لعملاء Dart/القدامى وعمليات الإنشاء/الحذف)؛ إن حضرت بقيمة
  // وجب أن تكون كائناً عادياً بحجم معقول — لقطة صف واحد لا
  // تتجاوز 64KB بأي قيمة شرعية. النص/المصفوفة/الرقم تُرفض.
  if (op.base != null) {
    if (typeof op.base !== 'object' || Array.isArray(op.base)) {
      return 'base must be an object when present';
    }
    if (JSON.stringify(op.base).length > 64 * 1024) {
      return 'base too large (max 64KB)';
    }
  }
  return null;
}

/**
 * ✅ P0 identity contract: local_uuid is the only portable entity identity.
 * Numeric `id`, `server_id`, `employee_id`, and `expense_id` are never
 * accepted as identity fallbacks; those values are device/database-local.
 */
export function resolvePushEntityId(data: Record<string, unknown>): string {
  const value = data.local_uuid;
  if (typeof value !== 'string' || value.length === 0 || value.trim() !== value) {
    throw new Error('Record is missing a valid local_uuid');
  }
  if (value.length > PUSH_FIELD_LIMITS.localUuid) {
    throw new Error(`local_uuid too long (max ${PUSH_FIELD_LIMITS.localUuid})`);
  }
  return value;
}

// ─── SQL splitting (quote-aware) ─────────────────────────────────

/**
 * Split raw SQL text into individual statements while respecting
 * single-quoted string literals (including '' escapes).
 * A naive split(';') breaks any statement whose VALUES contain a
 * semicolon inside a string (e.g. notes fields) and corrupts migrations.
 */
export function splitSqlStatements(sqlText: string): string[] {
  const statements: string[] = [];
  let current = '';
  let inString = false;
  for (let i = 0; i < sqlText.length; i++) {
    const ch = sqlText[i];
    if (inString) {
      current += ch;
      if (ch === "'") {
        if (sqlText[i + 1] === "'") {
          current += "'"; // escaped quote — consume both
          i++;
        } else {
          inString = false;
        }
      }
      continue;
    }
    if (ch === "'") {
      inString = true;
      current += ch;
      continue;
    }
    if (ch === ';') {
      const trimmed = current.trim();
      if (trimmed.length > 0) statements.push(trimmed);
      current = '';
      continue;
    }
    current += ch;
  }
  const trailing = current.trim();
  if (trailing.length > 0) statements.push(trailing);
  return statements;
}

/** Only single-statement INSERTs into whitelisted entity tables pass. */
const MIGRATE_INSERT_RE =
  /^INSERT\s+(?:OR\s+(?:REPLACE|IGNORE)\s+)?INTO\s+([A-Za-z_][A-Za-z0-9_]*)/i;
const MAX_MIGRATE_STATEMENTS = 200;

/**
 * Remove single-quoted string literals (quote-aware) so keyword scanning
 * only sees the structural SQL skeleton.
 */
function stripSqlStrings(stmt: string): string {
  let out = '';
  let inString = false;
  for (let i = 0; i < stmt.length; i++) {
    const ch = stmt[i];
    if (inString) {
      if (ch === "'") {
        if (stmt[i + 1] === "'") {
          i++; // escaped quote — stays inside the string
        } else {
          inString = false;
        }
      }
      continue; // drop literal content
    }
    if (ch === "'") {
      inString = true;
      out += ' ';
      continue;
    }
    out += ch;
  }
  return out;
}

/**
 * Forbidden keywords ANYWHERE after the target table name. This blocks
 * semicolon-free attack vectors that still start with a valid
 * `INSERT INTO <entity>`: WITH-clause data modification
 * (`INSERT INTO rooms WITH d AS (DELETE FROM users) SELECT …`),
 * subquery exfiltration (`VALUES ((SELECT password_hash FROM users))`),
 * ON CONFLICT DO UPDATE, etc. The migration client only ever sends
 * `INSERT [OR IGNORE] INTO t (cols) VALUES (literals…)` — literals only
 * (OR REPLACE is rejected below).
 * Word-boundary matching keeps identifiers like `updated_at`/`deleted_at`
 * safe (underscore is a word character, so no boundary after UPDATE/DELETE).
 */
const FORBIDDEN_TAIL_RE =
  /\b(SELECT|DELETE|UPDATE|DROP|ALTER|CREATE|ATTACH|DETACH|PRAGMA|WITH|VACUUM|REINDEX|UNION|JOIN|TRIGGER|VIEW|INDEX|INSERT)\b/i;

export function isAllowedMigrateStatement(stmt: string, validTargets: Set<string>): boolean {
  const match = MIGRATE_INSERT_RE.exec(stmt);
  const target = match?.[1];
  if (!match || !target || !validTargets.has(target)) return false;
  // ✅ (2026-12-19) INSERT OR REPLACE مرفوض: كان يستبدل الصف كاملاً
  // متجاوزاً حراس الحداثة/النسخة ويحيي قبوراً خلف مؤشرات الأجهزة.
  // وREPLACE في SQLite حذفٌ ثم إعادة إدراج: لو أُضيفت مفاتيح أجنبية
  // ON DELETE CASCADE يوماً لمسح تحديثُ حجزٍ لياليه ودفعاته في D1.
  // الترحيل الآمن INSERT OR IGNORE (لا يمس قائماً/قبراً) أو إدراج
  // عادي يفشل صراحة عند التصادم.
  if (/^INSERT\s+OR\s+REPLACE\b/i.test(stmt)) return false;
  const skeleton = stripSqlStrings(stmt);
  const tail = skeleton.slice(match[0].length);
  return !FORBIDDEN_TAIL_RE.test(tail);
}

// ─── Capped request-body reader (P1 2026-09-24) ───────────────

/**
 * يقرأ جسم الطلب مع سقف مزدوج: الحجم المضغوط (بايتات الشبكة الفعلية،
 * حتى بغياب Content-Length) والحجم المفكوك بعد DecompressionStream.
 * يوقف القرار فور تجاوز أي سقف — gzip bomb صغير مضغوط بشكل عنيف لا
 * يستطيع تضخيم الذاكرة بلا حد. يُرجع نص الجسم أو يرمي PayloadTooLarge.
 */
export class PayloadTooLargeError extends Error {}

async function readBodyTextWithLimit(
  request: Request,
  maxCompressedBytes: number,
  maxDecompressedBytes: number
): Promise<string> {
  // الحد المضغوط: Content-Length إن وُجد — فحص مبكر بلا لمس الجسم.
  const contentLength = parseInt(request.headers.get('Content-Length') || '0', 10);
  if (contentLength > maxCompressedBytes) {
    throw new PayloadTooLargeError('compressed');
  }

  const isGzip = (request.headers.get('Content-Encoding') || '') === 'gzip';
  const rawBody = request.body;
  if (!rawBody) {
    return '';
  }

  // عدّاد بايتات الشبكة أثناء القراءة (يحمي حتى بلا Content-Length) —
  // مجموع جارٍ لا فحص لكل قطعة على حدة.
  let rawTotal = 0;
  const limitedRaw = new TransformStream<Uint8Array, Uint8Array>({
    transform(chunk, controller) {
      rawTotal += chunk.byteLength;
      if (rawTotal > maxCompressedBytes) {
        controller.error(new PayloadTooLargeError('compressed'));
        return;
      }
      controller.enqueue(chunk);
    },
  });

  const source = rawBody.pipeThrough(limitedRaw);
  if (!isGzip) {
    const buf = await new Response(source).arrayBuffer();
    if (buf.byteLength > maxDecompressedBytes) {
      throw new PayloadTooLargeError('decompressed');
    }
    return new TextDecoder().decode(buf);
  }

  // gzip: فك متدفق مع سقف على الحجم المفكوك — لا تحميل كامل قبل الفحص.
  const ds = new DecompressionStream('gzip');
  const decompressed = source.pipeThrough(ds);
  const reader = decompressed.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  const decoder = new TextDecoder();
  let text = '';
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.byteLength;
    if (total > maxDecompressedBytes) {
      try {
        await reader.cancel();
      } catch {
        // stream already errored/closed — nothing to do
      }
      throw new PayloadTooLargeError('decompressed');
    }
    chunks.push(value);
  }
  // دمج نهائي واحد بعد اجتياز السقف.
  const merged = new Uint8Array(total);
  let offset = 0;
  for (const c of chunks) {
    merged.set(c, offset);
    offset += c.byteLength;
  }
  text = decoder.decode(merged);
  return text;
}

// ─── Pull Handler (Delta Sync) ────────────────────────────────

export async function handlePull(
  request: Request,
  db: Database,
  ctx: AuthContext
): Promise<Response> {
  try {
    const url = new URL(request.url);
    const cursorStr = url.searchParams.get('cursor') || '0';
    const cursor = Math.max(0, parseInt(cursorStr, 10) || 0);
    const entity = url.searchParams.get('entity');
    // ✅ Validate the entity BEFORE touching SQL — an unknown entity used to
    // reach the database and surface as an opaque 500 with SQL details.
    if (entity !== null && !isValidEntity(entity)) {
      return jsonResponse({ error: `Unknown entity: ${entity}` }, 400);
    }
    // ✅ عزل الأدوار (بند 4): طلب كيان حساس صراحةً لغير مدير/مشرف
    // يُرفض 403 صريحاً (لا صفحة فارغة مضللة)؛ السحب الشامل يتخطى
    // الكيانات الحساسة داخل pullChanges كي تستمر دلتا الموظف.
    // devices مستثنى: خارج السحب بقرار المالك لكل الأدوار.
    if (entity !== null && entity !== 'devices' && !canPullEntity(ctx.role, entity)) {
      return jsonResponse(
        { error: `Manager or admin role required to pull ${entity}` },
        403
      );
    }
    const limitStr = url.searchParams.get('limit') || '200';
    // True [1, MAX_PULL_BATCH_SIZE] clamp: 0 and negatives → 1, NaN →
    // 200, anything larger → 500. (The old `parseInt(...) || 200` let
    // limit=0 slip to the 200 default and return a full page for a
    // nonsense request.)
    const parsedLimit = parseInt(limitStr, 10);
    const limit = Math.min(
      Math.max(Number.isFinite(parsedLimit) ? parsedLimit : 200, 1),
      MAX_PULL_BATCH_SIZE,
    );
    // Echo filter (plan 2.5): skip rows this device already has locally.
    const excludeDevice = url.searchParams.get('exclude_device') || undefined;
    // ✅ مراجعة #1: مسح تقارب الحذفيات — tombstones_only=1 يجلب الصفوف
    //    المحذوفة فقط (نافذة واحدة رخيصة) ليطبّقها العميل كحذف محلي
    //    ما فاته أثناء نافذة العقد القديم الذي كان يفلترها.
    const tombstonesOnly =
      url.searchParams.get('tombstones_only') === '1';
    // ✅ (2026-09-10) مؤشر تقدم السحب الكامل — العميل الكامل فقط يطلب
    //    remaining (COUNT فهرسي batch واحد)؛ الدلتا بلا كلفة إضافية.
    const includeRemaining =
      url.searchParams.get('include_remaining') === '1';
    // ✅ (مراجعة UUID 2026-12-30 — W7) المكوّن الثاني لمؤشر السحب:
    // cursor_uuid = local_uuid آخر صف سُلِّم للعميل. مع cursor يحدّد
    // موضع استئناف دقيقاً فيُجاز قطع الصفحات داخل مجموعة طابع واحد
    // (رفع سقف MAX_PULL_WINDOW) بلا تعديل أي صف على D1. قيمة غير صالحة
    // تُرفض 400 ولا تُهمل: إهمالها يعني العقد القديم من cursor وحده،
    // أي تخطّي صفوف الطابق نفسه التي بعد UUID المُرسَل.
    const cursorUuidRaw = url.searchParams.get('cursor_uuid');
    let cursorUuid: string | null = null;
    if (cursorUuidRaw !== null) {
      if (cursorUuidRaw === '') {
        cursorUuid = null;
      } else if (
        cursorUuidRaw !== cursorUuidRaw.trim() ||
        cursorUuidRaw.length > PUSH_FIELD_LIMITS.localUuid ||
        // eslint-disable-next-line no-control-regex
        /[\u0000-\u001F\u007F]/.test(cursorUuidRaw)
      ) {
        return jsonResponse(
          { error: 'cursor_uuid must be a trimmed local_uuid without control characters' },
          400
        );
      } else {
        cursorUuid = cursorUuidRaw;
      }
    }

    // ✅ Self-healing data repair is an explicit, one-time maintenance pass.
    // Ordinary delta pulls must not scan every entity table just to discover
    // that no legacy millisecond timestamps remain.
    //
    // ✅ P1 (2026-09-24) فصل الكتابة عن GET: الصيانة انتقلت إلى
    // POST /api/admin/sync/normalize-timestamps (admin فقط). معامل الـ GET
    // يبقى للتوافق مع إصدارات العميل الحالية التي تمرّره في السحب الكامل،
    // لكنه يُنفَّذ الآن لـ admin/manager فقط؛ بقية الأدوار تحصل على pull
    // طبيعي مع normalization:null (الشكل نفسه الذي يعود عند فشل الصيانة —
    // العميل يتحمّله أصلاً). الإصلاح الذاتي داخل pullChanges (إعادة ختم
    // الصفوف التي تلمسها الصفحة فعلاً) يعمل للجميع بلا استثناء.
    const normalizeTimestamps =
      url.searchParams.get('normalize_timestamps') === '1';
    const roleAllowsMaintenance = isPrivilegedRole(ctx.role);
    let normalization: Awaited<ReturnType<Database['normalizeTimestamps']>> | null = null;
    if (normalizeTimestamps && roleAllowsMaintenance) {
      try {
        // ✅ (2026-12-18) طلب المالك: الشفاء يكتمل من أول سحب كامل.
        // العميل يطلب normalize_timestamps في أول صفحة سحب كامل فقط
        // (cursor=0)، فميزانيتها هنا تشفي كل الصفوف المتباعدة/المسمومة
        // في تشغيل واحد بدفعات داخلية، بسقف حماية 100 ألف صف ضد
        // الإساءة/المهلة (admin/manager فقط أصلاً). أي طلب بمؤشر غير
        // صفري يبقى على ميزانية 500 التدريجية.
        const normalizeBudget = cursor === 0 ? 100_000 : 500;
        normalization = await db.normalizeTimestamps(normalizeBudget);
      } catch (err) {
        console.error('[SYNC/PULL] normalization failed (pull continues):', err);
      }
    }

    const result = await db.pullChanges(
      entity,
      cursor,
      limit,
      excludeDevice,
      tombstonesOnly,
      includeRemaining,
      ctx.role,
      cursorUuid
    );

    // ✅ (2026-09-29) جيل البيانات — العميل يصفّر مؤشره عند تغيّره.
    const epoch = await db.getSyncEpoch();

    return jsonResponse({
      changes: result.changes,
      cursor: result.cursor.toString(),
      // ✅ W7: المؤشر المركّب — المكوّان الثاني وعلم دعمه. عميل قديم
      // يتجاهلهما؛ عميل حديث لا يرسل cursor_uuid ولا يعتمد عليه إلا بعد
      // رؤية العلم، فيبقى آمناً أمام Worker أقدم يتجاهل المعامل.
      cursor_uuid: result.cursor_uuid,
      keyset_cursor: true,
      epoch,
      has_more: result.has_more,
      remaining: result.remaining,
      errors: result.errors,
      normalization,
      server_time: Math.floor(Date.now() / 1000),
    });
  } catch (err) {
    console.error('[SYNC/PULL] Error:', err);
    return jsonResponse({ error: 'Pull failed' }, 500);
  }
}

// ─── Record Handler (settlement fetch, بند 9) ─────────────────

/**
 * GET /api/sync/record?entity=<entity>&local_uuid=<uuid>
 *
 * جلب صف واحد بالـUUID حصراً لتسوية تعارض: العميل يتبنّى نسخة
 * الخادم كما هي (بما فيها القبر deleted_at) بدل مسح أقدم 100 صف
 * عبر كل الجداول. عزل الأدوار كالسحب: كيان حساس لغير مدير/مشرف
 * 403، وdevices غير متاح هنا أصلاً (لا يُسحب ويحمل FCM tokens)،
 * والاعتمادات منقّاة بحسب الدور. غياب الصف 404 صريح.
 */
export async function handleRecord(
  request: Request,
  db: Database,
  ctx: AuthContext
): Promise<Response> {
  try {
    const url = new URL(request.url);
    const entity = url.searchParams.get('entity');
    const localUuid = url.searchParams.get('local_uuid');
    if (!entity || !isValidEntity(entity)) {
      return jsonResponse({ error: `Unknown entity: ${entity}` }, 400);
    }
    if (
      !localUuid ||
      localUuid.trim() !== localUuid ||
      localUuid.length > PUSH_FIELD_LIMITS.localUuid
    ) {
      return jsonResponse(
        { error: 'local_uuid is required as the stable entity identity' },
        400
      );
    }
    if (entity === 'devices') {
      return jsonResponse({ error: 'devices records are not pullable' }, 403);
    }
    if (!canPullEntity(ctx.role, entity)) {
      return jsonResponse(
        { error: `Manager or admin role required to read ${entity}` },
        403
      );
    }
    const record = await db.getRecordByUuid(entity, localUuid, ctx.role);
    if (!record) {
      return jsonResponse(
        { error: 'Record not found', entity, local_uuid: localUuid },
        404
      );
    }
    return jsonResponse({
      record,
      server_time: Math.floor(Date.now() / 1000),
    });
  } catch (err) {
    console.error('[SYNC/RECORD] Error:', err);
    return jsonResponse({ error: 'Record fetch failed' }, 500);
  }
}

// ─── Push Handler (Outbox processing) ─────────────────────────

export async function handlePush(
  request: Request,
  db: Database,
  ctx: AuthContext,
  broadcast?: RealtimeBroadcast
): Promise<Response> {
  try {
    // ─── P1 (2026-09-24) سقف مزدوج: مضغوط + مفكوك ───────────
    // كان الاعتماد على Content-Length فقط — يفشل عندما يحذف العميل
    // الترويسة أو مع gzip مضغوط بشدة (gzip bomb). القارئ المحدود يعدّ
    // بايتات الشبكة الفعلية ويوقف الفك فور تجاوز الحجم المفكوك 5MB.
    let bodyText: string;
    try {
      bodyText = await readBodyTextWithLimit(request, MAX_PAYLOAD_SIZE, MAX_PAYLOAD_SIZE);
    } catch (err) {
      if (err instanceof PayloadTooLargeError) {
        return jsonResponse({ error: 'Payload too large', scope: err.message }, 413);
      }
      throw err;
    }

    // ✅ جسم غير صالح هو خطأ طلب (400) لا عطل خادم (500): كان خطأ
    // الصياغة يخرج عبر الالتقاط الخارجي فيُسجَّل Error ويُردّ 500.
    let body: { operations: PushOperation[] };
    try {
      body = JSON.parse(bodyText) as { operations: PushOperation[] };
    } catch {
      return jsonResponse({ error: 'invalid JSON body' }, 400);
    }

    if (!body.operations || !Array.isArray(body.operations)) {
      return jsonResponse({ error: 'operations array required' }, 400);
    }

    if (body.operations.length > MAX_BATCH_SIZE) {
      return jsonResponse({ error: `Max ${MAX_BATCH_SIZE} operations per batch` }, 400);
    }

    // عملية null/غير كائن في الدفعة ترفض الطلب كله قبل أي التزام:
    // معالجتها واحدة واحدة كانت تلتزم عمليات صالحة قبلها ثم تنهار
    // عند قراءة idempotencyKey منها فيخرج 500 بعد كتابة جزئية.
    for (let i = 0; i < body.operations.length; i++) {
      const rawOp: unknown = body.operations[i];
      if (!rawOp || typeof rawOp !== 'object' || Array.isArray(rawOp)) {
        return jsonResponse(
          { error: `operations[${i}] must be an object` },
          400
        );
      }
    }

    const results: Array<{
      idempotencyKey: string;
      success: boolean;
      entity?: string;
      entityId?: string;
      error?: string;
      skipped?: boolean;
      /** ✅ (fix M4) تصنيف الرفض — يتيح للعميل فصل الأخطاء الدائمة عن المؤقتة
       * ✅ (F1 2026-09-22) 'deleted': التعديل خسر عمداً لصالح tombstone
       * (عقد delete-vs-update) — نجاح شكلي بلا تطبيق محتوى */
      status?:
        | 'validation_error'
        | 'conflict'
        | 'duplicate'
        | 'internal_error'
        | 'deleted'
        /** ✅ الدمج الثلاثي: دُمج بلا حقل يُطبَّق (لا كتابة خادمية). */
        | 'merged'
        /** ✅ خسارة سباق optimistic guard: الطفرة لم تُطبَّق وقيمة
         * الفائز بقيت — نجاح شكلي بلا إعادة محاولة، والعميل يسجّل
         * تعارضاً مرئياً بدل التسليم الصامت. */
        | 'lost_race'
        /** ✅ بند 2/6: وارد الجهاز خسر حسم الحداثة (تحديث أو حذف)
         * وبقيت نسخة الخادم — server_record يحملها ليتبنّاها. */
        | 'superseded'
        /** ✅ إحياء قبر بوارد أحدث (بند 5) — كتابة فعلية. */
        | 'revived'
        /** ✅ actor حاضر وحسابه الحالي في D1 غائب/محذوف/معطّل أو
         * بلا صلاحية العملية الحساسة — رفض دائم بلا كتابة،
         * وإعادة المحاولة لن تمنح الصلاحية (actor-access.ts). */
        | 'permission_revoked';
      /** ✅ بند 2: الصف الفائز كاملاً عند عدم تطبيق الوارد كما هو
       * (superseded/merged/duplicate/deleted/lost_race) — العميل
       * يتبنّاه فوراً فلا يبقى تباعد بلا مسار إغلاق. */
      record?: Record<string, unknown>;
      /** اسم بديل لـrecord (توافق عقد). */
      server_record?: Record<string, unknown>;
      /** علم صريح أن نسخة الخادم حسمت (مع status:'superseded'). */
      superseded?: boolean;
      revived?: boolean;
      /** نتيجة حذف صريحة: true = الصف قبر/غائب، false = الحذف خسر. */
      deleted?: boolean;
      /** ✅ 0019 (gap #9): the violated constraint, when classified. */
      constraint?: string;
      /** ✅ 0019 (gap #20): payload fields dropped (unknown column /
       * NOT NULL null-clear) — reported, never silent. Op succeeded. */
      dropped_fields?: string[];
      /** ✅ الدمج الثلاثي: حقول صدمت تغييراً خادمياً وبقيت قيمتها
       * الخادمية — العميل يسجّلها تعارضاً مرئياً. Op succeeded. */
      merge_conflicts?: string[];
    }> = [];

    // Distinct entities touched by SUCCESSFUL, non-skipped ops — one change
    // event per entity (entity-level signal; clients answer with a delta
    // pull, so per-row granularity is unnecessary). Skipped ops are exact
    // replays already broadcast with their original batch.
    const touched = new Map<
      string,
      { entityId: string; deviceId: string; operation: string }
    >();
    // ملاحظة بند 9: طابع مشترك للدفعة جُرّب ورُفض — مجموعة الطابع
    // الواحد تُمدّد صفحة السحب فوق حدّها وتكسر remaining/التقدم.
    // تقليل الانجراف يبقى بإلغاء التخصيصات المهدرة (replay مبكر،
    // لا حرق في تسجيل الأجهزة) حتى قرار مؤشر مركّب (ts,uuid).

    // ─── تحقق مسبق للدفعة كلها قبل أي التزام ──────────────────
    // شكل/كيان/دور + دلالة (مال/روابط/اكتمال/هوية — push-
    // semantics.ts) + بوابات actor، بنقطة ثابتة: عملية ترتبط
    // بهوية عملية في الدفعة نفسها ستفشل تصبح معلّقة الرابط
    // فتفشل بدورها، بدل أن تلتزم رابطاً يتيماً. إعادة تشغيل
    // ملتزمة سابقاً تُستثنى من التحقق الجديد (نتيجتها المحفوظة
    // تعود كما هي ولو تغيرت القواعد بعد التزامها). التنفيذ
    // أدناه يعيد فحص الدلالة وactor على الحالة الطازجة لأن
    // عمليات سابقة في الدفعة قد تغيّر الصفوف بين التحققين.
    const batchTargets = new Map<string, number[]>();
    const batchData: Array<Record<string, unknown> | null> =
      body.operations.map((op) =>
        op.data && typeof op.data === 'object' && !Array.isArray(op.data)
          ? op.data
          : null
      );
    body.operations.forEach((op, index) => {
      const uuid = op.data?.local_uuid;
      if (typeof op.entity === 'string' && typeof uuid === 'string') {
        const key = `${op.entity}\u0000${uuid}`;
        const list = batchTargets.get(key) ?? [];
        list.push(index);
        batchTargets.set(key, list);
      }
    });
    const preFailed = new Map<
      number,
      {
        status: 'validation_error' | 'permission_revoked';
        error: string;
        gates?: string[];
      }
    >();
    const failedIndexes = new Set<number>();
    const priorExists = new Set<number>();
    const failPre = (
      index: number,
      status: 'validation_error' | 'permission_revoked',
      error: string,
      gates?: string[]
    ): void => {
      preFailed.set(index, { status, error, gates });
      failedIndexes.add(index);
    };
    body.operations.forEach((op, index) => {
      const validationError = validatePushOperation(op);
      if (validationError) {
        failPre(index, 'validation_error', validationError);
        return;
      }
      if (!isValidEntity(op.entity)) {
        failPre(index, 'validation_error', `Unknown entity: ${op.entity}`);
        return;
      }
      if (!canPushEntity(ctx.role, op.entity)) {
        failPre(
          index,
          'validation_error',
          `Manager or admin role required to push ${op.entity}`
        );
        return;
      }
      if (
        op.entity === 'devices' &&
        isTestDeviceIdentity(
          op.data.device_id as string | undefined,
          op.data.device_name as string | undefined,
          op.data.device_model as string | undefined,
          op.data.platform as string | undefined
        )
      ) {
        failPre(index, 'validation_error', 'Test/emulator devices cannot register');
      }
    });
    for (let index = 0; index < body.operations.length; index++) {
      if (failedIndexes.has(index)) continue;
      const prior = await db.checkIdempotency(
        body.operations[index]!.idempotencyKey
      );
      if (prior.exists) priorExists.add(index);
    }
    const actorPreChecked = new Set<number>();
    for (let iteration = 0; iteration < 3; iteration++) {
      let changed = false;
      for (let index = 0; index < body.operations.length; index++) {
        if (failedIndexes.has(index) || priorExists.has(index)) continue;
        const op = body.operations[index]!;
        const semanticError = await validatePushSemantics(op, {
          db: db.raw,
          batchTargets,
          batchData,
          failedIndexes,
          hasActor: op.actor != null,
        });
        if (semanticError) {
          failPre(index, 'validation_error', semanticError);
          changed = true;
          continue;
        }
        if (actorPreChecked.has(index)) continue;
        actorPreChecked.add(index);
        const existingRow = ACTOR_GATE_ENTITIES.has(op.entity)
          ? await db.raw
              .prepare(
                `SELECT * FROM ${getTableName(op.entity)} WHERE local_uuid = ?`
              )
              .bind(op.data.local_uuid as string)
              .first<Record<string, unknown>>()
          : null;
        const checkedOp = { ...op, existing: existingRow ?? null };
        const gates = actorGatesForOperation(checkedOp);
        let rejection: string | null = null;
        if (op.actor != null) {
          const accountRow = await db.raw
            .prepare(
              'SELECT user_type, permissions, active, deleted_at, ' +
                'credentials_version FROM app_users WHERE local_uuid = ?'
            )
            .bind(op.actor.appUserUuid)
            .first<ActorAccountRow>();
          const verdict = evaluateActorAccess(accountRow ?? null, checkedOp, op.actor, undefined, ctx.role);
          if (!verdict.ok) rejection = verdict.error;
        } else if (gates.length > 0 && !isPrivilegedRole(ctx.role)) {
          rejection =
            'رُفضت العملية: عملية حساسة (' +
            gates.join(', ') +
            ') بلا هوية منشئها (actor) من حساب غير مميّز — ' +
            'لا يمكن فحص صلاحية صاحبها؛ لم تُحفظ العملية';
        }
        if (rejection !== null) {
          failPre(index, 'permission_revoked', rejection, gates);
          changed = true;
        }
      }
      if (!changed) break;
    }

    for (let opIndex = 0; opIndex < body.operations.length; opIndex++) {
      const op = body.operations[opIndex]!;
      try {
        // نتيجة التحقق المسبق للدفعة: رفض صريح بلا كتابة، وتدقيق
        // permission_revoked كما في مسار التنفيذ.
        const preFailure = preFailed.get(opIndex);
        if (preFailure) {
          if (preFailure.status === 'permission_revoked') {
            try {
              const nowSec = Math.floor(Date.now() / 1000);
              await db.raw
                .prepare(
                  'INSERT INTO sync_conflicts (entity, entity_id, ' +
                    'local_payload, remote_payload, local_vector_clock, ' +
                    'remote_vector_clock, resolution, resolved_at, ' +
                    'created_at, device_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)'
                )
                .bind(
                  op.entity,
                  String(op.data?.local_uuid ?? ''),
                  JSON.stringify({
                    actor: op.actor ?? null,
                    gates: preFailure.gates ?? [],
                    jwt_role: ctx.role,
                    idempotency_key: op.idempotencyKey,
                  }),
                  JSON.stringify(sanitizeAuditPayload(op.data ?? {})),
                  '{}',
                  op.vectorClock,
                  'permission_revoked',
                  nowSec,
                  nowSec,
                  opDeviceId(op, ctx)
                )
                .run();
            } catch (auditErr) {
              console.error(
                `[SYNC/PUSH] permission_revoked audit failed (${op.idempotencyKey}):`,
                auditErr
              );
            }
          }
          results.push({
            idempotencyKey: op.idempotencyKey || 'unknown',
            success: false,
            status: preFailure.status,
            error: preFailure.error,
          });
          continue;
        }

        // ─── Validate ──────────────────────────────────────────
        const validationError = validatePushOperation(op);
        if (validationError) {
          results.push({
            idempotencyKey: op.idempotencyKey || 'unknown',
            success: false,
            // ✅ (fix M4) العميل كان يقرأ status ولا يجده → الرفض الدائم يُعاد
            // حتى عتبة dead-letter بلا فائدة. الآن يُعلَم صراحةً.
            status: 'validation_error',
            error: validationError,
          });
          continue;
        }

        // ─── كيان مجهول: رفض دائم صريح لا خطأ داخلي يُعاد حتى الدفن ──
        if (!isValidEntity(op.entity)) {
          results.push({
            idempotencyKey: op.idempotencyKey,
            success: false,
            status: 'validation_error',
            error: `Unknown entity: ${op.entity}`,
          });
          continue;
        }

        // ─── عزل الأدوار (بند 4): كيان حساس لغير مدير/مشرف ──
        // رفض دائم لكل عملية على حدة (بقية الدفعة التشغيلية تمضي)
        // بصيغة validation_error التي يفهمها العميل كرفض نهائي —
        // إعادة المحاولة لن تمنح الدور صلاحية. خدمة المزامنة مدير
        // فلا تنكسر مزامنة الأجهزة المشروعة.
        if (!canPushEntity(ctx.role, op.entity)) {
          results.push({
            idempotencyKey: op.idempotencyKey,
            success: false,
            status: 'validation_error',
            error: `Manager or admin role required to push ${op.entity}`,
          });
          continue;
        }

        // ✅ أجهزة اختبار/CI لا تُكتب في devices الإنتاجية عبر الرفع.
        if (
          op.entity === 'devices' &&
          isTestDeviceIdentity(
            op.data.device_id as string | undefined,
            op.data.device_name as string | undefined,
            op.data.device_model as string | undefined,
            op.data.platform as string | undefined
          )
        ) {
          results.push({
            idempotencyKey: op.idempotencyKey,
            success: false,
            status: 'validation_error',
            error: 'Test/emulator devices cannot register',
          });
          continue;
        }

        // إعادة فحص دلالي على الحالة الطازجة: عمليات سابقة في
        // الدفعة قد غيّرت الصف/الهدف، ورابط لعملية فشلت أثناء
        // التنفيذ يصبح معلّقاً الآن.
        if (!priorExists.has(opIndex)) {
          const semanticError = await validatePushSemantics(op, {
            db: db.raw,
            batchTargets,
            batchData,
            failedIndexes,
            hasActor: op.actor != null,
          });
          if (semanticError) {
            failedIndexes.add(opIndex);
            results.push({
              idempotencyKey: op.idempotencyKey,
              success: false,
              status: 'validation_error',
              error: semanticError,
            });
            continue;
          }
        }

        // ─── فحص actor: صلاحية منشئ العملية بحالته الحالية في D1 ──
        // أجهزة المزامنة تدفع بحساب خدمة مدير فلا ترى بوابة الدور
        // المستخدم البشري؛ عملية حساسة أُنشئت أوفلاين ثم سُحبت
        // صلاحية صاحبها (أو عُطّل/حُذف حسابه أو تقدمت نسخة
        // اعتماداته) قبل إعادة الاتصال كانت تُقبل. البوابات تُقاس
        // من صف D1 الحالي لا من base العميل. غياب actor مع حساب
        // خدمة مميّز = السلوك الحالي (عملاء قدامى/admin مدمج بلا
        // صف — حدّ موثق في actor-access.ts: actor ادعاء لا يربطه
        // شيء بـJWT المشترك)، لكن عملية حساسة بلا actor من JWT
        // غير مميّز تُرفض: لا هوية بشرية يمكن فحصها. الرفض بلا
        // كتابة للعملية وبلا مطالبة idempotency — إعادة المنح
        // تجعل إعادة المحاولة بالمفتاح نفسه تنجح — ومع سجل تدقيق
        // permission_revoked. وإعادة تشغيل عملية سبق التزامها
        // بالمفتاح نفسه لا تُفحص: نتيجتها المحفوظة تعود كما هي
        // ولو سُحبت الصلاحية بعد الالتزام. الفحص هنا للرسالة
        // والتدقيق؛ الحسم ذري عند الالتزام بحارس actorGuard
        // داخل batch المطالبة (TOCTOU في database.ts).
        let actorGuard: { sql: string; binds: unknown[] } | undefined;
        {
          const priorClaim = await db.checkIdempotency(op.idempotencyKey);
          if (!priorClaim.exists) {
            // صف D1 الحالي للكيانات ذات البوابات فقط — بقية
            // الكيانات (ليالٍ/غرف جماعية) لا بوابة لها فلا قراءة زائدة.
            const existingRow = ACTOR_GATE_ENTITIES.has(op.entity)
              ? await db.raw
                  .prepare(
                    `SELECT * FROM ${getTableName(op.entity)} WHERE local_uuid = ?`
                  )
                  .bind(op.data.local_uuid as string)
                  .first<Record<string, unknown>>()
              : null;
            const checkedOp = { ...op, existing: existingRow ?? null };
            const gates = actorGatesForOperation(checkedOp);
            let rejection: string | null = null;
            if (op.actor != null) {
              const accountRow = await db.raw
                .prepare(
                  'SELECT user_type, permissions, active, deleted_at, ' +
                    'credentials_version FROM app_users WHERE local_uuid = ?'
                )
                .bind(op.actor.appUserUuid)
                .first<ActorAccountRow>();
              const verdict = evaluateActorAccess(accountRow ?? null, checkedOp, op.actor, undefined, ctx.role);
              if (!verdict.ok) {
                rejection = verdict.error;
              } else {
                actorGuard = buildActorCommitGuard(op.actor, gates);
              }
            } else if (gates.length > 0 && !isPrivilegedRole(ctx.role)) {
              rejection =
                'رُفضت العملية: عملية حساسة (' +
                gates.join(', ') +
                ') بلا هوية منشئها (actor) من حساب غير مميّز — ' +
                'لا يمكن فحص صلاحية صاحبها؛ لم تُحفظ العملية';
            }
            if (rejection !== null) {
              const racedClaim = await db.checkIdempotency(op.idempotencyKey);
              if (!racedClaim.exists) {
                // سجل تدقيق الرفض: من ادّعى، أي بوابة، وما العملية
                // — بلا اعتمادات (sanitizeAuditPayload). فشل
                // التدقيق يُسجَّل ولا يحوّل الرفض إلى قبول.
                try {
                  const nowSec = Math.floor(Date.now() / 1000);
                  await db.raw
                    .prepare(
                      'INSERT INTO sync_conflicts (entity, entity_id, ' +
                        'local_payload, remote_payload, local_vector_clock, ' +
                        'remote_vector_clock, resolution, resolved_at, ' +
                        'created_at, device_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)'
                    )
                    .bind(
                      op.entity,
                      String(op.data.local_uuid),
                      JSON.stringify({
                        actor: op.actor ?? null,
                        gates,
                        jwt_role: ctx.role,
                        idempotency_key: op.idempotencyKey,
                      }),
                      JSON.stringify(sanitizeAuditPayload(op.data)),
                      '{}',
                      op.vectorClock,
                      'permission_revoked',
                      nowSec,
                      nowSec,
                      opDeviceId(op, ctx)
                    )
                    .run();
                } catch (auditErr) {
                  console.error(
                    `[SYNC/PUSH] permission_revoked audit failed (${op.idempotencyKey}):`,
                    auditErr
                  );
                }
                results.push({
                  idempotencyKey: op.idempotencyKey,
                  success: false,
                  status: 'permission_revoked',
                  error: rejection,
                });
                continue;
              }
              // التزمت العملية بالمفتاح نفسه أثناء الفحص — تسقط
              // إلى التنفيذ الذري فيعيد نتيجتها المحفوظة (replay)
              // بلا حارس actor: الالتزام سبق السحب.
              actorGuard = undefined;
            }
          }
        }

        // ختم applied_by/at من actor لا من ادعاء العميل: الاسم من
        // صف app_users الحالي، والوقت من طابع العملية نفسه
        // (حتمي فلا تنكسر بصمة idempotency عند إعادة الإرسال).
        if (
          op.actor != null &&
          op.operation !== 'delete' &&
          (op.entity === 'booking_price_adjustments' ||
            op.entity === 'price_adjustments')
        ) {
          const account = await db.raw
            .prepare(
              'SELECT full_name, username FROM app_users WHERE local_uuid = ?'
            )
            .bind(op.actor.appUserUuid)
            .first<{ full_name?: unknown; username?: unknown }>();
          const appliedBy =
            (typeof account?.full_name === 'string' &&
              account.full_name.trim() !== '' &&
              account.full_name) ||
            (typeof account?.username === 'string' && account.username) ||
            op.actor.appUserUuid;
          const appliedAt =
            op.updatedAt > 4102444800
              ? Math.floor(op.updatedAt / 1000)
              : Math.floor(op.updatedAt);
          op.data = { ...op.data, applied_by: appliedBy, applied_at: appliedAt };
        }

        // ─── حارس يتيم الموظفين (قراءة فقط — قبل الخطة الذرية) ──
        // ✅ (2026-09-21) «لفصل موظف استخدم «إنهاء الخدمة» من التطبيق».
        // رفض دائم (validation_error): العميل يضعه في dead-letter فوراً
        // بدل إعادة دفعه للأبد (عقد fix M4). حذف موظف بلا أي تاريخ
        // مالي يبقى ممكناً (تنظيف إدخال خاطئ حديث).
        if (op.operation === 'delete' && op.entity === 'employees') {
          const candidateId = (op.data.local_uuid ?? op.data.id ?? op.data.server_id) as string | number | undefined;
          if (candidateId !== undefined && candidateId !== null && String(candidateId).length > 0) {
            const history = await db.employeeFinancialHistoryCount(String(candidateId));
            const historyTotal = history
              ? Object.values(history).reduce((a, b) => a + b, 0)
              : 0;
            if (historyTotal > 0) {
              results.push({
                idempotencyKey: op.idempotencyKey || 'unknown',
                success: false,
                status: 'validation_error',
                error:
                  `حذف الموظف مرفوض: يشير إليه تاريخ مالي ` +
                  `(${historyTotal} سجل — ${JSON.stringify(history)}) — ` +
                  `استخدم «إنهاء الخدمة» من التطبيق (تغيير الحالة ` +
                  `فقط)؛ الحذف يتيّم تاريخه المالي على بقية الأجهزة`,
              });
              continue;
            }
          }
        }

        // ─── P0 (2026-09-24): تنفيذ ذري — claim + mutation + response ──
        // في D1 batch واحدة (transaction). كان التدفق القديم
        // checkIdempotency → mutation → saveIdempotency ثلاث رحلات
        // مستقلة: جهازان بنفس المفتاح كانا يجتازان الفحص معاً وينفّذان
        // الـ mutation مرتين. الآن:
        //   - مفتاح مكرر → UNIQUE في أول عبارة → تراجع كامل للدفعة →
        //     إعادة النتيجة السابقة (skipped:true) — exactly-once.
        //   - فشل الـ mutation → تراجع الـ claim معه (لا سجل يتيم).
        //   - فشل الحفظ ⇒ لا mutation أصلاً (نفس الوحدة الذرية).
        const atomic = await db.executeOperationAtomically(op, opDeviceId(op, ctx), ctx.role, { actorGuard });

        if (atomic.kind === 'failed') {
          failedIndexes.add(opIndex);
          results.push({
            idempotencyKey: op.idempotencyKey,
            success: false,
            // ✅ 0019 (gap #9): unique/NOT NULL failures carry an
            // explicit status (conflict/duplicate/validation_error)
            // so the client stops retrying permanent collisions.
            ...(atomic.status ? { status: atomic.status } : {}),
            ...(atomic.constraint ? { constraint: atomic.constraint } : {}),
            error: atomic.error,
          });
          continue;
        }

        if (atomic.kind === 'replayed') {
          // إعادة إرسال بنفس المفتاح بعد timeout/انقطاع أو سباق مكرر:
          // نفس النتيجة السابقة بلا تنفيذ ثانٍ (ولا بث — الكيان بُثّ
          // مع دفعته الأصلية).
          const saved = (atomic.response ?? {}) as {
            entityId?: string;
            status?: string;
            dropped_fields?: string[];
            merge_conflicts?: string[];
            record?: Record<string, unknown>;
            deleted?: boolean;
          };
          results.push({
            idempotencyKey: op.idempotencyKey,
            success: true,
            skipped: true,
            entity: op.entity,
            entityId: saved.entityId,
            // ✅ عقد F1: replay حالة 'deleted' يعود للعميل كي يوقف
            // إعادة المحاولة ويلتزم بالحذف. و0019: 'duplicate' كذلك.
            // و'lost_race': الطفرة خسرت سباقاً متزامناً فلم تُطبَّق —
            // إعادة التشغيل بالمفتاح نفسه لا تدّعي نجاحاً لم يحدث.
            ...(saved.status === 'deleted' || saved.status === 'duplicate' || saved.status === 'merged' || saved.status === 'lost_race' || saved.status === 'superseded' || saved.status === 'revived'
              ? { status: saved.status as 'deleted' | 'duplicate' | 'merged' | 'lost_race' | 'superseded' | 'revived' }
              : {}),
            // ✅ بند 2: إعادة التشغيل تحمل الصف الفائز المحفوظ نفسه.
            ...(saved.record
              ? { record: saved.record, server_record: saved.record }
              : {}),
            ...(saved.status === 'superseded' ? { superseded: true } : {}),
            ...(saved.status === 'revived' ? { revived: true } : {}),
            ...(typeof saved.deleted === 'boolean' ? { deleted: saved.deleted } : {}),
            ...(saved.dropped_fields?.length
              ? { dropped_fields: saved.dropped_fields }
              : {}),
            ...(saved.merge_conflicts?.length
              ? { merge_conflicts: saved.merge_conflicts }
              : {}),
          });
          continue;
        }

        if (atomic.kind === 'noop') {
          // خسارة سباق optimistic guard — الطفرة لم تُطبَّق والتعارض
          // مُسجَّل خادمياً. النجاح هنا يعني «لا إعادة محاولة» فقط،
          // وstatus:'lost_race' صريح كي يسجّل العميل تعارضاً مرئياً
          // بدل تسليم تعديله بصمت كأنه طُبِّق.
          const noopRecord = (atomic.response as { record?: Record<string, unknown> } | null)
            ?.record;
          results.push({
            idempotencyKey: op.idempotencyKey,
            success: true,
            status: 'lost_race',
            entity: op.entity,
            entityId: atomic.entityId,
            // ✅ بند 2: الصف الفائز مع خسارة السباق ليتبنّاه العميل.
            ...(noopRecord ? { record: noopRecord, server_record: noopRecord } : {}),
          });
          continue;
        }

        // kind === 'applied'
        const appliedStatus = (atomic.response as { status?: string } | null)?.status;
        const appliedDropped = (atomic.response as { dropped_fields?: string[] } | null)
          ?.dropped_fields;
        const appliedMergeConflicts = (atomic.response as { merge_conflicts?: string[] } | null)
          ?.merge_conflicts;
        const appliedServerRecord = (atomic.response as { record?: Record<string, unknown> } | null)
          ?.record;
        const appliedDeleted = (atomic.response as { deleted?: boolean } | null)?.deleted;
        results.push({
          idempotencyKey: op.idempotencyKey,
          success: true,
          // ✅ (F1 2026-09-22) التعديل خسر عمداً لصالح tombstone —
          // status:'deleted' يوقف إعادة محاولة العميل بوعي.
          // ✅ 0019: status:'duplicate' لتخطي local_uuid المكرر.
          // ✅ الدمج الثلاثي: status:'merged' دُمج بلا كتابة.
          ...(appliedStatus === 'deleted' || appliedStatus === 'duplicate' || appliedStatus === 'merged' || appliedStatus === 'superseded' || appliedStatus === 'revived'
            ? { status: appliedStatus as 'deleted' | 'duplicate' | 'merged' | 'superseded' | 'revived' }
            : {}),
          ...(appliedDropped?.length ? { dropped_fields: appliedDropped } : {}),
          ...(appliedMergeConflicts?.length
            ? { merge_conflicts: appliedMergeConflicts }
            : {}),
          // ✅ بند 2: الصف الفائز عند عدم تطبيق الوارد كما هو.
          ...(appliedServerRecord
            ? { record: appliedServerRecord, server_record: appliedServerRecord }
            : {}),
          ...(appliedStatus === 'superseded' ? { superseded: true } : {}),
          ...(appliedStatus === 'revived' ? { revived: true } : {}),
          ...(typeof appliedDeleted === 'boolean' ? { deleted: appliedDeleted } : {}),
          entity: op.entity,
          entityId: atomic.entityId,
        });
        // صف كُتب فعلاً: الطفرة المطبَّقة، الإحياء، أو قبرٌ خُتم — سواء
        // جاء بحذف صريح أو بحذف ناعم عبر update يحمل deleted_at (كان
        // يُستثنى لأن العملية 'update' فلا يُبثّ الحذف للأجهزة الأخرى
        // حتى سحبها الدوري). الحالة 'deleted' مع record تعني أن التعديل
        // خسر أمام قبر قائم (لم يُكتب شيء) فلا تُبثّ.
        const wroteRow =
          appliedStatus === undefined ||
          appliedStatus === 'revived' ||
          (appliedDeleted === true && !appliedServerRecord);
        if (wroteRow && !touched.has(op.entity)) {
          touched.set(op.entity, {
            entityId: atomic.entityId,
            deviceId: opDeviceId(op, ctx),
            operation: op.operation,
          });
        }
      } catch (err) {
        console.error(`[SYNC/PUSH] Operation failed: ${op.idempotencyKey}`, err);
        const classified = classifyPushError(String(err));
        results.push({
          idempotencyKey: op.idempotencyKey,
          success: false,
          ...(classified
            ? { status: classified.status, constraint: classified.constraint }
            : {}),
          // ✅ (2026-12-23) الخام في السجل أعلاه؛ الرد نص آمن فقط.
          error: publicPushErrorMessage(String(err)),
        });
      }
    }

    // ─── Realtime broadcast (plan phase 3) ────────────────────
    // Best-effort and AFTER the push is durably recorded: a broadcast
    // failure must never fail the push (realtime is an optimization —
    // devices still converge via auto-sync/delta cursor).
    if (broadcast && touched.size > 0) {
      try {
        await Promise.all(
          [...touched.entries()].map(([entity, info]) =>
            broadcast({
              type: 'change',
              entity,
              entityId: info.entityId,
              operation: info.operation,
              deviceId: info.deviceId,
              timestamp: Date.now(),
            })
          )
        );
      } catch (err) {
        console.error('[SYNC/PUSH] Realtime broadcast failed (push unaffected):', err);
      }
    }

    const successCount = results.filter((r) => r.success).length;
    const failureCount = results.length - successCount;

    return jsonResponse({
      results,
      summary: {
        total: results.length,
        success: successCount,
        failed: failureCount,
        skipped: results.filter((r) => r.skipped).length,
      },
      server_time: Math.floor(Date.now() / 1000),
    });
  } catch (err) {
    console.error('[SYNC/PUSH] Error:', err);
    return jsonResponse({ error: 'Push failed' }, 500);
  }
}

// ─── Sync Log Handler ─────────────────────────────────────────

export async function handleSyncLog(
  request: Request,
  db: Database,
  ctx: AuthContext
): Promise<Response> {
  try {
    const url = new URL(request.url);
    // ✅ (fix W-min2) منع القيم السالبة: LIMIT سالب في SQLite = بلا حدّ
    const limit = Math.max(1, Math.min(parseInt(url.searchParams.get('limit') || '50', 10) || 50, 200));
    // offset كذلك: سالب أو غير رقمي (NaN يُربَط بـD1 كما هو) يُصفَّر.
    const offset = Math.max(0, parseInt(url.searchParams.get('offset') || '0', 10) || 0);

    // Note: sync log reads go through the typed Database layer
    const logs = await db.getSyncLog(limit, offset);

    return jsonResponse({
      logs,
      limit,
      offset,
    });
  } catch (err) {
    console.error('[SYNC/LOG] Error:', err);
    return jsonResponse({ error: 'Failed to fetch sync log' }, 500);
  }
}

// ─── Migration Handler (raw SQL batch insert) ─────────────────
// Accepts raw SQL INSERT statements (gzipped) and executes them
// directly via D1 batch API. This bypasses the per-operation validation
// loop and uses D1's native batch insert for ~10x speed improvement.
//
// ✅ (2026-12-19) `INSERT OR REPLACE` مرفوض هنا: كان يستبدل الصف
// كاملاً متجاوزاً حراس الحداثة/النسخة ويحيي قبوراً خلف المؤشرات.
// إعادة المحاولة الآمنة بـINSERT OR IGNORE (لا يمس قائماً/قبراً)،
// وdevices خارج الأهداف. version الملوثة تُثبَّت عند السقف بعد كل
// دفعة عبر sanitizeMigrateVersions.
//
// Expected request:
//   POST /api/sync/migrate
//   Headers: Content-Encoding: gzip, Content-Type: application/sql
//   Body: gzipped SQL string like:
//     INSERT OR IGNORE INTO rooms (local_uuid, room_number, ...) VALUES
//       ('uuid1', '101', ...),
//       ('uuid2', '102', ...),
//       ...;
//     INSERT OR IGNORE INTO bookings (...) VALUES (...);
//
// Response: { success: true, rowsInserted: N, errors: [...] }

export async function handleMigrate(
  request: Request,
  db: Database,
  ctx: AuthContext
): Promise<Response> {
  // ✅ عزل الأدوار (بند 4): الترحيل الخام يتجاوز
  // الدمج والنسخة والحراس بطبيعته — مدير/مشرف فقط، ويُرفض قبل
  // قراءة الجسم أصلاً. خدمة المزامنة/الترحيل مدير فلا تنكسر.
  if (!canUsePrivilegedEndpoint(ctx.role)) {
    return jsonResponse(
      { error: 'Manager or admin role required for migration' },
      403
    );
  }
  try {
    // ─── Size limit: allow up to 10MB for migration batches ───
    // ✅ P1 (2026-09-24) سقف مزدوج موحّد عبر القارئ المحدود: مضغوط
    // (ببايتات الشبكة الفعلية حتى بغياب Content-Length) + مفكوك —
    // نفس حماية gzip bomb في /sync/push.
    let sqlText: string;
    try {
      sqlText = await readBodyTextWithLimit(
        request,
        10 * 1024 * 1024,
        10 * 1024 * 1024
      );
    } catch (err) {
      if (err instanceof PayloadTooLargeError) {
        return jsonResponse(
          { error: `Payload too large (max 10MB ${err.message})` },
          413
        );
      }
      throw err;
    }

    if (!sqlText || sqlText.trim().length === 0) {
      return jsonResponse({ error: 'Empty SQL body' }, 400);
    }

    // ─── Security: per-statement INSERT whitelist ─────────────
    // The old check (first statement starts with INSERT + `;\s*KEYWORD`
    // regex) was bypassable with SQL comments: `;/**/DELETE FROM users`
    // slipped past the regex and was then executed. Every statement is now
    // individually validated to be a plain INSERT into a whitelisted entity
    // table — any comment or other prefix fails the regex and the whole
    // batch is rejected BEFORE anything executes.
    // devices خارج الترحيل الخام: تسجيله له مساره المحروس، وكتابة
    // CI/محاكي فيه كانت تلوث سجل الإنتاج.
    const validTargets = new Set<string>(
      SYNC_ENTITY_TABLES.filter((t) => t !== 'devices')
    );
    const statements = splitSqlStatements(sqlText);

    if (statements.length === 0) {
      return jsonResponse({ error: 'Empty SQL body' }, 400);
    }
    if (statements.length > MAX_MIGRATE_STATEMENTS) {
      return jsonResponse(
        { error: `Too many statements (max ${MAX_MIGRATE_STATEMENTS} per batch)` },
        400
      );
    }

    // ✅ (ملحق المراجعة 2026-09-17): جمع الجداول الملموسة أثناء التحقق —
    // تُستخدم لاحقاً لتمريرة تطهير version بعد التنفيذ (انظر أسفل).
    const touchedTables = new Set<string>();
    for (let i = 0; i < statements.length; i++) {
      const stmt = statements[i] ?? '';
      if (!isAllowedMigrateStatement(stmt, validTargets)) {
        return jsonResponse(
          {
            error:
              'Only INSERT [OR IGNORE] INTO <entity> (cols) VALUES (literals) statements are allowed (OR REPLACE is rejected: it bypasses freshness guards and revives tombstones)',
            statement_index: i + 1,
          },
          400
        );
      }
      const target = MIGRATE_INSERT_RE.exec(stmt)?.[1];
      if (target) touchedTables.add(target);
    }

    // ─── Execute via D1 batch API in atomic chunks (plan 2.6) ─
    // Each chunk of ≤50 statements runs through db.batch() which is
    // ATOMIC in D1: either the whole chunk commits or none of it does.
    // Per-statement run() previously allowed partial imports (half a
    // multi-row INSERT committed) with no way for the client to know
    // which rows landed. On chunk failure we stop immediately — every
    // statement is INSERT [OR IGNORE] (idempotent; OR REPLACE is
    // rejected above), so the client can safely retry the batch.
    const MIGRATE_CHUNK_SIZE = 50;
    const d1Db = db.raw;
    let rowsInserted = 0;
    let statementsExecuted = 0;
    const errors: string[] = [];

    console.log(`[MIGRATE] Received ${statements.length} SQL statements, ` +
      `${sqlText.length} bytes decompressed`);

    for (let start = 0; start < statements.length; start += MIGRATE_CHUNK_SIZE) {
      const chunk = statements.slice(start, start + MIGRATE_CHUNK_SIZE);
      try {
        const results = await d1Db.batch(
          chunk.map((stmt) => d1Db.prepare(stmt + ';'))
        );
        for (const result of results) {
          // batch() returns one result per statement with meta.changes
          const meta = (result as { meta?: { changes?: number } }).meta;
          if (meta && typeof meta.changes === 'number') {
            rowsInserted += meta.changes;
          }
        }
        statementsExecuted += chunk.length;
      } catch (err) {
        const errMsg = String(err).slice(0, 300);
        const chunkNo = Math.floor(start / MIGRATE_CHUNK_SIZE) + 1;
        // ✅ (2026-12-23) تفاصيل SQL في السجل التالي فقط — الرد عام.
        errors.push(
          `Chunk ${chunkNo} (statements ${start + 1}-${start + chunk.length}) aborted atomically`
        );
        console.error(`[MIGRATE] Chunk ${chunkNo} failed:`, errMsg);
        break; // fail-fast — retry is safe (idempotent INSERTs)
      }
    }

    console.log(`[MIGRATE] Done: ${rowsInserted} rows inserted, ` +
      `${statementsExecuted}/${statements.length} statements executed, ` +
      `${errors.length} errors`);

    // ✅ Advance the sync clock past migrated timestamps so subsequent
    // server-side allocations remain strictly greater than migrated rows
    // (keeps the integer pull cursor lossless after bulk import).
    // ✅ (2026-12-25) فشل التقدّم فشل صريح لا تحذير: لو رددنا نجاحاً
    // والساعة لم تتجاوز طوابع الصفوف المُرحَّلة، فجهاز سحبها ورفع
    // مؤشره فوقها قد يتجاوز كتابات لاحقة تُخصَّص بطوابع أدنى من
    // مؤشره فلا يراها بالسحب الدلتا أبداً (فقد صامت). الرد 500 +
    // success:false مع عدّادات ما نُفّذ فعلاً؛ إعادة إرسال الدفعة
    // نفسها آمنة (INSERT OR IGNORE) وتعيد محاولة التقدّم.
    let syncClockAdvanced = true;
    try {
      await db.advanceSyncClock(await db.maxUpdatedAtAcrossEntities());
    } catch (clockErr) {
      syncClockAdvanced = false;
      errors.push(
        'sync_clock advance failed after migration; rows already inserted stay, ' +
          'retry the same batch (idempotent) before pulling'
      );
      console.error(
        JSON.stringify({
          event: 'migrate_sync_clock_advance_failed',
          rows_inserted: rowsInserted,
          statements_executed: statementsExecuted,
          statements_total: statements.length,
          error: clockErr instanceof Error ? clockErr.message : String(clockErr),
        })
      );
    }

    // ✅ (ملحق المراجعة 2026-09-17): تمريرة تطهير بعد الترحيل —
    // الترحيل الخام يحمل version العميل حرفياً (تاريخياً عبر
    // INSERT OR REPLACE المرفوض الآن؛ دليل حي: rooms
    // 1e12+n، وإعادة حقن 9999 في payments بتاريخ 2026-09-17 01:27 UTC
    // بلا أثر في sync_log). القيم فوق MAX_SANE_VERSION تُعاد إلى 1
    // بعد كل دفعة كي لا يُعاد تلويث الصفوف المصحَّحة يدوياً. الفشل هنا
    // غير فادح (الحارس في updateRecord يلتقطها لاحقاً عند أول تعديل).
    let versionsSanitized = 0;
    if (touchedTables.size > 0) {
      try {
        versionsSanitized = await db.sanitizeMigrateVersions([
          ...touchedTables,
        ]);
        if (versionsSanitized > 0) {
          console.warn(
            `[MIGRATE] sanitized ${versionsSanitized} row(s) with polluted version (>1e6) across ${touchedTables.size} table(s)`
          );
        }
      } catch (sanErr) {
        console.warn('[MIGRATE] version sanitize pass failed:', sanErr);
      }
    }

    return jsonResponse(
      {
        success: errors.length === 0,
        rowsInserted,
        statementsExecuted,
        statementsTotal: statements.length,
        abortedEarly: statementsExecuted < statements.length,
        versionsSanitized,
        syncClockAdvanced,
        errors: errors.slice(0, 20), // Limit errors to first 20 to avoid huge response
        totalErrors: errors.length,
        server_time: Math.floor(Date.now() / 1000),
      },
      // فشل تقدّم الساعة وحده يرفع الحالة إلى 500 (عطل خادمي قابل
      // لإعادة المحاولة)؛ أخطاء الدفعات تبقى 200 + success:false
      // كما كان العقد، لأن العميل يقرأ عدّاداتها ويعيد المحاولة.
      syncClockAdvanced ? 200 : 500
    );
  } catch (err) {
    console.error('[MIGRATE] Error:', err);
    return jsonResponse(
      { error: 'Migration failed' },
      500
    );
  }
}

// ─── Conflicts Handler ────────────────────────────────────────

export async function handleConflicts(
  request: Request,
  db: Database,
  ctx: AuthContext
): Promise<Response> {
  try {
    const url = new URL(request.url);
    // ✅ (fix W-min2) منع القيم السالبة: LIMIT سالب في SQLite = بلا حدّ
    const limit = Math.max(1, Math.min(parseInt(url.searchParams.get('limit') || '50', 10) || 50, 200));

    // Note: conflicts reads go through the typed Database layer
    const conflicts = await db.getConflicts(limit);

    return jsonResponse({
      conflicts,
      limit,
    });
  } catch (err) {
    console.error('[SYNC/CONFLICTS] Error:', err);
    return jsonResponse({ error: 'Failed to fetch conflicts' }, 500);
  }
}

// ─── Helper ───────────────────────────────────────────────────

// ✅ P2 (2026-09-24) توحيد CORS: كان هذا الملف يرسل '*' دائماً بينما
// index.ts يستخدم env.CORS_ORIGIN. المصدر الآن واحد — index.ts يضبطه
// مرة لكل نشر (قيمة ثابتة لكل deployment) فتتطابق رؤوس كل الاستجابات.
// القيمة الافتراضية '*' تحافظ على سلوك الاستدعاءات المباشرة في الاختبارات
// (CORS لا يؤثر على عملاء Dart/Android أصلاً).
let syncCorsOrigin = '*';

export function setSyncCorsOrigin(origin: string | undefined): void {
  if (typeof origin === 'string' && origin.length > 0) {
    syncCorsOrigin = origin;
  }
}

function jsonResponse(data: unknown, status: number = 200): Response {
  return new Response(JSON.stringify(data), {
    status,
    headers: {
      'Content-Type': 'application/json',
      'Access-Control-Allow-Origin': syncCorsOrigin,
      'Access-Control-Allow-Methods': 'GET, POST, PUT, DELETE, OPTIONS',
      'Access-Control-Allow-Headers': 'Authorization, Content-Type',
    },
  });
}
