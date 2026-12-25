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
//  تماماً لحساب خدمة مدير/مشرف (عملاء قدامى وadmin المدمج بلا صف
//  app_users)، لكن عملية حساسة بلا actor من JWT غير مميّز (staff)
//  تُرفض في handlePush: لا هوية بشرية يمكن فحصها أصلاً. عند حضور
//  actor يُفحص الحساب بحالته الحالية في D1 (لا نسخة العميل):
//  غائب/محذوف/معطّل → رفض كل عملية، ونسخة اعتمادات لا تطابق
//  الحالية → رفض (كل تغيير كلمة/صلاحية/تفعيل يرفع النسخة في
//  العميل، وجلسته نفسها تُقطع عند اختلافها — فعملية بنسخة قديمة
//  أُنشئت بجلسة لم تعد صالحة؛ إعادة المحاولة اليدوية بعد الدخول
//  الجديد تعيد ختم actor بالنسخة الحالية)، وعملية حساسة بلا
//  صلاحيتها الحالية → رفض، وكلها status:'permission_revoked'
//  بلا أي كتابة للعملية (مع سجل تدقيق في sync_conflicts).
//
//  حدّ صريح لا يُدّعى إغلاقه: actor ادعاء من العميل لا يربطه شيء
//  بـJWT — حساب خدمة المزامنة مشترك بين البشر على الجهاز، ولا
//  توجد في البروتوكول الحالي هوية جلسة بشرية موقّعة يمكن التحقق
//  منها دون كسر العملاء القدامى والأوفلاين متعدد المستخدمين.
//  من يملك توكن خدمة مدير يستطيع إغفال actor أو ادعاء UUID مدير
//  بنسخته الحالية. الفحص هنا حدّ سحب صلاحية (revocation) لا حدّ
//  تفويض (authorization) ضد حامل توكن الخدمة؛ إغلاقه الكامل
//  يحتاج توكن جلسة بشرية موقّعاً من الخادم لكل app_user (تغيير
//  عقد عميلين) — قرار مالك مؤجل، لا يُخفى هنا.
//
//  ضد TOCTOU: الفحص المسبق في handlePush للرسالة والتدقيق فقط؛
//  الحسم عند الالتزام — buildActorCommitGuard يبني شرط SQL على
//  صف app_users الحالي (نشط + نسخة مطابقة + منح كل بوابة) يُدمج
//  في عبارة مطالبة idempotency داخل الـbatch الذري نفسه، والطفرة
//  مشروطة بوجود المطالبة، فسحبٌ بين الفحص والالتزام يمنع الكتابة.
//
//  تحديد البوابات يقارن بصف D1 الحالي (existing) لا بـbase
//  العميل: base قابلة للادعاء (مغادرة «من فارغ» مزيفة)، بينما
//  الانتقال الحقيقي (actual_checkout/discount/is_voided/نوع
//  مصروف الراتب) يُقاس من الحالة المخزنة. غياب existing
//  (undefined) = مسار وحدة/قديم: يُستخدم base للمغادرة فقط.
//
//  قواعد الصلاحيات حرفياً من كتالوج العميل (Kotlin AuthUser
//  المطابق Dart AuthLocalStore): isAdmin = user_type 'admin' أو
//  مفتاح 'all'، والدور الإداري admin/manager/supervisor/'all'،
//  وcanPerform(module,action) = دخول الوحدة (مفتاح الوحدة أو أي
//  module.*) مع دور إداري أو مفتاح module.action الصريح.
//
//  إعادة التشغيل idempotent ليست هنا: handlePush يتخطى هذا الفحص
//  إن وُجدت مطالبة idempotency_log للمفتاح، فعملية سبق التزامها
//  تعيد نتيجتها المحفوظة ولا تُرفض بسحب لاحق.
// ═══════════════════════════════════════════════════════════════

import { EXPENSE_KINDS, legacyExpenseKind } from './expense-kind';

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
  credentials_version?: unknown;
}

/** شكل العملية الذي يحتاجه تحديد الحساسية — بلا اعتماد على database.ts. */
export interface ActorCheckedOperation {
  entity: string;
  operation: string;
  data: Record<string, unknown>;
  base?: Record<string, unknown> | null;
  /**
   * صف D1 الحالي للكيان (بالـlocal_uuid) كما قرأه handlePush قبل
   * التنفيذ: كائن = قائم، null = غائب فعلاً، undefined = لم يُقرأ
   * (وحدة اختبار/مسار قديم) فيُرجع لـbase في المغادرة وحدها.
   */
  existing?: Record<string, unknown> | null;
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
  | 'bookings.checkout'
  // حذف سجل مالي: قاعدة canPerform(module,'delete') في الكتالوج
  // (دور إداري مع دخول الوحدة أو مفتاح module.delete الصريح) —
  // حذف دفعة/مصروف كان يمر خارج البوابات الست كلها.
  | 'payments.delete'
  | 'expenses.delete';

const GATE_LABELS: Record<ActorGate, string> = {
  'payments.discount': 'خصم/تعديل سعر الحجز (payments.discount)',
  'payments.void': 'إلغاء دفعة (payments.void)',
  'employees.withdraw': 'سلفة/سحب/خصم موظف (employees.withdraw)',
  'debts.settle': 'سداد دين (debts.settle)',
  'notes.complete': 'إنجاز ملاحظة (notes.complete)',
  'bookings.checkout': 'تسجيل مغادرة (bookings.checkout)',
  'payments.delete': 'حذف دفعة (payments.delete)',
  'expenses.delete': 'حذف مصروف (expenses.delete)',
};

/**
 * أنواع مصروف الراتب الصريحة في عقد expense_kind: سلفة/قسط/سحب/
 * خصم — كلها مال موظف يخرج أو يُخصم، فيحكمها مفتاح السحب نفسه
 * كي لا يكون مصروف «رواتب» المرآة التفافاً حول salary_withdrawals.
 * يُشتق من EXPENSE_KINDS فيبقى متزامناً مع العقد.
 */
const SALARY_EXPENSE_KINDS: ReadonlySet<string> = new Set(
  [...EXPENSE_KINDS].filter((kind) => kind.startsWith('salary_'))
);

function isEmptyValue(value: unknown): boolean {
  return value === null || value === undefined || String(value).trim() === '';
}

function truthyFlag(value: unknown): boolean {
  return value === true || Number(value) === 1 || value === '1';
}

function numOr(value: unknown, fallback: number): number {
  const n = Number(value);
  return Number.isFinite(n) ? n : fallback;
}

/** حذف صريح أو حذف ناعم بتحديث يحمل deleted_at رقمياً. */
function isDeleteOperation(op: ActorCheckedOperation): boolean {
  return (
    op.operation === 'delete' ||
    (op.operation === 'update' && typeof op.data.deleted_at === 'number')
  );
}

/**
 * نوع المصروف الفعّال كما سيُخزَّن: الصريح المرسل، وإلا نوع الصف
 * القائم في D1 (التحديث بلا نوع يحفظه خادمياً)، وإلا الاشتقاق
 * الإرثي من expense_type كما يفعله مسار التخزين عند الإنشاء —
 * مصروف راتب بلا expense_kind صريح كان يُشتق ويُخزن بلا بوابة.
 */
function effectiveExpenseKind(op: ActorCheckedOperation): string {
  if (typeof op.data.expense_kind === 'string') return op.data.expense_kind;
  const existingKind = op.existing?.expense_kind;
  if (typeof existingKind === 'string' && existingKind.length > 0) {
    return existingKind;
  }
  return legacyExpenseKind(op.data);
}

function isSalaryExpense(op: ActorCheckedOperation): boolean {
  if (SALARY_EXPENSE_KINDS.has(effectiveExpenseKind(op))) return true;
  // إعادة تصنيف مصروف راتب قائم إلى عادي (أو حذف مرآته) فعلٌ في
  // مال موظف ولو كان النوع الوارد عادياً — البوابة على الأصل أيضاً.
  const existingKind = op.existing?.expense_kind;
  return typeof existingKind === 'string' && SALARY_EXPENSE_KINDS.has(existingKind);
}

const SETTLED_DEBT_STATUSES: ReadonlySet<string> = new Set([
  'settled',
  'paid',
  'closed',
  'مسدد',
  'مسددة',
  'مدفوع',
  'مغلق',
]);

function debtCreatedSettled(data: Record<string, unknown>): boolean {
  if (truthyFlag(data.is_settled) || truthyFlag(data.settlement_confirmed)) {
    return true;
  }
  if (
    typeof data.status === 'string' &&
    SETTLED_DEBT_STATUSES.has(data.status.trim().toLowerCase())
  ) {
    return true;
  }
  const total = numOr(data.total_amount ?? data.amount, 0);
  const paid = numOr(data.paid_amount, 0);
  return total > 0 && paid >= total;
}

/**
 * كل بوابات العملية الحساسة (عملية واحدة قد تحمل خصماً ومغادرة
 * معاً، ففحص بوابة واحدة كان التفافاً على الأخرى). الانتقالات
 * تُقاس من صف D1 الحالي (existing) لا من base العميل؛ وبلا
 * existing مقروء تُستخدم base للمغادرة وحدها كالسابق.
 */
export function actorGatesForOperation(
  op: ActorCheckedOperation
): ActorGate[] {
  const gates: ActorGate[] = [];
  const add = (gate: ActorGate): void => {
    if (!gates.includes(gate)) gates.push(gate);
  };
  const existing = op.existing;
  switch (op.entity) {
    case 'booking_price_adjustments':
    case 'price_adjustments':
      add('payments.discount');
      break;
    case 'payment_voids':
      // إنشاء/تعديل/حذف سجل الإلغاء كلها أفعال إلغاء: حذف سجل
      // الإلغاء يُحيي الدفعة فعلياً فلا يمر بلا بوابة.
      add('payments.void');
      break;
    case 'salary_withdrawals':
      add('employees.withdraw');
      break;
    case 'expenses':
      if (isDeleteOperation(op)) {
        add(isSalaryExpense(op) ? 'employees.withdraw' : 'expenses.delete');
      } else if (isSalaryExpense(op)) {
        add('employees.withdraw');
      }
      break;
    case 'payments':
      if (isDeleteOperation(op)) {
        add('payments.delete');
        break;
      }
      // إبطال مباشر على صف الدفعة (is_voided) التفاف حول
      // payment_voids إن مر بلا بوابة الإلغاء.
      if (
        truthyFlag(op.data.is_voided) &&
        !(existing && truthyFlag(existing.is_voided))
      ) {
        add('payments.void');
      }
      if (
        'discount_amount' in op.data &&
        numOr(op.data.discount_amount, 0) !==
          numOr(existing?.discount_amount, 0)
      ) {
        add('payments.discount');
      }
      break;
    case 'debts':
      // تحديث/حذف دين سدادٌ أو محو مستحق؛ وإنشاء دين بحالة مسددة
      // سدادٌ مقنّع — كلها ببوابة السداد. إنشاء دين مفتوح عادي.
      if (op.operation !== 'create' || debtCreatedSettled(op.data)) {
        add('debts.settle');
      }
      break;
    case 'booking_notes':
      // إنشاء ملاحظة غير نشطة إنجاز مقنّع؛ والتحديث/الحذف كما كانا.
      if (
        op.operation !== 'create' ||
        ('is_active' in op.data && !truthyFlag(op.data.is_active))
      ) {
        add('notes.complete');
      }
      break;
    case 'shift_notes':
      // الإنجاز الفعلي في العميل تعليم shift_notes مقروءة
      // (is_read) — إنشاؤها مقروءة أو تعليمها أو حذفها بلا بوابة
      // كان التفافاً، بينما booking_notes وحدها كانت محروسة.
      if (
        isDeleteOperation(op) ||
        (truthyFlag(op.data.is_read) &&
          !(existing && truthyFlag(existing.is_read)))
      ) {
        add('notes.complete');
      }
      break;
    case 'bookings': {
      if (isDeleteOperation(op)) break;
      // خصم مباشر على الحجز التفاف حول booking_price_adjustments:
      // تغيّر discount عن المخزن (أو إنشاء بخصم) ببوابة الخصم،
      // وتغيّر نوعه/بدايته أثناء خصم قائم/وارد كذلك. لقطة كاملة
      // بخصم لم يتغير لا تُبوَّب فلا تنكسر التحديثات العادية.
      if ('discount' in op.data) {
        const incoming = numOr(op.data.discount, 0);
        const stored = numOr(existing?.discount, 0);
        const typeChanged =
          'discount_type' in op.data &&
          String(op.data.discount_type ?? '') !==
            String(existing?.discount_type ?? 'per_night');
        const startChanged =
          'discount_start_date' in op.data &&
          String(op.data.discount_start_date ?? '') !==
            String(existing?.discount_start_date ?? '');
        if (
          incoming !== stored ||
          ((incoming !== 0 || stored !== 0) && (typeChanged || startChanged))
        ) {
          add('payments.discount');
        }
      }
      // مغادرة: انتقال actual_checkout من فارغ في D1 إلى قيمة —
      // ادعاء base لا يُصدَّق إن قُرئ الصف. بلا صف قائم (إنشاء أو
      // تحديث-كإنشاء) حجزٌ يولد مغادراً ببوابة المغادرة، وبلا
      // قراءة أصلاً (undefined) يبقى حكم base السابق.
      if (!isEmptyValue(op.data.actual_checkout)) {
        if (existing === undefined) {
          if (
            op.operation === 'update' &&
            op.base != null &&
            typeof op.base === 'object' &&
            !Array.isArray(op.base) &&
            isEmptyValue(op.base.actual_checkout)
          ) {
            add('bookings.checkout');
          }
        } else if (existing === null || isEmptyValue(existing.actual_checkout)) {
          add('bookings.checkout');
        }
      }
      break;
    }
    default:
      break;
  }
  return gates;
}

/** أول بوابة — توافق مع المستدعين القدامى؛ الحكم على القائمة كلها. */
export function actorGateForOperation(
  op: ActorCheckedOperation
): ActorGate | null {
  return actorGatesForOperation(op)[0] ?? null;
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
 * Dart AuthLocalStore.canPerform(module, action) حرفياً لغير
 * الحساس: دخول الوحدة شرط أول (مفتاح الوحدة القديم أو أي
 * module.*)، ثم دور إداري أو مفتاح module.action الصريح. دور
 * إداري بلا دخول وحدة لا يمنح، ومفتاح الوحدة وحده لغير الإداري
 * لا يمنح.
 */
function canPerformAction(
  account: ActorAccount,
  module: string,
  action: string
): boolean {
  if (isAdmin(account)) return true;
  const canEnter =
    account.permissions.includes(module) ||
    account.permissions.some((p) => p.startsWith(`${module}.`));
  if (!canEnter) return false;
  return (
    canManageRecords(account) ||
    account.permissions.includes(`${module}.${action}`)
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
        isAdmin(account) || has('debts.settle') || canPerformAction(account, 'debts', 'update')
      );
    case 'notes.complete':
      return (
        isAdmin(account) ||
        has('notes.complete') ||
        canPerformAction(account, 'notes', 'update')
      );
    case 'bookings.checkout':
      return (
        isAdmin(account) ||
        has('bookings.checkout') ||
        canPerformAction(account, 'bookings', 'update')
      );
    case 'payments.delete':
      return canPerformAction(account, 'payments', 'delete');
    case 'expenses.delete':
      return canPerformAction(account, 'expenses', 'delete');
  }
}

export type ActorVerdict = { ok: true } | { ok: false; error: string };

/**
 * حكم العملية بحالة الحساب الحالية في D1: غائب/محذوف أو معطّل
 * يرفض كل عملية (حساب سُحبت هويته لا يكتب شيئاً جديداً)، ونسخة
 * اعتمادات لا تطابق الحالية ترفض كذلك (الجلسة التي أنشأت
 * العملية لم تعد صالحة — تغيير كلمة/صلاحية/تفعيل)، وعملية
 * حساسة بلا منح أيٍّ من بواباتها الحالي تُرفض، وما عدا ذلك
 * يمضي. actor اختياري هنا لتوافق وحدات قديمة؛ handlePush يمرره
 * دائماً عند حضوره.
 */
export function evaluateActorAccess(
  row: ActorAccountRow | null,
  op: ActorCheckedOperation,
  actor?: PushActor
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
  const account: ActorAccount = {
    userType: typeof row.user_type === 'string' ? row.user_type : '',
    permissions: parseActorPermissions(row.permissions),
  };
  for (const gate of actorGatesForOperation(op)) {
    if (gateAllowed(account, gate)) continue;
    return {
      ok: false,
      error:
        `رُفضت العملية: لم تعد لدى حساب المستخدم صلاحية ${GATE_LABELS[gate]} ` +
        '(سُحبت صلاحيته بعد إنشاء العملية) — لم تُحفظ العملية',
    };
  }
  if (actor) {
    const currentVersion = Number(row.credentials_version);
    if (
      !Number.isInteger(currentVersion) ||
      currentVersion !== actor.credentialsVersion
    ) {
      return {
        ok: false,
        error:
          'رُفضت العملية: تغيّرت اعتمادات حساب المستخدم الذي أنشأها ' +
          '(كلمة مرور/صلاحيات/تفعيل) بعد إنشائها، فجلسته لم تعد ' +
          'صالحة — سجّل الدخول مجدداً وأعد المحاولة يدوياً؛ لم تُحفظ العملية',
      };
    }
  }
  return { ok: true };
}

// ─── حارس الالتزام الذري (TOCTOU) ─────────────────────────────

interface SqlPredicate {
  sql: string;
  binds: unknown[];
}

const and = (...parts: SqlPredicate[]): SqlPredicate => ({
  sql: `(${parts.map((p) => p.sql).join(' AND ')})`,
  binds: parts.flatMap((p) => p.binds),
});
const or = (...parts: SqlPredicate[]): SqlPredicate => ({
  sql: `(${parts.map((p) => p.sql).join(' OR ')})`,
  binds: parts.flatMap((p) => p.binds),
});
const literal = (sql: string): SqlPredicate => ({ sql, binds: [] });

/**
 * امتلاك مفتاح صلاحية في عمود permissions بصيغتيه: قائمة JSON
 * (json_each — مطابقة عنصر كامل لا جزء نصي) أو قائمة فواصل
 * إرثية (حدّا فاصلة حول القيمة بعد نزع المسافات). مفاتيح
 * الكتالوج بلا %/_ فلا حاجة لهروب LIKE.
 */
function hasKeySql(key: string): SqlPredicate {
  return {
    sql:
      `(EXISTS (SELECT 1 FROM json_each(CASE WHEN ` +
      `json_valid(COALESCE(permissions, '')) AND ` +
      `substr(ltrim(COALESCE(permissions, '')), 1, 1) = '[' ` +
      `THEN permissions ELSE '[]' END) WHERE value = ?) ` +
      `OR (',' || replace(COALESCE(permissions, ''), ' ', '') || ',') ` +
      `LIKE '%,' || ? || ',%')`,
    binds: [key, key],
  };
}

function hasModulePrefixSql(module: string): SqlPredicate {
  return {
    sql:
      `(EXISTS (SELECT 1 FROM json_each(CASE WHEN ` +
      `json_valid(COALESCE(permissions, '')) AND ` +
      `substr(ltrim(COALESCE(permissions, '')), 1, 1) = '[' ` +
      `THEN permissions ELSE '[]' END) WHERE value LIKE ? || '.%') ` +
      `OR (',' || replace(COALESCE(permissions, ''), ' ', '') || ',') ` +
      `LIKE '%,' || ? || '.%')`,
    binds: [module, module],
  };
}

function gatePredicateSql(gate: ActorGate): SqlPredicate {
  const admin = or(literal(`user_type = 'admin'`), hasKeySql('all'));
  const manage = or(
    literal(`user_type IN ('admin', 'manager', 'supervisor')`),
    hasKeySql('all')
  );
  const canPerform = (module: string, action: string): SqlPredicate =>
    or(
      admin,
      and(
        or(hasKeySql(module), hasModulePrefixSql(module)),
        or(manage, hasKeySql(`${module}.${action}`))
      )
    );
  switch (gate) {
    case 'payments.discount':
      return or(admin, hasKeySql('payments.discount'));
    case 'payments.void':
      return or(admin, manage, hasKeySql('payments.void'));
    case 'employees.withdraw':
      return or(admin, hasKeySql('employees.withdraw'));
    case 'debts.settle':
      return or(admin, hasKeySql('debts.settle'), canPerform('debts', 'update'));
    case 'notes.complete':
      return or(admin, hasKeySql('notes.complete'), canPerform('notes', 'update'));
    case 'bookings.checkout':
      return or(
        admin,
        hasKeySql('bookings.checkout'),
        canPerform('bookings', 'update')
      );
    case 'payments.delete':
      return canPerform('payments', 'delete');
    case 'expenses.delete':
      return canPerform('expenses', 'delete');
  }
}

/**
 * شرط التزام ذري على حساب actor الحالي في D1: الصف قائم غير
 * محذوف، نشط، نسخة اعتماداته هي نسخة العملية نفسها، ويملك منح
 * كل بوابة — يُدمج في عبارة مطالبة idempotency داخل الـbatch
 * نفسه فيُحسم السحب لحظة الالتزام لا لحظة الفحص المسبق.
 */
export function buildActorCommitGuard(
  actor: PushActor,
  gates: readonly ActorGate[]
): SqlPredicate {
  const parts: SqlPredicate[] = [
    {
      sql:
        'EXISTS (SELECT 1 FROM app_users WHERE local_uuid = ? ' +
        'AND deleted_at IS NULL AND active > 0 ' +
        'AND credentials_version = ?',
      binds: [actor.appUserUuid, actor.credentialsVersion],
    },
  ];
  // بوابات داخل EXISTS نفسه: تُغلق القوس بعد آخر شرط.
  let sql = parts[0]!.sql;
  const binds: unknown[] = [...parts[0]!.binds];
  for (const gate of gates) {
    const predicate = gatePredicateSql(gate);
    sql += ` AND ${predicate.sql}`;
    binds.push(...predicate.binds);
  }
  sql += ')';
  return { sql, binds };
}
