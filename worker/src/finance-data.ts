// ═══════════════════════════════════════════════════════════════
//  finance-data.ts — محمل بيانات D1 لمحركات التمويل + مستودع اللقطات
//
//  يجمع «مدخل التمويل» (FinanceInput) من الجداول الحية بنفس فلترة
//  النشطة التي تستخدمها شاشات التطبيق:
//    bookings / expenses / employees / cash_transactions → deleted_at IS NULL
//    payments → + is_voided = 0 (الدفعات الملغاة ليست نقداً محصلاً)
//    rooms → العدد الكلي = الغرف المتاحة
//  ويدير جدول finance_snapshots لاعتماد نسخة أسبوعية مؤرّخة من النموذج
//  (خطوات التحديث الأسبوعي §8) وتتبع «الفعلي مقابل المتوقع».
// ═══════════════════════════════════════════════════════════════

import type { FinanceInput } from './finance';
import { hotelDayExpr } from './daily-report';

// ─── تحميل مدخل التمويل من D1 ───────────────────────────────────

/**
 * تعبير SQL: أول 10 أحرف مفتاح يوم تقويمي صالح فعلاً (yyyy-MM-dd).
 * ما عداه (فارغ/فاسد/شهر 13/30 شباط…) يعالجه parseDate في
 * finance.ts بتدوير JS أو التجاهل، فلا يُحسم بمقارنة نصية هنا:
 * المدفوعات/المصروفات الفاسدة التاريخ تدخل مجموع ما قبل النافذة
 * الكلي فقط (رصيد الصندوق يجمعها، وكل حساب مؤرخ يتجاهلها أصلاً)،
 * والحجوزات فاسدة التاريخ تُحمَّل صفوفاً تحفظاً.
 */
function validDayKeySql(col: string): string {
  const y = `CAST(substr(${col},1,4) AS INTEGER)`;
  const m = `CAST(substr(${col},6,2) AS INTEGER)`;
  const d = `CAST(substr(${col},9,2) AS INTEGER)`;
  const leap = `(${y} % 4 = 0 AND (${y} % 100 <> 0 OR ${y} % 400 = 0))`;
  return `(
    substr(${col},1,10) GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'
    AND ${m} BETWEEN 1 AND 12
    AND ${d} BETWEEN 1 AND 31
    AND NOT (${m} = 2 AND ${d} >= 30)
    AND NOT (${m} = 2 AND ${d} = 29 AND NOT ${leap})
    AND NOT (${m} IN (4,6,9,11) AND ${d} = 31)
  )`;
}

/**
 * ✅ (2026-12-23) نافذة تاريخية بدل قراءة الجداول كاملة: الصفوف
 * من sinceKey (yyyy-MM-dd) فصاعداً، وما قبلها مجاميع SQL فقط
 * (انظر FinanceInput في finance.ts) فتبقى الإجماليات الكلية —
 * رصيد افتتاح النموذج ورصيد الصندوق التراكمي — مطابقة لقراءة
 * كل التاريخ، بينما ينكمش ما يعبر الشبكة/الذاكرة مع نمو البيانات.
 * على المستدعي (finance-routes) اختيار sinceKey يغطي كل حساباته
 * المؤرخة: ملف التحصيل 90 يوماً، خارج النموذج 60 يوماً قبل بدايته،
 * KPI آخر 28 يوماً، وأسابيع اللقطة في variance. بداية نموذج قديمة
 * بأمر المستخدم توسّع النافذة تلقائياً فلا تنكسر الإجماليات.
 *
 * الحجوزات: تُحمَّل إن بدأت/انتهت داخل النافذة أو بعدها، أو بلا
 * مغادرة صريحة ونهايتها المحسوبة (دخول+ليالٍ) داخلها، أو تاريخها
 * فاسد، أو تشير إليها دفعة داخل النافذة (بحث دخولها لأيام تأخر
 * التحصيل — دفعة متأخرة بعد مغادرة قديمة). حجز انتهى قبل النافذة
 * لا يمس أي حساب: الإشغال/المستحق/المتبقي كلها بعد sinceKey.
 * حركات الصندوق: داخل النافذة فقط — مستهلكها الوحيد KPI آخر
 * 14 يوماً، ولا إجمالي كلياً يعتمدها.
 * الغرف/الموظفون كاملون: عدّ/رواتب حالية وحجمها محدود بطبيعته.
 */
export async function loadFinanceInput(
  db: D1Database,
  sinceKey: string
): Promise<FinanceInput> {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(sinceKey)) {
    throw new Error('invalid finance window start');
  }
  const payDay = hotelDayExpr('hotel_day_key', 'payment_date');
  const expDay = hotelDayExpr('hotel_day_key', 'date');
  const payValid = validDayKeySql(payDay);
  const expValid = validDayKeySql(expDay);
  const [roomsRes, bookingsRes, paymentsRes, expensesRes, employeesRes, cashRes, payAggRes, expAggRes] =
    await db.batch<
      | { c: number }[]
      | FinanceBookingRow[]
      | FinancePaymentRow[]
      | FinanceExpenseRow[]
      | FinanceEmployeeRow[]
      | FinanceCashRow[]
      | FinancePreWindowRow[]
    >([
      db
        .prepare('SELECT COUNT(*) AS c FROM rooms WHERE deleted_at IS NULL')
        .bind(),
      db
        .prepare(
          `SELECT local_uuid AS booking_uuid, checkin_date, checkout_date,
                  actual_checkout, status, calculated_nights,
                  total_due_cached, total_paid_cached
           FROM bookings
           WHERE deleted_at IS NULL AND (
             (${validDayKeySql('checkin_date')} AND substr(checkin_date,1,10) >= ?1)
             OR (${validDayKeySql('actual_checkout')} AND substr(actual_checkout,1,10) >= ?1)
             OR (${validDayKeySql('checkout_date')} AND substr(checkout_date,1,10) >= ?1)
             OR (
               COALESCE(TRIM(actual_checkout),'') = ''
               AND COALESCE(TRIM(checkout_date),'') = ''
               AND ${validDayKeySql('checkin_date')}
               AND date(substr(checkin_date,1,10),
                        '+' || MAX(1, COALESCE(calculated_nights,1)) || ' days') >= ?1
             )
             OR NOT ${validDayKeySql('checkin_date')}
             OR (COALESCE(TRIM(actual_checkout),'') <> '' AND NOT ${validDayKeySql('actual_checkout')})
             OR (COALESCE(TRIM(checkout_date),'') <> '' AND NOT ${validDayKeySql('checkout_date')})
             OR local_uuid IN (
               SELECT booking_uuid_cache FROM payments
               WHERE deleted_at IS NULL
                 AND COALESCE(is_voided, 0) = 0
                 AND COALESCE(is_pending_balance, 0) = 0
                 AND booking_uuid_cache IS NOT NULL
                 AND ${payValid} AND ${payDay} >= ?1
             )
           )`
        )
        .bind(sinceKey),
      db
        .prepare(
          `SELECT booking_uuid_cache, amount, payment_date, payment_method, revenue_type
           FROM payments
           WHERE deleted_at IS NULL
             AND COALESCE(is_voided, 0) = 0
             AND COALESCE(is_pending_balance, 0) = 0
             AND ${payValid} AND ${payDay} >= ?1`
        )
        .bind(sinceKey),
      db
        .prepare(
          `SELECT expense_type, amount, date FROM expenses
           WHERE deleted_at IS NULL
             AND ${expValid} AND ${expDay} >= ?1`
        )
        .bind(sinceKey),
      db
        .prepare(
          'SELECT basic_salary, status FROM employees WHERE deleted_at IS NULL'
        )
        .bind(),
      db
        .prepare(
          `SELECT transaction_type, amount, transaction_time
           FROM cash_transactions
           WHERE deleted_at IS NULL
             AND ${validDayKeySql('transaction_time')}
             AND substr(transaction_time,1,10) >= ?1`
        )
        .bind(sinceKey),
      // ما قبل النافذة (أو فاسد التاريخ): مجموعان — الكلي لرصيد
      // الصندوق، والمؤرخ الصالح لرصيد افتتاح النموذج.
      db
        .prepare(
          `SELECT COALESCE(SUM(amount),0) AS total,
                  COALESCE(SUM(CASE WHEN ${payValid} THEN amount ELSE 0 END),0) AS dated_total
           FROM payments
           WHERE deleted_at IS NULL
             AND COALESCE(is_voided, 0) = 0
             AND COALESCE(is_pending_balance, 0) = 0
             AND NOT (${payValid} AND ${payDay} >= ?1)`
        )
        .bind(sinceKey),
      db
        .prepare(
          `SELECT COALESCE(SUM(amount),0) AS total,
                  COALESCE(SUM(CASE WHEN ${expValid} THEN amount ELSE 0 END),0) AS dated_total
           FROM expenses
           WHERE deleted_at IS NULL
             AND NOT (${expValid} AND ${expDay} >= ?1)`
        )
        .bind(sinceKey),
    ]);

  const rooms = roomsRes.results as unknown as { c: number }[];
  const bookings = bookingsRes.results as unknown as FinanceBookingRow[];
  const payments = paymentsRes.results as unknown as FinancePaymentRow[];
  const expenses = expensesRes.results as unknown as FinanceExpenseRow[];
  const employees = employeesRes.results as unknown as FinanceEmployeeRow[];
  const cash = cashRes.results as unknown as FinanceCashRow[];
  const payAgg = (payAggRes.results as unknown as FinancePreWindowRow[])[0];
  const expAgg = (expAggRes.results as unknown as FinancePreWindowRow[])[0];

  return {
    bookings: bookings.map((b) => ({
      booking_uuid: String(b.booking_uuid ?? ''),
      checkin_date: String(b.checkin_date ?? ''),
      checkout_date: b.checkout_date == null ? null : String(b.checkout_date),
      actual_checkout: b.actual_checkout == null ? null : String(b.actual_checkout),
      status: String(b.status ?? ''),
      calculated_nights: Number(b.calculated_nights ?? 1),
      total_due_cached: Number(b.total_due_cached ?? 0),
      total_paid_cached: Number(b.total_paid_cached ?? 0),
    })),
    payments: payments.map((p) => ({
      booking_uuid_cache:
        p.booking_uuid_cache == null ? null : String(p.booking_uuid_cache),
      amount: Number(p.amount ?? 0),
      payment_date: String(p.payment_date ?? ''),
      payment_method: String(p.payment_method ?? ''),
      revenue_type: String(p.revenue_type ?? ''),
    })),
    expenses: expenses.map((e) => ({
      expense_type: String(e.expense_type ?? ''),
      amount: Number(e.amount ?? 0),
      date: String(e.date ?? ''),
    })),
    employees: employees.map((e) => ({
      basic_salary: Number(e.basic_salary ?? 0),
      status: String(e.status ?? ''),
    })),
    cashTransactions: cash.map((t) => ({
      transaction_type: String(t.transaction_type ?? ''),
      amount: Number(t.amount ?? 0),
      transaction_time: String(t.transaction_time ?? ''),
    })),
    totalRooms: rooms[0]?.c ?? 0,
    windowStart: sinceKey,
    preWindowPaymentsTotal: Number(payAgg?.total ?? 0),
    preWindowPaymentsDatedTotal: Number(payAgg?.dated_total ?? 0),
    preWindowExpensesTotal: Number(expAgg?.total ?? 0),
    preWindowExpensesDatedTotal: Number(expAgg?.dated_total ?? 0),
  };
}

// أسماء صفوف D1 الخام قبل التطبيع (snake_case كما في القاعدة)
interface FinanceBookingRow {
  booking_uuid: string;
  checkin_date: string;
  checkout_date: string | null;
  actual_checkout: string | null;
  status: string;
  calculated_nights: number;
  total_due_cached: number;
  total_paid_cached: number;
}
interface FinancePaymentRow {
  booking_uuid_cache: string | null;
  amount: number;
  payment_date: string;
  payment_method: string;
  revenue_type: string;
}
interface FinanceExpenseRow {
  expense_type: string;
  amount: number;
  date: string;
}
interface FinanceEmployeeRow {
  basic_salary: number;
  status: string;
}
interface FinanceCashRow {
  transaction_type: string;
  amount: number;
  transaction_time: string;
}
interface FinancePreWindowRow {
  total: number;
  dated_total: number;
}

// ─── مستودع اللقطات الأسبوعية (finance_snapshots) ────────────────

export interface FinanceSnapshotRow {
  id: number;
  label: string;
  scenario_key: string;
  scenario_json: string;
  model_start: string;
  model_end: string;
  opening_balance: number;
  total_inflow: number;
  total_outflow: number;
  financing_need: number;
  weeks_below_threshold: number;
  forecast_json: string;
  approved_by: string;
  approved_at: number;
}

export async function saveFinanceSnapshot(
  db: D1Database,
  snap: {
    label: string;
    scenarioKey: string;
    scenarioJson: string;
    modelStart: string;
    modelEnd: string;
    openingBalance: number;
    totalInflow: number;
    totalOutflow: number;
    financingNeed: number;
    weeksBelowThreshold: number;
    forecastJson: string;
    approvedBy: string;
  }
): Promise<FinanceSnapshotRow> {
  const approvedAt = Date.now();
  const res = await db
    .prepare(
      `INSERT INTO finance_snapshots
         (label, scenario_key, scenario_json, model_start, model_end,
          opening_balance, total_inflow, total_outflow, financing_need,
          weeks_below_threshold, forecast_json, approved_by, approved_at)
       VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13)`
    )
    .bind(
      snap.label,
      snap.scenarioKey,
      snap.scenarioJson,
      snap.modelStart,
      snap.modelEnd,
      snap.openingBalance,
      snap.totalInflow,
      snap.totalOutflow,
      snap.financingNeed,
      snap.weeksBelowThreshold,
      snap.forecastJson,
      snap.approvedBy,
      approvedAt
    )
    .run();

  const id = Number(res.meta?.last_row_id ?? 0);
  return {
    id,
    label: snap.label,
    scenario_key: snap.scenarioKey,
    scenario_json: snap.scenarioJson,
    model_start: snap.modelStart,
    model_end: snap.modelEnd,
    opening_balance: snap.openingBalance,
    total_inflow: snap.totalInflow,
    total_outflow: snap.totalOutflow,
    financing_need: snap.financingNeed,
    weeks_below_threshold: snap.weeksBelowThreshold,
    forecast_json: snap.forecastJson,
    approved_by: snap.approvedBy,
    approved_at: approvedAt,
  };
}

/** سجل مختصر (بدون forecast_json) لقائمة اللقطات. */
export interface FinanceSnapshotMeta {
  id: number;
  label: string;
  scenario_key: string;
  model_start: string;
  model_end: string;
  total_inflow: number;
  total_outflow: number;
  financing_need: number;
  approved_by: string;
  approved_at: number;
}

export async function listFinanceSnapshots(
  db: D1Database,
  limit = 26
): Promise<FinanceSnapshotMeta[]> {
  const capped = Math.min(Math.max(1, limit), 100);
  const res = await db
    .prepare(
      `SELECT id, label, scenario_key, model_start, model_end,
              total_inflow, total_outflow, financing_need,
              approved_by, approved_at
       FROM finance_snapshots
       ORDER BY approved_at DESC, id DESC
       LIMIT ${capped}`
    )
    .all<FinanceSnapshotMeta>();
  return (res.results ?? []).map((r) => ({
    ...r,
    id: Number(r.id),
    total_inflow: Number(r.total_inflow ?? 0),
    total_outflow: Number(r.total_outflow ?? 0),
    financing_need: Number(r.financing_need ?? 0),
    approved_at: Number(r.approved_at ?? 0),
  }));
}

export async function getFinanceSnapshot(
  db: D1Database,
  id: number
): Promise<FinanceSnapshotRow | null> {
  const res = await db
    .prepare('SELECT * FROM finance_snapshots WHERE id = ?1')
    .bind(id)
    .first<FinanceSnapshotRow>();
  return res ?? null;
}
