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
//  module.*)؛ view/create بدخول الوحدة وحده، وupdate/delete
//  بدخولها مع دور إداري أو مفتاح module.action الصريح.
//  الخصم: isSettlementManager (admin/'all' أو manager بلا مفتاح)
//  أو مفتاح payments.discount — المشرف لا يرث. والتصحيح الرجعي
//  (سريان قبل اليوم الفندقي الحالي 14:01 Asia/Aden، أو إلغاء/
//  تصحيح فترة ماضية) للمدير الكامل وحده ببوابة مستقلة، عدا خصم
//  التسوية المقطوع (type 0 + total) الذي يسمح به العميل لصاحب
//  المفتاح على ليالٍ منقضية.
//
//  إعادة التشغيل idempotent ليست هنا: handlePush يتخطى هذا الفحص
//  إن وُجدت مطالبة idempotency_log للمفتاح، فعملية سبق التزامها
//  تعيد نتيجتها المحفوظة ولا تُرفض بسحب لاحق.
// ═══════════════════════════════════════════════════════════════

import { EXPENSE_KINDS, legacyExpenseKind } from './expense-kind';
import { hotelDayKeyAden } from './daily-report';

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
 *
 * الهوية هنا هي `app_users.local_uuid` كما هي في D1، لا UUID حصراً.
 * عقد هوية الكيانات (push-semantics) يقبل تحديث/حذف الصف الإرثي القائم
 * ذي الهوية غير UUID، فالحساب البشري خلف صف إرثي من هذا النوع منشئ
 * شرعي لعمليات جديدة تماماً كغيره. فحص شكل UUID قانوني هنا كان يرفض
 * عملياته كلها قبل البحث في D1 — دفنٌ شامل (validation_error) لمصروفات
 * ودفعات سليمة بينما حسابه قائم ونشط. وجود الهوية وشرعيتها يحسمه البحث
 * عن صف app_users في handlePush/evaluateActorAccess (استعلام بمتغيرات
 * مرتبطة): هوية لا تطابق صفاً تُرفض permission_revoked بلا كتابة. هنا
 * شكل فقط: نص غير فارغ بلا مسافات أطراف، ضمن حد الطول، بلا محارف تحكم.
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
  // لا قيد UUID على هوية app_users (انظر وثيقة الدالة): الصفوف الإرثية
  // القائمة بهويات غير UUID شرعية، والبحث في D1 يحسم الوجود. محارف
  // التحكم لا ترد في هوية حقيقية؛ رفضها يبقي حدّ الشكل صريحاً.
  // eslint-disable-next-line no-control-regex
  if (/[\u0000-\u001F\u007F]/.test(appUserUuid)) {
    return 'actor.appUserUuid must not contain control characters';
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
  // تصحيح/إلغاء سعر بأثر رجعي: مدير كامل وحده (canRetroactive-
  // PriceCorrection في Android) ولو ملك مفتاح الخصم.
  | 'payments.discount.retroactive'
  | 'payments.void'
  | 'employees.withdraw'
  | 'debts.settle'
  | 'notes.complete'
  | 'bookings.checkout'
  // حذف سجل مالي: قاعدة canPerform(module,'delete') في الكتالوج
  // (دور إداري مع دخول الوحدة أو مفتاح module.delete الصريح) —
  // حذف دفعة/مصروف كان يمر خارج البوابات الست كلها.
  | 'payments.delete'
  | 'expenses.delete'
  // إنشاء/تعديل مال وحجز ودين بقاعدة canPerform نفسها: إنشاء
  // الدفعة/الدين بدخول الوحدة، وتعديل مبلغ/ربط/تعليق دفعة وحذف
  // حجز وتعديل حجز غير الخصم بدخولها مع دور إداري أو مفتاح دقيق.
  // بلا هذه كان موظف عرض فقط ينشئ دفعة ويغيّر مبلغها ويحذف حجزاً.
  | 'payments.create'
  | 'payments.update'
  | 'bookings.delete'
  | 'bookings.update'
  | 'debts.create';

const GATE_LABELS: Record<ActorGate, string> = {
  'payments.discount': 'خصم/تعديل سعر الحجز (payments.discount)',
  'payments.discount.retroactive':
    'تصحيح سعر بأثر رجعي للمدير فقط (payments.discount.retroactive)',
  'payments.void': 'إلغاء دفعة (payments.void)',
  'employees.withdraw': 'سلفة/سحب/خصم موظف (employees.withdraw)',
  'debts.settle': 'سداد دين (debts.settle)',
  'notes.complete': 'إنجاز ملاحظة (notes.complete)',
  'bookings.checkout': 'تسجيل مغادرة (bookings.checkout)',
  'payments.delete': 'حذف دفعة (payments.delete)',
  'expenses.delete': 'حذف مصروف (expenses.delete)',
  'payments.create': 'إنشاء دفعة (payments.create)',
  'payments.update': 'تعديل دفعة (payments.update)',
  'bookings.delete': 'حذف حجز (bookings.delete)',
  'bookings.update': 'تعديل حجز (bookings.update)',
  'debts.create': 'إنشاء دين (debts.create)',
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
    ((op.operation === 'create' ||
        op.operation === 'update') &&
        typeof op.data.deleted_at === 'number')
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

function dayKeyOf(value: unknown): string | null {
  if (typeof value !== 'string') return null;
  const day = value.trim().slice(0, 10);
  return /^\d{4}-\d{2}-\d{2}$/.test(day) ? day : null;
}

function nextDayKey(day: string): string {
  const [y, m, d] = day.split('-').map(Number);
  const next = new Date(Date.UTC(y!, m! - 1, d! + 1));
  return next.toISOString().slice(0, 10);
}

function fieldChanged(
  op: ActorCheckedOperation,
  field: string
): boolean {
  if (!(field in op.data)) return false;
  if (!op.existing) return true;
  const incoming = op.data[field];
  const stored = op.existing[field];
  if (typeof incoming === 'number' || typeof stored === 'number') {
    return numOr(incoming, Number.NaN) !== numOr(stored, Number.NaN);
  }
  return String(incoming ?? '') !== String(stored ?? '');
}

function anyFieldChanged(
  op: ActorCheckedOperation,
  fields: readonly string[]
): boolean {
  return fields.some((field) => fieldChanged(op, field));
}

/** علامة إبطال دفعة بأي حقل — تعريف counted-payment نفسه. */
function paymentVoidMarked(row: Record<string, unknown>): boolean {
  return (
    truthyFlag(row.is_voided) ||
    numOr(row.voided_at, 0) > 0 ||
    String(row.void_reason ?? '').trim() !== ''
  );
}

/**
 * رجعية تعديل سعر: سريان قبل اليوم الفندقي الحالي، أو تصحيح/
 * إلغاء فترة بدأت في الماضي. خصم التسوية المقطوع (type 0 +
 * total) عند إنشائه على ليالٍ منقضية مسموح لصاحب مفتاح الخصم
 * في العميل (allowRetroactiveDiscount) فلا يُبوَّب رجعياً؛
 * تصحيحه بعد إنشائه يبقى للمدير كأي تصحيح في المكان.
 */
function isRetroactivePriceOperation(
  op: ActorCheckedOperation,
  todayHotelDay: string
): boolean {
  const existing = op.existing;
  if (op.entity === 'booking_price_adjustments') {
    const existingEff = dayKeyOf(existing?.effective_hotel_day);
    const incomingEff =
      dayKeyOf(op.data.effective_hotel_day) ?? existingEff;
    const type = op.data.adjustment_type ?? existing?.adjustment_type;
    const mode = op.data.adjustment_mode ?? existing?.adjustment_mode;
    const settlementDiscount =
      Number(type) === 0 && String(mode ?? '') === 'total';
    if (isDeleteOperation(op)) {
      return existingEff !== null && existingEff < todayHotelDay;
    }
    if (!existing) {
      return (
        incomingEff !== null &&
        incomingEff < todayHotelDay &&
        !settlementDiscount
      );
    }
    // تعطيل فترة ماضية إلغاء رجعي؛ تعطيل فترة اليوم/المستقبل
    // إيقاف عادي (persistClosed عند إغلاق بلا حصة منقضية).
    if (
      'is_active' in op.data &&
      truthyFlag(existing.is_active) &&
      !truthyFlag(op.data.is_active)
    ) {
      return existingEff !== null && existingEff < todayHotelDay;
    }
    if (
      'is_active' in op.data &&
      !truthyFlag(existing.is_active) &&
      truthyFlag(op.data.is_active) &&
      existingEff !== null &&
      existingEff < todayHotelDay
    ) {
      return true;
    }
    // تصحيح في المكان (مبلغ/نوع/نمط/بداية) لفترة ماضية أو إلى
    // بداية ماضية — للمدير وحده ولو كان خصم تسوية.
    if (
      anyFieldChanged(op, [
        'amount',
        'adjustment_type',
        'adjustment_mode',
        'effective_hotel_day',
      ]) &&
      ((existingEff !== null && existingEff < todayHotelDay) ||
        (incomingEff !== null && incomingEff < todayHotelDay))
    ) {
      return true;
    }
    // إغلاق/إيقاف بتغيير النهاية وحده: يوم الإيقاف = النهاية+1؛
    // إيقاف قبل اليوم رجعي، ونهاية قبل البداية إلغاء كامل رجعي.
    // إغلاق عند أمس (إيقاف من اليوم) عادي لصاحب المفتاح.
    if (fieldChanged(op, 'end_hotel_day')) {
      const newEnd = dayKeyOf(op.data.end_hotel_day);
      if (newEnd !== null) {
        if (existingEff !== null && newEnd < existingEff) return true;
        if (nextDayKey(newEnd) < todayHotelDay) return true;
      }
    }
    return false;
  }
  if (op.entity === 'price_adjustments') {
    const existingEff =
      dayKeyOf(existing?.hotel_day_key) ?? dayKeyOf(existing?.effective_date);
    const incomingEff =
      dayKeyOf(op.data.hotel_day_key) ??
      dayKeyOf(op.data.effective_date) ??
      existingEff;
    if (isDeleteOperation(op)) {
      return existingEff !== null && existingEff < todayHotelDay;
    }
    if (!existing) {
      return incomingEff !== null && incomingEff < todayHotelDay;
    }
    return (
      anyFieldChanged(op, [
        'new_value',
        'previous_value',
        'target_uuid',
        'effective_date',
        'hotel_day_key',
      ]) &&
      ((existingEff !== null && existingEff < todayHotelDay) ||
        (incomingEff !== null && incomingEff < todayHotelDay))
    );
  }
  return false;
}

/** حقول دفعة جوهرية: تغييرها تعديل مال لا تحديث كاش. */
const PAYMENT_SUBSTANTIVE_FIELDS = [
  'amount',
  'booking_uuid_cache',
  'booking_id',
  'booking_local_id',
  'debt_uuid',
  'linked_debt_uuid',
  'is_pending_balance',
  'room_number',
  'payment_date',
  'hotel_day_key',
  'payment_method',
  'revenue_type',
  'reference_number',
  'discount_amount',
] as const;

/**
 * حقول حجز جوهرية غير الخصم/المغادرة: تغييرها bookings.update.
 * كاشات الإجماليات/الليالي المحسوبة مستثناة — إعادة اشتقاقها
 * بعد دفعة لا يجب أن تُحجب عن موظف لا يملك تعديل الحجز.
 */
const BOOKING_SUBSTANTIVE_FIELDS = [
  'room_number',
  'guest_name',
  'guest_phone',
  'guest_id_type',
  'guest_id_number',
  'guest_id_issue_date',
  'guest_id_issue_place',
  'guest_nationality',
  'guest_email',
  'guest_address',
  'checkin_date',
  'checkout_date',
  'status',
  'notes',
  'expected_nights',
  'hotel_day_checkin',
  'hotel_day_checkout',
] as const;

/**
 * كل بوابات العملية الحساسة (عملية واحدة قد تحمل خصماً ومغادرة
 * معاً، ففحص بوابة واحدة كان التفافاً على الأخرى). الانتقالات
 * تُقاس من صف D1 الحالي (existing) لا من base العميل؛ وبلا
 * existing مقروء تُستخدم base للمغادرة وحدها كالسابق.
 */
export function actorGatesForOperation(
  op: ActorCheckedOperation,
  todayHotelDay: string = hotelDayKeyAden(Date.now())
): ActorGate[] {
  const gates: ActorGate[] = [];
  const add = (gate: ActorGate): void => {
    if (!gates.includes(gate)) gates.push(gate);
  };
  const existing = op.existing;
  // إحياء صف محذوف (tombstone) بعملية ليست حذفاً هو إنشاءٌ من جديد، فيحتاج
  // بوابة إنشاء الكيان نفسها. قبل هذا كان «create» على صف محذوف بحمولة
  // لا تُغيّر حقلاً يمرّ من staff بلا أي بوابة فيُعاد الصف إلى الإيرادات.
  if (existing != null && existing.deleted_at != null && !isDeleteOperation(op)) {
    actorGatesForOperation({ ...op, operation: 'create', existing: null }, todayHotelDay).forEach(add);
  }
  switch (op.entity) {
    case 'rooms':
      // تغيير سعر الغرف فعل مدير (ai.ts يرفضه لغير المدير) — كان مسار
      // المزامنة يقبله من staff بلا بوابة.
      if (isMoneyFieldChange(op, 'price')) add('payments.discount');
      break;
    case 'employees':
      if (isMoneyFieldChange(op, 'basic_salary')) add('employees.withdraw');
      break;
    case 'booking_price_adjustments':
    case 'price_adjustments':
      add('payments.discount');
      if (isRetroactivePriceOperation(op, todayHotelDay)) {
        add('payments.discount.retroactive');
      }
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
    case 'payments': {
      if (isDeleteOperation(op)) {
        add('payments.delete');
        break;
      }
      // إنشاء دفعة (أو تحديث-كإنشاء لصف غائب) بدخول وحدة
      // المدفوعات؛ وتغيير مبلغ/ربط/تعليق/تاريخ قائم تعديل مال.
      // لقطة كاملة بلا تغيير جوهري لا تُبوَّب فلا تنكسر إعادة
      // المزامنة/الكاش.
      if (existing === null || (existing === undefined && op.operation === 'create')) {
        add('payments.create');
      } else if (anyFieldChanged(op, PAYMENT_SUBSTANTIVE_FIELDS)) {
        add('payments.update');
      }
      // إبطال مباشر على صف الدفعة بأي علامة التفاف حول
      // payment_voids إن مر بلا بوابة الإلغاء — وفكّ الإبطال
      // (مسح العلامات عن مبطلة قائمة) إحياء مال بنفس البوابة.
      const incomingMarked = paymentVoidMarked(op.data);
      const existingMarked = existing ? paymentVoidMarked(existing) : false;
      const markerTouched =
        'is_voided' in op.data ||
        'voided_at' in op.data ||
        'void_reason' in op.data;
      if (incomingMarked && !existingMarked) {
        add('payments.void');
      } else if (existingMarked && markerTouched && !incomingMarked) {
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
    }
    case 'debts':
      // إنشاء دين بدخول وحدة الديون؛ وتحديث/حذف دين سدادٌ أو محو
      // مستحق، وإنشاء دين بحالة مسددة سدادٌ مقنّع — ببوابة السداد
      // فوق بوابة الإنشاء.
      if (existing) {
        // تحديث/حذف قائم — أو إنشاء مقنّع فوق قائم يغيّر مستحقه.
        if (
          op.operation !== 'create' ||
          anyFieldChanged(op, [
            'total_amount',
            'paid_amount',
            'remaining_amount',
            'is_settled',
            'status',
            'guest_name',
            'booking_uuid_cache',
          ])
        ) {
          add('debts.settle');
        }
      } else if (
        op.operation === 'create' ||
        (op.operation === 'update' && existing === null)
      ) {
        add('debts.create');
        if (debtCreatedSettled(op.data)) add('debts.settle');
      } else {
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
      if (isDeleteOperation(op)) {
        add('bookings.delete');
        break;
      }
      // تعديل حجز جوهري غير الخصم/المغادرة (اسم/غرفة/تواريخ/
      // حالة…) ببوابة bookings.update. إنشاء/تحديث-كإنشاء لصف
      // غائب ليس تعديلاً، ولقطة كاش محسوبة وحدها لا تُبوَّب.
      if (
        existing &&
        anyFieldChanged(op, BOOKING_SUBSTANTIVE_FIELDS)
      ) {
        add('bookings.update');
      } else if (
        existing === undefined &&
        op.operation === 'update' &&
        anyFieldChanged(op, BOOKING_SUBSTANTIVE_FIELDS)
      ) {
        add('bookings.update');
      }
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

/** هل تغيّر حقل مالي بين الحالة المخزنة/base والقيمة الجديدة؟ */
function isMoneyFieldChange(op: ActorCheckedOperation, field: string): boolean {
  const next = op.data[field];
  if (next === undefined || next === null) return false;
  // إنشاء صف جديد: السعر/الراتب تعريفٌ للصف لا تعديلٌ عليه — لا بوابة.
  if (op.existing === null) return false;
  const before = op.existing ? op.existing[field] : op.base ? op.base[field] : undefined;
  if (before === undefined || before === null) return false;
  return Number(before) !== Number(next);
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
 * module.*)؛ view/create بدخول الوحدة وحده، وupdate/delete
 * بدخولها مع دور إداري أو مفتاح module.action الصريح. دور
 * إداري بلا دخول وحدة لا يمنح.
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
  if (action === 'view' || action === 'create') return true;
  return (
    canManageRecords(account) ||
    account.permissions.includes(`${module}.${action}`)
  );
}

/** Android isSettlementManager: admin/'all' أو manager بلا مفتاح. */
function isSettlementManager(account: ActorAccount): boolean {
  return (
    isAdmin(account) ||
    account.userType.trim().toLowerCase() === 'manager'
  );
}

/** منح البوابة بقواعد AuthUser الحساسة حرفياً (لا وراثة ضمنية). */
function gateAllowed(account: ActorAccount, gate: ActorGate): boolean {
  const has = (key: string): boolean => account.permissions.includes(key);
  switch (gate) {
    case 'payments.discount':
      // سياسة المالك: فقط المدير الكامل من بإمكانه إنشاء أو تعديل التخفيض أو الزيادة.
      return isSettlementManager(account);
    case 'payments.discount.retroactive':
      // الرجعي للمدير الكامل وحده ولو ملك مفتاح الخصم.
      return isSettlementManager(account);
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
    case 'payments.create':
      return canPerformAction(account, 'payments', 'create');
    case 'payments.update':
      return canPerformAction(account, 'payments', 'update');
    case 'bookings.delete':
      return canPerformAction(account, 'bookings', 'delete');
    case 'bookings.update':
      return canPerformAction(account, 'bookings', 'update');
    case 'debts.create':
      return canPerformAction(account, 'debts', 'create');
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
  actor?: PushActor,
  todayHotelDay: string = hotelDayKeyAden(Date.now()),
  jwtRole?: string,
): ActorVerdict {
  // ─── سقف الصلاحية (إصلاح جذري 2027-01-02) ───
  // actor ادعاء من العميل لا يربطه شيء بالـJWT، فكان حساب خدمة staff
  // يستطيع ادعاء UUID مدير فيتجاوز مصفوفة البوابات كاملة. القاعدة:
  // الهوية البشرية المُدّعاة لا تتجاوز دور التوكن الذي يحملها — JWT
  // غير مميّز لا يتصرّف باسم حساب إداري، ومدير لا يتصرّف باسم مشرف.
  // غياب الدور = مسار الوحدات القديمة (لا تغيير).
  if (jwtRole && row && row.deleted_at == null && Number(row.active) > 0) {
    const ceiling: ActorAccount = {
      userType: typeof row.user_type === 'string' ? row.user_type : '',
      permissions: parseActorPermissions(row.permissions),
    };
    const jwtPriv = jwtRole === 'admin' || jwtRole === 'manager';
    const exceeds =
      (!jwtPriv && canManageRecords(ceiling)) ||
      (jwtPriv && jwtRole !== 'admin' && isAdmin(ceiling));
    if (exceeds) {
      return { ok: false, error:
        'رُفضت العملية: هوية منشئها المُدّعاة (actor) أعلى صلاحية من دور ' +
        'حساب الدخول الذي يرسلها — لا يجوز لحساب أن يتصرّف باسم حساب ' +
        'أعلى منه؛ لم تُحفظ العملية' };
    }
  }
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
  for (const gate of actorGatesForOperation(op, todayHotelDay)) {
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
    action === 'view' || action === 'create'
      ? or(
          admin,
          or(hasKeySql(module), hasModulePrefixSql(module))
        )
      : or(
          admin,
          and(
            or(hasKeySql(module), hasModulePrefixSql(module)),
            or(manage, hasKeySql(`${module}.${action}`))
          )
        );
  const settlementManager = or(
    admin,
    literal(`LOWER(TRIM(COALESCE(user_type, ''))) = 'manager'`)
  );
  switch (gate) {
    case 'payments.discount':
      return settlementManager;
    case 'payments.discount.retroactive':
      return settlementManager;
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
    case 'payments.create':
      return canPerform('payments', 'create');
    case 'payments.update':
      return canPerform('payments', 'update');
    case 'bookings.delete':
      return canPerform('bookings', 'delete');
    case 'bookings.update':
      return canPerform('bookings', 'update');
    case 'debts.create':
      return canPerform('debts', 'create');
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
