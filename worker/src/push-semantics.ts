// ═══════════════════════════════════════════════════════════════
//  push-semantics.ts — تحقق دلالي عند حدود sync push
//
//  قبل هذه الوحدة كان validatePushOperation يفحص الشكل والتواريخ
//  فقط، وcleanInsertRecord يملأ أعمدة NOT NULL الغائبة بلا default
//  بـ0/'' — فإنشاء ناقص ينجح صفاً صفرياً، ومبلغ سالب/كسري/عبثي
//  يمر، ورابط UUID معلّق أو غير متطابق يُخزَّن ثم يختفي من
//  التقارير، وهوية repair:<table>:<id> التصادمية تُقبل رغم منع
//  العميل إنشاءها. العقد الآن عند الحد نفسه:
//
//   * هوية local_uuid صيغة UUID قانونية (إصدارات 1..5 — تشمل
//     v5 الحتمية لليالي/القبور وv3 للرواتب) عدا devices
//     (local_uuid = deviceId). هوية repair: مرفوضة دائماً إلا
//     حذف صف قائم بها (تنظيف إرثي). تحديث/حذف صف قائم بهوية
//     إرثية غير UUID يبقى ممكناً فلا يخلد صف فاسد.
//   * مبالغ ريال كامل موجب (أو غير سالب حيث الصفر شرعي) بسقف
//     معقول؛ رد مغادرة سالب مقيّد بمرجع CHECKOUT_REFUND وحجز
//     مرتبط، فلا يُفتح باب أي مبلغ سالب.
//   * روابط UUID موجودة (في D1 أو في دفعة push نفسها غير
//     الفاشلة) ومتطابقة (غرفة/حجز/موظف/مبلغ حيث العقد يربطها).
//   * إنشاء ناقص يُرفض: كل عمود NOT NULL بلا default في المخطط
//     الفعلي (PRAGMA) يجب حضوره غير null، عدا ما يختمه الخادم.
//     يشمل update على صف غائب لأنه يتحول إنشاءً.
//   * تعديل سعر الحجز: نوع 0/1 ونمط per_night/total وفترة
//     صالحة (total بفترة صريحة) وسبب إلزامي ومبلغ موجب بسقف
//     تناسبي مع سعر الليلة وعدد الليالي ومنع ليلة مجانية مع
//     التخفيضات المتداخلة. applied_by/at يختمهما handlePush
//     من actor قبل التنفيذ.
//   * حذف صف فاسد يبقى ممكناً: عمليات delete لا تُفحص دلالياً
//     عدا الهوية، وقبر cancelled-gap الغائب يحتاج حقول ليلته
//     (يوم فندقي + حجز) وإلا كان نجاحاً وهمياً بلا قبر مفيد.
// ═══════════════════════════════════════════════════════════════

import { getTableName, type PushOperation } from './database';

export const MAX_MONEY_YER = 100_000_000;
export const MAX_NIGHT_PRICE_YER = 10_000_000;

const CANONICAL_UUID_RE =
  /^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[1-5][0-9a-fA-F]{3}-[89abAB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}$/;

export function isCanonicalUuid(value: unknown): value is string {
  return typeof value === 'string' && CANONICAL_UUID_RE.test(value);
}

export interface PushSemanticContext {
  db: D1Database;
  /** هويات دفعة push نفسها: entity\0uuid ← فهارس عملياتها. */
  batchTargets: Map<string, number[]>;
  /** حمولات الدفعة بالفهرس لمطابقة الروابط داخل الدفعة. */
  batchData: Array<Record<string, unknown> | null>;
  /** فهارس عمليات فشلت تحققاً — رابط إليها وحدها معلّق. */
  failedIndexes: ReadonlySet<number>;
  /** actor حاضر: applied_by سيُختم خادمياً فلا يُطلب من العميل. */
  hasActor: boolean;
}

type Row = Record<string, unknown>;

function present(value: unknown): boolean {
  return value !== null && value !== undefined && String(value).trim() !== '';
}

function describe(value: unknown): string {
  if (typeof value === 'string') {
    return JSON.stringify(value.length > 32 ? `${value.slice(0, 32)}…` : value);
  }
  return `${typeof value} ${String(value)}`;
}

async function fetchRow(
  db: D1Database,
  entity: string,
  uuid: string
): Promise<Row | null> {
  const row = await db
    .prepare(`SELECT * FROM ${getTableName(entity)} WHERE local_uuid = ?`)
    .bind(uuid)
    .first<Row>();
  return row ?? null;
}

/**
 * هدف رابط: صف D1، أو حمولة عملية في الدفعة نفسها لم تفشل كل
 * عمليات هويتها. يعيد null إن كان الرابط معلّقاً.
 */
async function resolveLink(
  ctx: PushSemanticContext,
  entity: string,
  uuid: string
): Promise<Row | null> {
  // UUID بشرطات ومضغوط هوية واحدة (عقد الدمج) — رابط مضغوط
  // لصف بشرطات موجود لا معلّق.
  const variants = [uuid];
  if (/^[0-9a-fA-F]{32}$/.test(uuid)) {
    variants.push(
      `${uuid.slice(0, 8)}-${uuid.slice(8, 12)}-${uuid.slice(12, 16)}-` +
        `${uuid.slice(16, 20)}-${uuid.slice(20)}`.toLowerCase()
    );
  } else if (isCanonicalUuid(uuid)) {
    variants.push(uuid.replace(/-/g, ''));
  }
  for (const variant of variants) {
    const row = await fetchRow(ctx.db, entity, variant);
    if (row) return row;
  }
  for (const variant of variants) {
    const indexes = ctx.batchTargets.get(`${entity}\u0000${variant}`) ?? [];
    for (const index of indexes) {
      if (!ctx.failedIndexes.has(index)) {
        const data = ctx.batchData[index];
        if (data) return data;
      }
    }
  }
  return null;
}

function wholeMoneyError(
  entity: string,
  field: string,
  value: unknown,
  opts: { min: number; max: number }
): string | null {
  if (typeof value !== 'number' || !Number.isFinite(value) || !Number.isInteger(value)) {
    return `Invalid ${entity}.${field}: amount must be a whole riyal integer (got ${describe(value)})`;
  }
  if (value < opts.min || value > opts.max) {
    return (
      `Invalid ${entity}.${field}: amount ${value} outside allowed ` +
      `${opts.min}..${opts.max} riyals`
    );
  }
  return null;
}

/** حقول مال بحسب الكيان: [حقل، حد أدنى، سقف]. */
const MONEY_FIELDS: Record<string, Array<[string, number, number]>> = {
  payments: [['discount_amount', 0, MAX_MONEY_YER]],
  expenses: [['amount', 1, MAX_MONEY_YER]],
  cash_transactions: [['amount', 1, MAX_MONEY_YER]],
  salary_withdrawals: [['amount', 1, MAX_MONEY_YER]],
  salary_payments: [['amount', 1, MAX_MONEY_YER]],
  payment_voids: [
    ['voided_amount', 1, MAX_MONEY_YER],
    ['original_amount', 0, MAX_MONEY_YER],
  ],
  debts: [
    ['total_amount', 1, MAX_MONEY_YER],
    ['paid_amount', 0, MAX_MONEY_YER],
    ['remaining_amount', 0, MAX_MONEY_YER],
  ],
  rooms: [['price', 1, MAX_NIGHT_PRICE_YER]],
  employees: [['basic_salary', 0, MAX_MONEY_YER]],
  salary_cycles: [
    ['expected_amount', 0, MAX_MONEY_YER],
    ['actual_paid', 0, MAX_MONEY_YER],
    ['remaining_amount', 0, MAX_MONEY_YER],
  ],
  bookings: [
    ['discount', 0, MAX_MONEY_YER],
    ['total_due_cached', 0, MAX_MONEY_YER],
    ['total_paid_cached', 0, MAX_MONEY_YER],
    // رصيد متبقٍ سالب = رصيد دائن للنزيل؛ عدد صحيح دائماً.
    ['remaining_balance_cached', -MAX_MONEY_YER, MAX_MONEY_YER],
  ],
  booking_nights: [
    ['nightly_rate', 0, MAX_NIGHT_PRICE_YER],
    ['base_rate', 0, MAX_NIGHT_PRICE_YER],
    ['final_rate', 0, MAX_NIGHT_PRICE_YER],
    // تعديل موجب (زيادة) أو سالب (خصم): عدد صحيح.
    ['adjustment', -MAX_MONEY_YER, MAX_MONEY_YER],
  ],
  // ترحيل راتب موجب أو سالب: عدد صحيح.
  salary_carry_over_logs: [['amount', -MAX_MONEY_YER, MAX_MONEY_YER]],
  booking_price_adjustments: [['amount', 1, MAX_MONEY_YER]],
  price_adjustments: [
    ['previous_value', 1, MAX_NIGHT_PRICE_YER],
    ['new_value', 1, MAX_NIGHT_PRICE_YER],
  ],
};

interface LinkSpec {
  field: string;
  target: string;
  /** مطابقة إضافية بين حمولة العملية وصف الهدف. */
  match?: (data: Row, target: Row) => string | null;
}

function roomMatch(entity: string): LinkSpec['match'] {
  return (data, target) => {
    if (
      present(data.room_number) &&
      present(target.room_number) &&
      String(data.room_number) !== String(target.room_number)
    ) {
      return (
        `Invalid ${entity}.room_number: ${describe(data.room_number)} does not match ` +
        `linked booking room ${describe(target.room_number)}`
      );
    }
    return null;
  };
}

const LINK_FIELDS: Record<string, LinkSpec[]> = {
  payments: [
    { field: 'booking_uuid_cache', target: 'bookings', match: roomMatch('payments') },
    {
      field: 'linked_debt_uuid',
      target: 'debts',
      match: (data, target) =>
        present(data.booking_uuid_cache) &&
        present(target.booking_uuid_cache) &&
        String(data.booking_uuid_cache) !== String(target.booking_uuid_cache)
          ? 'Invalid payments.linked_debt_uuid: debt belongs to a different booking'
          : null,
    },
    { field: 'cash_transaction_uuid', target: 'cash_transactions' },
  ],
  booking_nights: [
    { field: 'booking_uuid_cache', target: 'bookings', match: roomMatch('booking_nights') },
  ],
  booking_price_adjustments: [
    { field: 'booking_uuid', target: 'bookings', match: roomMatch('booking_price_adjustments') },
    { field: 'booking_local_uuid', target: 'bookings', match: roomMatch('booking_price_adjustments') },
  ],
  debts: [
    { field: 'booking_uuid_cache', target: 'bookings', match: roomMatch('debts') },
  ],
  expenses: [
    { field: 'employee_uuid', target: 'employees' },
    {
      field: 'salary_withdrawal_uuid',
      target: 'salary_withdrawals',
      match: (data, target) =>
        present(data.employee_uuid) &&
        present(target.employee_uuid) &&
        String(data.employee_uuid) !== String(target.employee_uuid)
          ? 'Invalid expenses.salary_withdrawal_uuid: withdrawal belongs to a different employee'
          : null,
    },
    { field: 'category_uuid', target: 'custom_list_items' },
    { field: 'cash_transaction_uuid', target: 'cash_transactions' },
  ],
  salary_withdrawals: [
    { field: 'employee_uuid', target: 'employees' },
    {
      field: 'expense_uuid',
      target: 'expenses',
      match: (data, target) => {
        if (
          present(data.employee_uuid) &&
          present(target.employee_uuid) &&
          String(data.employee_uuid) !== String(target.employee_uuid)
        ) {
          return 'Invalid salary_withdrawals.expense_uuid: expense belongs to a different employee';
        }
        if (
          typeof data.amount === 'number' &&
          typeof target.amount === 'number' &&
          data.amount !== target.amount
        ) {
          return 'Invalid salary_withdrawals.expense_uuid: mirror expense amount does not match withdrawal amount';
        }
        return null;
      },
    },
  ],
  salary_cycles: [{ field: 'employee_uuid', target: 'employees' }],
  salary_payments: [
    { field: 'employee_uuid', target: 'employees' },
    {
      field: 'cycle_uuid',
      target: 'salary_cycles',
      match: (data, target) =>
        present(data.employee_uuid) &&
        present(target.employee_uuid) &&
        String(data.employee_uuid) !== String(target.employee_uuid)
          ? 'Invalid salary_payments.cycle_uuid: cycle belongs to a different employee'
          : null,
    },
  ],
  payment_voids: [
    {
      field: 'original_payment_uuid',
      target: 'payments',
      match: (data, target) => {
        if (
          present(data.booking_uuid) &&
          present(target.booking_uuid_cache) &&
          String(data.booking_uuid) !== String(target.booking_uuid_cache)
        ) {
          return 'Invalid payment_voids.original_payment_uuid: void booking does not match original payment booking';
        }
        if (
          typeof data.voided_amount === 'number' &&
          typeof target.amount === 'number' &&
          data.voided_amount !== Math.abs(target.amount)
        ) {
          return 'Invalid payment_voids.voided_amount: does not match original payment amount';
        }
        return null;
      },
    },
    { field: 'booking_uuid', target: 'bookings' },
  ],
  booking_notes: [{ field: 'booking_uuid', target: 'bookings' }],
  inventory_transactions: [{ field: 'item_local_uuid', target: 'inventory_items' }],
};

/** أعمدة يختمها الخادم أو يشتقها — لا تُطلب من العميل عند الإنشاء.
 *
 * last_modified وlast_modified_epoch من ختم createRecord (يختم `now` عند
 * غياب last_modified، وكل تحديث يعيد ختمه). فحص الاكتمال أعلاه يقرأ
 * `PRAGMA table_info` لقاعدة التشغيل: مخطط الإنتاج يعرف last_modified بلا
 * قيمة افتراضية في كل الجداول المتزامنة (schema.sql يعطيه DEFAULT 0)، فبدون
 * هذا الإدراج طلبه من كل إنشاء — وتطبيق Android يرسل نموذج المجال لأكثر من
 * 12 كياناً ولا نموذج مجال يحمله، فكان كل إنشاء منها يُدفن.
 */
const SERVER_STAMPED_COLUMNS = new Set([
  'id',
  'local_uuid',
  'created_at',
  'updated_at',
  'server_id',
  'last_modified',
  'last_modified_epoch',
]);

const columnMetaCache = new Map<
  string,
  Array<{ name: string; type: string; notnull: number; dflt_value: unknown; pk: number }>
>();

async function tableColumns(
  db: D1Database,
  table: string
): Promise<Array<{ name: string; type: string; notnull: number; dflt_value: unknown; pk: number }>> {
  const cached = columnMetaCache.get(table);
  if (cached) return cached;
  const result = await db
    .prepare(`PRAGMA table_info(${table})`)
    .all<{ name: string; type: string; notnull: number; dflt_value: unknown; pk: number }>();
  columnMetaCache.set(table, result.results);
  return result.results;
}

/**
 * نصوص إلزامية غير فارغة عند الإنشاء (فارغها صف صفري المعنى).
 *
 * `expenses.description` ليس منها عمداً: الوصف في عقد التطبيقين ملاحظة
 * اختيارية — نافذة المصروف تسمح بحفظه بلا وصف وتعرضه «مصروف بدون وصف»،
 * ومصروف الراتب (سحب/سلفة/خصم) يُنشأ غالباً بلا ملاحظة. تشترطه غير
 * فارغ هنا كان يرفض كل مصروف بلا وصف (ومعه مرآة salary_withdrawals)
 * رفضاً دائماً فيُدفن، فلا يصل إلى الأجهزة الأخرى أبداً. الهوية
 * المالية للمصروف نوعه ومبلغه وتاريخه، لا ملاحظته.
 */
const REQUIRED_TEXT_FIELDS: Record<string, string[]> = {
  rooms: ['room_number', 'type', 'status'],
  employees: ['name', 'status'],
  bookings: ['room_number', 'guest_name', 'checkin_date', 'status'],
  payments: ['payment_date', 'payment_method', 'revenue_type'],
  expenses: ['expense_type', 'date'],
  cash_transactions: ['transaction_type', 'transaction_time'],
  debts: ['guest_name'],
  booking_nights: ['hotel_day_key', 'night_start', 'night_end'],
  booking_price_adjustments: ['booking_local_uuid', 'effective_hotel_day'],
  price_adjustments: ['target_type', 'target_uuid', 'adjustment_type', 'effective_date'],
  salary_withdrawals: ['withdraw_date'],
  salary_cycles: ['cycle_key'],
  app_users: ['username'],
  devices: ['device_id'],
};

function dayDiffInclusive(fromDay: string, toDay: string): number {
  const from = Date.parse(`${fromDay}T00:00:00Z`);
  const to = Date.parse(`${toDay}T00:00:00Z`);
  return Math.floor((to - from) / 86_400_000) + 1;
}

async function validateBookingPriceAdjustment(
  ctx: PushSemanticContext,
  op: PushOperation,
  merged: Row
): Promise<string | null> {
  const type = merged.adjustment_type ?? 0;
  if (type !== 0 && type !== 1) {
    return `Invalid booking_price_adjustments.adjustment_type: must be 0 (discount) or 1 (surcharge) (got ${describe(type)})`;
  }
  const mode = merged.adjustment_mode ?? 'per_night';
  if (mode !== 'per_night' && mode !== 'total') {
    return `Invalid booking_price_adjustments.adjustment_mode: must be per_night or total (got ${describe(mode)})`;
  }
  if (!present(merged.reason)) {
    return 'Invalid booking_price_adjustments.reason: price adjustment reason is required';
  }
  const effective = String(merged.effective_hotel_day ?? '');
  const end = present(merged.end_hotel_day) ? String(merged.end_hotel_day) : null;
  if (mode === 'total' && !end) {
    return 'Invalid booking_price_adjustments.end_hotel_day: total adjustment requires an explicit period end';
  }
  if (end && end < effective) {
    return 'Invalid booking_price_adjustments.end_hotel_day: period end is before its start';
  }
  const amount = Number(merged.amount);
  const nights = end ? dayDiffInclusive(effective, end) : 1;
  if (nights < 1 || nights > 366) {
    return `Invalid booking_price_adjustments period: ${nights} nights outside 1..366`;
  }
  // سقف تناسبي: سعر ليلة الحجز المرتبط (أو غرفته) أساس النسبة.
  const bookingUuid = String(merged.booking_uuid ?? merged.booking_local_uuid ?? '');
  const booking = bookingUuid
    ? await resolveLink(ctx, 'bookings', bookingUuid)
    : null;
  let baseRate = 0;
  if (bookingUuid) {
    const night = await ctx.db
      .prepare(
        'SELECT MAX(base_rate) AS r FROM booking_nights ' +
          'WHERE booking_uuid_cache = ? AND deleted_at IS NULL'
      )
      .bind(bookingUuid)
      .first<{ r: number | null }>();
    baseRate = Number(night?.r ?? 0);
  }
  if (!(baseRate > 0) && booking && present(booking.room_number)) {
    const room = await ctx.db
      .prepare('SELECT price FROM rooms WHERE room_number = ? AND deleted_at IS NULL')
      .bind(String(booking.room_number))
      .first<{ price: number }>();
    baseRate = Number(room?.price ?? 0);
  }
  if (baseRate > 0) {
    const perNight = mode === 'per_night' ? amount : amount / nights;
    if (type === 0 && perNight > baseRate - 1) {
      return (
        `Invalid booking_price_adjustments.amount: discount ${amount} over ${nights} night(s) ` +
        `leaves less than 1 riyal per night at base rate ${baseRate} (free night)`
      );
    }
    if (type === 1 && perNight > Math.max(baseRate, 5000)) {
      return (
        `Invalid booking_price_adjustments.amount: surcharge ${amount} over ${nights} night(s) ` +
        `exceeds proportional cap at base rate ${baseRate}`
      );
    }
    // منع ليلة مجانية بالتراكم: تخفيضات نشطة متداخلة + هذا.
    if (type === 0 && bookingUuid) {
      const others = await ctx.db
        .prepare(
          'SELECT amount, adjustment_mode, effective_hotel_day, end_hotel_day ' +
            'FROM booking_price_adjustments WHERE booking_uuid = ? ' +
            'AND local_uuid != ? AND deleted_at IS NULL ' +
            'AND COALESCE(is_active, 1) != 0 AND COALESCE(adjustment_type, 0) = 0'
        )
        .bind(bookingUuid, String(op.data.local_uuid))
        .all<Row>();
      let stackedPerNight = perNight;
      for (const other of others.results) {
        const otherFrom = String(other.effective_hotel_day ?? '');
        const otherTo = present(other.end_hotel_day)
          ? String(other.end_hotel_day)
          : null;
        const overlaps =
          otherFrom <= (end ?? effective) &&
          (otherTo === null || otherTo >= effective);
        if (!overlaps) continue;
        const otherNights = otherTo
          ? Math.max(1, dayDiffInclusive(otherFrom, otherTo))
          : 1;
        stackedPerNight +=
          other.adjustment_mode === 'total'
            ? Number(other.amount) / otherNights
            : Number(other.amount);
      }
      if (stackedPerNight > baseRate - 1) {
        return (
          'Invalid booking_price_adjustments.amount: stacked discounts leave ' +
          `less than 1 riyal per night at base rate ${baseRate} (free night)`
        );
      }
    }
  }
  return null;
}

async function validatePriceAdjustment(
  ctx: PushSemanticContext,
  merged: Row
): Promise<string | null> {
  if (merged.target_type !== 'room') {
    return `Invalid price_adjustments.target_type: must be room (got ${describe(merged.target_type)})`;
  }
  if (merged.adjustment_type !== 'price_change') {
    return `Invalid price_adjustments.adjustment_type: must be price_change (got ${describe(merged.adjustment_type)})`;
  }
  if (!present(merged.reason)) {
    return 'Invalid price_adjustments.reason: price adjustment reason is required';
  }
  const targetUuid = String(merged.target_uuid ?? '');
  const room = targetUuid ? await resolveLink(ctx, 'rooms', targetUuid) : null;
  if (!room) {
    return `Invalid price_adjustments.target_uuid: linked rooms record does not exist (${describe(targetUuid)})`;
  }
  if (
    present(merged.room_number) &&
    present(room.room_number) &&
    String(merged.room_number) !== String(room.room_number)
  ) {
    return 'Invalid price_adjustments.room_number: does not match linked room';
  }
  return null;
}

/**
 * تحقق دلالي لعملية واحدة. existing يُقرأ هنا من D1 (لا يُصدَّق
 * ادعاء العميل)؛ الدفعة نفسها تصلح هدف رابط عبر ctx.
 */
export async function validatePushSemantics(
  op: PushOperation,
  ctx: PushSemanticContext
): Promise<string | null> {
  const entity = op.entity;
  const data = op.data;
  const localUuid = String(data.local_uuid ?? '');
  const existing = await fetchRow(ctx.db, entity, localUuid);
  const isDelete = op.operation === 'delete';
  const softDelete = typeof data.deleted_at === 'number';

  // ─── الهوية ────────────────────────────────────────────────
  if (localUuid.startsWith('repair:')) {
    if (!(isDelete && existing)) {
      return (
        `Invalid ${entity}.local_uuid: repair identity ${describe(localUuid)} ` +
        'is not a portable sync identity'
      );
    }
    return null; // حذف تنظيفي لصف إرثي قائم
  }
  if (entity !== 'devices' && !isCanonicalUuid(localUuid) && !existing) {
    // إنشاء/تحديث-كإنشاء بهوية غير UUID مرفوض؛ تحديث/حذف قائم
    // إرثي يبقى ممكناً (existing حاضر أعلاه).
    return (
      `Invalid ${entity}.local_uuid: must be a canonical UUID ` +
      `(deterministic v5/v3 identities included) (got ${describe(localUuid)})`
    );
  }
  if (isDelete) {
    // دفن صف فاسد يبقى ممكناً — عدا قبر فجوة غائب يحتاج حقول
    // ليلته ليصل المستقبِل قبراً مفيداً لا نجاحاً وهمياً.
    if (
      entity === 'booking_nights' &&
      data.origin === 'cancelled-gap' &&
      !existing
    ) {
      if (!present(data.hotel_day_key) || !present(data.booking_uuid_cache)) {
        return (
          'Invalid booking_nights delete: cancelled-gap tombstone for an ' +
          'absent row requires hotel_day_key and booking_uuid_cache'
        );
      }
      const booking = await resolveLink(
        ctx,
        'bookings',
        String(data.booking_uuid_cache)
      );
      if (!booking) {
        return 'Invalid booking_nights.booking_uuid_cache: linked bookings record does not exist';
      }
    }
    return null;
  }

  const merged: Row = { ...(existing ?? {}), ...data };
  const creating = !existing;

  // ─── اكتمال الإنشاء ────────────────────────────────────────
  if (creating) {
    const columns = await tableColumns(ctx.db, getTableName(entity));
    for (const col of columns) {
      if (col.notnull !== 1 || col.dflt_value !== null || col.pk !== 0) continue;
      if (SERVER_STAMPED_COLUMNS.has(col.name)) continue;
      if (col.name === 'applied_by' && ctx.hasActor) continue;
      const value = data[col.name];
      // أعمدة مرآة/مشتقة يملؤها الخادم من رفيقها الوارد
      // (mirrorAliasedFields): حضور الرفيق اكتمال.
      const aliasSatisfied =
        (col.name === 'movement_type' && present(data.transaction_type)) ||
        (col.name === 'booking_local_uuid' && present(data.booking_uuid)) ||
        (col.name === 'booking_uuid' && present(data.booking_local_uuid));
      if ((value === null || value === undefined) && !aliasSatisfied) {
        return (
          `Invalid ${entity}.${col.name}: required field missing on create ` +
          '(incomplete create is rejected, not zero-filled)'
        );
      }
    }
    for (const field of REQUIRED_TEXT_FIELDS[entity] ?? []) {
      if (!present(data[field])) {
        return `Invalid ${entity}.${field}: required text field is empty on create`;
      }
    }
    // روابط هوية الحجز/الليلة/الدفعة الأساسية عند الإنشاء:
    // ليلة أو تعديل سعر بلا حجز رابط معلّق بالتعريف.
    if (
      (entity === 'booking_nights' || entity === 'booking_price_adjustments') &&
      !present(data.booking_uuid_cache) &&
      !present(data.booking_uuid) &&
      !present(data.booking_local_uuid)
    ) {
      return `Invalid ${entity}: booking link (booking_uuid) is required on create`;
    }
    if (
      entity === 'booking_price_adjustments' &&
      present(data.booking_uuid) &&
      present(data.booking_local_uuid) &&
      String(data.booking_uuid) !== String(data.booking_local_uuid)
    ) {
      return 'Invalid booking_price_adjustments: booking_uuid and booking_local_uuid do not match';
    }
  }

  // ─── المال ─────────────────────────────────────────────────
  for (const [field, min, max] of MONEY_FIELDS[entity] ?? []) {
    if (!(field in data) || data[field] === null || data[field] === undefined) {
      continue;
    }
    const error = wholeMoneyError(entity, field, data[field], { min, max });
    if (error) return error;
  }
  if (entity === 'payments' && 'amount' in data && data.amount != null) {
    const amount = data.amount;
    if (typeof amount !== 'number' || !Number.isInteger(amount)) {
      return `Invalid payments.amount: amount must be a whole riyal integer (got ${describe(amount)})`;
    }
    const reference = String(merged.reference_number ?? merged.payment_reference ?? '').trim();
    const isCheckoutRefund = reference.startsWith('CHECKOUT_REFUND');
    if (amount < 0) {
      if (!isCheckoutRefund || !present(merged.booking_uuid_cache)) {
        return (
          'Invalid payments.amount: negative amount is only allowed for a ' +
          'CHECKOUT_REFUND linked to a booking'
        );
      }
      if (amount < -MAX_MONEY_YER) {
        return `Invalid payments.amount: refund ${amount} outside allowed -${MAX_MONEY_YER}..-1 riyals`;
      }
    } else if (amount === 0) {
      return 'Invalid payments.amount: amount must be positive (whole riyals)';
    } else if (amount > MAX_MONEY_YER) {
      return `Invalid payments.amount: amount ${amount} outside allowed 1..${MAX_MONEY_YER} riyals`;
    }
    if (isCheckoutRefund && amount > 0) {
      return 'Invalid payments.amount: CHECKOUT_REFUND amount must be negative';
    }
  }
  if (entity === 'debts') {
    const total = Number(merged.total_amount);
    const paid = Number(merged.paid_amount);
    const remaining = Number(merged.remaining_amount);
    if (
      Number.isFinite(total) &&
      Number.isFinite(paid) &&
      Number.isFinite(remaining) &&
      'total_amount' in merged &&
      'paid_amount' in merged &&
      'remaining_amount' in merged &&
      paid + remaining !== total
    ) {
      return (
        `Invalid debts: paid_amount ${paid} + remaining_amount ${remaining} ` +
        `does not equal total_amount ${total}`
      );
    }
  }
  if (
    entity === 'booking_nights' &&
    !softDelete &&
    data.origin !== 'cancelled-gap' &&
    typeof merged.final_rate === 'number' &&
    merged.final_rate < 1 &&
    creating
  ) {
    return 'Invalid booking_nights.final_rate: live night rate must be at least 1 riyal';
  }

  // ─── الروابط ───────────────────────────────────────────────
  for (const spec of LINK_FIELDS[entity] ?? []) {
    const value = data[spec.field];
    if (!present(value)) continue;
    const target = await resolveLink(ctx, spec.target, String(value));
    if (!target) {
      return (
        `Invalid ${entity}.${spec.field}: linked ${spec.target} record ` +
        `does not exist (${describe(value)})`
      );
    }
    const matchError = spec.match?.(merged, target);
    if (matchError) return matchError;
  }
  // رابط صندوق بحسب نوع المرجع الواضح فقط.
  if (entity === 'cash_transactions' && present(data.reference_uuid)) {
    const typeMap: Record<string, string> = {
      payment: 'payments',
      payments: 'payments',
      expense: 'expenses',
      expenses: 'expenses',
      salary_withdrawal: 'salary_withdrawals',
      debt: 'debts',
      booking: 'bookings',
    };
    const targetEntity = typeMap[String(merged.reference_type ?? '').trim().toLowerCase()];
    if (targetEntity) {
      const target = await resolveLink(ctx, targetEntity, String(data.reference_uuid));
      if (!target) {
        return (
          `Invalid cash_transactions.reference_uuid: linked ${targetEntity} ` +
          'record does not exist'
        );
      }
    }
  }

  // ─── تعديلات السعر ─────────────────────────────────────────
  if (entity === 'booking_price_adjustments') {
    const error = await validateBookingPriceAdjustment(ctx, op, merged);
    if (error) return error;
  }
  if (entity === 'price_adjustments') {
    const error = await validatePriceAdjustment(ctx, merged);
    if (error) return error;
  }

  return null;
}
