// ═══════════════════════════════════════════════════════════════
//  daily-report.ts — تقرير اليوم الفندقي الشامل (بناء وتجميع فقط)
//
//  الواقع (2026-12-25): لا يوجد أي إرسال Telegram في الـWorker —
//  فقط حقول إعدادات في app_settings (telegram_enabled/chat_id/
//  daily_report_*) بلا توكن بوت ولا مسار إرسال، وcron الصيانة
//  وحده. لذلك هذه الوحدة تبني التقرير وتُنسّقه نصاً جاهزاً
//  للإرسال مستقبلاً (Telegram أو غيره) دون ادعاء إرسال، وهي
//  المستعمَلة فعلياً الآن في مسار AI ‏daily_summary (ai.ts) الذي
//  كان يقتصر على مصروفات بالتاريخ التقويمي بلا ملخص نصي.
//
//  قواعد الأرقام (مطابقة لعقود التطبيق القائمة):
//  - اليوم الفندقي: hotel_day_key إن وُجد، وإلا يُشتق من وقت
//    القيد بحدّ 14:01 Asia/Aden (resolvePaymentHotelDayKey).
//  - الدفعة المحسوبة: مسند counted-payment.ts الموحّد المطابق
//    Android (أي علامة إبطال، معلّقة، رد مغادرة لحجز نشط تُستبعد)؛
//    المبطل/المعلّق يُعرض تنبيهاً ولا يدخل الإيراد.
//  - الرواتب النقدية: سحب راتب + سلفة فقط؛ الخصومات وأقساط
//    السلف غير نقدية فتُستبعد من المصروف النقدي والصافي وتُعرض
//    منفصلة للشفافية (تصنيف expense-kind.ts، مع fallback
//    legacy عند غياب expense_kind).
//  - أرصدة الحجوزات من remaining_balance_cached (قد يتأخر
//    الكاش عن الدفعات المحسوبة — يُصرَّح بذلك في النص).
//  - ريالات كاملة (ROUND لكل قيد) وأرقام إنجليزية فقط.
// ═══════════════════════════════════════════════════════════════

import { countedPaymentExpr, voidMarkedExpr } from './counted-payment';

// حالات ثنائية اللغة كما في ai.ts — الإنتاج يحمل الصيغ العربية،
// وكل فلتر حالة يجب أن يقبل اللغتين وإلا طابق صفر صفوف بصمت.
const ACTIVE_BOOKING_STATUSES = ['محجوزة', 'محجوز', 'نشط', 'active', 'confirmed', 'قيد الحجز', 'in_progress', 'مؤقت', 'provisional'];
const CANCELLED_BOOKING_STATUSES = ['ملغي', 'ملغى', 'cancelled', 'canceled'];
const AVAILABLE_ROOM_STATUSES = ['شاغرة', 'شاغره', 'متاحة', 'متاح', 'available', 'vacant', 'empty'];
const OCCUPIED_ROOM_STATUSES = ['محجوزة', 'محجوز', 'مشغولة', 'occupied', 'محجوز temporarily', 'نشط', 'active', 'مؤقت', 'provisional'];
const MAINTENANCE_ROOM_STATUSES = ['صيانة', 'تحت الصيانة', 'maintenance', 'عطل'];

function sqlList(values: readonly string[]): string {
  return `(${values.map((v) => `'${v.replace(/'/g, "''")}'`).join(',')})`;
}

/**
 * مفتاح اليوم الفندقي الحالي (حدّ 14:01 Asia/Aden) للحظة معطاة —
 * نفس عقد HotelTimeEngine في العميلين: قبل 14:01 بتوقيت عدن
 * ينتمي الوقت لليوم الفندقي السابق. الساعة محقونة للاختبار.
 */
export function hotelDayKeyAden(nowMs: number): string {
  const parts = new Intl.DateTimeFormat('en-CA', {
    timeZone: 'Asia/Aden',
    year: 'numeric', month: '2-digit', day: '2-digit',
    hour: '2-digit', minute: '2-digit', hourCycle: 'h23',
  }).formatToParts(new Date(nowMs));
  const get = (t: string) => parts.find((x) => x.type === t)?.value ?? '00';
  const day = `${get('year')}-${get('month')}-${get('day')}`;
  const minutes = Number(get('hour')) * 60 + Number(get('minute'));
  if (minutes >= 14 * 60 + 1) return day;
  const prev = new Date(`${day}T00:00:00Z`);
  prev.setUTCDate(prev.getUTCDate() - 1);
  return prev.toISOString().slice(0, 10);
}

/**
 * مفتاح اليوم الفندقي لقيد مالي: الصريح الصالح إن وُجد وإلا
 * يُشتق من وقت القيد بحدّ 14:01 Asia/Aden (نفس
 * resolvePaymentHotelDayKey في العميل): قيد بلا مفتاح الساعة
 * 01:00 ينتمي لليوم السابق لا لتاريخه التقويمي. التاريخ وحده
 * بلا وقت = يومه كما هو. النص بلا إزاحة جداري عدن، وذو
 * Z/±hh:mm (أو ±hhmm/±hh) لحظة تُحوَّل لعدن (UTC+3) قبل
 * الحدّ: 2026-05-19T10:00:00Z هي 13:00 عدن فيومها الفندقي
 * 18 مايو. الساعة أحادية الرقم (9:00) تُطبَّع 09:00 فلا
 * تنحرف بمقارنة نصية. التاريخ/الوقت المستحيل (2100-02-29)
 * يعيد NULL فلا يطابق أي مدى ولا يُدوَّر ليوم مختلق.
 * التعبير مضغوط عمداً: يُكرَّر داخل استعلامات D1 ذات حدّ
 * طول الجملة، وdatetime() في SQLite يرفض الأوقات والإزاحات
 * المستحيلة ويحوّل الإزاحة إلى UTC فنضيف 3 ساعات لعدن.
 */
export function hotelDayExpr(keyCol: string, dateCol: string): string {
  const k = `TRIM(${keyCol})`;
  const d = `TRIM(${dateCol})`;
  const pattern = `'[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]'`;
  // تطبيع: ساعة أحادية، أو إزاحة ±hh / ±hhmm إلى ±hh:mm.
  const norm = `(CASE
    WHEN substr(${d},13,1) = ':' THEN substr(${d},1,11) || '0' || substr(${d},12)
    WHEN substr(${d},-3,1) IN ('+','-') THEN ${d} || ':00'
    WHEN substr(${d},-5,1) IN ('+','-')
      THEN substr(${d},1,length(${d})-2) || ':' || substr(${d},-2)
    ELSE ${d} END)`;
  const hasZone = `(substr(${d},-1) IN ('Z','z')
    OR substr(${d},-6,1) IN ('+','-')
    OR substr(${d},-5,1) IN ('+','-')
    OR substr(${d},-3,1) IN ('+','-'))`;
  // وقت عدن الجداري، واليوم الفندقي تاريخه بعد طرح حدّ 14:01.
  const aden = `datetime(${norm}, CASE WHEN ${hasZone} THEN '+3 hours' ELSE '+0 seconds' END)`;
  return `(CASE
    WHEN ${k} GLOB ${pattern} AND date(${k}) = ${k} THEN ${k}
    WHEN substr(${d},1,10) NOT GLOB ${pattern}
      OR date(substr(${d},1,10)) IS NOT substr(${d},1,10) THEN NULL
    WHEN length(${d}) = 10 THEN substr(${d},1,10)
    ELSE date(${aden},'-14 hours','-1 minute') END)`;
}

/** expense_kind المحسوم: الصريح، وإلا تصنيف legacy (expense-kind.ts). */
const EXPENSE_KIND_EXPR = `CASE
  WHEN expense_kind IS NOT NULL THEN expense_kind
  WHEN TRIM(expense_type) IN ('رواتب', 'سحب راتب', 'سحب من الراتب') THEN 'salary_withdrawal'
  WHEN TRIM(expense_type) = 'سلفة' THEN 'salary_advance'
  WHEN TRIM(expense_type) = 'خصم من الراتب' AND is_auto_generated = 1
    AND description LIKE '%قسط سلفة%' THEN 'salary_installment'
  WHEN TRIM(expense_type) = 'خصم من الراتب' AND is_auto_generated = 1 THEN 'unclassified'
  WHEN TRIM(expense_type) IN ('خصم راتب', 'خصم', 'غياب', 'خصم من الراتب') THEN 'salary_deduction'
  ELSE 'normal'
END`;

export interface DailyReport {
  hotelDayFrom: string;
  hotelDayTo: string;
  rooms: {
    total: number;
    occupied: number;
    available: number;
    maintenance: number;
    other: number;
    occupancyPct: number;
    activeBookings: number;
  };
  movement: {
    arrivals: number;
    departuresActual: number;
    departuresScheduled: number;
  };
  finance: {
    revenue: number;
    revenueCount: number;
    voidedAmount: number;
    voidedCount: number;
    pendingAmount: number;
    pendingCount: number;
    expensesCash: number;
    expensesCashCount: number;
    salaryCash: number;
    salaryCashCount: number;
    operatingExpenses: number;
    nonCashDeductions: number;
    nonCashCount: number;
    net: number;
  };
  balances: {
    remainingBalance: number;
    bookingsWithBalance: number;
    creditBalance: number;
    unsettledDebts: number;
    unsettledDebtsCount: number;
  };
  alerts: string[];
}

const num = (v: unknown): number => Math.round(Number(v ?? 0)) || 0;

/**
 * يجمع تقرير مدى يوم فندقي [from, to] من D1 (قراءة فقط).
 * الغرف/الأرصدة/الديون لقطة حالية، والحركة والمالية داخل المدى.
 */
export async function buildDailyReport(
  db: D1Database,
  from: string,
  to: string,
): Promise<DailyReport> {
  const roomsRow = await db.prepare(
    `SELECT COUNT(*) AS total,
       COALESCE(SUM(CASE WHEN status IN ${sqlList(OCCUPIED_ROOM_STATUSES)} THEN 1 ELSE 0 END), 0) AS occupied,
       COALESCE(SUM(CASE WHEN status IN ${sqlList(AVAILABLE_ROOM_STATUSES)} THEN 1 ELSE 0 END), 0) AS available,
       COALESCE(SUM(CASE WHEN status IN ${sqlList(MAINTENANCE_ROOM_STATUSES)} THEN 1 ELSE 0 END), 0) AS maintenance
     FROM rooms WHERE deleted_at IS NULL`,
  ).first<{ total: number; occupied: number; available: number; maintenance: number }>();

  const bookingsRow = await db.prepare(
    `SELECT
       COALESCE(SUM(CASE WHEN status IN ${sqlList(ACTIVE_BOOKING_STATUSES)} THEN 1 ELSE 0 END), 0) AS active_bookings,
       COALESCE(SUM(CASE WHEN status NOT IN ${sqlList(CANCELLED_BOOKING_STATUSES)}
         AND ${hotelDayExpr('hotel_day_checkin', 'checkin_date')} BETWEEN ?1 AND ?2 THEN 1 ELSE 0 END), 0) AS arrivals,
       COALESCE(SUM(CASE WHEN actual_checkout IS NOT NULL AND TRIM(actual_checkout) <> ''
         AND ${hotelDayExpr("''", 'actual_checkout')} BETWEEN ?1 AND ?2 THEN 1 ELSE 0 END), 0) AS departures_actual,
       COALESCE(SUM(CASE WHEN status IN ${sqlList(ACTIVE_BOOKING_STATUSES)}
         AND (actual_checkout IS NULL OR TRIM(actual_checkout) = '')
         AND checkout_date IS NOT NULL
         AND ${hotelDayExpr('hotel_day_checkout', 'checkout_date')} BETWEEN ?1 AND ?2
         THEN 1 ELSE 0 END), 0) AS departures_scheduled,
       COALESCE(SUM(CASE WHEN status IN ${sqlList(ACTIVE_BOOKING_STATUSES)}
         AND checkout_date IS NOT NULL AND ${hotelDayExpr('hotel_day_checkout', 'checkout_date')} < ?2
         AND (actual_checkout IS NULL OR TRIM(actual_checkout) = '') THEN 1 ELSE 0 END), 0) AS overdue,
       COALESCE(SUM(CASE WHEN status IN ${sqlList(ACTIVE_BOOKING_STATUSES)}
         THEN MAX(ROUND(COALESCE(remaining_balance_cached, 0)), 0) ELSE 0 END), 0) AS remaining_balance,
       COALESCE(SUM(CASE WHEN status IN ${sqlList(ACTIVE_BOOKING_STATUSES)}
         AND ROUND(COALESCE(remaining_balance_cached, 0)) > 0 THEN 1 ELSE 0 END), 0) AS bookings_with_balance,
       COALESCE(SUM(CASE WHEN status IN ${sqlList(ACTIVE_BOOKING_STATUSES)}
         THEN MIN(ROUND(COALESCE(remaining_balance_cached, 0)), 0) ELSE 0 END), 0) AS credit_balance
     FROM bookings WHERE deleted_at IS NULL`,
  ).bind(from, to).first<Record<string, number>>();

  const paymentsRow = await db.prepare(
    `SELECT
       COALESCE(SUM(CASE WHEN ${countedPaymentExpr('payments')}
         THEN ROUND(amount) ELSE 0 END), 0) AS revenue,
       COALESCE(SUM(CASE WHEN ${countedPaymentExpr('payments')}
         THEN 1 ELSE 0 END), 0) AS revenue_count,
       COALESCE(SUM(CASE WHEN ${voidMarkedExpr('payments')} THEN ROUND(amount) ELSE 0 END), 0) AS voided_amount,
       COALESCE(SUM(CASE WHEN ${voidMarkedExpr('payments')} THEN 1 ELSE 0 END), 0) AS voided_count,
       COALESCE(SUM(CASE WHEN NOT ${voidMarkedExpr('payments')} AND COALESCE(is_pending_balance, 0) <> 0
         THEN ROUND(amount) ELSE 0 END), 0) AS pending_amount,
       COALESCE(SUM(CASE WHEN NOT ${voidMarkedExpr('payments')} AND COALESCE(is_pending_balance, 0) <> 0
         THEN 1 ELSE 0 END), 0) AS pending_count
     FROM payments
     WHERE deleted_at IS NULL AND ${hotelDayExpr('hotel_day_key', 'payment_date')} BETWEEN ?1 AND ?2`,
  ).bind(from, to).first<Record<string, number>>();

  const expensesRow = await db.prepare(
    `SELECT
       COALESCE(SUM(CASE WHEN kind NOT IN ('salary_deduction', 'salary_installment')
         THEN amt ELSE 0 END), 0) AS expenses_cash,
       COALESCE(SUM(CASE WHEN kind NOT IN ('salary_deduction', 'salary_installment')
         THEN 1 ELSE 0 END), 0) AS expenses_cash_count,
       COALESCE(SUM(CASE WHEN kind IN ('salary_withdrawal', 'salary_advance')
         THEN amt ELSE 0 END), 0) AS salary_cash,
       COALESCE(SUM(CASE WHEN kind IN ('salary_withdrawal', 'salary_advance')
         THEN 1 ELSE 0 END), 0) AS salary_cash_count,
       COALESCE(SUM(CASE WHEN kind IN ('salary_deduction', 'salary_installment')
         THEN amt ELSE 0 END), 0) AS non_cash,
       COALESCE(SUM(CASE WHEN kind IN ('salary_deduction', 'salary_installment')
         THEN 1 ELSE 0 END), 0) AS non_cash_count
     FROM (
       SELECT ${EXPENSE_KIND_EXPR} AS kind, ROUND(amount) AS amt
       FROM expenses
       WHERE deleted_at IS NULL AND ${hotelDayExpr('hotel_day_key', 'date')} BETWEEN ?1 AND ?2
     )`,
  ).bind(from, to).first<Record<string, number>>();

  const debtsRow = await db.prepare(
    `SELECT COALESCE(SUM(ROUND(COALESCE(remaining_amount, 0))), 0) AS unsettled,
       COUNT(*) AS unsettled_count
     FROM debts
     WHERE deleted_at IS NULL AND COALESCE(is_settled, 0) = 0
       AND ROUND(COALESCE(remaining_amount, 0)) > 0`,
  ).first<{ unsettled: number; unsettled_count: number }>();

  const totalRooms = num(roomsRow?.total);
  const occupied = num(roomsRow?.occupied);
  const available = num(roomsRow?.available);
  const maintenance = num(roomsRow?.maintenance);
  const revenue = num(paymentsRow?.revenue);
  const expensesCash = num(expensesRow?.expenses_cash);
  const salaryCash = num(expensesRow?.salary_cash);
  const overdue = num(bookingsRow?.overdue);
  const voidedCount = num(paymentsRow?.voided_count);
  const pendingCount = num(paymentsRow?.pending_count);
  const net = revenue - expensesCash;

  const alerts: string[] = [];
  if (overdue > 0) alerts.push(`حجوزات متأخرة عن المغادرة: ${overdue}`);
  if (maintenance > 0) alerts.push(`غرف في الصيانة: ${maintenance}`);
  if (voidedCount > 0) alerts.push(`دفعات مبطلة في المدى (خارج الإيراد): ${voidedCount} بمبلغ ${fmt(num(paymentsRow?.voided_amount))} ريال`);
  if (pendingCount > 0) alerts.push(`دفعات معلّقة في المدى (خارج الإيراد): ${pendingCount} بمبلغ ${fmt(num(paymentsRow?.pending_amount))} ريال`);
  if (net < 0) alerts.push(`الصافي النقدي سالب: ${fmt(net)} ريال`);
  if (num(debtsRow?.unsettled_count) > 0) alerts.push(`ديون غير مسددة: ${num(debtsRow?.unsettled_count)} بمبلغ ${fmt(num(debtsRow?.unsettled))} ريال`);

  return {
    hotelDayFrom: from,
    hotelDayTo: to,
    rooms: {
      total: totalRooms,
      occupied,
      available,
      maintenance,
      other: Math.max(totalRooms - occupied - available - maintenance, 0),
      occupancyPct: totalRooms > 0 ? Math.round((occupied / totalRooms) * 1000) / 10 : 0,
      activeBookings: num(bookingsRow?.active_bookings),
    },
    movement: {
      arrivals: num(bookingsRow?.arrivals),
      departuresActual: num(bookingsRow?.departures_actual),
      departuresScheduled: num(bookingsRow?.departures_scheduled),
    },
    finance: {
      revenue,
      revenueCount: num(paymentsRow?.revenue_count),
      voidedAmount: num(paymentsRow?.voided_amount),
      voidedCount,
      pendingAmount: num(paymentsRow?.pending_amount),
      pendingCount,
      expensesCash,
      expensesCashCount: num(expensesRow?.expenses_cash_count),
      salaryCash,
      salaryCashCount: num(expensesRow?.salary_cash_count),
      operatingExpenses: expensesCash - salaryCash,
      nonCashDeductions: num(expensesRow?.non_cash),
      nonCashCount: num(expensesRow?.non_cash_count),
      net,
    },
    balances: {
      remainingBalance: num(bookingsRow?.remaining_balance),
      bookingsWithBalance: num(bookingsRow?.bookings_with_balance),
      creditBalance: Math.abs(num(bookingsRow?.credit_balance)),
      unsettledDebts: num(debtsRow?.unsettled),
      unsettledDebtsCount: num(debtsRow?.unsettled_count),
    },
    alerts,
  };
}

/** عدد صحيح بأرقام إنجليزية وفواصل آلاف (حتمي بلا اعتماد على ICU). */
export function fmt(value: number): string {
  const rounded = Math.round(value);
  const sign = rounded < 0 ? '-' : '';
  const digits = String(Math.abs(rounded));
  return sign + digits.replace(/\B(?=(\d{3})+(?!\d))/g, ',');
}

function fmtPct(pct: number): string {
  return Number.isInteger(pct) ? String(pct) : pct.toFixed(1);
}

/**
 * نص التقرير الكامل بأقسام ثابتة: تنفيذي، غرف/إشغال، حركة،
 * مالي باليوم الفندقي، أرصدة/ديون، تنبيهات. صالح كجسم رسالة
 * Telegram مستقبلاً كما هو — لكن لا إرسال هنا.
 */
export function formatDailyReportText(report: DailyReport): string {
  const { rooms, movement, finance, balances } = report;
  const range = report.hotelDayFrom === report.hotelDayTo
    ? `اليوم الفندقي ${report.hotelDayFrom}`
    : `الأيام الفندقية من ${report.hotelDayFrom} إلى ${report.hotelDayTo}`;
  const lines: string[] = [
    `تقرير مارينا — ${range}`,
    '',
    'الملخص التنفيذي:',
    `- الصافي النقدي: ${fmt(finance.net)} ريال (إيراد ${fmt(finance.revenue)} − مصروف نقدي ${fmt(finance.expensesCash)})`,
    `- الإشغال الحالي: ${rooms.occupied}/${rooms.total} غرفة (${fmtPct(rooms.occupancyPct)}%)`,
    `- وصولات المدى: ${movement.arrivals}، مغادرات فعلية: ${movement.departuresActual}`,
    '',
    'الغرف والإشغال (حالياً):',
    `- مشغولة: ${rooms.occupied}، شاغرة: ${rooms.available}، صيانة: ${rooms.maintenance}${rooms.other > 0 ? `، أخرى: ${rooms.other}` : ''}، الإجمالي: ${rooms.total}`,
    `- نسبة الإشغال: ${fmtPct(rooms.occupancyPct)}%، حجوزات نشطة: ${rooms.activeBookings}`,
    '',
    'الحركة في المدى:',
    `- وصولات: ${movement.arrivals}`,
    `- مغادرات فعلية: ${movement.departuresActual}، مغادرات مجدولة لحجوزات نشطة: ${movement.departuresScheduled}`,
    '',
    'المالي باليوم الفندقي:',
    `- الإيراد المحسوب: ${fmt(finance.revenue)} ريال (${finance.revenueCount} دفعة)`,
    `- المصروف النقدي: ${fmt(finance.expensesCash)} ريال (${finance.expensesCashCount} قيد)`,
    `- منه رواتب نقدية (سحب/سلفة): ${fmt(finance.salaryCash)} ريال (${finance.salaryCashCount} قيد)، وتشغيلي: ${fmt(finance.operatingExpenses)} ريال`,
  ];
  if (finance.nonCashCount > 0) {
    lines.push(`- خصومات/أقساط غير نقدية (خارج الصافي): ${fmt(finance.nonCashDeductions)} ريال (${finance.nonCashCount} قيد)`);
  }
  lines.push(
    `- الصافي النقدي: ${fmt(finance.net)} ريال`,
    '',
    'الأرصدة والديون (حالياً):',
    `- متبقٍ على حجوزات نشطة: ${fmt(balances.remainingBalance)} ريال على ${balances.bookingsWithBalance} حجزاً (حسب كاش الحجوزات)`,
  );
  if (balances.creditBalance > 0) {
    lines.push(`- رصيد دائن للنزلاء (دفع زائد): ${fmt(balances.creditBalance)} ريال`);
  }
  lines.push(
    `- ديون غير مسددة: ${fmt(balances.unsettledDebts)} ريال (${balances.unsettledDebtsCount} ديناً)`,
    '',
    'التنبيهات:',
    ...(report.alerts.length > 0 ? report.alerts.map((a) => `- ${a}`) : ['- لا تنبيهات']),
  );
  return lines.join('\n');
}

/** صف مسطّح لعقد rows في مسار AI (كما في occupancy_summary). */
export function dailyReportRow(report: DailyReport): Record<string, number | string> {
  return {
    hotel_day_from: report.hotelDayFrom,
    hotel_day_to: report.hotelDayTo,
    total_rooms: report.rooms.total,
    occupied_rooms: report.rooms.occupied,
    available_rooms: report.rooms.available,
    maintenance_rooms: report.rooms.maintenance,
    occupancy_pct: report.rooms.occupancyPct,
    active_bookings: report.rooms.activeBookings,
    arrivals: report.movement.arrivals,
    departures_actual: report.movement.departuresActual,
    departures_scheduled: report.movement.departuresScheduled,
    revenue: report.finance.revenue,
    revenue_count: report.finance.revenueCount,
    expenses_cash: report.finance.expensesCash,
    expenses_cash_count: report.finance.expensesCashCount,
    salary_cash: report.finance.salaryCash,
    operating_expenses: report.finance.operatingExpenses,
    non_cash_deductions: report.finance.nonCashDeductions,
    net: report.finance.net,
    remaining_balance: report.balances.remainingBalance,
    bookings_with_balance: report.balances.bookingsWithBalance,
    credit_balance: report.balances.creditBalance,
    unsettled_debts: report.balances.unsettledDebts,
    unsettled_debts_count: report.balances.unsettledDebtsCount,
    alerts_count: report.alerts.length,
  };
}
