// ═══════════════════════════════════════════════════════════════
//  actor-access.ts — إعادة فحص صلاحية منشئ العملية خادمياً
//
//  أجهزة المزامنة تدفع بحساب خدمة مدير، فبوابة الدور في access.ts
//  لا ترى المستخدم البشري الذي أنشأ العملية على الجهاز. عملية
//  حساسة أُنشئت أوفلاين ثم سُحبت صلاحية صاحبها (أو عُطّل حسابه)
//  قبل إعادة الاتصال كانت تُقبل في D1 رغم السحب.
//
//  العقد (متفق عليه مع العميلين): كل عملية push قد تحمل
//    actor: { appUserUuid: string, credentialsVersion: number }
//  اختيارياً — غيابه (أو null من serializeNulls) = السلوك الحالي
//  تماماً، فلا ينكسر عميل قديم ولا حساب admin المدمج بلا صف
//  app_users. عند حضوره يُفحص الحساب بحالته الحالية في D1 (لا
//  نسخة العميل): غائب/محذوف/معطّل → رفض كل عملية، وعملية حساسة
//  بلا صلاحيتها الحالية → رفض، وكلاهما status:'permission_revoked'
//  بلا أي كتابة. اختلاف credentialsVersion وحده لا يرفض: تغيّر
//  كلمة مرور/مفتاح آخر مع بقاء الصلاحية يبقى قبولاً — الفحص على
//  الحالة الحالية لا على رقم النسخة.
//
//  قواعد الصلاحيات حرفياً من كتالوج العميل (Kotlin AuthUser
//  المطابق Dart AuthLocalStore): isAdmin = user_type 'admin' أو
//  مفتاح 'all'، والدور الإداري admin/manager/supervisor/'all'،
//  وcanPerform(module,'update') = دخول الوحدة (مفتاح الوحدة أو
//  أي module.*) مع دور إداري أو مفتاح module.update الصريح.
//
//  إعادة التشغيل idempotent ليست هنا: handlePush يتخطى هذا الفحص
//  إن وُجدت مطالبة idempotency_log للمفتاح، فعملية سبق التزامها
//  تعيد نتيجتها المحفوظة ولا تُرفض بسحب لاحق.
// ═══════════════════════════════════════════════════════════════

import { EXPENSE_KINDS } from './expense-kind';

/** منشئ العملية على الجهاز كما يرسله العميل (اختياري على السلك). */
export interface PushActor {
  appUserUuid: string;
  credentialsVersion: number;
}

/** صف app_users الحالي في D1 — الحقول التي يحكم بها الفحص فقط. */
export interface ActorAccountRow {
  user_type?: unknown;
  permissions?: unknown;
  active?: unknown;
  deleted_at?: unknown;
}

/** شكل العملية الذي يحتاجه تحديد الحساسية — بلا اعتماد على database.ts. */
export interface ActorCheckedOperation {
  entity: string;
  operation: string;
  data: Record<string, unknown>;
  base?: Record<string, unknown> | null;
}

const MAX_ACTOR_UUID_LENGTH = 256;

/**
 * شكل actor على السلك: غائب/null = لا فحص (توافق خلفي). حاضر بشكل
 * فاسد = خطأ تحقق صريح لا تجاهل صامت — تجاهله كان سيحوّل عميلاً
 * يظن أنه يرسل هويته إلى مسار بلا فحص دون أن يعلم أحد.
 */
export function validateActorShape(actor: unknown): string | null {
  if (actor === undefined || actor === null) return null;
  if (typeof actor !== 'object' || Array.isArray(actor)) {
    return 'actor must be an object when present';
  }
  const { appUserUuid, credentialsVersion } = actor as Record<string, unknown>;
  if (
    typeof appUserUuid !== 'string' ||
    appUserUuid.length === 0 ||
    appUserUuid.trim() !== appUserUuid
  ) {
    return 'actor.appUserUuid is required as the app_users local_uuid';
  }
  if (appUserUuid.length > MAX_ACTOR_UUID_LENGTH) {
    return `actor.appUserUuid too long (max ${MAX_ACTOR_UUID_LENGTH})`;
  }
  if (
    typeof credentialsVersion !== 'number' ||
    !Number.isInteger(credentialsVersion) ||
    credentialsVersion < 0
  ) {
    return 'actor.credentialsVersion must be a non-negative integer';
  }
  return null;
}

/**
 * permissions في D1: نص JSON لقائمة ('["dashboard"]' كما يكتبها
 * العميلان) أو نص مفصول بفواصل (الصيغة القديمة التي يقرأها
 * Kotlin parsePermissions) أو قائمة فعلية إن وصلت كذلك. JSON فاسد
 * = قائمة فارغة (إغلاق آمن، كسلوك العميل) لا منح ضمني.
 */
export function parseActorPermissions(raw: unknown): string[] {
  const clean = (values: unknown[]): string[] =>
    values
      .filter((v): v is string => typeof v === 'string')
      .map((v) => v.trim())
      .filter((v) => v.length > 0);
  if (Array.isArray(raw)) return clean(raw);
  if (typeof raw !== 'string') return [];
  const text = raw.trim();
  if (text.length === 0) return [];
  if (text.startsWith('[')) {
    try {
      const parsed: unknown = JSON.parse(text);
      return Array.isArray(parsed) ? clean(parsed) : [];
    } catch {
      return [];
    }
  }
  return clean(text.split(','));
}

/** بوابات العمليات الحساسة — بمفاتيح الكتالوج نفسها. */
export type ActorGate =
  | 'payments.discount'
  | 'payments.void'
  | 'employees.withdraw'
  | 'debts.settle'
  | 'notes.complete'
  | 'bookings.checkout';

const GATE_LABELS: Record<ActorGate, string> = {
  'payments.discount': 'خصم/تعديل سعر الحجز (payments.discount)',
  'payments.void': 'إلغاء دفعة (payments.void)',
  'employees.withdraw': 'سلفة/سحب/خصم موظف (employees.withdraw)',
  'debts.settle': 'سداد دين (debts.settle)',
  'notes.complete': 'إنجاز ملاحظة (notes.complete)',
  'bookings.checkout': 'تسجيل مغادرة (bookings.checkout)',
};

/**
 * أنواع مصروف الراتب الصريحة في عقد expense_kind: سلفة/قسط/سحب/
 * خصم — كلها مال موظف يخرج أو يُخصم، فيحكمها مفتاح السحب نفسه
 * كي لا يكون مصروف «رواتب» المرآة التفافاً حول salary_withdrawals.
 * يُشتق من EXPENSE_KINDS فيبقى متزامناً مع العقد. النوع الغائب
 * (عميل قديم يُصنَّف من expense_type عند التخزين) لا يُبوَّب هنا:
 * التبوّب على النوع الصريح المرسل فقط.
 */
const SALARY_EXPENSE_KINDS: ReadonlySet<string> = new Set(
  [...EXPENSE_KINDS].filter((kind) => kind.startsWith('salary_'))
);

function isEmptyCheckoutValue(value: unknown): boolean {
  return value === null || value === undefined || String(value).trim() === '';
}

/**
 * البوابة الحساسة لهذه العملية إن وُجدت، بنطاق الكتالوج حرفياً:
 * تعديلات السعر وسحوبات الراتب أي عملية، إلغاء الدفعة إنشاء/
 * تحديث، وسداد الدين/إنجاز الملاحظة تحديث، والمغادرة انتقال
 * actual_checkout من فارغ في base إلى قيمة في data — بلا base
 * (عميل قديم) لا فحص مغادرة خاص، ويبقى فحص الحساب النشط وحده.
 */
export function actorGateForOperation(
  op: ActorCheckedOperation
): ActorGate | null {
  switch (op.entity) {
    case 'booking_price_adjustments':
      return 'payments.discount';
    case 'payment_voids':
      return op.operation === 'create' || op.operation === 'update'
        ? 'payments.void'
        : null;
    case 'salary_withdrawals':
      return 'employees.withdraw';
    case 'expenses':
      return typeof op.data.expense_kind === 'string' &&
        SALARY_EXPENSE_KINDS.has(op.data.expense_kind)
        ? 'employees.withdraw'
        : null;
    case 'debts':
      return op.operation === 'update' ? 'debts.settle' : null;
    case 'booking_notes':
      return op.operation === 'update' ? 'notes.complete' : null;
    case 'bookings':
      return op.operation === 'update' &&
        op.base != null &&
        typeof op.base === 'object' &&
        !Array.isArray(op.base) &&
        isEmptyCheckoutValue(op.base.actual_checkout) &&
        !isEmptyCheckoutValue(op.data.actual_checkout)
        ? 'bookings.checkout'
        : null;
    default:
      return null;
  }
}

interface ActorAccount {
  userType: string;
  permissions: string[];
}

function isAdmin(account: ActorAccount): boolean {
  return account.userType === 'admin' || account.permissions.includes('all');
}

/** Dart/Kotlin canManageRecords: admin/manager/supervisor أو 'all'. */
function canManageRecords(account: ActorAccount): boolean {
  return (
    account.userType === 'admin' ||
    account.userType === 'manager' ||
    account.userType === 'supervisor' ||
    account.permissions.includes('all')
  );
}

/**
 * Dart AuthLocalStore.canPerform(module, 'update') حرفياً: دخول
 * الوحدة شرط أول (مفتاح الوحدة القديم أو أي module.*)، ثم دور
 * إداري أو مفتاح module.update الصريح. دور إداري بلا دخول وحدة
 * لا يمنح، ومفتاح الوحدة وحده لغير الإداري لا يمنح.
 */
function canPerformUpdate(account: ActorAccount, module: string): boolean {
  if (isAdmin(account)) return true;
  const canEnter =
    account.permissions.includes(module) ||
    account.permissions.some((p) => p.startsWith(`${module}.`));
  if (!canEnter) return false;
  return (
    canManageRecords(account) ||
    account.permissions.includes(`${module}.update`)
  );
}

/** منح البوابة بقواعد AuthUser الحساسة حرفياً (لا وراثة ضمنية). */
function gateAllowed(account: ActorAccount, gate: ActorGate): boolean {
  const has = (key: string): boolean => account.permissions.includes(key);
  switch (gate) {
    case 'payments.discount':
      // المدير/'all' أو المفتاح الصريح فقط — لا الدور الإداري.
      return isAdmin(account) || has('payments.discount');
    case 'payments.void':
      return isAdmin(account) || canManageRecords(account) || has('payments.void');
    case 'employees.withdraw':
      return isAdmin(account) || has('employees.withdraw');
    case 'debts.settle':
      return (
        isAdmin(account) || has('debts.settle') || canPerformUpdate(account, 'debts')
      );
    case 'notes.complete':
      return (
        isAdmin(account) ||
        has('notes.complete') ||
        canPerformUpdate(account, 'notes')
      );
    case 'bookings.checkout':
      return (
        isAdmin(account) ||
        has('bookings.checkout') ||
        canPerformUpdate(account, 'bookings')
      );
  }
}

export type ActorVerdict = { ok: true } | { ok: false; error: string };

/**
 * حكم العملية بحالة الحساب الحالية في D1: غائب/محذوف أو معطّل
 * يرفض كل عملية (حساب سُحبت هويته لا يكتب شيئاً جديداً)، وعملية
 * حساسة بلا منحها الحالي تُرفض، وما عدا ذلك يمضي — العملية
 * العادية من حساب نشط بلا مفاتيح خاصة تُقبل كما أُنشئت أوفلاين.
 * credentialsVersion لا يدخل الحكم إطلاقاً (انظر رأس الملف).
 */
export function evaluateActorAccess(
  row: ActorAccountRow | null,
  op: ActorCheckedOperation
): ActorVerdict {
  if (!row || row.deleted_at != null) {
    return {
      ok: false,
      error:
        'رُفضت العملية: حساب المستخدم الذي أنشأها غير موجود أو محذوف، ' +
        'فسُحبت صلاحيته ولا تُقبل عملياته — لم تُحفظ العملية',
    };
  }
  // active في D1 عدد 1/0؛ أي قيمة لا تُقرأ موجبة (0/فارغ/فاسد)
  // تُعامل تعطيلاً — إغلاق آمن لا منح عند الشك.
  if (!(Number(row.active) > 0)) {
    return {
      ok: false,
      error:
        'رُفضت العملية: حساب المستخدم الذي أنشأها معطّل، ' +
        'فلا تُقبل عملياته حتى إعادة تفعيله — لم تُحفظ العملية',
    };
  }
  const gate = actorGateForOperation(op);
  if (gate === null) return { ok: true };
  const account: ActorAccount = {
    userType: typeof row.user_type === 'string' ? row.user_type : '',
    permissions: parseActorPermissions(row.permissions),
  };
  if (gateAllowed(account, gate)) return { ok: true };
  return {
    ok: false,
    error:
      `رُفضت العملية: لم تعد لدى حساب المستخدم صلاحية ${GATE_LABELS[gate]} ` +
      '(سُحبت صلاحيته بعد إنشاء العملية) — لم تُحفظ العملية',
  };
}
